# npu_top directed program: the DTCM above the first 64 KB. The core copies the two hand_4x4_k4 quads to the
# last 32 bytes of the DTCM and clears the originals, checks that the originals stay 0 (an address bit that
# is dropped would alias), then the engine loads both quads from there and all 16 results must match.
    .option norelax
    .include "common.inc"
    .text
    .globl _start
_start:
    li s0, SIM_CTRL
    li s1, SIM_PUTC
    la a0, w_quad
    li a1, DTCM_END - 32
    li t2, 8
1:  lw t0, 0(a0)
    sw t0, 0(a1)
    sw x0, 0(a0)
    addi a0, a0, 4
    addi a1, a1, 4
    addi t2, t2, -1
    bnez t2, 1b
    la a0, w_quad
    li s2, 1
    li s3, 0
    li t2, 8
2:  lw t0, 0(a0)
    bnez t0, fail
    addi a0, a0, 4
    addi t2, t2, -1
    bnez t2, 2b
    li a0, DTCM_END - 32
    li a1, DTCM_END - 16
    li a2, 4
    NPU_LDW a0, a2
    NPU_LDI a1, a2
    NPU_MAC a2, 1
    li s2, 2
    la s4, expected
    li s5, 16
3:  NPU_RDR t0, s3
    lw t1, 0(s4)
    bne t0, t1, fail
    addi s4, s4, 4
    addi s3, s3, 1
    blt s3, s5, 3b
    csrr t0, NPU_STATUS
    li t1, 2
    li s2, 3
    bne t0, t1, fail
    j pass
    .include "common_end.inc"
    .data
    .balign 16
# Weights: row i = W[i][0..3]; word i of the quad (spec 6.2), lane 0 = LSB.
w_quad:
    .word 0x04030201                # [   1,    2,    3,    4]
    .word 0xFCFDFEFF                # [  -1,   -2,   -3,   -4]
    .word 0x0000007F                # [ 127,    0,    0,    0]
    .word 0x80000000                # [   0,    0,    0, -128]
# Inputs: image j = x_j[0..3]; word j of the quad.
i_quad:
    .word 0x01010101                # [   1,    1,    1,    1]
    .word 0x00000001                # [   1,    0,    0,    0]
    .word 0x80808080                # [-128, -128, -128, -128]
    .word 0xFE02FE02                # [   2,   -2,    2,   -2]
# expected[4*i + j] = dot(row i, image j): plan Task 14 t_ldw_ldi_mac, HAND[] in test_npu_ref.c
expected:
    .word     10,    1, -1280,   -4
    .word    -10,   -1,  1280,    4
    .word    127,  127, -16256, 254
    .word   -128,    0, 16384,  256
msg_ok:
    .asciz "hand ok\n"
msg_bad:
    .asciz "MISMATCH idx "
    .balign 4                       # whole words only: the hex file holds 32-bit words
