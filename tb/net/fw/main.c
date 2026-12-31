/* Network firmware for verification (coverage review 2027-01-01, gap G2; plan 2027-01-01, Task 9).
 *
 * It runs whatever network the configuration table in the DTCM describes, batch after batch, and lets
 * the testbench (tb/net/npu_net_tb.sv) compare the logits. There is no address, size or layer count of
 * a particular network in this file: the same ITCM image runs every network (criterion W3).
 *
 * This is test firmware owned by Track B. Track A's product firmware (sw/net, plan Task 8) may replace
 * it; the testbench only depends on net.h.
 *
 *   -DVARIANT_READ  LOAD, LOAD, COMPUTE, 16 x READ_RESULT, bias + requantization + ReLU on the core
 *   -DVARIANT_CPU   everything on the core, no custom instruction
 *   -DVARIANT_PPU   STORE_RESULT for the hidden layers; needs the core of plan Task 5
 *
 * Memory-ordering rules it must obey (checked by A-SOC-1/2): no store into a buffer a queued LOAD reads,
 * no access to the destination of a queued STORE_RESULT. READ_RESULT is the only barrier. */
#include "net.h"

#define SIM_CTRL (*(volatile uint32_t *)0x00020000u)
#define CSR_READ(csr) ({ uint32_t v_; __asm__ volatile("csrr %0, " #csr : "=r"(v_) :: "memory"); v_; })

static inline void npu_ldw(uint32_t a, uint32_t k) { __asm__ volatile(".insn r 0x0B, 0, 0, x0, %0, %1" :: "r"(a), "r"(k) : "memory"); }
static inline void npu_ldi(uint32_t a, uint32_t k) { __asm__ volatile(".insn r 0x0B, 1, 0, x0, %0, %1" :: "r"(a), "r"(k) : "memory"); }
static inline void npu_mac_clr(uint32_t k)         { __asm__ volatile(".insn r 0x0B, 2, 1, x0, %0, x0" :: "r"(k) : "memory"); }
static inline int32_t npu_read(uint32_t idx)       { int32_t r; __asm__ volatile(".insn r 0x0B, 3, 0, %0, %1, x0" : "=r"(r) : "r"(idx) : "memory"); return r; }
static inline void npu_str(uint32_t d, uint32_t p) { __asm__ volatile(".insn r 0x0B, 4, 0, x0, %0, %1" :: "r"(d), "r"(p) : "memory"); }

/* spec 9.3; unsigned arithmetic wraps like the PPU and npu_ref */
static inline int32_t requant(int32_t a, int32_t m, int32_t s)
{
    int32_t v = (int32_t)((uint32_t)a * (uint32_t)m + (1u << (s - 1))) >> s;
    return v < 0 ? 0 : v > 127 ? 127 : v;
}

/* One tile of one position on the core: acc[4i + j] = sum over k of w[i][k] * x[j][k]. */
static inline void tile_cpu(const int8_t *w, const int8_t *x, uint32_t K, int32_t acc[16])
{
    for (uint32_t i = 0; i < 4; i++)
        for (uint32_t j = 0; j < 4; j++) {
            int32_t sum = 0;
            for (uint32_t s = 0; s < K / 4; s++)
                for (uint32_t t = 0; t < 4; t++)
                    sum += w[16 * s + 4 * i + t] * x[16 * s + 4 * j + t];
            acc[4 * i + j] = sum;
        }
}

/* bias, and for hidden layers requantization and ReLU; word j = image j, lane i = output i */
static inline void finish_tile(const layer_t *l, const param_t *p, uint32_t quad, const int32_t acc[16])
{
    if (l->flags & FLAG_LAST) {
        int32_t *o = (int32_t *)l->out + 16 * quad;
        for (uint32_t i = 0; i < 4; i++)
            for (uint32_t j = 0; j < 4; j++) o[4 * j + i] = acc[4 * i + j] + p->bias[i];
    } else {
        int8_t *o = (int8_t *)l->out + 16 * quad;
        for (uint32_t i = 0; i < 4; i++)
            for (uint32_t j = 0; j < 4; j++) o[4 * j + i] = (int8_t)requant(acc[4 * i + j] + p->bias[i], p->M, p->S);
    }
}

/* One loop for every layer: a fully connected layer is P = 1. */
static void run_layer(const layer_t *l)
{
    const uint32_t K = l->K, tiles = l->n_out / 4;
    int32_t acc[16];

    for (uint32_t t = 0; t < tiles; t++) {
        const uint32_t w = l->w + 4 * K * t;
        const param_t *p = (const param_t *)l->par + t;
#ifndef VARIANT_CPU
        npu_ldw(w, K);
#endif
        for (uint32_t pos = 0; pos < l->P; pos++) {
            const uint32_t x = l->in + 4 * K * pos, quad = pos * tiles + t;
#ifdef VARIANT_CPU
            tile_cpu((const int8_t *)w, (const int8_t *)x, K, acc);
#else
            npu_ldi(x, K);
            npu_mac_clr(K);
#ifdef VARIANT_PPU
            if (!(l->flags & FLAG_LAST)) {
                npu_str(l->out + 16 * quad, (uint32_t)p);
                continue;
            }
#endif
            for (uint32_t i = 0; i < 16; i++) acc[i] = npu_read(i);
#endif
            finish_tile(l, p, quad, acc);
        }
    }
}

int main(void)
{
    const net_t *net = (const net_t *)NET_BASE;
    ctl_t *ctl = (ctl_t *)net->ctl_addr;

    if (net->magic != NET_MAGIC) SIM_CTRL = 2;              /* FAIL: no network was loaded */
    for (;;) {
        uint32_t c0 = CSR_READ(mcycle), b0 = CSR_READ(0x7C1), i0 = CSR_READ(minstret);
        for (uint32_t n = 0; n < net->n_layers; n++) run_layer(&net->layer[n]);
        uint32_t i1 = CSR_READ(minstret), b1 = CSR_READ(0x7C1), c1 = CSR_READ(mcycle);
        ctl->cycles = c1 - c0;
        ctl->busy = b1 - b0;
        ctl->instret = i1 - i0;
        SIM_CTRL = 0x10;                                    /* BATCH_DONE */
        uint32_t m;
        while ((m = ctl->mailbox) == 0) {}
        ctl->mailbox = 0;
        if (m == 2) break;
    }
    /* any error bit of npu_status means a command was dropped */
    SIM_CTRL = (CSR_READ(0x7C0) & 0x1F00) ? 2 : 1;
    for (;;) {}
}
