/* What C expects to be true when main starts. Each check returns its own number on failure.
 * The DTCM image fills the unused upper half with 0xA5A5A5A5 (sw/tools/mkhex.py), because memory that is
 * 0 by accident in simulation would hide a missing .bss clear. */
#include "sim.h"

extern uint32_t _bss_start[], _bss_end[], _stack_top[];

int32_t initialised = -12345;                   /* .data */
const uint8_t table[5] = {3, 1, 4, 1, 5};       /* .rodata */
uint32_t zeroed[64];                            /* .bss */
uint8_t odd_size;                               /* .bss, so that its end is not a multiple of 4 by itself */

static int check(void)
{
    volatile int32_t *d = &initialised;         /* volatile: the compiler must really load and store */
    volatile const uint8_t *t = table;
    volatile uint32_t *z = zeroed;
    uint32_t sp;

    if (*d != -12345) return 1;
    *d = 77;
    if (*d != 77) return 2;
    if (t[0] != 3 || t[1] != 1 || t[2] != 4 || t[3] != 1 || t[4] != 5) return 3;
    for (int i = 0; i < 64; i++) if (z[i] != 0) return 4;
    if (*(volatile uint8_t *)&odd_size != 0) return 5;
    for (volatile uint32_t *p = _bss_start; p < _bss_end; p++) if (*p != 0) return 6;

    __asm__ volatile("mv %0, sp" : "=r"(sp));
    if (sp & 15) return 7;                      /* RISC-V calling convention */
    if (sp > (uint32_t)_stack_top || sp <= (uint32_t)_bss_end) return 8;
    return 0;
}

int main(void)
{
    int err = check();
    if (err) { sim_puts("boot check "); sim_puthex((uint32_t)err); sim_putc('\n'); }
    return err;
}
