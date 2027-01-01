/* sim.h - talk to the testbench. These two addresses exist only in simulation (spec 4.1). */
#ifndef SIM_H
#define SIM_H
#include <stdint.h>

#define SIM_CTRL        (*(volatile uint32_t *)0x00020000u)
#define SIM_PUTC        (*(volatile uint32_t *)0x00020004u)

#define SIM_PASS        0x01u           /* ends the simulation */
#define SIM_FAIL        0x02u           /* ends the simulation */
#define SIM_BATCH_DONE  0x10u           /* results are in the DTCM, the testbench may look */

static inline void sim_putc(char c)    { SIM_PUTC = (uint8_t)c; }
static inline void sim_batch_done(void) { SIM_CTRL = SIM_BATCH_DONE; }

static inline void sim_puts(const char *s)
{
    while (*s) sim_putc(*s++);
}

static inline void sim_puthex(uint32_t v)   /* 8 digits */
{
    for (int shift = 28; shift >= 0; shift -= 4) {
        uint32_t d = (v >> shift) & 15u;
        sim_putc((char)(d < 10 ? '0' + d : 'a' + d - 10));
    }
}
#endif
