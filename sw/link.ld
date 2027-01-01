/* link.ld - which part of the program goes to which memory (spec 4.1, D34).
 *
 *   ITCM     0x0000_0000  16 KB   instructions. The core cannot read it as data (a load returns 0), so
 *                                 constants must not go here.
 *   NET      0x0004_0000  64 KB   lower half of the DTCM: the network image. The linker puts nothing here.
 *   DATA     0x0005_0000  64 KB   upper half of the DTCM: constants, variables, stack.
 */
ENTRY(_start)

MEMORY
{
    ITCM (rx) : ORIGIN = 0x00000000, LENGTH = 16K
    DATA (rw) : ORIGIN = 0x00050000, LENGTH = 64K
}

_stack_top  = ORIGIN(DATA) + LENGTH(DATA);      /* 0x0006_0000; the stack grows down from here */
_stack_size = 4K;                               /* reserved: the link fails if the variables leave less */

SECTIONS
{
    /* .text.init is _start: it must be at 0, where the core fetches its first instruction */
    .text : { *(.text.init) *(.text .text.*) } > ITCM

    /* loaded by the simulator together with the DTCM image, so crt0.S has nothing to copy */
    .data : ALIGN(4) { *(.rodata .rodata.* .srodata .srodata.*) *(.data .data.* .sdata .sdata.*) . = ALIGN(4); } > DATA

    /* not in any file: crt0.S writes zeros from _bss_start to _bss_end, word by word */
    .bss (NOLOAD) : ALIGN(4)
    {
        _bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > DATA

    /DISCARD/ : { *(.comment) *(.note .note.*) *(.eh_frame) }
}

ASSERT(_start == 0, "crt0.S must be first in the ITCM")
ASSERT(_bss_end + _stack_size <= _stack_top, "the variables leave less than 4 KB for the stack")
