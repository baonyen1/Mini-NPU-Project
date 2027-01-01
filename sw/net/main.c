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
/* One row of weights times one row of inputs. Both are stored in blocks of 16 bytes: 4 consecutive values of
 * row 0, then of rows 1, 2, 3 (spec 6.2). This loop is the reference of the speed-up, and a slow one would make
 * the engine look better than it is: hence 4 products per round, and noinline, because inlined into its callers
 * gcc runs out of registers and keeps the values on the stack. */
static __attribute__((noinline)) int32_t dot(const int8_t *a, const int8_t *b, uint32_t K)
{
    const int8_t *end = a + 4 * K;
    int32_t sum = 0;

    for (; a != end; a += 16, b += 16)
        sum += a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
    return sum;
}

static inline void sums_of_tile(const layer_t *l, uint32_t t, uint32_t p, int32_t sum[16])
{
    const int8_t *w = (const int8_t *)(l->w + 4 * l->K * t);
    const int8_t *x = (const int8_t *)(l->in + 4 * l->K * p);

    for (uint32_t i = 0; i < 4; i++)
        for (uint32_t j = 0; j < 4; j++)
            sum[4 * i + j] = dot(w + 4 * i, x + 4 * j, l->K);
}
#else
#error "build with -DVARIANT_READ or -DVARIANT_CPU"
#endif

/* Hidden layer: 16 int8 results. Image j fills word j, output i is byte i of it: exactly what LOAD_INPUT of
 * the next layer expects, so nothing is ever rearranged. */
static inline void save_hidden(int8_t *out, const param_t *par, const int32_t sum[16])
{
    const int32_t M = par->M, S = par->S;       /* copies: gcc must assume that a store to out may change *par */

    for (uint32_t i = 0; i < 4; i++) {
        const int32_t bias = par->bias[i];
        for (uint32_t j = 0; j < 4; j++)
            out[4 * j + i] = (int8_t)requant(sum[4 * i + j] + bias, M, S);
    }
}

/* Last layer: the same order, but full int32 values (the logits) */
static inline void save_last(int32_t *out, const param_t *par, const int32_t sum[16])
{
    for (uint32_t i = 0; i < 4; i++)
        for (uint32_t j = 0; j < 4; j++)
            out[4 * j + i] = sum[4 * i + j] + par->bias[i];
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

static void run_net(const net_t *net)
{
    for (uint32_t n = 0; n < net->n_layers; n++) run_layer(&net->layer[n]);
}

int main(void)
{
    const net_t *net = (const net_t *)DTCM_BASE;
    ctl_t *ctl;
    uint32_t cycles, busy, instret, mail;

    if (net->magic != NET_MAGIC || net->n_layers == 0 || net->n_layers > NET_LAYERS) return 1;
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
