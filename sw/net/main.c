/* Network firmware: runs the network that the table in the DTCM describes, 4 images at a time.
 *
 * Nothing here belongs to one network: no size, no layer count, no weight address. Another network means
 * another DTCM image and the same program (spec 2026-12-23, D27 and W3).
 *
 *     main       one batch after the other, hand-over with the testbench
 *     run_net    every layer
 *     run_layer  every tile (4 outputs) at every position
 *     sums_of_tile   the 16 sums of products: the engine's job (or the core's, see below)
 *     save_hidden, save_last   bias, requantization, store: this is the core's job
 *
 * No constant tables, string literals or initialised variables: the build rejects them (see Makefile). */
#include "csr.h"
#include "npu.h"
#include "sim.h"
#include "net.h"
#include "requant.h"

/* sum[4 i + j] = weights of output i (of tile t) times inputs of image j (at position p).
 * This function is the only difference between the two variants of the program. */
#if defined(VARIANT_READ)                                   /* the engine computes, READ_RESULT fetches */
static inline void sums_of_tile(const layer_t *l, uint32_t t, uint32_t p, int32_t sum[16])
{
    const uint32_t K = l->K;

    if (p == 0) npu_load_w(l->w + 4 * K * t, K);            /* the weights serve every position */
    if (t == 0 || l->P > 1) npu_load_i(l->in + 4 * K * p, K); /* with one position the inputs stay loaded */
    npu_compute(K, 1);
    for (uint32_t idx = 0; idx < 16; idx++) sum[idx] = npu_read(idx);
}
#elif defined(VARIANT_CPU)                                  /* the core alone, as the reference for speed-up */
/* Two outputs for all 4 images: sum[0..3] = weights of row 0 times images 0..3, sum[4..7] = row 1. Weights and
 * inputs are stored in blocks of 16 bytes: 4 consecutive values of row (or image) 0, then of 1, 2, 3 (spec 6.2).
 * This loop is the reference of the speed-up, and a slow one would make the engine look better than it is. So it
 * loads 2 weights and 4 inputs and uses them for 8 products; more rows at once do not fit in the registers.
 * noinline keeps gcc from mixing it with the callers, which would push values out of the registers too. */
static __attribute__((noinline)) void two_rows(const int8_t *w, const int8_t *x, uint32_t K, int32_t sum[8])
{
    const int8_t *end = x + 4 * K;
    int32_t s0 = 0, s1 = 0, s2 = 0, s3 = 0, s4 = 0, s5 = 0, s6 = 0, s7 = 0;

    while (x != end) {
        for (const int8_t *block = x + 4; x != block; x++, w++) {
            const int32_t w0 = w[0], w1 = w[4], x0 = x[0], x1 = x[4], x2 = x[8], x3 = x[12];
            s0 += w0 * x0;  s1 += w0 * x1;  s2 += w0 * x2;  s3 += w0 * x3;
            s4 += w1 * x0;  s5 += w1 * x1;  s6 += w1 * x2;  s7 += w1 * x3;
        }
        x += 12;
        w += 12;
    }
    sum[0] = s0;  sum[1] = s1;  sum[2] = s2;  sum[3] = s3;
    sum[4] = s4;  sum[5] = s5;  sum[6] = s6;  sum[7] = s7;
}

static inline void sums_of_tile(const layer_t *l, uint32_t t, uint32_t p, int32_t sum[16])
{
    const int8_t *w = (const int8_t *)(l->w + 4 * l->K * t);
    const int8_t *x = (const int8_t *)(l->in + 4 * l->K * p);

    two_rows(w,     x, l->K, sum);
    two_rows(w + 8, x, l->K, sum + 8);
}
#else
#error "build with -DVARIANT_READ or -DVARIANT_CPU"
#endif

/* unsigned for the same reason as in requant.h: it wraps like the PPU, signed overflow would be undefined */
static inline int32_t add_bias(int32_t sum, int32_t bias) { return (int32_t)((uint32_t)sum + (uint32_t)bias); }

/* Hidden layer: 16 int8 results. Image j fills word j, output i is byte i of it: exactly what LOAD_INPUT of
 * the next layer expects, so nothing is ever rearranged. */
static inline void save_hidden(int8_t *out, const param_t *par, const int32_t sum[16])
{
    const int32_t M = par->M, S = par->S;       /* copies: gcc must assume that a store to out may change *par */

    for (uint32_t i = 0; i < 4; i++) {
        const int32_t bias = par->bias[i];
        for (uint32_t j = 0; j < 4; j++)
            out[4 * j + i] = (int8_t)requant(add_bias(sum[4 * i + j], bias), M, S);
    }
}

/* Last layer: the same order, but full int32 values (the logits) */
static inline void save_last(int32_t *out, const param_t *par, const int32_t sum[16])
{
    for (uint32_t i = 0; i < 4; i++)
        for (uint32_t j = 0; j < 4; j++)
            out[4 * j + i] = add_bias(sum[4 * i + j], par->bias[i]);
}

static void run_layer(const layer_t *l)
{
    const uint32_t tiles = l->n_out / 4;
    int32_t sum[16];

    for (uint32_t t = 0; t < tiles; t++) {
        const param_t *par = (const param_t *)l->par + t;
        for (uint32_t p = 0; p < l->P; p++) {
            const uint32_t block = 16 * (p * tiles + t);    /* 16 results per tile and position */
            sums_of_tile(l, t, p, sum);
            if (l->flags & LAYER_LAST) save_last((int32_t *)l->out + block, par, sum);
            else                       save_hidden((int8_t *)l->out + block, par, sum);
        }
    }
}

/* A wrong image must stop the program, not give wrong numbers. Addresses are not checked here: the engine
 * rejects wrong ones and npu_errors reports it. */
static int table_is_valid(const net_t *net)
{
    if (net->magic != NET_MAGIC || net->n_layers == 0 || net->n_layers > NET_LAYERS) return 0;
    for (uint32_t n = 0; n < net->n_layers; n++) {
        const layer_t *l = &net->layer[n];
        if (l->P == 0) return 0;
        if (l->K == 0 || l->K > NET_KMAX || l->K % 4 != 0) return 0;
        if (l->n_out == 0 || l->n_out % 4 != 0) return 0;
    }
    return 1;
}

static void run_net(const net_t *net)
{
    for (uint32_t n = 0; n < net->n_layers; n++) run_layer(&net->layer[n]);
}

int main(void)
{
    const net_t *net = (const net_t *)DTCM_BASE;
    ctl_t *ctl;
    uint32_t cycles, busy, instret, mail;

    if (!table_is_valid(net)) return 1;
    ctl = (ctl_t *)net->ctl_addr;

    do {
        cycles  = csr_mcycle();
        busy    = csr_npu_busy();
        instret = csr_minstret();
        run_net(net);
        ctl->instret = csr_minstret() - instret;
        ctl->busy    = csr_npu_busy() - busy;
        ctl->cycles  = csr_mcycle() - cycles;

        if (npu_errors() != 0) return 2;        /* a command was dropped: the results are wrong */

        sim_batch_done();
        while ((mail = ctl->mailbox) == 0) {}   /* the testbench checks the logits, then loads 4 new images */
        ctl->mailbox = 0;
    } while (mail != 2);
    return 0;
}
