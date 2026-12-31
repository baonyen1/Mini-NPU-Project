`timescale 1ns / 1ps

// Directed DPI testbench of mac_engine (plan Task 11, Step 1). No UVM.
//
// Every command the testbench pushes is mirrored into the golden model npu_ref (through npu_dpi_pkg)
// at the edge where the engine accepts it, so the model runs in program order. compare() waits until
// the engine has drained (rd_ready, the READ_RESULT condition), then checks npu_status and all 16
// READ_RESULT values against the model. Many tests also check hand-computed values, so a bug the
// model shares with the RTL is still caught. DTCM contents go to dtcm_model and to npu_ref together,
// and only while the engine is drained (the WAR rule, spec 6.3 rule 5).
//
// Mismatches are counted per test in three classes, so a stage of the build can be judged before the
// later stages exist: status (npu_status, csr_rdata), value (READ_RESULT data) and other (handshake,
// timing, X on an output, a hang). The run ends with one line per test, then "RESULT: PASS" or
// "RESULT: FAIL" and a $fatal.
//
//   +SEEDS=<n>     number of seeds of t_rand_seeds (default 60); +SEED0=<n> the first one (default 1)
//   +TEST=<name>   run only that test (default: all, in the order of list_tests)
//   -GGATING_EN=1  run against D1 (clock gating on); the default 0 is D0. Every test must give the same
//                  result in both; t_clock_gate checks the clk_mac edges each configuration must have.
//
// Conventions: inputs change 1 ns after a rising edge (tick()); combinational outputs are read 1 ns
// after the inputs they depend on change. The engine samples at the next rising edge.
// Waived for this testbench only: helper arguments are plain ints narrowed to port widths (WIDTH*),
// some DUT outputs are only read in some tests (UNUSEDSIGNAL), and the negedge monitors count
// mismatches with blocking updates of testbench variables, which is not sequential logic (BLKSEQ),
// and they test rst_n as data while the engine uses it as an asynchronous reset (SYNCASYNCNET).
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off WIDTHTRUNC */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off BLKSEQ */
/* verilator lint_off SYNCASYNCNET */
module mac_engine_tb #(
    parameter bit GATING_EN = 1'b0
);
    import npu_pkg::*;
    import npu_dpi_pkg::*;

    // ---- DUT and port-B memory -----------------------------------------------------------------
    logic                    clk = 1'b0;
    logic                    rst_n = 1'b0;
    logic                    cmd_valid = 1'b0;
    logic                    cmd_ready;
    logic [CMD_OP_W-1:0]     cmd_op = '0;
    logic [31:0]             cmd_addr = 32'd0;
    logic [31:0]             cmd_k = 32'd0;
    logic                    cmd_clr = 1'b0;
    logic                    rd_req = 1'b0;
    logic [RD_IDX_W-1:0]     rd_idx = '0;
    logic                    rd_ready;
    logic [31:0]             rd_data;
    logic                    csr_we = 1'b0;
    logic [11:0]             csr_addr = CSR_NPU_STATUS;
    logic [31:0]             csr_wdata = 32'd0;
    logic [31:0]             csr_rdata;
    logic                    b_req;
    logic [QUAD_ADDR_W-1:0]  b_addr;
    logic [PORT_B_W-1:0]     b_rdata;
    logic                    b_we;
    logic [PORT_B_W-1:0]     b_wdata;

    mac_engine #(.GATING_EN(GATING_EN)) dut (.*);

    dtcm_model u_dtcm (
        .clk     (clk),
        .b_req   (b_req),
        .b_addr  (b_addr),
        .b_rdata (b_rdata),
        .b_we    (b_we),
        .b_wdata (b_wdata)
    );

    mac_engine_bind u_mac_engine_bind ();              // A-MAC-1..6 (tb/sva)

    initial forever #5 clk = ~clk;

    // ---- constants -----------------------------------------------------------------------------
    localparam logic [31:0] DTCM_END = DTCM_BASE + DTCM_BYTES;   // one past the last byte
    localparam logic [31:0] W0    = DTCM_BASE;     // hand case, as in Task 10 test_npu_ref.c
    localparam logic [31:0] I0    = DTCM_BASE + 32'h10;
    localparam logic [31:0] BIG_W = DTCM_BASE;     // K = KMAX operands, 4 KB each
    localparam logic [31:0] BIG_I = DTCM_BASE + 32'h1000;
    localparam int          DRAIN_LIMIT = 20000;       // cycles; the longest drain here is 10 x K=1024
    localparam logic [31:0] ERR_K_B   = 32'd1 << ST_ERR_K;
    localparam logic [31:0] ERR_ADDR_B = 32'd1 << ST_ERR_ADDR;
    localparam logic [31:0] ERR_ILL_B = 32'd1 << ST_ERR_ILLEGAL;
    localparam logic [31:0] ERR_ALN_B = 32'd1 << ST_ERR_ALIGN;
    localparam logic [31:0] ERR_PAR_B = 32'd1 << ST_ERR_PARAM;
    localparam logic [31:0] STR_D = DTCM_BASE + 32'h2000;   // STORE_RESULT: destination and parameter
    localparam logic [31:0] STR_P = DTCM_BASE + 32'h2100;   // block, clear of the hand and BIG operands
    localparam int          STR_LAT_MAX = 32;               // busy cycles (spec 2026-12-23, 8.4)

    // HAND[4*i + j] = dot(row i, image j) of the hand case (Task 10 hand_4x4_k4)
    int hand_acc [16] = '{10, 1, -1280, -4, -10, -1, 1280, 4, 127, 127, -16256, 254, -128, 0, 16384, 256};

    // ---- bookkeeping ---------------------------------------------------------------------------
    string cur = "(none)";
    int    n_status, n_value, n_buffer, n_other;       // mismatches in the current test
    int    n_failed = 0;
    string results [$];
    int unsigned exp_reads = 0;                        // port-B reads expected so far (see exp_quads)
    int unsigned exp_writes = 0;                       // port-B writes expected so far: 1 per good STORE_RESULT

    // Shadow of WBUF/IBUF: what each entry must hold after the LOADs pushed so far (spec 6.3). Only
    // entries written since the last reset are compared; the RTL buffers are not reset (spec 7.2).
    // compare() reads dut.wbuf / dut.ibuf hierarchically: a white-box check, so that LOAD can be
    // proved (plan stage 3) before COMPUTE exists, and buffer corruption stays visible afterwards.
    logic [PORT_B_W-1:0] exp_wbuf [BUF_DEPTH];
    logic [PORT_B_W-1:0] exp_ibuf [BUF_DEPTH];
    bit                  wbuf_valid [BUF_DEPTH];
    bit                  ibuf_valid [BUF_DEPTH];

    // ---- scoreboard counters and functional coverage ---------------------------------------------
    // sb_*: comparisons made against npu_ref or a hand value. Printed as one SCOREBOARD line.
    // fcov: hits per bin. fcov_declare() lists every bin, so a bin that is never hit is printed with 0
    // instead of being absent. One "FCOV <bin> <hits>" line per bin; tools/coverage.py adds up the groups.
    longint unsigned sb_status = 0, sb_acc = 0, sb_buffer = 0, sb_mem = 0, sb_bad = 0;
    longint unsigned fcov [string];

    function automatic string k_bin(input logic [31:0] k);
        if (k == 0)           return "k0";
        if (k[1:0] != 2'b00)  return "k_mod4";
        if (k > KMAX)         return "k_gt_max";
        if (k == 4)           return "k4";
        if (k < 64)           return "k8_60";
        if (k < 512)          return "k64_508";
        if (k < KMAX)         return "k512_1020";
        return "k1024";
    endfunction

    function automatic string op_name(input logic [CMD_OP_W-1:0] op);
        case (op)
            OP_LDW:  return "ldw";
            OP_LDI:  return "ldi";
            OP_MAC:  return "mac";
            OP_STR:  return "str";
            default: return "illegal";
        endcase
    endfunction

    function automatic void fcov_declare();
        string kb [8] = '{"k0", "k_mod4", "k_gt_max", "k4", "k8_60", "k64_508", "k512_1020", "k1024"};
        string st [11] = '{"idle_check", "check_idle", "check_load", "check_mac", "check_param", "load_idle",
                           "mac_idle", "param_idle", "param_post", "post_store", "store_idle"};
        string er [5] = '{"k", "addr", "illegal", "align", "param"};
        for (int o = 0; o < 3; o++)
            for (int k = 0; k < 8; k++) fcov[{"cmd.", op_name(CMD_OP_W'(o)), ".", kb[k]}] = 0;
        fcov["cmd.illegal"]  = 0;
        fcov["mac.clr0"]     = 0;
        fcov["mac.clr1"]     = 0;
        fcov["load.first_quad"]    = 0;
        fcov["load.last_quad"]     = 0;
        fcov["load.one_past_end"]  = 0;
        for (int s = 1; s < 32; s++) fcov[$sformatf("str.s%0d", s)] = 0;
        fcov["str.byte_zero"]      = 0;
        fcov["str.byte_mid"]       = 0;
        fcov["str.byte_127"]       = 0;
        for (int e = 0; e < 5; e++) begin
            fcov[{"err.set.", er[e]}]   = 0;
            fcov[{"err.clear.", er[e]}] = 0;
        end
        for (int n = 0; n < FIFO_DEPTH; n++) fcov[$sformatf("fifo.push_at_%0d", n)] = 0;
        fcov["fifo.stall_full"] = 0;
        for (int t = 0; t < 11; t++) fcov[{"fsm.", st[t]}] = 0;
    endfunction

    function automatic void fcov_hit(input string b);
        if (!fcov.exists(b)) begin
            $display("FCOV undeclared bin %s", b);
            n_other++;
        end else fcov[b]++;
    endfunction

    function automatic void report(input int kind, input string msg);
        string cls;
        sb_bad++;
        case (kind)
            0:       begin n_status++; cls = "status"; end
            1:       begin n_value++;  cls = "value";  end
            3:       begin n_buffer++; cls = "buffer"; end
            default: begin n_other++;  cls = "other";  end
        endcase
        if (n_status + n_value + n_buffer + n_other <= 6) $display("  FAIL [%s] %s: %s", cur, cls, msg);
    endfunction

    // Resets every testbench-side model: npu_ref (its DTCM too), dtcm_model, the read count, the shadow.
    task automatic model_reset();
        npu_ref_reset();
        u_dtcm.clear();
        exp_reads = 0;
        exp_writes = 0;
        for (int s = 0; s < BUF_DEPTH; s++) begin
            wbuf_valid[s] = 1'b0;
            ibuf_valid[s] = 1'b0;
        end
    endtask

    task automatic tick();
        @(posedge clk);
        #1;
    endtask

    // ---- stimulus helpers ----------------------------------------------------------------------
    task automatic reset_all();
        cmd_valid = 1'b0;
        rd_req    = 1'b0;
        csr_we    = 1'b0;
        csr_addr  = CSR_NPU_STATUS;
        rst_n     = 1'b0;
        model_reset();
        repeat (2) tick();
        rst_n = 1'b1;                                  // released just after an edge (npu_top synchronises it)
        tick();
    endtask

    task automatic mem_write(input logic [31:0] byte_addr, input logic [31:0] data);
        int unsigned w;
        w = (byte_addr - DTCM_BASE) >> 2;
        if (rd_ready !== 1'b1) report(2, "testbench wrote DTCM while the engine was busy (WAR rule)");
        u_dtcm.write_word(w, data);
        npu_ref_mem_write(w, data);
    endtask

    int last_push_wait;                                // cycles the last push() waited for cmd_ready

    // Port-B reads a LOAD must make: K/4 if it passes every check, 0 for any other command. For
    // STORE_RESULT see str_fate below.
    // Written here from spec 6.3 independently of the RTL and of npu_ref; compare() checks the count
    // that dtcm_model saw, so a LOAD that reads one quad too many or too few is caught. (exp_reads is
    // declared with the bookkeeping above.)

    function automatic int unsigned load_quads(input logic [CMD_OP_W-1:0] op, input logic [31:0] addr, input logic [31:0] k);
        longint unsigned last_byte;
        if (op != OP_LDW && op != OP_LDI) return 0;
        if (k == 0 || k > KMAX || k[1:0] != 2'b00) return 0;
        if (addr[3:0] != 4'h0) return 0;
        last_byte = longint'(addr) + 4 * longint'(k);
        if (addr < DTCM_BASE || last_byte > longint'(DTCM_BASE) + DTCM_BYTES) return 0;
        return k / 4;
    endfunction

    // What a STORE_RESULT must do (spec 2026-12-23, 8.3), written here independently of the RTL and of
    // npu_ref: 0 dropped in CHECK (no port-B access), 1 S is bad (2 reads), 2 executes (2 reads, 1 write).
    function automatic int str_fate(input logic [31:0] dst, input logic [31:0] par);
        longint unsigned dend;
        logic [31:0] sword;
        dend = longint'(DTCM_BASE) + DTCM_BYTES;
        if (dst[3:0] != 4'h0 || par[3:0] != 4'h0) return 0;
        if (dst < DTCM_BASE || longint'(dst) + 16 > dend) return 0;
        if (par < DTCM_BASE || longint'(par) + 32 > dend) return 0;
        sword = npu_ref_mem_read((par - DTCM_BASE) / 4 + 5);
        return (sword >= 1 && sword <= 31) ? 2 : 1;
    endfunction

    // Called at the push. The data come from npu_ref's DTCM, which is in program order: a STORE_RESULT
    // still queued in the engine has already written it. Core writes cannot come in between (WAR rule).
    task automatic shadow_load(input logic [CMD_OP_W-1:0] op, input logic [31:0] addr, input int unsigned quads);
        int unsigned w;
        logic [PORT_B_W-1:0] q;
        for (int unsigned s = 0; s < quads; s++) begin
            w = ((addr - DTCM_BASE) >> 2) + 4 * s;
            for (int i = 0; i < 4; i++) q[32 * i +: 32] = npu_ref_mem_read(w + i);
            if (op == OP_LDW) begin exp_wbuf[s] = q; wbuf_valid[s] = 1'b1; end
            else              begin exp_ibuf[s] = q; ibuf_valid[s] = 1'b1; end
        end
    endtask

    task automatic check_buffers(input string where);
        int bad;
        bad = 0;
        for (int s = 0; s < BUF_DEPTH; s++) begin
            sb_buffer += 64'(wbuf_valid[s]) + 64'(ibuf_valid[s]);
            // (no bad++ inside the if condition: Verilator 5.020 stops with an internal error on it)
            if (wbuf_valid[s] && dut.wbuf[s] !== exp_wbuf[s]) begin
                if (bad < 2) report(3, $sformatf("%s: WBUF[%0d] = %032x, expected %032x", where, s, dut.wbuf[s], exp_wbuf[s]));
                else n_buffer++;
                bad++;
            end
            if (ibuf_valid[s] && dut.ibuf[s] !== exp_ibuf[s]) begin
                if (bad < 2) report(3, $sformatf("%s: IBUF[%0d] = %032x, expected %032x", where, s, dut.ibuf[s], exp_ibuf[s]));
                else n_buffer++;
                bad++;
            end
        end
    endtask

    int fcov_fate;                                     // of the STORE_RESULT being pushed

    function automatic void fcov_cmd(input logic [CMD_OP_W-1:0] op, input logic [31:0] addr, input logic [31:0] k, input logic clr);
        int unsigned s;
        fcov_hit($sformatf("fifo.push_at_%0d", dut.u_fifo.count_q));       // sampled before the edge's update
        if (op == OP_LDW || op == OP_LDI || op == OP_MAC) fcov_hit({"cmd.", op_name(op), ".", k_bin(k)});
        else if (op != OP_STR)                            fcov_hit("cmd.illegal");
        if (op == OP_MAC && load_quads(OP_LDW, DTCM_BASE, k) != 0) fcov_hit(clr ? "mac.clr1" : "mac.clr0");
        if (load_quads(op, addr, k) != 0) begin
            if (addr == DTCM_BASE)          fcov_hit("load.first_quad");
            if (addr + 4 * k == DTCM_END)   fcov_hit("load.last_quad");
        end else if ((op == OP_LDW || op == OP_LDI) && k != 0 && k <= KMAX && k[1:0] == 2'b00 &&
                     addr >= DTCM_BASE && addr + 4 * k == DTCM_END + QUAD_BYTES) fcov_hit("load.one_past_end");
        fcov_fate = (op == OP_STR) ? str_fate(addr, k) : 0;
        if (fcov_fate == 2) begin
            s = npu_ref_mem_read((k - DTCM_BASE) / 4 + 5);
            fcov_hit($sformatf("str.s%0d", s));
        end
    endfunction

    // what an executed STORE_RESULT wrote, by class of byte (from the model: program order)
    function automatic void fcov_result(input logic [CMD_OP_W-1:0] op, input logic [31:0] addr, input logic [31:0] k);
        logic [31:0] w;
        if (op == OP_STR && fcov_fate == 2)
            for (int i = 0; i < 4; i++) begin
                w = npu_ref_mem_read((addr - DTCM_BASE) / 4 + i);
                for (int b = 0; b < 4; b++)
                    fcov_hit(w[8*b +: 8] == 8'd0 ? "str.byte_zero" : w[8*b +: 8] == 8'd127 ? "str.byte_127" : "str.byte_mid");
            end
    endfunction

    // FSM transitions and error bits, white-box, once per cycle
    logic [2:0] fsm_prev = 3'd0;
    logic [4:0] err_prev = 5'd0;
    always @(negedge clk) begin
        if (!rst_n) begin
            fsm_prev = 3'd0;
            err_prev = 5'd0;
        end else begin
            if (dut.state_q !== fsm_prev)
                case ({fsm_prev, dut.state_q})
                    {3'd0, 3'd1}: fcov_hit("fsm.idle_check");
                    {3'd1, 3'd0}: fcov_hit("fsm.check_idle");
                    {3'd1, 3'd2}: fcov_hit("fsm.check_load");
                    {3'd1, 3'd3}: fcov_hit("fsm.check_mac");
                    {3'd1, 3'd4}: fcov_hit("fsm.check_param");
                    {3'd2, 3'd0}: fcov_hit("fsm.load_idle");
                    {3'd3, 3'd0}: fcov_hit("fsm.mac_idle");
                    {3'd4, 3'd0}: fcov_hit("fsm.param_idle");
                    {3'd4, 3'd5}: fcov_hit("fsm.param_post");
                    {3'd5, 3'd6}: fcov_hit("fsm.post_store");
                    {3'd6, 3'd0}: fcov_hit("fsm.store_idle");
                    default:      report(2, $sformatf("illegal FSM transition %0d -> %0d", fsm_prev, dut.state_q));
                endcase
            for (int e = 0; e < 5; e++)
                if (dut.err_q[e] !== err_prev[e])
                    fcov_hit({dut.err_q[e] ? "err.set." : "err.clear.",
                              e == 0 ? "k" : e == 1 ? "addr" : e == 2 ? "illegal" : e == 3 ? "align" : "param"});
            fsm_prev = dut.state_q;
            err_prev = dut.err_q;
        end
    end

    // Present one command and hold it until the engine accepts it. Consecutive calls are back to back.
    task automatic push(input logic [CMD_OP_W-1:0] op, input logic [31:0] addr, input logic [31:0] k, input logic clr);
        int waited;
        waited = 0;
        cmd_op = op; cmd_addr = addr; cmd_k = k; cmd_clr = clr; cmd_valid = 1'b1;
        while (cmd_ready !== 1'b1) begin
            if (waited == 0) fcov_hit("fifo.stall_full");
            tick();
            waited++;
            if (waited > DRAIN_LIMIT) begin
                report(2, "cmd_ready stuck at 0");
                cmd_valid = 1'b0;
                last_push_wait = waited;
                return;
            end
        end
        @(posedge clk);                                // accepted at this edge
        if (op == OP_STR) begin                        // before the model runs it: dst may cover the block
            int fate;
            fate = str_fate(addr, k);
            if (fate >= 1) exp_reads += 2;
            if (fate == 2) exp_writes += 1;
        end
        fcov_cmd(op, addr, k, clr);
        npu_ref_cmd(op, addr, k, clr);
        fcov_result(op, addr, k);
        exp_reads += load_quads(op, addr, k);
        shadow_load(op, addr, load_quads(op, addr, k));
        #1 cmd_valid = 1'b0;
        last_push_wait = waited;
    endtask

    task automatic drain();
        int n;
        n = 0;
        while (rd_ready !== 1'b1) begin
            tick();
            n++;
            if (n > DRAIN_LIMIT) begin
                report(2, "the engine never drained (rd_ready stuck at 0)");
                return;
            end
        end
    endtask

    task automatic csr_read(input logic [11:0] a, output logic [31:0] d);
        csr_addr = a;
        #1 d = csr_rdata;
    endtask

    // One CSR write. D21: csr_rdata in the cycle of the write must still show the old value.
    task automatic csr_write(input logic [11:0] a, input logic [31:0] d, input bit mirror = 1'b1);
        logic [31:0] rd_old, rd_during;
        csr_addr = a;
        #1 rd_old = csr_rdata;
        csr_wdata = d;
        csr_we    = 1'b1;
        #1 rd_during = csr_rdata;
        if (rd_during !== rd_old)
            report(0, $sformatf("D21: csr_rdata of 0x%03x changed in the cycle of the write: %08x -> %08x", a, rd_old, rd_during));
        @(posedge clk);
        if (mirror) npu_ref_csr_write(a, d);
        #1 csr_we = 1'b0;
    endtask

    task automatic compare(input string where);
        logic [31:0] st;
        drain();
        csr_read(CSR_NPU_STATUS, st);
        sb_status++;
        sb_acc += 16;
        if (st !== npu_ref_status())
            report(0, $sformatf("%s: npu_status %08x, npu_ref %08x", where, st, npu_ref_status()));
        if (u_dtcm.n_reads !== exp_reads)
            report(2, $sformatf("%s: %0d port-B reads, expected %0d", where, u_dtcm.n_reads, exp_reads));
        if (u_dtcm.n_writes !== exp_writes)
            report(2, $sformatf("%s: %0d port-B writes, expected %0d", where, u_dtcm.n_writes, exp_writes));
        check_buffers(where);
        for (int idx = 0; idx < 16; idx++) begin
            rd_idx = idx;
            rd_req = 1'b1;
            #1;
            if (rd_ready !== 1'b1) report(2, $sformatf("%s: rd_ready = %b while drained", where, rd_ready));
            if (rd_data !== npu_ref_read(idx))
                report(1, $sformatf("%s: acc[%0d] = %08x, npu_ref %08x", where, idx, rd_data, npu_ref_read(idx)));
        end
        rd_req = 1'b0;
        tick();
    endtask

    // The whole DTCM against the model's, so a STORE_RESULT that writes a wrong or a second place shows.
    task automatic check_mem(input string where);
        int bad;
        bad = 0;
        drain();
        sb_mem += DTCM_BYTES / 4;
        for (int w = 0; w < DTCM_BYTES / 4; w++)
            if (u_dtcm.mem[w] !== npu_ref_mem_read(w)) begin
                if (bad < 2) report(1, $sformatf("%s: DTCM word %0d = %08x, npu_ref %08x", where, w, u_dtcm.mem[w], npu_ref_mem_read(w)));
                else n_value++;
                bad++;
            end
    endtask

    task automatic expect_errs(input string where, input logic [31:0] want);
        logic [31:0] st;
        drain();
        csr_read(CSR_NPU_STATUS, st);
        if ((st & ST_ERR_MASK) !== want)
            report(0, $sformatf("%s: error bits %08x, expected %08x", where, st & ST_ERR_MASK, want));
    endtask

    task automatic expect_acc(input string where, input int unsigned idx, input logic [31:0] want);
        drain();
        rd_idx = idx;
        rd_req = 1'b1;
        #1;
        sb_acc++;
        if (rd_data !== want) report(1, $sformatf("%s: acc[%0d] = %08x, expected %08x", where, idx, rd_data, want));
        rd_req = 1'b0;
    endtask

    task automatic expect_all_acc(input string where, input logic [31:0] want);
        for (int idx = 0; idx < 16; idx++) expect_acc(where, idx, want);
    endtask

    // ---- data helpers --------------------------------------------------------------------------
    function automatic logic [31:0] pack4(input int l0, input int l1, input int l2, input int l3);
        return {l3[7:0], l2[7:0], l1[7:0], l0[7:0]};
    endfunction

    function automatic int unsigned xorshift32(input int unsigned x);
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        return x;
    endfunction

    int unsigned rng;

    task automatic fill_random(input logic [31:0] byte_addr, input int unsigned nwords);
        for (int unsigned n = 0; n < nwords; n++) begin
            rng = xorshift32(rng);
            mem_write(byte_addr + 4 * n, rng);
        end
    endtask

    task automatic fill(input logic [31:0] byte_addr, input int unsigned nwords, input logic [31:0] w);
        for (int unsigned n = 0; n < nwords; n++) mem_write(byte_addr + 4 * n, w);
    endtask

    task automatic hand_setup();
        mem_write(W0 +  0, pack4(1, 2, 3, 4));
        mem_write(W0 +  4, pack4(-1, -2, -3, -4));
        mem_write(W0 +  8, pack4(127, 0, 0, 0));
        mem_write(W0 + 12, pack4(0, 0, 0, -128));
        mem_write(I0 +  0, pack4(1, 1, 1, 1));
        mem_write(I0 +  4, pack4(1, 0, 0, 0));
        mem_write(I0 +  8, pack4(-128, -128, -128, -128));
        mem_write(I0 + 12, pack4(2, -2, 2, -2));
    endtask

    task automatic hand_run();
        push(OP_LDW, W0, 4, 1'b0);
        push(OP_LDI, I0, 4, 1'b0);
        push(OP_MAC, 32'd0, 4, 1'b1);
    endtask

    task automatic check_hand(input string where);
        for (int idx = 0; idx < 16; idx++) expect_acc(where, idx, hand_acc[idx]);
    endtask

    // Task 10's expect_dropped: run the hand case, overwrite its DTCM data with zeros, issue one
    // command, check exactly `want` error bits, then show that the buffers and accumulators are
    // unchanged (a dropped LOAD that wrongly ran would have pulled in the zeros).
    task automatic expect_dropped(input logic [CMD_OP_W-1:0] op, input logic [31:0] addr, input logic [31:0] k,
                                  input logic clr, input logic [31:0] want);
        string where;
        where = $sformatf("op %0d addr %08x k %0d clr %0d", op, addr, k, clr);
        reset_all();
        hand_setup();
        hand_run();
        drain();
        fill(W0, 4, 32'd0);
        fill(I0, 4, 32'd0);
        push(op, addr, k, clr);
        compare(where);
        expect_errs(where, want);
        check_hand({where, ", state kept"});
        push(OP_MAC, 32'd0, 4, 1'b1);                  // recompute from the buffers
        compare({where, ", recompute"});
        check_hand({where, ", recompute"});
    endtask

    task automatic big_setup(input logic [31:0] w);
        reset_all();
        fill(BIG_W, 1024, w);
        fill(BIG_I, 1024, w);
        push(OP_LDW, BIG_W, 1024, 1'b0);
        push(OP_LDI, BIG_I, 1024, 1'b0);
    endtask

    task automatic big_random_setup(input int unsigned seed);
        reset_all();
        rng = seed;
        fill_random(BIG_W, 1024);
        fill_random(BIG_I, 1024);
        push(OP_LDW, BIG_W, 1024, 1'b0);
        push(OP_LDI, BIG_I, 1024, 1'b0);
    endtask

    task automatic set_all_errors();
        push(OP_MAC, 32'd0, 6, 1'b0);                  // err_k
        push(OP_LDW, DTCM_END - 32'h10, 8, 1'b0);          // err_addr
        push(OP_ILLEGAL, W0, 4, 1'b0);                 // err_illegal
        push(OP_LDI, DTCM_BASE + 32'h4, 4, 1'b0);          // err_align
        push(OP_STR, STR_D, STR_P, 1'b0);              // err_param: the block is 0 in these tests, so S = 0
        compare("set all errors");
        expect_errs("set all errors", ST_ERR_MASK);
    endtask

    // Returns in the cycle in which npu_status.busy is 1, 2 ns after the edge. With a single
    // ILLEGAL or dropped command in flight that is its CHECK cycle.
    task automatic wait_busy(input string where);
        logic [31:0] st;
        for (int n = 0; n < 20; n++) begin
            csr_read(CSR_NPU_STATUS, st);
            if (st[ST_BUSY]) return;
            @(posedge clk);
            #1;
        end
        report(2, {where, ": npu_status.busy never became 1"});
    endtask

    // ---- monitors ------------------------------------------------------------------------------
    // No X or Z on an output once reset is released (QuestaSim is 4-state).
    always @(negedge clk) begin
        if (rst_n) begin
            if ($isunknown({cmd_ready, rd_ready, b_req, b_we, csr_rdata}))
                report(2, $sformatf("X/Z on an output: cmd_ready %b rd_ready %b b_req %b b_we %b csr_rdata %08x",
                                    cmd_ready, rd_ready, b_req, b_we, csr_rdata));
            if ((b_req || b_we) && $isunknown(b_addr)) report(2, "X/Z on b_addr while b_req or b_we");
            if (b_we && $isunknown(b_wdata)) report(2, "X/Z on b_wdata while b_we");
            if (rd_ready && $isunknown(rd_data)) report(2, "X/Z on rd_data while rd_ready");
        end
    end

    // A-MAC-3 (b_req only in LOAD and PARAM), A-MAC-6 (b_we only in STORE, never with b_req) and A-MAC-4 (buffers never written outside LOAD), white-box on
    // mac_engine's state_q and buffer write strobe. tb/sva checks the same; this copy stays as a cross-check. A buffer write outside
    // LOAD is invisible in D0 but is lost in D1, where clk_mac is gated in IDLE (spec 8).
    localparam logic [2:0] FSM_LOAD = 3'd2, FSM_PARAM = 3'd4, FSM_STORE = 3'd6;   // mac_engine state_e
    always @(negedge clk) begin
        if (rst_n) begin
            if (b_req && dut.state_q !== FSM_LOAD && dut.state_q !== FSM_PARAM) report(2, $sformatf("A-MAC-3: b_req in state %0d", dut.state_q));
            if (dut.wr_pend_q && dut.state_q !== FSM_LOAD) report(2, $sformatf("A-MAC-4: buffer write in state %0d", dut.state_q));
            if (b_we && dut.state_q !== FSM_STORE) report(2, $sformatf("A-MAC-6: b_we in state %0d", dut.state_q));
            if (b_we && b_req)                     report(2, "A-MAC-6: b_we and b_req in one cycle");
        end
    end

    // Counts busy cycles from outside: npu_status.busy, sampled in the middle of each cycle while the
    // testbench holds csr_addr at npu_status.
    bit count_busy = 1'b0;
    int n_busy_seen = 0;
    always @(negedge clk) begin
        if (count_busy && csr_addr == CSR_NPU_STATUS && csr_rdata[ST_BUSY]) n_busy_seen++;
    end

    // ---- tests ---------------------------------------------------------------------------------
    task automatic t_single_k4();
        reset_all();
        hand_setup();
        hand_run();
        compare("hand");
        check_hand("hand");
        expect_errs("hand", 32'd0);
    endtask

    // Task 10 test_hand_k8_accumulate: random words, an oracle written here from the word arrays.
    task automatic t_k8_layout();
        logic [31:0] wm [8], im [8], want [16];
        int unsigned s;
        logic [31:0] WA, IA;
        WA = DTCM_BASE;
        IA = DTCM_BASE + 32'h100;
        s = 12345;
        for (int n = 0; n < 8; n++) begin
            s = s * 1664525 + 1013904223; wm[n] = s;
            s = s * 1664525 + 1013904223; im[n] = s;
        end
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 4; j++) begin
                int sum;
                sum = 0;
                for (int q = 0; q < 2; q++)
                    for (int t = 0; t < 4; t++) begin
                        int a, b;
                        a = $signed(wm[4 * q + i][8 * t +: 8]);
                        b = $signed(im[4 * q + j][8 * t +: 8]);
                        sum += a * b;
                    end
                want[4 * i + j] = sum;
            end
        // (a) one COMPUTE with K = 8
        reset_all();
        for (int n = 0; n < 8; n++) begin mem_write(WA + 4 * n, wm[n]); mem_write(IA + 4 * n, im[n]); end
        push(OP_LDW, WA, 8, 1'b0);
        push(OP_LDI, IA, 8, 1'b0);
        push(OP_MAC, 32'd0, 8, 1'b1);
        compare("K=8");
        for (int idx = 0; idx < 16; idx++) expect_acc("K=8", idx, want[idx]);
        // (b) two COMPUTEs with K = 4, the second accumulating
        reset_all();
        for (int n = 0; n < 8; n++) begin mem_write(WA + 4 * n, wm[n]); mem_write(IA + 4 * n, im[n]); end
        push(OP_LDW, WA, 4, 1'b0);
        push(OP_LDI, IA, 4, 1'b0);
        push(OP_MAC, 32'd0, 4, 1'b1);
        push(OP_LDW, WA + 16, 4, 1'b0);
        push(OP_LDI, IA + 16, 4, 1'b0);
        push(OP_MAC, 32'd0, 4, 1'b0);
        compare("2 x K=4");
        for (int idx = 0; idx < 16; idx++) expect_acc("2 x K=4", idx, want[idx]);
        expect_errs("2 x K=4", 32'd0);
    endtask

    task automatic t_k_kmax();
        big_random_setup(32'hC0FF_EE01);
        push(OP_MAC, 32'd0, 1024, 1'b1);
        compare("K=1024 random");
        expect_errs("K=1024 random", 32'd0);
        big_setup(32'h8080_8080);                      // every lane -128
        push(OP_MAC, 32'd0, 1024, 1'b1);
        compare("K=1024 all -128");
        expect_all_acc("K=1024 all -128", 32'd16777216);   // 1024 * (-128)^2
    endtask

    task automatic t_k0();
        logic [CMD_OP_W-1:0] ops [3] = '{OP_LDW, OP_LDI, OP_MAC};
        foreach (ops[o])
            for (int clr = 0; clr < 2; clr++)
                expect_dropped(ops[o], 32'hFFFF_FFFF, 0, clr, 32'd0);  // the address must not even be checked
    endtask

    task automatic t_k_too_big();
        logic [CMD_OP_W-1:0]  ops [3] = '{OP_LDW, OP_LDI, OP_MAC};
        logic [31:0] ks  [5] = '{1028, 2048, 32'h0001_0000, 32'h8000_0400, 32'hFFFF_FFFC};
        foreach (ops[o]) foreach (ks[n]) expect_dropped(ops[o], W0, ks[n], 1'b1, ERR_K_B);
    endtask

    task automatic t_k_mod4();
        logic [CMD_OP_W-1:0]  ops [3] = '{OP_LDW, OP_LDI, OP_MAC};
        logic [31:0] ks  [6] = '{1, 2, 3, 6, 1022, 32'hFFFF_FFFF};
        foreach (ops[o]) foreach (ks[n]) expect_dropped(ops[o], W0, ks[n], 1'b1, ERR_K_B);
    endtask

    task automatic t_addr_oob();
        logic [CMD_OP_W-1:0] loads [2] = '{OP_LDW, OP_LDI};
        foreach (loads[o]) begin
            expect_dropped(loads[o], DTCM_BASE - 32'h10, 4, 1'b0, ERR_ADDR_B);     // just below the DTCM
            expect_dropped(loads[o], 32'h0000_0000, 4, 1'b0, ERR_ADDR_B);     // ITCM
            expect_dropped(loads[o], DTCM_END - 32'h10, 8, 1'b0, ERR_ADDR_B);     // runs past the end
            expect_dropped(loads[o], DTCM_END, 4, 1'b0, ERR_ADDR_B);     // starts at the end
            expect_dropped(loads[o], DTCM_END - 32'hFF0, 1024, 1'b0, ERR_ADDR_B);  // K=KMAX, 16 bytes too far
            // legal edge cases: no error. Random data everywhere, and each LOAD checked on its own, so
            // the buffer shadow sees every quad-index bit: the upper-half quads are distinct.
            reset_all();
            rng = 32'hA11C_E5E0 + o;
            fill_random(DTCM_BASE, DTCM_BYTES / 4);
            push(loads[o], DTCM_BASE, 1024, 1'b0);                            // the first 256 quads
            compare("legal edge: base, K=1024");
            push(loads[o], DTCM_END - 32'h1000, 1024, 1'b0);                        // ends exactly at the end
            compare("legal edge: last 4 KB, K=1024");
            push(loads[o], DTCM_BASE + DTCM_BYTES / 2, 64, 1'b0);                          // first quad of the upper half: top index bit
            compare("legal edge: upper half, K=64");
            push(loads[o], DTCM_END - 32'h10, 4, 1'b0);                           // the last quad
            compare("legal edge: last quad");
            expect_errs("legal edge loads", 32'd0);
        end
    endtask

    task automatic t_addr_misaligned();
        logic [CMD_OP_W-1:0] loads [2] = '{OP_LDW, OP_LDI};
        foreach (loads[o]) begin
            expect_dropped(loads[o], DTCM_BASE + 32'h4, 4, 1'b0, ERR_ALN_B);
            expect_dropped(loads[o], DTCM_BASE + 32'h1, 4, 1'b0, ERR_ALN_B);
            expect_dropped(loads[o], DTCM_BASE + 32'hF, 4, 1'b0, ERR_ALN_B);
            expect_dropped(loads[o], DTCM_END - 32'hC, 8, 1'b0, ERR_ALN_B);      // also out of range: align first
            // K is checked before alignment and range (D16 order)
            expect_dropped(loads[o], DTCM_BASE + 32'h4, 6,    1'b0, ERR_K_B);
            expect_dropped(loads[o], DTCM_BASE + 32'h4, 1028, 1'b0, ERR_K_B);
            expect_dropped(loads[o], 32'hFFFF_FFF0, 6,    1'b0, ERR_K_B);
            expect_dropped(loads[o], 32'hFFFF_FFF0, 1028, 1'b0, ERR_K_B);
        end
        expect_dropped(OP_MAC, 32'h0000_0003, 4, 1'b1, 32'd0);                // COMPUTE ignores the address
    endtask

    task automatic load_addr_wraps_32bit();
        logic [CMD_OP_W-1:0] loads [2] = '{OP_LDW, OP_LDI};
        foreach (loads[o]) begin
            expect_dropped(loads[o], 32'hFFFF_FFF0, 8,    1'b0, ERR_ADDR_B);  // a + 4K wraps to 0x10
            expect_dropped(loads[o], 32'hFFFF_FFF0, 4,    1'b0, ERR_ADDR_B);  // a + 4K wraps to exactly 0
            expect_dropped(loads[o], 32'hFFFF_FF00, 1024, 1'b0, ERR_ADDR_B);  // wraps into the ITCM range
        end
    endtask

    task automatic compute_k0_clr_keeps_acc();
        reset_all();
        hand_setup();
        hand_run();
        push(OP_MAC, 32'd0, 0, 1'b1);
        compare("COMPUTE K=0 clr=1");
        check_hand("COMPUTE K=0 clr=1");
        expect_errs("COMPUTE K=0 clr=1", 32'd0);
    endtask

    task automatic t_illegal();
        logic [31:0] addrs [4] = '{W0, DTCM_BASE + 32'h4, 32'hFFFF_FFF0, 32'h0000_0000};
        logic [31:0] ks    [4] = '{0, 4, 6, 1028};
        foreach (addrs[a]) foreach (ks[n])
            for (int clr = 0; clr < 2; clr++)
                expect_dropped(OP_ILLEGAL, addrs[a], ks[n], clr, ERR_ILL_B);
    endtask

    task automatic t_clr_vs_acc();
        reset_all();
        hand_setup();
        hand_run();
        push(OP_MAC, 32'd0, 4, 1'b0);                  // accumulate: every value doubles
        compare("accumulate");
        for (int idx = 0; idx < 16; idx++) expect_acc("accumulate", idx, 2 * hand_acc[idx]);
        push(OP_MAC, 32'd0, 4, 1'b1);                  // clr: back to one copy
        compare("clr");
        check_hand("clr");
    endtask

    // Task 10 test_stale_quads_survive_short_load: buffers keep old quads (spec 7.2).
    task automatic t_stale_quads();
        logic [31:0] WA, IA;
        WA = DTCM_BASE;
        IA = DTCM_BASE + 32'h100;
        reset_all();
        mem_write(WA +  0, pack4(1, 1, 1, 1));
        mem_write(WA + 16, pack4(2, 2, 2, 2));
        mem_write(IA +  0, pack4(1, 1, 1, 1));
        mem_write(IA + 16, pack4(1, 1, 1, 1));
        push(OP_LDW, WA, 8, 1'b0);
        push(OP_LDI, IA, 8, 1'b0);
        drain();
        mem_write(WA, pack4(3, 3, 3, 3));
        mem_write(WA + 16, pack4(5, 5, 5, 5));         // a K=4 LOAD that also read quad 1 would load this
        push(OP_LDW, WA, 4, 1'b0);                     // K=4: WBUF quad 1 must stay
        push(OP_MAC, 32'd0, 8, 1'b1);
        compare("stale quad 1");
        expect_acc("stale quad 1", 0, 3 * 4 + 2 * 4);
    endtask

    // Task 10 test_wrap: 257 x 2^24 passes 2^31 and 2^32.
    task automatic t_wrap();
        big_setup(32'h8080_8080);
        push(OP_MAC, 32'd0, 1024, 1'b1);
        for (int n = 1; n < 128; n++) push(OP_MAC, 32'd0, 1024, 1'b0);
        compare("128 x 2^24");
        expect_all_acc("128 x 2^24", 32'h8000_0000);
        for (int n = 128; n < 256; n++) push(OP_MAC, 32'd0, 1024, 1'b0);
        compare("256 x 2^24");
        expect_all_acc("256 x 2^24", 32'h0000_0000);
        push(OP_MAC, 32'd0, 1024, 1'b0);
        compare("257 x 2^24");
        expect_all_acc("257 x 2^24", 32'h0100_0000);
        expect_errs("wrap", 32'd0);
    endtask

    // 10 back-to-back pushes of long commands. The first is popped at once, the next 8 fill the FIFO,
    // so pushes 1..9 are accepted in 9 consecutive cycles and push 10 must wait. Every cycle,
    // cmd_ready must equal !npu_status.fifo_full. No command may be lost: the final result depends
    // on all ten.
    bit mon_ready = 1'b0;
    int n_full_seen = 0;
    always @(negedge clk) begin
        if (mon_ready && csr_addr == CSR_NPU_STATUS) begin
            if (cmd_ready !== !csr_rdata[ST_FIFO_FULL])
                report(2, $sformatf("cmd_ready %b but npu_status.fifo_full %b", cmd_ready, csr_rdata[ST_FIFO_FULL]));
            if (csr_rdata[ST_FIFO_FULL]) n_full_seen++;
        end
    end

    task automatic t_fifo_full();
        int waits [10];
        rng = 32'h0F1F_0001;
        reset_all();
        fill_random(BIG_W, 1024);
        fill_random(BIG_I, 1024);
        csr_addr    = CSR_NPU_STATUS;
        n_full_seen = 0;
        mon_ready   = 1'b1;
        push(OP_LDW, BIG_W, 1024, 1'b0);  waits[0] = last_push_wait;
        push(OP_LDI, BIG_I, 1024, 1'b0);  waits[1] = last_push_wait;
        push(OP_MAC, 32'd0, 1024, 1'b1);  waits[2] = last_push_wait;
        for (int n = 3; n < 10; n++) begin
            push(OP_MAC, 32'd0, 1024, 1'b0);
            waits[n] = last_push_wait;
        end
        drain();
        mon_ready = 1'b0;
        for (int n = 0; n < 9; n++)
            if (waits[n] != 0) report(2, $sformatf("push %0d waited %0d cycles, expected 0", n + 1, waits[n]));
        if (waits[9] == 0) report(2, "push 10 was accepted at once: the FIFO never filled");
        if (n_full_seen == 0) report(2, "npu_status.fifo_full was never seen");
        compare("10 pushes");
        expect_errs("10 pushes", 32'd0);
    endtask

    // While commands are queued or running, rd_ready must be 0; it must equal
    // npu_status.fifo_empty && !npu_status.busy in every cycle (A-MAC-2), then the data must match.
    task automatic t_read_while_busy();
        logic [31:0] st;
        int waited;
        big_random_setup(32'h5EED_0002);
        push(OP_MAC, 32'd0, 1024, 1'b1);
        rd_idx = 5;
        rd_req = 1'b1;
        waited = 0;
        forever begin
            csr_read(CSR_NPU_STATUS, st);
            if (rd_ready !== (st[ST_FIFO_EMPTY] && !st[ST_BUSY]))
                report(2, $sformatf("rd_ready %b, npu_status %08x", rd_ready, st));
            if (rd_ready === 1'b1) break;
            tick();
            waited++;
            if (waited > DRAIN_LIMIT) begin report(2, "rd_ready never became 1"); break; end
        end
        // three commands of 256 quads each, one quad per cycle at best (spec 7.2)
        if (waited < 3 * 256) report(2, $sformatf("rd_ready came after %0d cycles, at least 768 expected", waited));
        if (rd_data !== npu_ref_read(5)) report(1, $sformatf("acc[5] = %08x, npu_ref %08x", rd_data, npu_ref_read(5)));
        rd_req = 1'b0;
        tick();
        compare("after the read");
    endtask

    task automatic t_w1c();
        logic [31:0] st;
        logic [31:0] bits [5] = '{ERR_K_B, ERR_ADDR_B, ERR_ILL_B, ERR_ALN_B, ERR_PAR_B};
        logic [31:0] left;
        reset_all();
        set_all_errors();
        csr_write(CSR_NPU_STATUS, 32'd0);              // writing 0 clears nothing
        compare("write 0");
        expect_errs("write 0", ST_ERR_MASK);
        csr_write(CSR_NPU_STATUS, 32'h0000_0007);      // RO bits: no effect
        compare("write RO bits");
        left = ST_ERR_MASK;
        foreach (bits[b]) begin                        // one bit at a time
            csr_write(CSR_NPU_STATUS, bits[b]);
            left &= ~bits[b];
            compare($sformatf("clear bit %0d", b));
            expect_errs($sformatf("clear bit %0d", b), left);
        end
        set_all_errors();
        csr_write(CSR_NPU_STATUS, 32'hFFFF_FFFF);
        compare("write all ones");
        expect_errs("write all ones", 32'd0);

        // D23: CHECK sets err_illegal in the same cycle as a W1C of err_illegal and err_k.
        push(OP_MAC, 32'd0, 6, 1'b0);                  // err_k
        expect_errs("D23 setup", ERR_K_B);
        push(OP_ILLEGAL, W0, 4, 1'b0);
        wait_busy("D23");                              // the ILLEGAL's CHECK cycle
        csr_read(CSR_NPU_STATUS, st);
        if (st[ST_ERR_ILLEGAL] !== 1'b0) report(0, "D23: err_illegal already 1 before its CHECK edge");
        csr_wdata = ERR_ILL_B | ERR_K_B;
        csr_we    = 1'b1;
        @(posedge clk);
        #1 csr_we = 1'b0;
        npu_ref_csr_write(CSR_NPU_STATUS, ERR_K_B);    // the model has no same-cycle case: apply set-wins
        csr_read(CSR_NPU_STATUS, st);
        if ((st & ST_ERR_MASK) !== ERR_ILL_B)
            report(0, $sformatf("D23: error bits %08x after set + clear in one cycle, expected %08x (set wins, err_k cleared)",
                                st & ST_ERR_MASK, ERR_ILL_B));
        compare("D23");
    endtask

    task automatic t_csr_write_semantics();
        logic [31:0] st, bc, v, rd0, rd1;
        logic [11:0] aliases [$];
        logic [11:0] csrs [2] = '{CSR_NPU_STATUS, CSR_NPU_BUSY_CYC};
        // every address one bit away from 0x7C0 or 0x7C1 (bit 0 of 0x7C1 gives 0x7C0, a real CSR, so
        // the flips start at bit 1), plus two far ones: a decoder that ignores any address bit fails
        aliases = '{12'h000, 12'hB00};
        for (int b = 1; b < 12; b++) begin
            aliases.push_back(CSR_NPU_STATUS ^ (12'd1 << b));
            aliases.push_back(CSR_NPU_BUSY_CYC ^ (12'd1 << b));
        end
        reset_all();
        csr_read(CSR_NPU_BUSY_CYC, bc);
        if (bc !== 32'd0) report(0, $sformatf("npu_busy_cyc after reset = %0d", bc));

        // npu_busy_cyc counts exactly the cycles with npu_status.busy = 1
        csr_addr    = CSR_NPU_STATUS;
        n_busy_seen = 0;
        count_busy  = 1'b1;
        push(OP_ILLEGAL, W0, 4, 1'b0);
        drain();
        count_busy = 1'b0;
        csr_read(CSR_NPU_BUSY_CYC, bc);
        if (n_busy_seen != 1) report(2, $sformatf("an ILLEGAL command kept the engine busy %0d cycles, expected 1 (CHECK)", n_busy_seen));
        if (bc !== n_busy_seen) report(0, $sformatf("npu_busy_cyc %0d, busy cycles seen %0d", bc, n_busy_seen));
        csr_addr    = CSR_NPU_STATUS;
        n_busy_seen = 0;
        count_busy  = 1'b1;
        push(OP_MAC, 32'd0, 6, 1'b0);
        push(OP_LDW, W0, 4, 1'b0);
        push(OP_MAC, 32'd0, 0, 1'b1);
        push(OP_LDI, I0, 8, 1'b0);
        push(OP_MAC, 32'd0, 4, 1'b1);
        push(OP_LDW, DTCM_BASE + 32'h4, 4, 1'b0);
        drain();
        count_busy = 1'b0;
        csr_read(CSR_NPU_BUSY_CYC, v);
        if (v - bc !== n_busy_seen) report(0, $sformatf("npu_busy_cyc grew by %0d, busy cycles seen %0d", v - bc, n_busy_seen));

        // W1C writes (D17)
        reset_all();
        set_all_errors();
        csr_write(CSR_NPU_STATUS, 32'h0000_0100);      // clears err_k only
        compare("write 0x100");
        expect_errs("write 0x100", ST_ERR_MASK & ~ERR_K_B);
        csr_write(CSR_NPU_STATUS, 32'd0);              // changes nothing
        compare("write 0");
        expect_errs("write 0", ST_ERR_MASK & ~ERR_K_B);

        // a write to npu_busy_cyc in a busy cycle wins over the increment
        v = 32'h1234_5678;
        push(OP_ILLEGAL, W0, 4, 1'b0);
        wait_busy("busy_cyc write");
        csr_addr  = CSR_NPU_BUSY_CYC;
        csr_wdata = v;
        csr_we    = 1'b1;
        @(posedge clk);
        npu_ref_csr_write(CSR_NPU_BUSY_CYC, v);
        #1 csr_we = 1'b0;
        csr_read(CSR_NPU_BUSY_CYC, bc);
        if (bc !== v) report(0, $sformatf("npu_busy_cyc %08x after a write of %08x in a busy cycle", bc, v));
        compare("busy_cyc write");

        // other addresses read 0 and ignore writes, while error bits are set and npu_busy_cyc != 0
        set_all_errors();
        csr_write(CSR_NPU_BUSY_CYC, v);
        foreach (aliases[a]) begin
            csr_read(aliases[a], st);
            if (st !== 32'd0) report(0, $sformatf("CSR 0x%03x reads %08x, expected 0", aliases[a], st));
            csr_write(aliases[a], 32'hFFFF_FFFF);
            compare($sformatf("write to 0x%03x", aliases[a]));
            expect_errs($sformatf("write to 0x%03x", aliases[a]), ST_ERR_MASK);
            csr_read(CSR_NPU_BUSY_CYC, bc);
            if (bc !== v) report(0, $sformatf("npu_busy_cyc %08x after a write to 0x%03x", bc, aliases[a]));
        end

        // D21: no combinational path from the other inputs either. Inside one cycle, raise cmd_valid
        // (dropped again before the edge, so nothing is pushed), rd_req and rd_idx: csr_rdata must not move.
        foreach (csrs[c]) begin
            tick();
            csr_addr = csrs[c];
            #0.5 rd0 = csr_rdata;
            cmd_op = OP_ILLEGAL; cmd_addr = 32'hFFFF_FFF0; cmd_k = 6; cmd_clr = 1'b1; cmd_valid = 1'b1;
            rd_req = 1'b1; rd_idx = 4'hF;
            #0.5 rd1 = csr_rdata;
            cmd_valid = 1'b0;
            rd_req    = 1'b0;
            if (rd1 !== rd0)
                report(0, $sformatf("D21: CSR 0x%03x moved from %08x to %08x with cmd_valid/rd_req/rd_idx", csrs[c], rd0, rd1));
        end
        compare("after the D21 input sweep");
    endtask

    // D18: an asynchronous reset in the middle of a cycle, with error bits set, non-zero accumulators,
    // a non-zero npu_busy_cyc, commands queued and one running. Buffers are not checked (spec 7.2).
    task automatic t_reset_state();
        logic [31:0] st, bc;
        reset_all();
        hand_setup();
        hand_run();
        push(OP_MAC, 32'd0, 6, 1'b0);
        push(OP_ILLEGAL, W0, 4, 1'b0);
        compare("before reset");
        expect_errs("before reset", ERR_K_B | ERR_ILL_B);
        push(OP_LDW, BIG_W, 1024, 1'b0);
        for (int n = 0; n < 4; n++) push(OP_MAC, 32'd0, 1024, 1'b0);
        // We are 1 ns after an edge. Assert reset now and read everything in 0.2 ns steps, so all phase-0
        // reads (about 4 ns) happen before the next edge: only asynchronous-reset flops pass them (D18).
        rst_n = 1'b0;
        for (int phase = 0; phase < 2; phase++) begin  // 0: at once, before any edge; 1: after release
            string when;
            when = phase == 0 ? "during reset, before an edge" : "after release";
            csr_addr = CSR_NPU_STATUS;
            #0.2 st = csr_rdata;
            if (st !== (32'd1 << ST_FIFO_EMPTY)) report(0, $sformatf("%s: npu_status %08x, expected %08x", when, st, 32'd1 << ST_FIFO_EMPTY));
            csr_addr = CSR_NPU_BUSY_CYC;
            #0.2 bc = csr_rdata;
            if (bc !== 32'd0) report(0, $sformatf("%s: npu_busy_cyc %0d", when, bc));
            if (cmd_ready !== 1'b1) report(2, $sformatf("%s: cmd_ready %b", when, cmd_ready));
            if (rd_ready !== 1'b1)  report(2, $sformatf("%s: rd_ready %b", when, rd_ready));
            if (b_req !== 1'b0)     report(2, $sformatf("%s: b_req %b", when, b_req));
            if (b_we !== 1'b0)      report(2, $sformatf("%s: b_we %b", when, b_we));
            rd_req = 1'b1;
            for (int idx = 0; idx < 16; idx++) begin
                rd_idx = idx;
                #0.2;
                if (rd_data !== 32'd0) report(1, $sformatf("%s: acc[%0d] = %08x", when, idx, rd_data));
            end
            rd_req = 1'b0;
            if (phase == 0) begin
                tick();
                tick();
                rst_n = 1'b1;
                tick();
            end
        end
        model_reset();                                 // resynchronise the models (npu_ref's DTCM too)
        compare("after reset");
    endtask

    // A-MAC-5 and docs/mac_engine.md: busy cycles of one command on an idle engine, i.e. from the pop
    // (CHECK) back to IDLE. Spec 7.2 bounds it by K/4 + 3; one quad per cycle at most (one port-B read,
    // one PE step) bounds an executed LOAD or COMPUTE from below by CHECK + K/4 = K/4 + 1. The
    // measured values are printed for the latency table.
    task automatic t_latency();
        logic [CMD_OP_W-1:0]  ops [9] = '{OP_LDW, OP_LDI, OP_LDW, OP_LDI, OP_LDW, OP_LDI, OP_MAC, OP_MAC, OP_MAC};
        logic [31:0] ks  [9] = '{4,      4,      8,      8,      1024,   1024,   4,      8,      1024};
        int lat;
        reset_all();
        for (int n = 0; n < 9; n++) begin
            drain();
            csr_addr    = CSR_NPU_STATUS;
            n_busy_seen = 0;
            count_busy  = 1'b1;
            push(ops[n], BIG_W, ks[n], 1'b1);
            drain();
            count_busy = 1'b0;
            lat = n_busy_seen;
            $display("  latency op %0d K=%0d: %0d busy cycles (K/4+2 = %0d, bound K/4+3 = %0d)",
                     ops[n], ks[n], lat, ks[n] / 4 + 2, ks[n] / 4 + 3);
            if (lat > ks[n] / 4 + 3) report(2, $sformatf("op %0d K=%0d took %0d cycles, bound %0d (A-MAC-5)", ops[n], ks[n], lat, ks[n] / 4 + 3));
            if (lat < ks[n] / 4 + 1) report(2, $sformatf("op %0d K=%0d took %0d cycles, below K/4+1: steps were skipped", ops[n], ks[n], lat));
        end
        compare("latency");
        expect_errs("latency", 32'd0);

        // Commands that do not execute (K = 0, every error, ILLEGAL) spend exactly one CHECK cycle.
        begin
            logic [CMD_OP_W-1:0]  dops   [6] = '{OP_MAC, OP_MAC, OP_LDW,        OP_LDW,        OP_LDI, OP_ILLEGAL};
            logic [31:0] daddrs [6] = '{BIG_W,  BIG_W,  DTCM_BASE + 32'h4, 32'h0000_0000, BIG_W,  BIG_W};
            logic [31:0] dks    [6] = '{0,      6,      4,             4,             1028,   4};
            for (int n = 0; n < 6; n++) begin
                drain();
                csr_addr    = CSR_NPU_STATUS;
                n_busy_seen = 0;
                count_busy  = 1'b1;
                push(dops[n], daddrs[n], dks[n], 1'b1);
                drain();
                count_busy = 1'b0;
                $display("  latency op %0d addr %08x K=%0d (not executed): %0d busy cycles", dops[n], daddrs[n], dks[n], n_busy_seen);
                if (n_busy_seen != 1)
                    report(2, $sformatf("op %0d addr %08x K=%0d is not executed but took %0d cycles, expected 1 (CHECK)",
                                        dops[n], daddrs[n], dks[n], n_busy_seen));
            end
        end
        compare("latency, dropped commands");
        expect_errs("latency, dropped commands", ST_ERR_MASK & ~ERR_PAR_B);
    endtask

    // Spec 8: clk_mac (white-box, dut.clk_mac) has an edge at the end of a cycle exactly when
    // en = !rst_n || fsm != IDLE || !fifo_empty held in that cycle; in D0 it has one in every cycle.
    // For one command pushed into an idle engine the enable is 1 in the cycle after the push (IDLE,
    // FIFO not empty) and in every busy cycle, so D1 must see busy + 1 edges, and none while idle.
    int n_gclk = 0;
    always @(posedge dut.clk_mac) n_gclk++;

    task automatic t_clock_gate();
        logic [CMD_OP_W-1:0]  ops [4] = '{OP_LDW, OP_LDI, OP_MAC, OP_ILLEGAL};
        logic [31:0] ks  [4] = '{1024, 8, 8, 4};
        int edges, cycles;
        reset_all();
        repeat (3) tick();
        n_gclk = 0;
        repeat (20) tick();                            // idle: FIFO empty, FSM in IDLE
        edges = n_gclk;
        if (edges != (GATING_EN ? 0 : 20))
            report(2, $sformatf("%0d clk_mac edges in 20 idle cycles, expected %0d", edges, GATING_EN ? 0 : 20));
        for (int n = 0; n < 4; n++) begin
            csr_addr    = CSR_NPU_STATUS;
            n_busy_seen = 0;
            n_gclk      = 0;
            count_busy  = 1'b1;
            push(ops[n], BIG_W, ks[n], 1'b1);
            cycles = 1;                                // the cycle after the accepting edge
            while (rd_ready !== 1'b1) begin tick(); cycles++; end
            count_busy = 1'b0;
            repeat (5) tick();                         // idle again: no further edges in D1
            cycles += 5;
            edges = n_gclk;
            if (GATING_EN && edges != n_busy_seen + 1)
                report(2, $sformatf("D1: op %0d K=%0d gave %0d clk_mac edges, expected busy %0d + 1",
                                    ops[n], ks[n], edges, n_busy_seen));
            if (!GATING_EN && edges != cycles)
                report(2, $sformatf("D0: op %0d K=%0d gave %0d clk_mac edges in %0d cycles", ops[n], ks[n], edges, cycles));
        end
        compare("clock gate");
        expect_errs("clock gate", ERR_ILL_B);
    endtask

    // ---- STORE_RESULT (spec 2026-12-23, 8.3 to 8.5) --------------------------------------------
    task automatic put_param(input logic [31:0] a, input int b0, input int b1, input int b2, input int b3,
                             input logic [31:0] mm, input logic [31:0] ss);
        mem_write(a +  0, b0);
        mem_write(a +  4, b1);
        mem_write(a +  8, b2);
        mem_write(a + 12, b3);
        mem_write(a + 16, mm);
        mem_write(a + 20, ss);
        mem_write(a + 24, 32'd0);
        mem_write(a + 28, 32'd0);
    endtask

    // The hand case is asymmetric (no row equals a column); with four different biases a swap of i and j
    // changes the quad. {image 3, 2, 1, 0}, neuron 3 in the top byte: (acc + bias + 1) >> 1, clamped, by hand
    // (the same numbers as test_str_layout in model/c/tests/test_npu_ref.c).
    localparam logic [31:0] STR_HAND [4] = '{{8'd0, 8'd79, 8'd5, 8'd10}, {8'd20, 8'd79, 8'd10, 8'd6},
                                             {8'd127, 8'd0, 8'd127, 8'd0}, {8'd127, 8'd127, 8'd12, 8'd3}};

    task automatic check_str_hand(input string where, input logic [31:0] dst);
        for (int j = 0; j < 4; j++)
            if (u_dtcm.mem[(dst - DTCM_BASE) / 4 + j] !== STR_HAND[j])
                report(1, $sformatf("%s: result word %0d = %08x, by hand %08x", where, j,
                                    u_dtcm.mem[(dst - DTCM_BASE) / 4 + j], STR_HAND[j]));
    endtask

    task automatic t_str_layout();
        reset_all();
        hand_setup();
        put_param(STR_P, 10, 20, 30, 40, 1, 1);
        fill(STR_D - 16, 12, 32'hA5A5_A5A5);           // guard quads on both sides
        hand_run();
        push(OP_STR, STR_D, STR_P, 1'b1);              // clr must be ignored
        compare("hand");
        check_mem("hand");
        check_str_hand("hand", STR_D);
        expect_errs("hand", 32'd0);
        check_hand("accumulators kept");
        push(OP_MAC, 32'd0, 4, 1'b1);                  // WBUF and IBUF kept: recompute, store again
        push(OP_STR, STR_D + 16, STR_P, 1'b0);
        compare("recompute");
        check_mem("recompute");
        check_str_hand("recompute", STR_D + 16);
        // negative results, saturation and wrap-around through the engine; npu_ref is the golden
        put_param(STR_P, 32'h7FFF_FFFF, -1280, 16000, -300, 32'hFFFF_FFFB, 3);
        push(OP_STR, STR_D, STR_P, 1'b0);
        compare("wrap");
        check_mem("wrap");
    endtask

    // One STORE_RESULT that must be dropped: exactly one error bit, no write, accumulators kept.
    task automatic str_dropped(input logic [31:0] dst, input logic [31:0] par, input logic [31:0] ss, input logic [31:0] want);
        string where;
        where = $sformatf("dst %08x par %08x S %08x", dst, par, ss);
        put_param(STR_P, 10, 20, 30, 40, 1, ss);
        push(OP_STR, dst, par, 1'b0);
        compare(where);
        check_mem(where);
        expect_errs(where, want);
        csr_write(CSR_NPU_STATUS, ST_ERR_MASK);
    endtask

    task automatic t_str_errors();
        reset_all();
        fill_random(DTCM_END - 64, 16);
        hand_setup();
        hand_run();
        drain();
        str_dropped(STR_D + 4,  STR_P,     1, ERR_ALN_B);
        str_dropped(STR_D + 8,  STR_P,     1, ERR_ALN_B);
        str_dropped(STR_D + 1,  STR_P,     1, ERR_ALN_B);
        str_dropped(STR_D,      STR_P + 4, 1, ERR_ALN_B);
        str_dropped(STR_D,      STR_P + 8, 1, ERR_ALN_B);
        str_dropped(STR_D,      STR_P + 2, 1, ERR_ALN_B);
        str_dropped(DTCM_END,   STR_P,     1, ERR_ADDR_B);
        str_dropped(DTCM_BASE - 16, STR_P, 1, ERR_ADDR_B);
        str_dropped(32'hFFFF_FFF0,  STR_P, 1, ERR_ADDR_B);          // dst + 16 wraps to 0
        str_dropped(32'd0,          STR_P, 1, ERR_ADDR_B);
        str_dropped(STR_D, DTCM_END - 16,  1, ERR_ADDR_B);          // half of the block is inside
        str_dropped(STR_D, DTCM_END,       1, ERR_ADDR_B);
        str_dropped(STR_D, DTCM_BASE - 16, 1, ERR_ADDR_B);
        str_dropped(STR_D, 32'hFFFF_FFE0,  1, ERR_ADDR_B);          // par + 32 wraps to 0
        str_dropped(STR_D, 32'd0,          1, ERR_ADDR_B);          // K = 0 is a no-op, address 0 is not
        str_dropped(STR_D, STR_P, 0,              ERR_PAR_B);
        str_dropped(STR_D, STR_P, 32,             ERR_PAR_B);
        str_dropped(STR_D, STR_P, 33,             ERR_PAR_B);       // S[4:0] = 1: the whole word counts
        str_dropped(STR_D, STR_P, 32'h8000_0001,  ERR_PAR_B);
        str_dropped(STR_D, STR_P, 32'hFFFF_FFFF,  ERR_PAR_B);
        // order: align, then range, then S
        str_dropped(DTCM_END + 4, STR_P,     0, ERR_ALN_B);
        str_dropped(DTCM_END,     STR_P + 4, 0, ERR_ALN_B);
        str_dropped(DTCM_END,     STR_P,     0, ERR_ADDR_B);
        check_hand("accumulators kept");
        // the other values of the 3-bit cmd_op are ILLEGAL
        for (int op = 5; op < 8; op++) begin
            push(op, STR_D, STR_P, 1'b0);
            compare($sformatf("op %0d", op));
            check_mem($sformatf("op %0d", op));
            expect_errs($sformatf("op %0d", op), ERR_ILL_B);
            csr_write(CSR_NPU_STATUS, ST_ERR_MASK);
        end
        // and the engine still works
        put_param(STR_P, 10, 20, 30, 40, 1, 1);
        push(OP_STR, STR_D, STR_P, 1'b0);
        compare("after the errors");
        check_str_hand("after the errors", STR_D);
    endtask

    // cmd_k carries an address: K > KMAX and K = 0 must not be applied to it (plan, review point 2).
    task automatic t_str_param_addr_not_k();
        reset_all();
        hand_setup();
        put_param(DTCM_BASE + 32'h800, 10, 20, 30, 40, 1, 1);
        hand_run();
        push(OP_STR, STR_D, DTCM_BASE + 32'h800, 1'b0);
        compare("block at base + 0x800");
        check_str_hand("block at base + 0x800", STR_D);
        expect_errs("block at base + 0x800", 32'd0);
    endtask

    task automatic t_str_legal_edges();
        reset_all();
        fill_random(DTCM_BASE, 64);
        fill_random(DTCM_END - 256, 64);
        hand_setup();
        hand_run();
        drain();
        put_param(DTCM_END - 32, 10, 20, 30, 40, 1, 1);
        push(OP_STR, DTCM_BASE, DTCM_END - 32, 1'b0);          // first quad; block = the last 32 bytes
        compare("first quad");
        check_mem("first quad");
        check_str_hand("first quad", DTCM_BASE);
        push(OP_STR, DTCM_END - 16, DTCM_END - 32, 1'b0);      // last quad; overwrites its own M and S
        compare("last quad");
        check_mem("last quad");
        check_str_hand("last quad", DTCM_END - 16);
        put_param(DTCM_BASE, 10, 20, 30, 40, 1, 1);            // block = the first 32 bytes
        push(OP_STR, DTCM_BASE + DTCM_BYTES / 2, DTCM_BASE, 1'b0);
        compare("first block");
        check_mem("first block");
        check_str_hand("first block", DTCM_BASE + DTCM_BYTES / 2);
        expect_errs("legal edges", 32'd0);
    endtask

    // STORE_RESULT then LOAD_INPUT from the same quad, back to back in the FIFO: the LOAD must see the
    // new data (plan, review point 4). WBUF rows pick one lane each, so acc[4i + j] is byte 4j + i.
    task automatic t_str_then_ldi();
        reset_all();
        hand_setup();
        put_param(STR_P, 10, 20, 30, 40, 1, 1);
        fill(STR_D, 4, 32'h5555_5555);
        mem_write(W0 + 32'h40, pack4(1, 0, 0, 0));
        mem_write(W0 + 32'h44, pack4(0, 1, 0, 0));
        mem_write(W0 + 32'h48, pack4(0, 0, 1, 0));
        mem_write(W0 + 32'h4C, pack4(0, 0, 0, 1));
        hand_run();
        push(OP_STR, STR_D, STR_P, 1'b0);
        push(OP_LDI, STR_D, 4, 1'b0);
        push(OP_LDW, W0 + 32'h40, 4, 1'b0);
        push(OP_MAC, 32'd0, 4, 1'b1);
        compare("STR, LDI");
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 4; j++) expect_acc("STR, LDI", 4 * i + j, 32'(STR_HAND[j][8 * i +: 8]));
        // two in a row into the same quad: the second one wins
        push(OP_STR, STR_D, STR_P, 1'b0);
        push(OP_MAC, 32'd0, 4, 1'b0);
        push(OP_STR, STR_D, STR_P, 1'b0);
        compare("STR, MAC, STR");
        check_mem("STR, MAC, STR");
    endtask

    task automatic str_busy(input string where, input logic [31:0] dst, input logic [31:0] par, output int lat);
        drain();
        csr_addr    = CSR_NPU_STATUS;
        n_busy_seen = 0;
        count_busy  = 1'b1;
        push(OP_STR, dst, par, 1'b0);
        drain();
        count_busy = 1'b0;
        lat = n_busy_seen;
        $display("  latency STORE_RESULT, %s: %0d busy cycles", where, lat);
    endtask

    // Busy cycles from the pop (CHECK) to IDLE, and D1's clk_mac edges (busy + 1, as in t_clock_gate).
    task automatic t_str_latency();
        int lat;
        reset_all();
        put_param(STR_P, 1, 2, 3, 4, 1, 1);
        put_param(STR_P + 32, 1, 2, 3, 4, 1, 0);
        n_gclk = 0;
        str_busy("executed", STR_D, STR_P, lat);
        if (lat > STR_LAT_MAX) report(2, $sformatf("STORE_RESULT took %0d cycles, bound %0d", lat, STR_LAT_MAX));
        if (lat < 19)          report(2, $sformatf("STORE_RESULT took %0d cycles: 16 results, 2 reads and a write need more", lat));
        repeat (5) tick();
        if (GATING_EN && n_gclk != lat + 1)
            report(2, $sformatf("D1: STORE_RESULT gave %0d clk_mac edges, expected busy %0d + 1", n_gclk, lat));
        str_busy("bad S", STR_D, STR_P + 32, lat);
        if (lat > 4)  report(2, $sformatf("STORE_RESULT with a bad S took %0d cycles, expected at most 4", lat));
        str_busy("bad address", 32'd0, STR_P, lat);
        if (lat != 1) report(2, $sformatf("STORE_RESULT with a bad address took %0d cycles, expected 1 (CHECK)", lat));
        compare("latency");
        check_mem("latency");
        expect_errs("latency", ERR_PAR_B | ERR_ADDR_B);
    endtask

    // Asynchronous reset in every cycle of a STORE_RESULT: idle at once, at most the one full quad
    // written, and the next STORE_RESULT is right.
    task automatic t_str_reset();
        for (int c = 0; c < 28; c++) begin
            reset_all();
            hand_setup();
            put_param(STR_P, 10, 20, 30, 40, 1, 1);
            hand_run();
            drain();
            push(OP_STR, STR_D, STR_P, 1'b0);
            repeat (c) tick();
            rst_n = 1'b0;
            #1;
            if (rd_ready !== 1'b1 || b_we !== 1'b0 || b_req !== 1'b0)
                report(2, $sformatf("reset in cycle %0d: rd_ready %b b_we %b b_req %b", c, rd_ready, b_we, b_req));
            tick();
            tick();
            rst_n = 1'b1;
            tick();
            repeat (30) tick();
            if (u_dtcm.n_writes > 1) report(2, $sformatf("reset in cycle %0d: %0d writes", c, u_dtcm.n_writes));
            model_reset();
            hand_setup();
            put_param(STR_P, 10, 20, 30, 40, 1, 1);
            hand_run();
            push(OP_STR, STR_D, STR_P, 1'b0);
            compare($sformatf("after a reset in cycle %0d", c));
            check_str_hand($sformatf("after a reset in cycle %0d", c), STR_D);
        end
    endtask

    // Random mix of all five commands, queued back to back, over a small region so that STORE_RESULT
    // results are loaded again as inputs and weights. The parameter blocks sit apart and are never
    // written by a command, except that some STORE_RESULTs point at a bad block or address.
    task automatic t_str_random();
        localparam int N_CMD = 1500;
        int unsigned r, n_str;
        logic [31:0] par, dst, k;
        reset_all();
        rng = 32'h0570_4E01;
        fill_random(DTCM_BASE, 1024);                      // 256 quads of data
        for (int p = 0; p < 32; p++) begin                 // 32 blocks; 30 and 31 have a bad S
            rng = xorshift32(rng);
            r   = rng;
            put_param(STR_P + 32 * p, $signed(rng) >>> 14, $signed(rng) >>> 16, $signed(rng) >>> 12, $signed({rng[15:0], rng[31:16]}) >>> 15,
                      1 + (r % 200), p == 30 ? 0 : p == 31 ? 40 : 1 + p);
        end
        push(OP_LDW, DTCM_BASE, 64, 1'b0);
        push(OP_LDI, DTCM_BASE + 32'h200, 64, 1'b0);
        push(OP_MAC, 32'd0, 64, 1'b1);
        n_str = 0;
        for (int n = 0; n < N_CMD; n++) begin
            rng = xorshift32(rng);
            r   = rng;
            k   = 4 * (1 + r[11:8]);                       // 4..64: only entries written above
            dst = DTCM_BASE + 16 * r[31:24];
            case (r[2:0])
                0:       push(OP_LDW, DTCM_BASE + 16 * (r[31:24] % 240), k, 1'b0);
                1, 2:    push(OP_LDI, DTCM_BASE + 16 * (r[31:24] % 240), k, 1'b0);
                3, 4:    push(OP_MAC, 32'd0, k, r[12]);
                default: begin
                    par = STR_P + 32 * r[17:13];
                    if (r[23:19] == 0) dst = dst + 4;
                    if (r[23:19] == 1) par = 32'd64;
                    push(OP_STR, dst, par, r[12]);
                    n_str++;
                end
            endcase
            if ((n % 100) == 99) begin
                compare($sformatf("after %0d commands", n + 1));
                check_mem($sformatf("after %0d commands", n + 1));
            end
        end
        $display("  t_str_random: %0d commands, %0d STORE_RESULT, %0d quads written", N_CMD, n_str, u_dtcm.n_writes);
        if (n_str < 400 || u_dtcm.n_writes < 300) report(2, "t_str_random: too few STORE_RESULTs");
    endtask

    // ---- every K, and many seeds (coverage review 2027-01-01, gap G1) ---------------------------
    // Before these two tests only K = 4..64 and 1024 were ever executed, while the networks use 96, 192,
    // 384 and 784: a step counter that lost bit 6 passed the whole suite.
    localparam logic [31:0] RND_W = DTCM_BASE + 32'h8000;    // operands of t_k_sweep, 4 KB each
    localparam logic [31:0] RND_I = DTCM_BASE + 32'hA000;
    localparam logic [31:0] RND_P = DTCM_BASE + 32'h1_0000;  // parameter blocks of t_rand_seeds

    // Every legal K once: LOAD, LOAD, COMPUTE (clr), STORE_RESULT on fresh random data.
    task automatic t_k_sweep();
        reset_all();
        rng = 32'h0C0F_FEE5;
        fill_random(RND_W, 1024);
        fill_random(RND_I, 1024);
        put_param(STR_P, 1000, -1000, 5, 70000, 768, 20);
        for (int k = 4; k <= KMAX; k += 4) begin
            push(OP_LDW, RND_W, k, 1'b0);
            push(OP_LDI, RND_I, k, 1'b0);
            push(OP_MAC, 32'd0, k, 1'b1);
            push(OP_STR, STR_D, STR_P, 1'b0);
            compare($sformatf("K=%0d", k));
            // fresh operands for the next K, so stale buffer entries differ from the new ones
            for (int n = 0; n < 8; n++) begin
                rng = xorshift32(rng);
                mem_write(RND_W + 4 * (rng[9:0]), xorshift32(rng));
                mem_write(RND_I + 4 * (rng[19:10]), ~xorshift32(rng));
            end
        end
        check_mem("K sweep");
        expect_errs("K sweep", 32'd0);
    endtask

    // Random mix of every command, legal and illegal, with K up to KMAX, random idle gaps, READ_RESULT and
    // W1C / npu_status reads in between. Every seed starts from reset with new data.
    task automatic t_rand_seeds();
        int unsigned r, q, n_seeds, seed0, n_ok, n_bad, n_str;
        logic [31:0] k, addr;
        if (!$value$plusargs("SEEDS=%d", n_seeds)) n_seeds = 60;
        if (!$value$plusargs("SEED0=%d", seed0))   seed0 = 1;
        n_ok = 0; n_bad = 0; n_str = 0;
        for (int unsigned sd = seed0; sd < seed0 + n_seeds; sd++) begin
            reset_all();
            rng = 32'h9E37_79B9 * sd;                          // never 0 for sd >= 1: the factor is odd
            fill_random(DTCM_BASE, 4096);                      // 16 KB of data
            for (int p = 0; p < 32; p++) begin                 // 32 parameter blocks, the last with a bad S
                rng = xorshift32(rng);
                r   = rng;
                put_param(RND_P + 32 * p, $signed(r) >>> 10, $signed(r) >>> 14, $signed(r) >>> 8,
                          -($signed(r) >>> 12), 1 + (r % 3000), p == 31 ? 0 : 1 + p);
            end
            push(OP_LDW, DTCM_BASE, KMAX, 1'b0);               // every buffer entry written (spec 7.2)
            push(OP_LDI, DTCM_BASE + 32'h1000, KMAX, 1'b0);
            push(OP_MAC, 32'd0, KMAX, 1'b1);
            for (int n = 0; n < 150; n++) begin
                rng = xorshift32(rng); r = rng;
                rng = xorshift32(rng); q = rng;
                // K: 1 in 16 any 16-bit value (mostly illegal), else legal, half of them up to KMAX
                k    = (q[3:0] == 0) ? 32'(q[31:16]) : 4 * (1 + (q[31:16] % (q[4] ? KMAX / 4 : 32)));
                addr = DTCM_BASE + 16 * (r[31:20] % 768) + (r[19:15] == 0 ? 4 : 0);
                if (load_quads(OP_LDW, addr, k) != 0) n_ok++; else n_bad++;
                case (r[3:0])
                    0, 1, 2:    push(OP_LDW, addr, k, 1'b0);
                    3, 4, 5:    push(OP_LDI, addr, k, 1'b0);
                    6, 7, 8, 9: push(OP_MAC, r, k, r[8]);
                    10, 11, 12: begin
                        push(OP_STR, DTCM_BASE + 16 * (r[31:20] % 1024), RND_P + 32 * q[12:8], r[8]);
                        n_str++;
                    end
                    13:         push(r[8] ? OP_ILLEGAL : CMD_OP_W'(5 + (r[9] ? 1 : 0)), r, q, r[10]);
                    14:         compare($sformatf("seed %0d step %0d", sd, n));
                    default: begin
                        drain();
                        csr_write(CSR_NPU_STATUS, q);
                        compare($sformatf("seed %0d W1C step %0d", sd, n));
                    end
                endcase
                if (r[14:12] == 0) repeat (r[7:4]) tick();
            end
            compare($sformatf("seed %0d end", sd));
            check_mem($sformatf("seed %0d end", sd));
        end
        $display("  t_rand_seeds: %0d seeds x 150 steps, %0d STORE_RESULT, K/address legal in %0d of %0d draws",
                 n_seeds, n_str, n_ok, n_ok + n_bad);
    endtask

    // ---- runner --------------------------------------------------------------------------------
    // The tests, in five groups. Verilator builds one group at a time (+define+TB_SPLIT+TB_GROUP_x, see
    // sim/verilator/Makefile): it expands every task at its call, and the whole suite in one build needs
    // more than 7 GB of RAM. Without TB_SPLIT (QuestaSim) all groups are in.
`ifndef TB_SPLIT
  `define TB_GROUP_A
  `define TB_GROUP_B
  `define TB_GROUP_C
  `define TB_GROUP_D
  `define TB_GROUP_E
`endif
    string TESTS [$];

    function automatic void list_tests();
`ifdef TB_GROUP_A
        TESTS.push_back("t_single_k4");
        TESTS.push_back("t_k8_layout");
        TESTS.push_back("t_k_kmax");
        TESTS.push_back("t_k0");
        TESTS.push_back("t_k_too_big");
        TESTS.push_back("t_k_mod4");
        TESTS.push_back("t_addr_oob");
`endif
`ifdef TB_GROUP_B
        TESTS.push_back("t_addr_misaligned");
        TESTS.push_back("load_addr_wraps_32bit");
        TESTS.push_back("compute_k0_clr_keeps_acc");
        TESTS.push_back("t_illegal");
        TESTS.push_back("t_clr_vs_acc");
        TESTS.push_back("t_stale_quads");
        TESTS.push_back("t_wrap");
`endif
`ifdef TB_GROUP_C
        TESTS.push_back("t_fifo_full");
        TESTS.push_back("t_read_while_busy");
        TESTS.push_back("t_w1c");
        TESTS.push_back("t_csr_write_semantics");
        TESTS.push_back("t_reset_state");
        TESTS.push_back("t_latency");
        TESTS.push_back("t_clock_gate");
`endif
`ifdef TB_GROUP_D
        TESTS.push_back("t_str_layout");
        TESTS.push_back("t_str_errors");
        TESTS.push_back("t_str_param_addr_not_k");
        TESTS.push_back("t_str_legal_edges");
        TESTS.push_back("t_str_then_ldi");
`endif
`ifdef TB_GROUP_E
        TESTS.push_back("t_str_latency");
        TESTS.push_back("t_str_reset");
        TESTS.push_back("t_str_random");
        TESTS.push_back("t_k_sweep");
        TESTS.push_back("t_rand_seeds");
`endif
    endfunction

    task automatic run_one(input string name);
        int unsigned sva_before;
        sva_before = npu_sva_pkg::n_fail;
        cur = name;
        n_status = 0; n_value = 0; n_buffer = 0; n_other = 0;
        case (name)
`ifdef TB_GROUP_A
            "t_single_k4":              t_single_k4();
            "t_k8_layout":              t_k8_layout();
            "t_k_kmax":                 t_k_kmax();
            "t_k0":                     t_k0();
            "t_k_too_big":              t_k_too_big();
            "t_k_mod4":                 t_k_mod4();
            "t_addr_oob":               t_addr_oob();
`endif
`ifdef TB_GROUP_B
            "t_addr_misaligned":        t_addr_misaligned();
            "load_addr_wraps_32bit":    load_addr_wraps_32bit();
            "compute_k0_clr_keeps_acc": compute_k0_clr_keeps_acc();
            "t_illegal":                t_illegal();
            "t_clr_vs_acc":             t_clr_vs_acc();
            "t_stale_quads":            t_stale_quads();
            "t_wrap":                   t_wrap();
`endif
`ifdef TB_GROUP_C
            "t_fifo_full":              t_fifo_full();
            "t_read_while_busy":        t_read_while_busy();
            "t_w1c":                    t_w1c();
            "t_csr_write_semantics":    t_csr_write_semantics();
            "t_reset_state":            t_reset_state();
            "t_latency":                t_latency();
            "t_clock_gate":             t_clock_gate();
`endif
`ifdef TB_GROUP_D
            "t_str_layout":             t_str_layout();
            "t_str_errors":             t_str_errors();
            "t_str_param_addr_not_k":   t_str_param_addr_not_k();
            "t_str_legal_edges":        t_str_legal_edges();
            "t_str_then_ldi":           t_str_then_ldi();
`endif
`ifdef TB_GROUP_E
            "t_str_latency":            t_str_latency();
            "t_str_reset":              t_str_reset();
            "t_str_random":             t_str_random();
            "t_k_sweep":                t_k_sweep();
            "t_rand_seeds":             t_rand_seeds();
`endif
            default: begin
                $display("unknown test %s", name);
                n_other++;
            end
        endcase
        if (npu_sva_pkg::n_fail != sva_before)
            report(2, $sformatf("%0d assertion failure(s)", npu_sva_pkg::n_fail - sva_before));
        if (n_status + n_value + n_buffer + n_other == 0) results.push_back($sformatf("PASS  %s", name));
        else begin
            n_failed++;
            results.push_back($sformatf("FAIL  %s status %0d  value %0d  buffer %0d  other %0d",
                                        name, n_status, n_value, n_buffer, n_other));
        end
    endtask

    initial begin
        string only;
        int    ran;
        bit    have_only;
        $display("mac_engine_tb: configuration D%0d (GATING_EN = %0d)", GATING_EN, GATING_EN);
        list_tests();
        fcov_declare();
        have_only = $value$plusargs("TEST=%s", only);
        ran = 0;
        foreach (TESTS[n]) begin
            if (!have_only || TESTS[n] == only) begin
                run_one(TESTS[n]);
                ran++;
            end
        end
        if (ran == 0) begin
            $display("no test named %s", only);
            n_failed++;
        end
        $display("---- mac_engine_tb summary ----");
        foreach (results[n]) $display("%s", results[n]);
        foreach (fcov[b]) $display("FCOV %s %0d", b, fcov[b]);
        $display("SCOREBOARD mac_engine_tb tests=%0d status=%0d accumulators=%0d buffer_quads=%0d dtcm_words=%0d mismatches=%0d",
                 ran, sb_status, sb_acc, sb_buffer, sb_mem, sb_bad);
        if (n_failed == 0) begin
            $display("RESULT: PASS");
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d of %0d tests)", n_failed, ran);
            $fatal(1, "mac_engine_tb failed");
        end
    end

    // a stuck run must fail, not hang
    initial begin
        #(10 * 40_000_000);
        $fatal(1, "FAIL global timeout in test %s", cur);
    end
endmodule
