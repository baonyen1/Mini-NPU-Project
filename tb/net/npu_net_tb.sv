`timescale 1ns / 1ps

// npu_net_tb - runs whole networks on npu_top and compares every logit with the golden model (plan
// 2027-01-01, Task 9; coverage review 2027-01-01, gap G2). Plain SystemVerilog, no UVM.
//
// The firmware (tb/net/fw) reads the network from the DTCM, runs one batch of 4 images, writes
// BATCH_DONE and waits. This testbench then, through the DTCM backdoor and only while the firmware
// polls its mailbox:
//   1  reads the int32 logits and compares them with golden.hex (from model/py/pack_weights.py),
//   2  writes the images of the next batch and mailbox = 1, or mailbox = 2 after the last batch.
// The firmware never sees the golden values. With a second network the testbench asserts reset, replaces
// the whole DTCM and starts again with the same ITCM image: same hardware, same firmware, other data (W3).
//
//   +ITCM=<hex>        firmware image (read by itcm.sv)
//   +NET0=<dir>        directory written by pack_weights.py; +NET1=<dir> a second network after a reset
//   +N_BATCH=<n>       only the first n batches (default: all)
//   +ORDER_SEED=<n>    run the batches in a random order (0 = in order); the logits of an image must not change
//   +CORRUPT=1         negative test: flips the signs of one weight word that is known to matter; must FAIL
//   +TIMEOUT_CYC=<n>   cycles allowed for one batch (default 40,000,000: the CPU-only variant is slow)
//
// Verdict, last line: "RESULT: PASS" needs every logit of every batch right, SIM_CTRL PASS from the firmware
// (no npu_status error bit), no npu_top_chk error and no assertion failure.
// "NET ..." lines give the measured numbers. Loading images through the backdoor takes no simulated time and
// is not part of the cycle counts.
/* verilator lint_off BLKSEQ */
/* verilator lint_off SYNCASYNCNET */
module npu_net_tb;
    import npu_pkg::*;

    localparam logic [31:0] SIM_CTRL = 32'h0002_0000;
    localparam logic [31:0] SIM_PUTC = 32'h0002_0004;
    localparam int unsigned WORDS    = DTCM_BYTES / 4;
    localparam int unsigned MAX_XW   = 1 << 21;              // input words of all batches
    localparam int unsigned MAX_LOG  = 1 << 17;              // golden logits
    localparam int unsigned MAX_IMG  = 1 << 14;

    logic        clk = 1'b0;
    logic        rst_n = 1'b0;
    logic        mmio_we;
    logic [31:0] mmio_addr, mmio_wdata;

    npu_top dut (.clk(clk), .rst_n(rst_n), .mmio_we(mmio_we), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata));

    mac_engine_bind  u_mac_engine_bind ();
    npu_top_sva_bind u_npu_top_sva_bind ();

    always #5 clk = ~clk;

    // ---- files of the current network --------------------------------------------------------------
    logic [31:0] img  [0:WORDS-1];
    logic [31:0] xb   [0:MAX_XW-1];
    logic [31:0] gold [0:MAX_LOG-1];
    logic [31:0] lab  [0:MAX_IMG-1];
    logic [31:0] meta [0:3];                                 // n_batches, n_real, x words per batch, weak word

    int unsigned n_total, n_real, x_words, n_layers;
    int unsigned x_w, logit_w, ctl_w;                        // DTCM word indexes
    int unsigned order [$];

    int unsigned bad_total = 0;                              // over all networks
    int unsigned n_batch_arg = 0, order_seed = 0, timeout_cyc = 40_000_000;
    bit          corrupt = 1'b0;

    function automatic int unsigned word_of(input logic [31:0] byte_addr);
        return (byte_addr - DTCM_BASE) >> 2;
    endfunction

    function automatic int unsigned xorshift32(input int unsigned x);
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        return x;
    endfunction

    task automatic load_net(input string dir);
        int unsigned nb, r, j, t;
        for (int i = 0; i < 4; i++) meta[i] = 'x;
        $readmemh({dir, "/dtcm.hex"}, img);
        $readmemh({dir, "/x_batches.hex"}, xb);
        $readmemh({dir, "/golden.hex"}, gold);
        $readmemh({dir, "/labels.hex"}, lab);
        $readmemh({dir, "/meta.hex"}, meta);
        if ($isunknown(meta[0]) || meta[0] == 0 || img[0] != 32'h4E50_5531) $fatal(1, "npu_net_tb: no network in %s", dir);
        nb       = meta[0];
        n_real   = meta[1];
        x_words  = meta[2];
        n_layers = img[1];
        n_total  = (n_batch_arg != 0 && n_batch_arg < nb) ? n_batch_arg : nb;
        if (nb * x_words > MAX_XW || nb * 4 * n_real > MAX_LOG || nb * 4 > MAX_IMG)
            $fatal(1, "npu_net_tb: %s is larger than the testbench arrays", dir);
        logit_w = word_of(img[2]);
        ctl_w   = word_of(img[3]);
        x_w     = word_of(img[4 + 5]);                       // layer 0, field "in"
        if (corrupt) img[meta[3]] ^= 32'h8080_8080;
        order.delete();
        for (int unsigned b = 0; b < n_total; b++) order.push_back(b);
        if (order_seed != 0) begin                           // Fisher-Yates
            r = order_seed * 32'h9E37_79B9;
            for (int unsigned i = n_total - 1; i > 0; i--) begin
                r = xorshift32(r);
                j = r % (i + 1);
                t = order[i];
                order[i] = order[j];
                order[j] = t;
            end
        end
        for (int unsigned w = 0; w < WORDS; w++) dut.u_dtcm.poke(WORD_ADDR_W'(w), img[w]);
        put_images(order[0]);
    endtask

    task automatic put_images(input int unsigned b);
        for (int unsigned w = 0; w < x_words; w++) dut.u_dtcm.poke(WORD_ADDR_W'(x_w + w), xb[b * x_words + w]);
    endtask

    // ---- one network --------------------------------------------------------------------------------
    // Everything here acts at falling edges. A core store holds mmio_* for the whole cycle, so sampling at the
    // falling edge sees each store exactly once, and the DTCM has already taken every older store.
    localparam int EV_NONE = 0, EV_BATCH = 1, EV_PASS = 2, EV_FAIL = 3, EV_TIMEOUT = 4;

    // n and n_busy: clock cycles, and cycles in which the engine was busy, until the event
    task automatic wait_event(input int unsigned limit, output int ev, output int unsigned n, output int unsigned n_busy);
        ev     = EV_NONE;
        n      = 0;
        n_busy = 0;
        while (ev == EV_NONE) begin
            @(negedge clk);
            n++;
            if (dut.u_mac_engine.busy === 1'b1) n_busy++;
            if (mmio_we === 1'b1 && mmio_addr == SIM_CTRL) begin
                case (mmio_wdata)
                    32'h10:  ev = EV_BATCH;
                    32'h1:   ev = EV_PASS;
                    default: ev = EV_FAIL;
                endcase
            end else if (mmio_we === 1'b1 && mmio_addr == SIM_PUTC) $write("%c", mmio_wdata[7:0]);
            if (ev == EV_NONE && n >= limit) ev = EV_TIMEOUT;
        end
    endtask

    task automatic check_batch(input int unsigned b, inout int unsigned bad, inout int unsigned right);
        logic signed [31:0] got, want, best;
        int unsigned label, b_bad;
        b_bad = 0;
        for (int unsigned j = 0; j < 4; j++) begin
            best  = 32'sh8000_0000;
            label = 0;
            for (int unsigned i = 0; i < n_real; i++) begin
                // tile i/4 is one block of 16 words; in it, word 4j + (i mod 4) is image j, output i
                got  = dut.u_dtcm.peek(WORD_ADDR_W'(logit_w + 16 * (i / 4) + 4 * j + (i % 4)));
                want = gold[(4 * b + j) * n_real + i];
                if (got !== want) begin
                    b_bad++;
                    if (bad + b_bad <= 5)
                        $display("MISMATCH batch %0d image %0d output %0d: %0d, golden %0d", b, 4 * b + j, i, got, want);
                end
                if (got > best) begin best = got; label = i; end
            end
            if (label == lab[4 * b + j]) right++;
        end
        bad += b_bad;
    endtask

    task automatic run_net(input string dir);
        int unsigned     bad, right;
        int              ev;
        longint unsigned cyc_sum, busy_sum, ins_sum;
        int unsigned     cyc_min, cyc_max, c, b, ins, n, n_busy;
        ev = EV_NONE; bad = 0; right = 0; cyc_sum = 0; busy_sum = 0; ins_sum = 0; cyc_min = '1; cyc_max = 0;
        load_net(dir);
        repeat (5) @(posedge clk);
        @(negedge clk) rst_n = 1'b1;
        for (int unsigned i = 0; i < n_total; i++) begin
            wait_event(timeout_cyc, ev, n, n_busy);
            if (ev != EV_BATCH) begin
                $display("npu_net_tb: batch %0d of %s: %s", order[i], dir, ev == EV_TIMEOUT ? "TIMEOUT" : "the firmware stopped early");
                bad_total++;
                break;
            end
            check_batch(order[i], bad, right);
            if (dut.u_dtcm.peek(WORD_ADDR_W'(ctl_w)) !== 32'd0) begin   // a slower host would be overrun
                $display("npu_net_tb: batch %0d of %s: the firmware did not take the mailbox back to 0", order[i], dir);
                bad_total++;
            end
            c = dut.u_dtcm.peek(WORD_ADDR_W'(ctl_w + 1));
            cyc_sum  += 64'(c);
            if (c < cyc_min) cyc_min = c;
            if (c > cyc_max) cyc_max = c;
            b   = dut.u_dtcm.peek(WORD_ADDR_W'(ctl_w + 2));
            ins = dut.u_dtcm.peek(WORD_ADDR_W'(ctl_w + 3));
            busy_sum += 64'(b);
            ins_sum  += 64'(ins);
            // The firmware measures itself, so its numbers are checked against the clock: outside its measurement lie
            // only the hand-over (50 cycles allowed) and, in the first batch, boot and the check of the table (300).
            if (c > n || n - c > (i == 0 ? 300 : 50) || b != n_busy || ins == 0 || ins > c) begin
                $display("npu_net_tb: batch %0d of %s: firmware reports cycles=%0d busy=%0d instret=%0d, testbench counted %0d cycles, %0d busy",
                         order[i], dir, c, b, ins, n, n_busy);
                bad_total++;
            end
            if (i + 1 < n_total) begin
                put_images(order[i + 1]);
                dut.u_dtcm.poke(WORD_ADDR_W'(ctl_w), 32'd1);
            end else dut.u_dtcm.poke(WORD_ADDR_W'(ctl_w), 32'd2);
        end
        // the firmware ends with PASS, or FAIL if npu_status shows an error
        if (ev == EV_BATCH) wait_event(1000, ev, n, n_busy);
        if (ev != EV_PASS) begin
            $display("npu_net_tb: %s: no SIM_CTRL PASS from the firmware", dir);
            bad_total++;
        end
        $display("NET %s images=%0d logits=%0d mismatches=%0d correct_labels=%0d cycles_per_batch=%0d (min %0d max %0d) busy_per_batch=%0d instret_per_batch=%0d",
                 dir, 4 * n_total, 4 * n_total * n_real, bad, right, cyc_sum / 64'(n_total), cyc_min, cyc_max,
                 busy_sum / 64'(n_total), ins_sum / 64'(n_total));
        bad_total += bad;
    endtask

    initial begin
        string dir0, dir1, dummy;
        int unsigned chk_errors;
        bit two;
        if (!$value$plusargs("ITCM=%s", dummy)) $fatal(1, "npu_net_tb: +ITCM=<hex> is required");
        if (!$value$plusargs("NET0=%s", dir0))  $fatal(1, "npu_net_tb: +NET0=<dir> is required");
        two = $value$plusargs("NET1=%s", dir1);
        void'($value$plusargs("N_BATCH=%d", n_batch_arg));
        void'($value$plusargs("ORDER_SEED=%d", order_seed));
        void'($value$plusargs("TIMEOUT_CYC=%d", timeout_cyc));
        corrupt = $test$plusargs("CORRUPT");
        #1;                                                  // after the initial blocks of the memories
        if (two) dut.u_chk.exp_releases = 2;
        run_net(dir0);
        if (two) begin
            @(negedge clk) rst_n = 1'b0;
            run_net(dir1);
        end
        @(negedge clk);
        chk_errors = dut.u_chk.final_check();
        dut.u_soc_sva.summary();
        if (chk_errors != 0)           $display("npu_net_tb: npu_top_chk reported %0d error(s)", chk_errors);
        if (npu_sva_pkg::n_fail != 0)  $display("npu_net_tb: %0d assertion failure(s)", npu_sva_pkg::n_fail);
        if (bad_total == 0 && chk_errors == 0 && npu_sva_pkg::n_fail == 0) begin
            $display("RESULT: PASS");
            $finish;
        end else begin
            $display("RESULT: FAIL");
            $fatal(1, "npu_net_tb failed");
        end
    end
endmodule
