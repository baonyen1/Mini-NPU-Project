/* Unit tests for npu_ref (Phase 1 plan, Task 10).
 * Run: make -C model/c test
 * Spec refs: 6.2 data format, 6.3 semantics and errors, 6.4 CSRs. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "npu_ref.h"

#define CHECK_EQ(got, want) do {                                              \
    uint32_t g_ = (uint32_t)(got), w_ = (uint32_t)(want);                     \
    if (g_ != w_) {                                                           \
        fprintf(stderr, "FAIL %s:%d: %s = 0x%08x, expected %s = 0x%08x\n",    \
                __FILE__, __LINE__, #got, g_, #want, w_);                     \
        exit(1);                                                              \
    }                                                                         \
} while (0)

#define RUN(t) do { printf("  %-28s", #t); t(); printf("ok\n"); } while (0)

/* ---- helpers ---------------------------------------------------------- */

/* 4 int8 lanes -> one DTCM word, lane 0 = LSB (spec 6.2). */
static uint32_t pack4(int8_t l0, int8_t l1, int8_t l2, int8_t l3)
{
    return  (uint32_t)(uint8_t)l0        | ((uint32_t)(uint8_t)l1 << 8) |
           ((uint32_t)(uint8_t)l2 << 16) | ((uint32_t)(uint8_t)l3 << 24);
}

static int32_t lane(uint32_t w, int t) { return (int8_t)(w >> (8 * t)); }

static uint32_t widx(uint32_t byte_addr) { return (byte_addr - NPU_DTCM_BASE) / 4u; }
static void put_word(uint32_t byte_addr, uint32_t w) { npu_ref_mem_write(widx(byte_addr), w); }
static uint32_t errs(void) { return npu_ref_status() & NPU_ERR_MASK; }

static void fill(uint32_t byte_addr, uint32_t nwords, uint32_t w)
{
    for (uint32_t i = 0; i < nwords; i++) put_word(byte_addr + 4 * i, w);
}

/* Hand case of the plan: weights at W0, inputs at I0, one quad each. */
#define DTCM_END (NPU_DTCM_BASE + NPU_DTCM_BYTES)   /* one past the last byte */
#define W0 NPU_DTCM_BASE
#define I0 (NPU_DTCM_BASE + 0x10u)

/* HAND[4*i + j] = dot(row i, image j). */
static const int32_t HAND[16] = {
      10,    1, -1280,   -4,
     -10,   -1,  1280,    4,
     127,  127, -16256, 254,
    -128,    0, 16384,  256,
};

static void hand_setup(void)
{
    npu_ref_reset();
    put_word(W0 +  0, pack4(1, 2, 3, 4));
    put_word(W0 +  4, pack4(-1, -2, -3, -4));
    put_word(W0 +  8, pack4(127, 0, 0, 0));
    put_word(W0 + 12, pack4(0, 0, 0, -128));
    put_word(I0 +  0, pack4(1, 1, 1, 1));
    put_word(I0 +  4, pack4(1, 0, 0, 0));
    put_word(I0 +  8, pack4(-128, -128, -128, -128));
    put_word(I0 + 12, pack4(2, -2, 2, -2));
}

static void hand_run(void)
{
    npu_ref_cmd(NPU_OP_LDW, W0, 4, 0);
    npu_ref_cmd(NPU_OP_LDI, I0, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);
}

static void check_hand_acc(void)
{
    for (uint32_t idx = 0; idx < 16; idx++) CHECK_EQ(npu_ref_read(idx), HAND[idx]);
}

/* Overwrite the hand data in DTCM with zeros. A dropped LOAD that wrongly
 * executes would then pull zeros into the buffer and the result changes. */
static void scribble_hand_mem(void)
{
    fill(W0, 4, 0);
    fill(I0, 4, 0);
}

/* The accumulators and both buffers still hold the hand case. */
static void expect_hand_state_kept(void)
{
    check_hand_acc();
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);   /* recompute from the buffers */
    check_hand_acc();
}

/* Run the hand case, destroy its memory, issue one command, then check that
 * exactly `want_err` is set and nothing else changed. */
static void expect_dropped(uint32_t op, uint32_t addr, uint32_t k, uint32_t clr,
                           uint32_t want_err)
{
    hand_setup();
    hand_run();
    scribble_hand_mem();
    npu_ref_cmd(op, addr, k, clr);
    CHECK_EQ(errs(), want_err);
    expect_hand_state_kept();
}

static const uint32_t OPS3[3] = { NPU_OP_LDW, NPU_OP_LDI, NPU_OP_MAC };
static const uint32_t LOADS[2] = { NPU_OP_LDW, NPU_OP_LDI };

/* Both buffers = 1024 elements of -128 (K = KMAX). */
#define BIG_W NPU_DTCM_BASE
#define BIG_I (NPU_DTCM_BASE + 0x1000u)
static void extremes_setup(void)
{
    npu_ref_reset();
    fill(BIG_W, 1024, 0x80808080u);
    fill(BIG_I, 1024, 0x80808080u);
    npu_ref_cmd(NPU_OP_LDW, BIG_W, 1024, 0);
    npu_ref_cmd(NPU_OP_LDI, BIG_I, 1024, 0);
}

static void check_all_acc(uint32_t want)
{
    for (uint32_t idx = 0; idx < 16; idx++) CHECK_EQ(npu_ref_read(idx), want);
}

/* ---- tests ------------------------------------------------------------ */

static void test_status_idle(void)
{
    npu_ref_reset();
    CHECK_EQ(npu_ref_status(), NPU_ST_FIFO_EMPTY);   /* untimed: busy=0 full=0 */
}

static void test_hand_4x4_k4(void)
{
    hand_setup();
    hand_run();
    check_hand_acc();
    CHECK_EQ(errs(), 0);
}

static void test_read_idx_masks(void)
{
    hand_setup();
    hand_run();
    CHECK_EQ(npu_ref_read(0x14), npu_ref_read(0x4));
    CHECK_EQ(npu_ref_read(0xFFFFFFF5u), npu_ref_read(0x5));
}

/* Random-looking data and an independent oracle that works straight from the
 * word arrays: catches quad/word/lane layout mistakes the hand case may hide. */
static void test_hand_k8_accumulate(void)
{
    enum { Q = 2 };                      /* 2 quads = K 8 */
    uint32_t wm[4 * Q], im[4 * Q], s = 12345u;
    for (int n = 0; n < 4 * Q; n++) {
        s = s * 1664525u + 1013904223u; wm[n] = s;
        s = s * 1664525u + 1013904223u; im[n] = s;
    }
    uint32_t want[16];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) {
            int32_t sum = 0;
            for (int q = 0; q < Q; q++)
                for (int t = 0; t < 4; t++)
                    sum += lane(wm[4 * q + i], t) * lane(im[4 * q + j], t);
            want[4 * i + j] = (uint32_t)sum;
        }
    const uint32_t WA = NPU_DTCM_BASE, IA = (NPU_DTCM_BASE + 0x100u);

    /* (a) one COMPUTE with K = 8 */
    npu_ref_reset();
    for (int n = 0; n < 4 * Q; n++) { put_word(WA + 4 * n, wm[n]); put_word(IA + 4 * n, im[n]); }
    npu_ref_cmd(NPU_OP_LDW, WA, 8, 0);
    npu_ref_cmd(NPU_OP_LDI, IA, 8, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 8, 1);
    for (uint32_t idx = 0; idx < 16; idx++) CHECK_EQ(npu_ref_read(idx), want[idx]);

    /* (b) two COMPUTEs with K = 4, the second one accumulating (clr = 0) */
    npu_ref_reset();
    for (int n = 0; n < 4 * Q; n++) { put_word(WA + 4 * n, wm[n]); put_word(IA + 4 * n, im[n]); }
    npu_ref_cmd(NPU_OP_LDW, WA, 4, 0);
    npu_ref_cmd(NPU_OP_LDI, IA, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);
    npu_ref_cmd(NPU_OP_LDW, WA + 16, 4, 0);
    npu_ref_cmd(NPU_OP_LDI, IA + 16, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 0);
    for (uint32_t idx = 0; idx < 16; idx++) CHECK_EQ(npu_ref_read(idx), want[idx]);
    CHECK_EQ(errs(), 0);
}

static void test_clr_vs_acc(void)
{
    hand_setup();
    hand_run();
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 0);          /* accumulate: every value doubles */
    for (uint32_t idx = 0; idx < 16; idx++) CHECK_EQ(npu_ref_read(idx), 2 * HAND[idx]);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);          /* clr: back to one copy */
    check_hand_acc();
}

static void test_extremes(void)
{
    extremes_setup();
    npu_ref_cmd(NPU_OP_MAC, 0, 1024, 1);
    check_all_acc(16777216u);                  /* 1024 * (-128)^2 */
    CHECK_EQ(errs(), 0);                       /* K = KMAX is legal */
}

/* The plan's 129 x 2^24 never reaches 2^32. 257 does: 128 -> 2^31 (signed
 * overflow point), 256 -> 0 (wrapped), 257 -> 2^24. */
static void test_wrap(void)
{
    extremes_setup();
    npu_ref_cmd(NPU_OP_MAC, 0, 1024, 1);                      /* total 1 */
    for (int n = 1; n < 128; n++) npu_ref_cmd(NPU_OP_MAC, 0, 1024, 0);
    check_all_acc(0x80000000u);                               /* total 128 */
    for (int n = 128; n < 256; n++) npu_ref_cmd(NPU_OP_MAC, 0, 1024, 0);
    check_all_acc(0u);                                        /* total 256 */
    npu_ref_cmd(NPU_OP_MAC, 0, 1024, 0);
    check_all_acc((uint32_t)(257ull * 16777216ull));          /* total 257 = 2^24 */
    CHECK_EQ(errs(), 0);
}

static void test_k0_noop(void)
{
    for (int o = 0; o < 3; o++)
        for (uint32_t clr = 0; clr < 2; clr++)
            expect_dropped(OPS3[o], 0xFFFFFFFFu, 0, clr, 0);  /* addr must not even be checked */
}

static void test_compute_k0_clr_keeps_acc(void)    /* Review Focus 5 */
{
    hand_setup();
    hand_run();
    npu_ref_cmd(NPU_OP_MAC, 0, 0, 1);
    check_hand_acc();
    CHECK_EQ(errs(), 0);
}

static void test_k_too_big(void)
{
    for (int o = 0; o < 3; o++) expect_dropped(OPS3[o], W0, 1028, 1, NPU_ST_ERR_K);
}

static void test_k_not_multiple_of_4(void)
{
    static const uint32_t ks[] = { 1, 2, 3, 6, 1022 };
    for (int o = 0; o < 3; o++)
        for (unsigned n = 0; n < sizeof ks / sizeof ks[0]; n++)
            expect_dropped(OPS3[o], W0, ks[n], 1, NPU_ST_ERR_K);
}

static void test_addr_out_of_range(void)
{
    for (int o = 0; o < 2; o++) {
        expect_dropped(LOADS[o], 0x0000FFF0u, 4, 0, NPU_ST_ERR_ADDR);   /* just below DTCM */
        expect_dropped(LOADS[o], 0x00000000u, 4, 0, NPU_ST_ERR_ADDR);   /* ITCM, not DTCM */
        expect_dropped(LOADS[o], (DTCM_END - 0x10u), 8, 0, NPU_ST_ERR_ADDR);   /* runs past the end */
        expect_dropped(LOADS[o], 0x00020000u, 4, 0, NPU_ST_ERR_ADDR);   /* starts at the end */
    }
}

static void test_load_addr_wraps_32bit(void)       /* Review Focus 4 */
{
    for (int o = 0; o < 2; o++)
        expect_dropped(LOADS[o], 0xFFFFFFF0u, 8, 0, NPU_ST_ERR_ADDR);
}

static void test_last_quad_ok(void)
{
    for (int o = 0; o < 2; o++) {
        npu_ref_reset();
        npu_ref_cmd(LOADS[o], (DTCM_END - 0x10u), 4, 0);
        CHECK_EQ(errs(), 0);
    }
}

static void test_addr_misaligned(void)
{
    for (int o = 0; o < 2; o++) {
        expect_dropped(LOADS[o], (NPU_DTCM_BASE + 0x4u), 4, 0, NPU_ST_ERR_ALIGN);
        expect_dropped(LOADS[o], (NPU_DTCM_BASE + 0x1u), 4, 0, NPU_ST_ERR_ALIGN);
        /* misaligned AND out of range: align is checked first, only it is set */
        expect_dropped(LOADS[o], (DTCM_END - 0xCu), 8, 0, NPU_ST_ERR_ALIGN);
    }
}

static void test_k_checked_before_align_and_addr(void)   /* Task 10 Step 3: K, then align, then range */
{
    for (int o = 0; o < 2; o++) {
        expect_dropped(LOADS[o], (NPU_DTCM_BASE + 0x4u), 6, 0, NPU_ST_ERR_K);      /* misaligned, K % 4 != 0 */
        expect_dropped(LOADS[o], (NPU_DTCM_BASE + 0x4u), 1028, 0, NPU_ST_ERR_K);   /* misaligned, K > KMAX */
        expect_dropped(LOADS[o], 0xFFFFFFF0u, 6, 0, NPU_ST_ERR_K);      /* out of range, K % 4 != 0 */
        expect_dropped(LOADS[o], 0xFFFFFFF0u, 1028, 0, NPU_ST_ERR_K);   /* out of range, K > KMAX */
    }
}

static void test_mac_ignores_addr(void)
{
    expect_dropped(NPU_OP_MAC, 0x00000003u, 4, 1, 0);
}

static void test_illegal_op(void)
{
    expect_dropped(NPU_OP_ILLEGAL, W0, 4, 0, NPU_ST_ERR_ILLEGAL);
}

static void test_w1c(void)
{
    npu_ref_reset();
    npu_ref_cmd(NPU_OP_MAC, 0, 6, 0);                 /* err_k */
    npu_ref_cmd(NPU_OP_LDW, (DTCM_END - 0x10u), 8, 0);       /* err_addr */
    npu_ref_cmd(NPU_OP_ILLEGAL, W0, 4, 0);            /* err_illegal */
    npu_ref_cmd(NPU_OP_LDI, (NPU_DTCM_BASE + 0x4u), 4, 0);       /* err_align */
    npu_ref_cmd(NPU_OP_STR, W0, W0, 0);               /* err_param: the block is all 0, so S = 0 */
    CHECK_EQ(errs(), NPU_ERR_MASK);                        /* sticky: all five are set */

    npu_ref_csr_write(NPU_CSR_STATUS, 0);             /* writing 0 clears nothing */
    CHECK_EQ(errs(), NPU_ERR_MASK);
    npu_ref_csr_write(NPU_CSR_STATUS, 0x7);           /* RO bits: no effect */
    CHECK_EQ(npu_ref_status(), NPU_ERR_MASK | NPU_ST_FIFO_EMPTY);
    npu_ref_csr_write(NPU_CSR_STATUS, NPU_ST_ERR_K);  /* clears only err_k */
    CHECK_EQ(errs(), NPU_ERR_MASK & ~NPU_ST_ERR_K);
    npu_ref_csr_write(NPU_CSR_STATUS, 0x1F00);        /* clears the rest */
    CHECK_EQ(errs(), 0);
    CHECK_EQ(npu_ref_status(), NPU_ST_FIFO_EMPTY);
}

/* ILLEGAL is decided from `op` alone: whatever K, address or clr come with it,
 * the only effect is err_illegal and nothing else changes. Ops above STORE_RESULT (4)
 * do not exist: the model must treat them as ILLEGAL, not misread them. */
static void test_illegal_wins_over_other_checks(void)
{
    static const uint32_t ks[]    = { 0, 4, 6, 1028 };
    static const uint32_t addrs[] = { W0, (NPU_DTCM_BASE + 0x4u), 0xFFFFFFF0u };
    for (unsigned a = 0; a < sizeof addrs / sizeof addrs[0]; a++)
        for (unsigned n = 0; n < sizeof ks / sizeof ks[0]; n++) {
            expect_dropped(NPU_OP_ILLEGAL, addrs[a], ks[n], 0, NPU_ST_ERR_ILLEGAL);
            expect_dropped(NPU_OP_ILLEGAL, addrs[a], ks[n], 1, NPU_ST_ERR_ILLEGAL);
        }
    for (uint32_t op = 5; op < 8; op++)              /* the other values of the 3-bit cmd_op */
        expect_dropped(op, W0, NPU_DTCM_BASE + 0x100u, 0, NPU_ST_ERR_ILLEGAL);
    expect_dropped(0xFFFFFFFFu, W0, 0, 1, NPU_ST_ERR_ILLEGAL);
}

/* reset must clear every piece of state. Each check below fails if exactly one
 * piece is left out: errors, accumulators, DTCM, WBUF, IBUF.
 * Note: the RTL buffers are NOT reset (spec 7.2); the model clears them only to
 * stay deterministic, so no random sequence may rely on this. */
static void test_reset_clears_everything(void)
{
    hand_setup();
    hand_run();
    npu_ref_cmd(NPU_OP_LDW, (NPU_DTCM_BASE + 0x4u), 4, 0);          /* leave an error bit set */
    CHECK_EQ(errs(), NPU_ST_ERR_ALIGN);

    npu_ref_reset();
    CHECK_EQ(npu_ref_status(), NPU_ST_FIFO_EMPTY);       /* errors gone */
    check_all_acc(0u);                                   /* accumulators gone */

    /* DTCM gone: loading the old addresses must now give zeros. */
    npu_ref_cmd(NPU_OP_LDW, W0, 4, 0);
    npu_ref_cmd(NPU_OP_LDI, I0, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);
    check_all_acc(0u);

    /* WBUF gone: only IBUF is loaded (with non-zero data), so any product
     * that is not zero came from a stale weight. */
    hand_setup();
    hand_run();
    npu_ref_reset();
    fill(I0, 4, 0x01010101u);
    npu_ref_cmd(NPU_OP_LDI, I0, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);
    check_all_acc(0u);

    /* IBUF gone: the mirror image. */
    hand_setup();
    hand_run();
    npu_ref_reset();
    fill(W0, 4, 0x01010101u);
    npu_ref_cmd(NPU_OP_LDW, W0, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);
    check_all_acc(0u);
    CHECK_EQ(errs(), 0);
}

/* The buffers keep their old quads (spec 7.2): a short LOAD does not clear the
 * quads behind it, and COMPUTE reads entries 0..K/4-1 whatever the last K was. */
static void test_stale_quads_survive_short_load(void)
{
    const uint32_t WA = NPU_DTCM_BASE, IA = (NPU_DTCM_BASE + 0x100u);   /* separate regions */
    npu_ref_reset();
    put_word(WA +  0, pack4(1, 1, 1, 1));                /* W quad 0, row 0 */
    put_word(WA + 16, pack4(2, 2, 2, 2));                /* W quad 1, row 0 */
    put_word(IA +  0, pack4(1, 1, 1, 1));                /* I quad 0, image 0 */
    put_word(IA + 16, pack4(1, 1, 1, 1));                /* I quad 1, image 0 */
    npu_ref_cmd(NPU_OP_LDW, WA, 8, 0);                   /* WBUF quads 0 and 1 */
    npu_ref_cmd(NPU_OP_LDI, IA, 8, 0);
    put_word(WA, pack4(3, 3, 3, 3));                     /* new data for quad 0 only */
    npu_ref_cmd(NPU_OP_LDW, WA, 4, 0);                   /* K=4: WBUF quad 1 must stay */
    npu_ref_cmd(NPU_OP_MAC, 0, 8, 1);
    CHECK_EQ(npu_ref_read(0), 3 * 4 + 2 * 4);            /* new quad 0 + stale quad 1 */
    CHECK_EQ(errs(), 0);
}

static void test_csr_read(void)
{
    npu_ref_reset();
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_STATUS), NPU_ST_FIFO_EMPTY);
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_BUSY_CYC), 0);

    npu_ref_cmd(NPU_OP_MAC, 0, 6, 0);                    /* err_k */
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_STATUS), npu_ref_status());
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_STATUS), NPU_ST_FIFO_EMPTY | NPU_ST_ERR_K);

    npu_ref_csr_write(NPU_CSR_BUSY_CYC, 0x12345678u);    /* plain stored value */
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_BUSY_CYC), 0x12345678u);
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_STATUS), NPU_ST_FIFO_EMPTY | NPU_ST_ERR_K);

    npu_ref_csr_write(NPU_CSR_STATUS, NPU_ST_ERR_K);     /* W1C must not touch busy_cyc */
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_BUSY_CYC), 0x12345678u);
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_STATUS), NPU_ST_FIFO_EMPTY);

    /* any other address: reads 0, writes are ignored */
    npu_ref_csr_write(0x7C2u, 0xFFFFFFFFu);
    npu_ref_csr_write(0x300u, 0xFFFFFFFFu);
    CHECK_EQ(npu_ref_csr_read(0x7C2u), 0);
    CHECK_EQ(npu_ref_csr_read(0x300u), 0);
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_BUSY_CYC), 0x12345678u);

    npu_ref_reset();
    CHECK_EQ(npu_ref_csr_read(NPU_CSR_BUSY_CYC), 0);     /* reset clears busy_cyc */
}

/* npu_ref_mem_read (Phase 2 Task 16): reads back exactly what npu_ref_mem_write stored, word by
 * word, including the first and the last word; reset clears the image. mac_env uses it to prove
 * that the responder memory and the model's DTCM never diverge (Review Focus 2). */
static void test_mem_read(void)
{
    npu_ref_reset();
    CHECK_EQ(npu_ref_mem_read(0), 0);
    CHECK_EQ(npu_ref_mem_read(NPU_DTCM_WORDS - 1u), 0);
    for (uint32_t w = 0; w < NPU_DTCM_WORDS; w += 97u) npu_ref_mem_write(w, 0xA5000000u ^ (w * 2654435761u));
    npu_ref_mem_write(NPU_DTCM_WORDS - 1u, 0xCAFEF00Du);
    for (uint32_t w = 0; w < NPU_DTCM_WORDS; w += 97u) CHECK_EQ(npu_ref_mem_read(w), 0xA5000000u ^ (w * 2654435761u));
    CHECK_EQ(npu_ref_mem_read(1), 0);                      /* untouched words stay 0 */
    CHECK_EQ(npu_ref_mem_read(NPU_DTCM_WORDS - 1u), 0xCAFEF00Du);
    npu_ref_reset();
    CHECK_EQ(npu_ref_mem_read(97), 0);
    CHECK_EQ(npu_ref_mem_read(NPU_DTCM_WORDS - 1u), 0);
}

/* ---- STORE_RESULT (spec 2026-12-23, 8.3) ------------------------------ */

/* The spec formula written with 64-bit integers and a floor division, on purpose not the way
 * npu_ref.c computes it (uint32_t wrap and an arithmetic shift). */
static uint8_t oracle(uint32_t acc, uint32_t bias, uint32_t m, uint32_t s)
{
    const uint64_t MOD = 1ull << 32;
    uint64_t a = ((uint64_t)acc + bias) % MOD;
    uint64_t p = ((a * m) % MOD + (1ull << (s - 1))) % MOD;
    int64_t  v = (p >= MOD / 2) ? (int64_t)p - (int64_t)MOD : (int64_t)p;
    int64_t  d = (int64_t)1 << s;
    int64_t  q = (v >= 0) ? v / d : -((-v + d - 1) / d);        /* floor */
    return (uint8_t)(q < 0 ? 0 : q > 127 ? 127 : q);
}

#define DST0 (NPU_DTCM_BASE + 0x200u)
#define PAR0 (NPU_DTCM_BASE + 0x100u)

static void put_param(uint32_t addr, const uint32_t bias[4], uint32_t m, uint32_t s)
{
    for (uint32_t i = 0; i < 4; i++) put_word(addr + 4 * i, bias[i]);
    put_word(addr + 16, m);
    put_word(addr + 20, s);
    put_word(addr + 24, 0);
    put_word(addr + 28, 0);
}

static uint8_t get_byte(uint32_t byte_addr)
{
    return (uint8_t)(npu_ref_mem_read(widx(byte_addr & ~3u)) >> (8 * (byte_addr & 3u)));
}

/* Byte 4j + i of the destination quad holds neuron i of image j: the hand case has 16 different
 * accumulators and 4 different biases, so swapping i and j changes the result. */
static void test_str_layout(void)
{
    static const uint32_t bias[4] = { 10, 20, 30, 40 };
    static const uint8_t want[16] = {                 /* (acc + bias + 1) >> 1, clamped, by hand */
        10,  5,  79,   0,                             /* image 0: acc   10,  -10,    127,  -128 */
         6, 10,  79,  20,                             /* image 1: acc    1,   -1,    127,     0 */
         0, 127,  0, 127,                             /* image 2: acc -1280, 1280, -16256, 16384 */
         3, 12, 127, 127,                             /* image 3: acc   -4,    4,    254,   256 */
    };
    hand_setup();
    hand_run();
    put_param(PAR0, bias, 1, 1);
    fill(DST0 - 16, 12, 0xA5A5A5A5u);                 /* guard quads on both sides */
    npu_ref_cmd(NPU_OP_STR, DST0, PAR0, 0);
    CHECK_EQ(errs(), 0);
    for (uint32_t j = 0; j < 4; j++)
        for (uint32_t i = 0; i < 4; i++) {
            CHECK_EQ(get_byte(DST0 + 4 * j + i), want[4 * j + i]);
            CHECK_EQ(want[4 * j + i], oracle((uint32_t)HAND[4 * i + j], bias[i], 1, 1));
        }
    for (uint32_t n = 0; n < 4; n++) {
        CHECK_EQ(npu_ref_mem_read(widx(DST0 - 16) + n), 0xA5A5A5A5u);
        CHECK_EQ(npu_ref_mem_read(widx(DST0 + 16) + n), 0xA5A5A5A5u);
    }
}

/* Runs one STORE_RESULT with all accumulators 0, so a = bias[i]: any 32-bit value can be tried. */
static void str_on_values(const uint32_t a[4], uint32_t m, uint32_t s)
{
    npu_ref_reset();
    put_param(PAR0, a, m, s);
    npu_ref_cmd(NPU_OP_STR, DST0, PAR0, 0);
    CHECK_EQ(errs(), 0);
}

static void test_str_mnist_values(void)
{
    const uint32_t a[4] = { 100000u, (uint32_t)-50000, 200000u, 0u };
    static const uint8_t want[4] = { 73, 0, 127, 0 };
    str_on_values(a, 768, 20);
    for (uint32_t j = 0; j < 4; j++)
        for (uint32_t i = 0; i < 4; i++) CHECK_EQ(get_byte(DST0 + 4 * j + i), want[i]);
}

/* Every step wraps mod 2^32: acc + bias, the product, and the rounding add. */
static void test_str_wrap(void)
{
    static const uint32_t bias[4] = { 0xFFFFFFF6u, 0x7FFFFFFFu, 0x80000000u, 0xFFFFFFFFu };
    hand_setup();                                     /* acc + bias crosses 2^32 and 2^31 */
    hand_run();
    put_param(PAR0, bias, 3, 2);
    npu_ref_cmd(NPU_OP_STR, DST0, PAR0, 0);
    for (uint32_t j = 0; j < 4; j++)
        for (uint32_t i = 0; i < 4; i++)
            CHECK_EQ(get_byte(DST0 + 4 * j + i), oracle((uint32_t)HAND[4 * i + j], bias[i], 3, 2));

    /* by hand: 0x40000000 * 4 = 2^32 -> 0;  0x20000000 * 4 = 2^31 -> negative -> 0;
     *          0x40000001 * 4 = 4 (mod 2^32) -> (4 + 2) >> 2 = 1;  5 * 4 = 20 -> 5 */
    const uint32_t a[4] = { 0x40000000u, 0x20000000u, 0x40000001u, 5u };
    static const uint8_t want[4] = { 0, 0, 1, 5 };
    str_on_values(a, 4, 2);
    for (uint32_t i = 0; i < 4; i++) CHECK_EQ(get_byte(DST0 + i), want[i]);
    /* rounding add wraps: 0x7FFFFFFF + 2^30 is negative -> 0, not 1 */
    const uint32_t r[4] = { 0x7FFFFFFFu, 0x3FFFFFFFu, 0x40000000u, 0xFFFFFFFFu };
    static const uint8_t wr[4] = { 0, 0, 0, 0 };
    str_on_values(r, 1, 31);
    for (uint32_t i = 0; i < 4; i++) CHECK_EQ(get_byte(DST0 + i), wr[i]);
}

static void test_str_random(void)
{
    uint32_t x = 2463534242u;
    for (int n = 0; n < 20000; n++) {
        uint32_t a[4], m, s;
        for (int i = 0; i < 4; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; a[i] = x >> (x % 24u); if (x & 0x100u) a[i] = 0u - a[i]; }
        x ^= x << 13; x ^= x >> 17; x ^= x << 5; m = x >> (x % 28u);
        s = 1u + (uint32_t)n % 31u;
        npu_ref_mem_write(widx(DST0), 0xEEEEEEEEu);
        put_param(PAR0, a, m, s);
        npu_ref_cmd(NPU_OP_STR, DST0, PAR0, 0);
        for (uint32_t i = 0; i < 4; i++) CHECK_EQ(get_byte(DST0 + i), oracle(npu_ref_read(4 * i), a[i], m, s));
    }
    CHECK_EQ(errs(), 0);
}

/* A STORE_RESULT that must be dropped: exactly one error bit and not one DTCM word changed. */
static void str_dropped(uint32_t dst, uint32_t par, uint32_t s, uint32_t want_err)
{
    static const uint32_t bias[4] = { 10, 20, 30, 40 };
    uint32_t before = 0, after = 0;
    hand_setup();
    hand_run();
    for (uint32_t w = 0; w < NPU_DTCM_WORDS; w++) npu_ref_mem_write(w, 0x5A000000u + w);
    if (par >= NPU_DTCM_BASE && par <= DTCM_END - 32u && (par & 3u) == 0) put_param(par, bias, 1, s);
    for (uint32_t w = 0; w < NPU_DTCM_WORDS; w++) before = before * 31u + npu_ref_mem_read(w);
    npu_ref_cmd(NPU_OP_STR, dst, par, 1);
    for (uint32_t w = 0; w < NPU_DTCM_WORDS; w++) after = after * 31u + npu_ref_mem_read(w);
    CHECK_EQ(errs(), want_err);
    CHECK_EQ(after, before);
    check_hand_acc();
}

static void test_str_errors(void)
{
    str_dropped(DST0 + 4,  PAR0, 1, NPU_ST_ERR_ALIGN);
    str_dropped(DST0 + 1,  PAR0, 1, NPU_ST_ERR_ALIGN);
    str_dropped(DST0, PAR0 + 4,  1, NPU_ST_ERR_ALIGN);
    str_dropped(DST0, PAR0 + 8,  1, NPU_ST_ERR_ALIGN);
    str_dropped(DTCM_END, PAR0, 1, NPU_ST_ERR_ADDR);
    str_dropped(NPU_DTCM_BASE - 16u, PAR0, 1, NPU_ST_ERR_ADDR);
    str_dropped(0xFFFFFFF0u, PAR0, 1, NPU_ST_ERR_ADDR);            /* dst + 16 wraps to 0 */
    str_dropped(DST0, DTCM_END - 16u, 1, NPU_ST_ERR_ADDR);         /* only half of the block is inside */
    str_dropped(DST0, DTCM_END, 1, NPU_ST_ERR_ADDR);
    str_dropped(DST0, NPU_DTCM_BASE - 16u, 1, NPU_ST_ERR_ADDR);
    str_dropped(DST0, 0xFFFFFFE0u, 1, NPU_ST_ERR_ADDR);            /* par + 32 wraps to 0 */
    str_dropped(DST0, 0u, 1, NPU_ST_ERR_ADDR);                     /* "K = 0" is an address here */
    str_dropped(DST0, PAR0, 0, NPU_ST_ERR_PARAM);
    str_dropped(DST0, PAR0, 32, NPU_ST_ERR_PARAM);
    str_dropped(DST0, PAR0, 33, NPU_ST_ERR_PARAM);                 /* S[4:0] = 1: the whole word counts */
    str_dropped(DST0, PAR0, 0x80000001u, NPU_ST_ERR_PARAM);
    str_dropped(DST0, PAR0, 0xFFFFFFFFu, NPU_ST_ERR_PARAM);
    /* order: align, then range, then S */
    str_dropped(DTCM_END + 4u, PAR0, 0, NPU_ST_ERR_ALIGN);
    str_dropped(DTCM_END, PAR0 + 4u, 0, NPU_ST_ERR_ALIGN);
    str_dropped(DTCM_END, PAR0, 0, NPU_ST_ERR_ADDR);
}

/* Legal edges: last quad as destination, last 32 bytes as block, S = 1 and 31. */
static void test_str_legal_edges(void)
{
    static const uint32_t a[4] = { 2, 4, 6, 8 };
    npu_ref_reset();
    put_param(DTCM_END - 32u, a, 1, 1);
    npu_ref_cmd(NPU_OP_STR, NPU_DTCM_BASE, DTCM_END - 32u, 0);
    CHECK_EQ(errs(), 0);
    CHECK_EQ(npu_ref_mem_read(0), 0x04030201u);
    npu_ref_cmd(NPU_OP_STR, DTCM_END - 16u, DTCM_END - 32u, 0);   /* overwrites M, S after reading them */
    CHECK_EQ(errs(), 0);
    CHECK_EQ(npu_ref_mem_read(NPU_DTCM_WORDS - 1u), 0x04030201u);
}

static void test_str_keeps_acc(void)
{
    static const uint32_t bias[4] = { 1, 2, 3, 4 };
    hand_setup();
    hand_run();
    put_param(PAR0, bias, 5, 3);
    npu_ref_cmd(NPU_OP_STR, DST0, PAR0, 1);           /* clr = 1 must be ignored */
    expect_hand_state_kept();
}

/* The next layer reads the quad straight back through LOAD_INPUT (spec 6.2 layout). */
static void test_str_then_ldi(void)
{
    static const uint32_t bias[4] = { 10, 20, 30, 40 };
    hand_setup();
    hand_run();
    put_param(PAR0, bias, 1, 1);
    put_word(W0 + 0, pack4(1, 0, 0, 0));              /* row i picks lane i */
    put_word(W0 + 4, pack4(0, 1, 0, 0));
    put_word(W0 + 8, pack4(0, 0, 1, 0));
    put_word(W0 + 12, pack4(0, 0, 0, 1));
    npu_ref_cmd(NPU_OP_STR, DST0, PAR0, 0);
    npu_ref_cmd(NPU_OP_LDW, W0, 4, 0);
    npu_ref_cmd(NPU_OP_LDI, DST0, 4, 0);
    npu_ref_cmd(NPU_OP_MAC, 0, 4, 1);
    for (uint32_t i = 0; i < 4; i++)
        for (uint32_t j = 0; j < 4; j++)
            CHECK_EQ(npu_ref_read(4 * i + j), oracle((uint32_t)HAND[4 * i + j], bias[i], 1, 1));
}

int main(void)
{
    printf("npu_ref unit tests\n");
    RUN(test_status_idle);
    RUN(test_hand_4x4_k4);
    RUN(test_read_idx_masks);
    RUN(test_hand_k8_accumulate);
    RUN(test_clr_vs_acc);
    RUN(test_extremes);
    RUN(test_wrap);
    RUN(test_k0_noop);
    RUN(test_compute_k0_clr_keeps_acc);
    RUN(test_k_too_big);
    RUN(test_k_not_multiple_of_4);
    RUN(test_addr_out_of_range);
    RUN(test_load_addr_wraps_32bit);
    RUN(test_last_quad_ok);
    RUN(test_addr_misaligned);
    RUN(test_k_checked_before_align_and_addr);
    RUN(test_mac_ignores_addr);
    RUN(test_illegal_op);
    RUN(test_illegal_wins_over_other_checks);
    RUN(test_reset_clears_everything);
    RUN(test_stale_quads_survive_short_load);
    RUN(test_csr_read);
    RUN(test_w1c);
    RUN(test_mem_read);
    RUN(test_str_layout);
    RUN(test_str_mnist_values);
    RUN(test_str_wrap);
    RUN(test_str_random);
    RUN(test_str_errors);
    RUN(test_str_legal_edges);
    RUN(test_str_keeps_acc);
    RUN(test_str_then_ldi);
    printf("npu_ref: all tests passed\n");
    return 0;
}
