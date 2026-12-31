# Entry of the network firmware: stack at the top of the DTCM, no .data and no .bss (build.sh checks).
    .section .text.init
    .globl _start
_start:
    li    sp, 0x00060000
    call  main
1:  j     1b
