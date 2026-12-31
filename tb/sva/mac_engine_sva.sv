`timescale 1ns / 1ps

// mac_engine_sva - the spec 10.6 assertions A-MAC-1..5 for mac_engine (Phase 2 Task 16) and A-MAC-6 for
// STORE_RESULT (spec 2026-12-23, 8.5; plan 2027-01-01, Task 4). Bound into
// every mac_engine instance by tb/sva/mac_engine_bind.sv (bind mac_engine mac_engine_sva u_sva (...)), so
// its inputs are the engine's own internal signals. A failure is reported with the assertion ID through
// SVA_FAIL: UVM_ERROR in mac_env, npu_sva_pkg::fail in the testbenches without UVM; both fail the test
// (CLAUDE.md section 5: zero assertion failures). Each property also has a cover, so a
// property that is never exercised shows up as uncovered rather than as a silent pass. The action blocks
// run after the edge's updates, so the messages print the $sampled values the property used.
module mac_engine_sva
  import npu_pkg::*;
(
    input logic                                  clk,
    input logic                                  rst_n,
    input logic [2:0]                            state,          // state_q: 0 IDLE, 1 CHECK, 2 LOAD, 3 MAC,
                                                                 //          4 PARAM, 5 POST, 6 STORE
    input logic                                  fifo_do_push,   // cmd_fifo: a push is accepted
    input logic                                  fifo_pop,       // the FSM asks the FIFO for a pop
    input logic                                  fifo_full,
    input logic                                  fifo_empty,
    input logic [$clog2(FIFO_DEPTH + 1)-1:0]     fifo_count,
    input logic                                  rd_ready,
    input logic                                  b_req,
    input logic [QUAD_ADDR_W-1:0]                b_addr,
    input logic                                  b_we,           // port-B write (STORE_RESULT)
    input logic                                  buf_we,         // WBUF/IBUF write strobe (wr_pend_q)
    input logic [CMD_OP_W-1:0]                   head_op,        // op of the FIFO head
    input logic [31:0]                           head_k,         // K of the FIFO head (the command in CHECK)
    input logic [31:0]                           head_addr       // address of the FIFO head
);
`ifdef SVA_UVM
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    `define SVA_FAIL(ID, MSG) `uvm_error(ID, MSG)
`else
    `define SVA_FAIL(ID, MSG) npu_sva_pkg::fail(ID, MSG);
`endif

    localparam logic [2:0] S_IDLE = 3'd0, S_CHECK = 3'd1, S_LOAD = 3'd2, S_PARAM = 3'd4, S_STORE = 3'd6;
    localparam logic [34:0] STR_BOUND = 35'd32;          // STORE_RESULT, pop to IDLE (spec 2026-12-23, 8.4)

    default clocking cb @(posedge clk); endclocking
    // "disable iff" stands in every property: Verilator 5.020 has no "default disable iff".

    // A-MAC-1: no FIFO push while full, no pop while empty
    a_mac1_push: assert property (disable iff (!rst_n) fifo_do_push |-> !fifo_full)
        else `SVA_FAIL("A-MAC-1", "a command was pushed into the full FIFO")
    a_mac1_pop: assert property (disable iff (!rst_n) fifo_pop |-> !fifo_empty)
        else `SVA_FAIL("A-MAC-1", "the FSM popped the empty FIFO")
    a_mac1_count: assert property (disable iff (!rst_n) 32'(fifo_count) <= FIFO_DEPTH)
        else `SVA_FAIL("A-MAC-1", $sformatf("FIFO count %0d above FIFO_DEPTH", $sampled(fifo_count)))
    c_mac1_full: cover property (disable iff (!rst_n) fifo_full);

    // A-MAC-2: rd_ready only when the FIFO is empty and the FSM is idle
    a_mac2: assert property (disable iff (!rst_n) rd_ready |-> (fifo_empty && state == S_IDLE))
        else `SVA_FAIL("A-MAC-2", "rd_ready while the engine has work")
`ifndef VERILATOR
    c_mac2: cover property (disable iff (!rst_n) !rd_ready ##1 rd_ready);
`endif

    // A-MAC-3: b_req only in LOAD, or in PARAM (STORE_RESULT reads its parameters); b_addr inside the DTCM
    a_mac3_state: assert property (disable iff (!rst_n) b_req |-> (state == S_LOAD || state == S_PARAM))
        else `SVA_FAIL("A-MAC-3", $sformatf("b_req in state %0d", $sampled(state)))
    a_mac3_addr: assert property (disable iff (!rst_n) b_req |-> 32'(b_addr) <= DTCM_QUADS - 1)
        else `SVA_FAIL("A-MAC-3", $sformatf("b_addr %0d outside the DTCM", $sampled(b_addr)))
    c_mac3: cover property (disable iff (!rst_n) b_req);

    // A-MAC-3, which quads: the n-th b_req after a CHECK reads quad (addr - DTCM_BASE)/16 + n of that
    // command (spec 6.2, 6.3), so the first read starts at the command's address and the reads are
    // consecutive. For STORE_RESULT that is the address of the parameter block, which cmd_k carries. exp_qaddr_q is loaded in every CHECK (a dropped command issues no b_req before the
    // next CHECK) and advances by one per b_req. The 12-bit check above alone holds for any b_addr.
    logic [QUAD_ADDR_W-1:0] exp_qaddr_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]            head_off;                    // only the quad-index bits are used
    /* verilator lint_on UNUSEDSIGNAL */
    assign head_off = ((head_op == OP_STR) ? head_k : head_addr) - DTCM_BASE;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                 exp_qaddr_q <= '0;
        else if (state == S_CHECK)  exp_qaddr_q <= head_off[$clog2(QUAD_BYTES) +: QUAD_ADDR_W];
        else if (b_req)             exp_qaddr_q <= exp_qaddr_q + 1'b1;
    end

    // the action block runs after this edge's updates: print the sampled values the property used
    a_mac3_quad: assert property (disable iff (!rst_n) b_req |-> b_addr == exp_qaddr_q)
        else `SVA_FAIL("A-MAC-3", $sformatf("b_addr %0d, expected quad %0d (the command's address + reads so far)",
                                             $sampled(b_addr), $sampled(exp_qaddr_q)))
`ifndef VERILATOR
    c_mac3_burst: cover property (disable iff (!rst_n) b_req ##1 b_req);
`endif

    // A-MAC-4: buffers are written only in LOAD
    a_mac4: assert property (disable iff (!rst_n) buf_we |-> state == S_LOAD)
        else `SVA_FAIL("A-MAC-4", $sformatf("WBUF/IBUF written in state %0d", $sampled(state)))
    c_mac4: cover property (disable iff (!rst_n) buf_we);

    // A-MAC-5: a popped command is back in IDLE within K/4 + 3 cycles, a STORE_RESULT (whose cmd_k is an
    // address) within STR_BOUND. run_q counts the non-IDLE cycles
    // before the current one; the command's bound is taken from the FIFO head in its CHECK cycle (35 bits,
    // so a large K cannot wrap the bound).
    logic [34:0] run_q, lim_q, lim_now;
    assign lim_now = (state != S_CHECK) ? lim_q :
                     (head_op == OP_STR) ? STR_BOUND : (35'(head_k) >> 2) + 35'd3;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run_q <= '0;
            lim_q <= '0;
        end else begin
            run_q <= (state != S_IDLE) ? run_q + 35'd1 : '0;
            lim_q <= lim_now;
        end
    end

    a_mac5: assert property (disable iff (!rst_n) (state != S_IDLE) |-> (run_q + 35'd1 <= lim_now))
        else `SVA_FAIL("A-MAC-5", $sformatf("command busy for %0d cycles, bound %0d (K/4+3, or 32 for STORE_RESULT)",
                                             $sampled(run_q) + 35'd1, $sampled(lim_now)))
`ifndef VERILATOR
    c_mac5: cover property (disable iff (!rst_n) state == S_CHECK ##1 state != S_IDLE);
`endif

    // A-MAC-6: port B is written only in STORE, never in a cycle that also reads, and never in two
    // cycles in a row (one quad per STORE_RESULT)
    a_mac6_state: assert property (disable iff (!rst_n) b_we |-> state == S_STORE)
        else `SVA_FAIL("A-MAC-6", $sformatf("b_we in state %0d", $sampled(state)))
    a_mac6_excl: assert property (disable iff (!rst_n) !(b_we && b_req))
        else `SVA_FAIL("A-MAC-6", "port B read and written in one cycle")
    a_mac6_once: assert property (disable iff (!rst_n) b_we |=> !b_we)
        else `SVA_FAIL("A-MAC-6", "b_we for two cycles in a row")
    c_mac6: cover property (disable iff (!rst_n) b_we);
endmodule
