# crt0.S - runs from reset to main. C needs a stack and zeroed variables; nothing else does that here.
    .section .text.init, "ax"
    .globl _start
_start:
    la    sp, _stack_top            # 1. the stack, 0x0006_0000, growing down

    la    t0, _bss_start            # 2. zero .bss: C promises that such variables start at 0
    la    t1, _bss_end
1:  bgeu  t0, t1, 2f
    sw    zero, 0(t0)
    addi  t0, t0, 4
    j     1b
2:
    call  main                      # 3. a0 = return value of main

    li    t0, 0x00020000            # SIM_CTRL
    li    t1, 1                     # PASS
    beqz  a0, 3f
    li    t1, 2                     # FAIL
3:  sw    t1, 0(t0)                 # the testbench ends the simulation here
4:  j     4b                        # nothing to return to
