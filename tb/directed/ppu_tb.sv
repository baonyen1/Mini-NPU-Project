`timescale 1ns / 1ps

// Directed + random self-checking test of rtl/npu/ppu.sv alone (plan 2027-01-01, Task 3). No UVM.
//
// The golden is npu_ref through DPI-C. npu_ref has no way to preset an accumulator, so the testbench
// lets the model work on the sum: for image j it runs one NPU_OP_STR with all accumulators 0 and
// bias'[i] = acc[4*i + j] + bias[i] (mod 2^32, added here), and takes the first word of the result.
// The PPU gets acc and bias separately, so its own adder is still checked. Some cases also have
// results worked out by hand, so an error shared with the model is caught.
//
// Checked for every vector: all 16 bytes and their position (4j + i), done is one cycle long and
// arrives within LAT_MAX cycles of start, always after the same number of cycles.
/* verilator lint_off WIDTHTRUNC */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off BLKSEQ */
/* verilator lint_off SYNCASYNCNET */
module ppu_tb;
    import npu_pkg::*;
    import npu_dpi_pkg::*;

    localparam int N_RANDOM = 10000;
    localparam int LAT_MAX  = 24;                       // cycles from start to done (plan Task 3)

    logic                               clk = 1'b0;
    logic                               rst_n = 1'b0;
    logic                               start = 1'b0;
    logic [PE_ROWS*PE_COLS-1:0][31:0]   acc = '0;
    logic [PE_ROWS-1:0][31:0]           bias = '0;
    logic [31:0]                        m = 32'd0;
    logic [4:0]                         s = 5'd1;
    logic                               done;
    logic [PORT_B_W-1:0]                quad;

    ppu dut (.*);

    initial forever #5 clk = ~clk;

    int errors = 0;
    int vectors = 0;
    int latency = -1;                                   // start -> done, set by the first vector
    int n_done = 0;                                     // cycles with done = 1
    int n_zero = 0, n_sat = 0, n_mid = 0;               // what the random vectors covered

    always @(negedge clk) if (done === 1'b1) n_done++;

    task automatic fail(input string msg);
        errors++;
        if (errors <= 10) $display("FAIL %s", msg);
    endtask

    task automatic tick();
        @(posedge clk);
        #1;
    endtask

    function automatic int unsigned xorshift32(input int unsigned x);
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        return x;
    endfunction
    int unsigned rng = 32'h2027_0101;
    function automatic int unsigned rnd();
        rng = xorshift32(rng);
        return rng;
    endfunction

    // the quad STORE_RESULT must write for the current inputs, from npu_ref
    task automatic golden(output logic [PORT_B_W-1:0] want);
        for (int j = 0; j < PE_COLS; j++) begin
            for (int i = 0; i < PE_ROWS; i++) npu_ref_mem_write(i, acc[PE_COLS * i + j] + bias[i]);
            npu_ref_mem_write(4, m);
            npu_ref_mem_write(5, 32'(s));
            npu_ref_cmd(OP_STR, DTCM_BASE + 32'h100, DTCM_BASE, 0);
            want[32 * j +: 32] = npu_ref_mem_read(32'h40);
        end
        if ((npu_ref_status() & ST_ERR_MASK) != 0) fail("npu_ref raised an error: a testbench bug");
    endtask

    // Called just after an edge. Runs one operation and returns just after the edge that ends the done
    // cycle, so consecutive calls start the next operation in the cycle right after done.
    task automatic run(input string where, output logic [PORT_B_W-1:0] got);
        int n;
        logic [PORT_B_W-1:0] want;
        golden(want);
        start = 1'b1;
        tick();
        start = 1'b0;
        n = 1;                                          // cycles since the start cycle
        while (done !== 1'b1 && n < 100) begin
            tick();
            n++;
        end
        got = quad;
        if (done !== 1'b1)      fail({where, ": done never came"});
        else if (n > LAT_MAX)   fail($sformatf("%s: done after %0d cycles, limit %0d", where, n, LAT_MAX));
        if (latency < 0) latency = n;
        if (n != latency)       fail($sformatf("%s: done after %0d cycles, %0d before", where, n, latency));
        if (quad !== want)
            fail($sformatf("%s: quad %032x, expected %032x (M=%0d S=%0d)", where, quad, want, m, s));
        tick();
        if (done !== 1'b0)      fail({where, ": done is longer than one cycle"});
        vectors++;
    endtask

    // all 16 accumulators and biases 0 except a[i] in every image: one hand case per row
    task automatic hand(input string where, input logic [31:0] a0, input logic [31:0] a1, input logic [31:0] a2,
                        input logic [31:0] a3, input logic [31:0] mm, input logic [4:0] ss, input logic [31:0] want);
        logic [PORT_B_W-1:0] got;
        for (int j = 0; j < PE_COLS; j++) begin
            acc[0 + j] = a0; acc[4 + j] = a1; acc[8 + j] = a2; acc[12 + j] = a3;
        end
        bias = '0; m = mm; s = ss;
        run(where, got);
        if (got !== {4{want}}) fail($sformatf("%s: quad %032x, by hand 4 x %08x", where, got, want));
    endtask

    logic [PORT_B_W-1:0] q;

    initial begin
        npu_ref_reset();
        repeat (2) tick();
        rst_n = 1'b1;
        tick();
        if (done !== 1'b0) fail("done after reset");

        // ---- hand cases; want = {row 3, row 2, row 1, row 0} -----------------------------------
        hand("MNIST-like",      100000, -50000, 200000, 0,  768, 20, {8'd0, 8'd127, 8'd0, 8'd73});
        hand("clamp edges",     126, 127, 128, -1,          2, 1,    {8'd0, 8'd127, 8'd127, 8'd126});
        hand("rounding ties",   1, 3, 5, -1,                1, 1,    {8'd0, 8'd3, 8'd2, 8'd1});     // x.5 rounds up
        hand("just below ties", 1, 3, 5, 7,                 1, 2,    {8'd2, 8'd1, 8'd1, 8'd0});
        hand("S = 31",          32'h3FFF_FFFF, 32'h4000_0000, 32'h7FFF_FFFF, 32'h8000_0000, 1, 31, 32'd0);
        hand("product wraps",   32'h4000_0000, 32'h2000_0000, 32'h4000_0001, 5, 4, 2, {8'd5, 8'd1, 8'd0, 8'd0});
        hand("negative M",      -5, 5, -127, -128,          32'hFFFF_FFFE, 1, {8'd127, 8'd127, 8'd0, 8'd5});

        // ---- layout: 16 different results, so any swap of i and j or of bytes shows ------------
        for (int n = 0; n < 16; n++) acc[n] = 7 * n;                       // acc[4i + j] = 28i + 7j
        bias = {32'd40, 32'd3, 32'd20, 32'd1};                             // rows 3, 2, 1, 0
        m = 1; s = 1;
        run("layout", q);
        for (int j = 0; j < 4; j++)
            for (int i = 0; i < 4; i++) begin
                int want;
                want = (28 * i + 7 * j + (i == 0 ? 1 : i == 1 ? 20 : i == 2 ? 3 : 40) + 1) >> 1;
                if (q[8 * (4 * j + i) +: 8] !== want[7:0])
                    fail($sformatf("layout: byte %0d = %0d, by hand %0d", 4 * j + i, q[8 * (4 * j + i) +: 8], want));
            end

        // ---- random: S over 1..31; most values scaled so the result lands around 0..127 --------
        for (int n = 0; n < N_RANDOM; n++) begin
            s = 1 + (n % 31);
            m = (rnd() & 32'hF) == 0 ? rnd() : 1 + (rnd() >> (12 + rnd() % 19));
            for (int e = 0; e < 16; e++) begin
                longint lim, v;
                int unsigned pick;
                lim = (longint'(150) <<< s) / longint'(m) + 1;
                if (lim > 64'h7FFF_FFFF) lim = 64'h7FFF_FFFF;
                v    = longint'(rnd());
                pick = rnd() & 32'h7;
                case (pick)
                    0:       acc[e] = v;
                    1:       acc[e] = -(v % lim);
                    default: acc[e] = v % lim;
                endcase
            end
            for (int i = 0; i < 4; i++) begin
                bias[i] = (rnd() & 32'h7) == 0 ? rnd() : $signed(rnd()) >>> 20;
                if ((n & 1) != 0) bias[i] = $signed(rnd()) >>> 4;
                if ((n & 1) != 0) for (int j = 0; j < 4; j++) acc[4 * i + j] -= bias[i];   // large, cancelling
            end
            run($sformatf("random %0d", n), q);
            for (int b = 0; b < 16; b++)
                if (q[8 * b +: 8] == 8'd0) n_zero++;
                else if (q[8 * b +: 8] == 8'd127) n_sat++;
                else n_mid++;
        end
        if (n_zero < 10000 || n_sat < 10000 || n_mid < 40000)
            fail($sformatf("random vectors are lopsided: %0d zero, %0d saturated, %0d between", n_zero, n_sat, n_mid));

        // ---- idle: no done without a start; reset in the middle kills the operation ------------
        n_done = 0;
        repeat (40) tick();
        if (n_done != 0) fail("done without a start");
        for (int c = 0; c < latency; c++) begin
            start = 1'b1;
            tick();
            start = 1'b0;
            repeat (c) tick();
            rst_n = 1'b0;
            #1 if (done !== 1'b0) fail($sformatf("done during reset (cycle %0d)", c));
            tick();
            rst_n = 1'b1;
            n_done = 0;
            repeat (30) tick();
            if (n_done != 0) fail($sformatf("done after a reset in cycle %0d of an operation", c));
            run("after a reset", q);
        end

        $display("ppu_tb: %0d vectors, start to done %0d cycles, random bytes: %0d zero, %0d saturated, %0d between",
                 vectors, latency, n_zero, n_sat, n_mid);
        $display("SCOREBOARD ppu_tb vectors=%0d bytes=%0d mismatches=%0d", vectors, 16 * vectors, errors);
        if (errors == 0) begin
            $display("RESULT: PASS");
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
            $fatal(1, "ppu_tb failed");
        end
    end

    // a stuck run must fail, not hang
    initial begin
        #(10 * 2_000_000);
        $fatal(1, "FAIL global timeout");
    end
endmodule
