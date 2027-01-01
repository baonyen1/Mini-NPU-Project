/* The driver on the real engine. Expected numbers are worked out by hand (the 4x4, K = 4 case of
 * tb/directed/prog/t_hand_4x4_k4.S), not taken from a model. Each check returns its own number. */
#include "csr.h"
#include "npu.h"
#include "sim.h"

#define QUAD __attribute__((aligned(16)))       /* the engine loads 16-byte blocks */

static int8_t w[16] QUAD = { 1,  2,  3,  4,     /* row i = weights of output i */
                            -1, -2, -3, -4,
                           127,  0,  0,  0,
                             0,  0,  0, -128};
static const int8_t x[16] QUAD = { 1, 1, 1, 1,  /* row j = inputs of image j */
                                   1, 0, 0, 0,
                                -128, -128, -128, -128,
                                   2, -2, 2, -2};
static const int32_t want[16] = { 10,   1,  -1280,  -4,      /* want[4i + j] = row i of w times row j of x */
                                 -10,  -1,   1280,   4,
                                 127, 127, -16256, 254,
                                -128,   0,  16384, 256};

static int results_are(int32_t factor)
{
    for (uint32_t i = 0; i < 16; i++)
        if (npu_read(i) != factor * want[i]) return 0;
    return 1;
}

static int check(void)
{
    const uint32_t wa = (uint32_t)w, xa = (uint32_t)x;
    uint32_t busy;

    if (npu_errors() != 0) return 1;

    npu_load_w(wa, 4);
    npu_load_i(xa, 4);
    npu_compute(4, 1);
    if (!results_are(1)) return 2;
    npu_compute(4, 0);                          /* without clr the new sums are added */
    if (!results_are(2)) return 3;
    npu_compute(4, 1);                          /* with clr they replace the old ones */
    if (!results_are(1)) return 4;

    npu_load_w(wa, 4);                          /* read, then overwrite: this LOAD still sees the old weights */
    npu_compute(4, 1);
    if (npu_read(0) != 10) return 5;
    ((volatile int8_t *)w)[0] = 5;
    npu_load_w(wa, 4);
    npu_compute(4, 1);
    if (npu_read(0) != 14) return 6;            /* 5 + 2 + 3 + 4 */
    if (npu_errors() != 0) return 7;

    npu_load_w(wa, 6);                          /* K is not a multiple of 4 */
    if (npu_errors() != NPU_ERR_K) return 8;
    npu_clear_errors();
    npu_load_w(wa + 4, 4);                      /* not 16-byte aligned */
    if (npu_errors() != NPU_ERR_ALIGN) return 9;
    npu_clear_errors();
    npu_load_i(0x00060000u, 4);                 /* first address after the DTCM */
    if (npu_errors() != NPU_ERR_ADDR) return 10;
    npu_clear_errors();
    if (npu_errors() != 0) return 11;
    if (npu_read(0) != 14) return 12;           /* dropped commands change nothing */

    busy = csr_npu_busy();
    npu_compute(4, 1);
    (void)npu_read(0);
    busy = csr_npu_busy() - busy;
    if (busy != 3) return 13;                   /* K/4 + 2, docs/mac_engine.md section 3 */
    return 0;
}

int main(void)
{
    int err = check();
    if (err) { sim_puts("driver check "); sim_puthex((uint32_t)err); sim_putc('\n'); }
    return err;
}
