`timescale 1ns / 1ps

// npu_top_sva - memory-ordering rules between the core and the engine, on npu_top. Plain SystemVerilog.
//
//   A-SOC-1  (spec 6.3 rule 5, 10.6) the core must not store to a DTCM word that a queued or running
//            LOAD will read.
//   A-SOC-2  (spec 2026-12-23, 8.3) while a STORE_RESULT is queued or running, the core must not load or
//            store its destination quad, nor store to its parameter block.
//
// These are rules for the firmware, not for the RTL: hardware does nothing to stop a violation, the
// result is just wrong logits. The checker keeps the address ranges of every accepted command until the
// engine has finished it (its FSM returns to IDLE) and compares every core access to the DTCM with them.
// A command that CHECK will drop has no range. The rule is applied to the whole LOAD until it ends, even
// if the word has already been read: that is how the spec states it, and firmware cannot see the difference.
module npu_top_sva
  import npu_pkg::*;
(
    input logic                clk,
    input logic                rst_n,            // rst_n_sync
    input logic                cmd_push,         // cmd_valid && cmd_ready
    input logic [CMD_OP_W-1:0] cmd_op,
    input logic [31:0]         cmd_addr,
    input logic [31:0]         cmd_k,
    input logic                eng_done,         // the engine finishes a command in this cycle
    input logic                core_re,          // core load from the DTCM
    input logic                core_we,          // core store to the DTCM (any byte)
    input logic [31:0]         core_addr
);
    typedef struct packed {
        logic        is_str;
        logic [31:0] rd_lo, rd_hi;               // [lo, hi) the engine reads; lo = hi: nothing
        logic [31:0] wr_lo, wr_hi;               // [lo, hi) the engine writes
    } range_t;

    localparam int unsigned N = FIFO_DEPTH + 1;          // the FIFO, plus the command being executed
    localparam logic [32:0] DTCM_END = 33'(DTCM_BASE) + 33'(DTCM_BYTES);

    range_t      q [N];                          // q[0] is the oldest
    int unsigned n_q = 0;

    // for the summary: how much was really checked
    int unsigned n_cmds = 0;
    int unsigned n_checked = 0;                  // core accesses while at least one range was open

    function automatic logic inside_dtcm(input logic [31:0] a, input logic [32:0] bytes);
        return (a >= DTCM_BASE) && (33'(a) + bytes <= DTCM_END);
    endfunction

    function automatic range_t ranges(input logic [CMD_OP_W-1:0] op, input logic [31:0] a, input logic [31:0] k);
        range_t r;
        r = '0;
        if (op == OP_LDW || op == OP_LDI) begin
            if (k <= KMAX && k[1:0] == 2'b00 && a[3:0] == 4'h0 && inside_dtcm(a, 33'(k) << 2)) begin
                r.rd_lo = a;
                r.rd_hi = a + (k << 2);
            end
        end else if (op == OP_STR) begin
            if (a[3:0] == 4'h0 && k[3:0] == 4'h0 && inside_dtcm(a, 33'(QUAD_BYTES)) && inside_dtcm(k, 33'(PARAM_BYTES))) begin
                r.is_str = 1'b1;
                r.rd_lo  = k;
                r.rd_hi  = k + PARAM_BYTES;
                r.wr_lo  = a;
                r.wr_hi  = a + QUAD_BYTES;
            end
        end
        return r;
    endfunction

    function automatic logic hit(input logic [31:0] a, input logic [31:0] lo, input logic [31:0] hi);
        logic [31:0] w;
        w = {a[31:2], 2'b00};
        return (w >= lo) && (w < hi);
    endfunction

    /* verilator lint_off BLKSEQ */               // a monitor's bookkeeping, not sequential logic
    always @(posedge clk) begin
        if (rst_n !== 1'b1) begin
            n_q = 0;
        end else begin
            if ((core_re === 1'b1 || core_we === 1'b1) && n_q != 0) n_checked++;
            for (int unsigned i = 0; i < n_q; i++) begin
                if (core_we === 1'b1 && !q[i].is_str && hit(core_addr, q[i].rd_lo, q[i].rd_hi))
                    npu_sva_pkg::fail("A-SOC-1", $sformatf("store to %08x, which a queued or running LOAD [%08x, %08x) reads",
                                                           core_addr, q[i].rd_lo, q[i].rd_hi));
                if (q[i].is_str && core_we === 1'b1 && hit(core_addr, q[i].rd_lo, q[i].rd_hi))
                    npu_sva_pkg::fail("A-SOC-2", $sformatf("store to %08x, in the parameter block of a queued STORE_RESULT", core_addr));
                if (q[i].is_str && hit(core_addr, q[i].wr_lo, q[i].wr_hi) && (core_we === 1'b1 || core_re === 1'b1))
                    npu_sva_pkg::fail("A-SOC-2", $sformatf("core access to %08x, the destination of a queued STORE_RESULT", core_addr));
            end
            if (eng_done === 1'b1 && n_q != 0) begin
                for (int unsigned i = 0; i + 1 < N; i++) q[i] = q[i + 1];
                n_q--;
            end
            if (cmd_push === 1'b1) begin
                if (n_q < N) begin
                    q[n_q] = ranges(cmd_op, cmd_addr, cmd_k);
                    n_q++;
                end else npu_sva_pkg::fail("A-SOC-0", "more commands in flight than the FIFO can hold: the checker lost track");
                n_cmds++;
            end
        end
    end
    /* verilator lint_on BLKSEQ */

    function automatic void summary();
        $display("npu_top_sva: summary commands=%0d core_accesses_checked=%0d failures=%0d", n_cmds, n_checked, npu_sva_pkg::n_fail);
    endfunction
endmodule

// Instantiated once by a testbench, like mac_engine_bind.
module npu_top_sva_bind;
    bind npu_top npu_top_sva u_soc_sva (
        .clk       (clk),
        .rst_n     (rst_n_sync),
        .cmd_push  (cmd_valid && cmd_ready),
        .cmd_op    (CMD_OP_W'(cmd_op)),
        .cmd_addr  (cmd_addr),
        .cmd_k     (cmd_k),
        .eng_done  ((u_mac_engine.state_q != 3'd0) && (u_mac_engine.state_d == 3'd0)),   // 0 = IDLE
        .core_re   (dmem_re && sel_dtcm),
        .core_we   ((dmem_we != 4'b0000) && sel_dtcm),
        .core_addr (dmem_addr)
    );
endmodule
