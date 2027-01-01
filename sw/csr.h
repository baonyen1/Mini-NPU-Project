/* csr.h - counters of the core and the engine (spec 5, 6.4). They count up and wrap at 2^32: subtract two
 * readings to get a duration.
 * "memory" keeps the compiler from moving loads and stores across a reading, so the work is inside it. */
#ifndef CSR_H
#define CSR_H
#include <stdint.h>

#define CSR_READ(csr) ({ uint32_t v_; __asm__ volatile("csrr %0, " #csr : "=r"(v_) : : "memory"); v_; })

static inline uint32_t csr_mcycle(void)   { return CSR_READ(mcycle); }      /* clock cycles */
static inline uint32_t csr_minstret(void) { return CSR_READ(minstret); }    /* instructions executed */
static inline uint32_t csr_npu_busy(void) { return CSR_READ(0x7C1); }       /* cycles in which the engine worked */
#endif
