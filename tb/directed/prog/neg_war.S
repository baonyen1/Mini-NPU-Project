# npu_top NEGATIVE program (spec 10.3 soc_war_violation): breaks the WAR rule on purpose, to prove that
# A-SOC-1 (tb/sva/npu_top_sva.sv) sees it. Expected: RESULT: FAIL, with A-SOC-1 failures only.
#   1  LOAD_WEIGHT K = 1024 keeps the engine busy; LOAD_INPUT K = 1024 waits behind it in the FIFO
#   2  the core stores to the last word of the LOAD_INPUT buffer while that LOAD is still queued
#   3  drain, then SIM_CTRL PASS: the program itself notices nothing, only the assertion can fail the run
# A second store, to the same word after the drain, is legal and must not be reported.
    .include "common.inc"
    .equ DTCM_BASE,  0x00040000

    .text
    .globl _start
_start:
    li    s0, SIM_CTRL
    li    a0, DTCM_BASE
    li    a1, DTCM_BASE + 0x1000
    li    a2, 1024
    li    a3, DTCM_BASE + 0x1FFC
    NPU_LDW a0, a2
    NPU_LDI a1, a2
    sw    a2, 0(a3)                 # step 2: the violation
    DRAIN
    sw    x0, 0(a3)                 # legal: the engine is idle
    li    t0, 0x1
    sw    t0, 0(s0)
end:
    j     end

    .data
    .word 0
