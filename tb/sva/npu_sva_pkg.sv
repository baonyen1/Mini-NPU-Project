`timescale 1ns / 1ps

// npu_sva_pkg - how an assertion failure is reported, with or without UVM.
//   with    +define+SVA_UVM   (mac_env)  `uvm_error with the assertion ID, as before
//   without it (directed testbenches, npu_top_tb, npu_net_tb): fail() prints
//       "SVA: FAIL <ID> t=<time>: <message>" and counts. A testbench must add n_fail to its verdict:
//       printing alone would let a run end in RESULT: PASS.
package npu_sva_pkg;
  int unsigned n_fail = 0;

  function automatic void fail(input string id, input string msg);
    /* verilator lint_off BLKSEQ */
    n_fail++;                                   // a testbench counter, not sequential logic
    /* verilator lint_on BLKSEQ */
    if (n_fail <= 20) $display("SVA: FAIL %s t=%0t: %s", id, $time, msg);
  endfunction
endpackage
