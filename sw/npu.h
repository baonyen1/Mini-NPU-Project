/* npu.h - driver of the MAC engine: one function per custom instruction (spec 6).
 *
 * The engine holds one tile: 4 outputs (i) x 4 images (j). A tile is computed like this:
 *     npu_load_w(w, K);  npu_load_i(x, K);  npu_compute(K, 1);      put in the command queue, no waiting
 *     v = npu_read(4 * i + j);                                      waits until the engine has finished
 *
 * npu_read is the only function that waits. Do not overwrite a buffer before a npu_read that comes after
 * the LOAD that reads it (spec 6.3 rule 5); nothing in hardware prevents it.
 *
 * About the assembly: "volatile" keeps every instruction, in order, even if its result looks unused or
 * already known. "memory" keeps the loads and stores of C on their side of it. No fence instruction is
 * needed: the core sends a command only after all older stores have reached the DTCM (spec 6.3 rule 2). */
#ifndef NPU_H
#define NPU_H
#include <stdint.h>

/* npu_status (CSR 0x7C0): a command with a mistake is dropped and sets a bit that stays until cleared */
#define NPU_ERR_K        (1u << 8)      /* K above 1024 or not a multiple of 4 */
#define NPU_ERR_ADDR     (1u << 9)      /* outside the DTCM */
#define NPU_ERR_ILLEGAL  (1u << 10)     /* unknown command */
#define NPU_ERR_ALIGN    (1u << 11)     /* address not a multiple of 16 */
#define NPU_ERR_PARAM    (1u << 12)     /* STORE_RESULT: shift outside 1..31 */
#define NPU_ERR_MASK     (NPU_ERR_K | NPU_ERR_ADDR | NPU_ERR_ILLEGAL | NPU_ERR_ALIGN | NPU_ERR_PARAM)

/* LOAD_WEIGHT: 4 x K bytes of weights from the DTCM into the engine */
static inline void npu_load_w(uint32_t addr, uint32_t k)
{
    __asm__ volatile(".insn r 0x0B, 0, 0, x0, %0, %1" : : "r"(addr), "r"(k) : "memory");
}

/* LOAD_INPUT: K inputs of 4 images */
static inline void npu_load_i(uint32_t addr, uint32_t k)
{
    __asm__ volatile(".insn r 0x0B, 1, 0, x0, %0, %1" : : "r"(addr), "r"(k) : "memory");
}

/* COMPUTE: 16 sums of K products. clr = 1 starts from 0, clr = 0 adds to the previous sums */
static inline void npu_compute(uint32_t k, int clr)
{
    if (clr) __asm__ volatile(".insn r 0x0B, 2, 1, x0, %0, x0" : : "r"(k) : "memory");
    else     __asm__ volatile(".insn r 0x0B, 2, 0, x0, %0, x0" : : "r"(k) : "memory");
}

/* READ_RESULT: waits for the engine, then returns sum number idx = 4 * i + j */
static inline int32_t npu_read(uint32_t idx)
{
    int32_t r;
    __asm__ volatile(".insn r 0x0B, 3, 0, %0, %1, x0" : "=r"(r) : "r"(idx) : "memory");
    return r;
}

/* The error bits, after everything sent so far has finished; 0 = no command was dropped */
static inline uint32_t npu_errors(void)
{
    uint32_t s;
    (void)npu_read(0);
    __asm__ volatile("csrr %0, 0x7C0" : "=r"(s) : : "memory");
    return s & NPU_ERR_MASK;
}

/* Writing 1 to an error bit clears it */
static inline void npu_clear_errors(void)
{
    __asm__ volatile("csrw 0x7C0, %0" : : "r"(NPU_ERR_MASK) : "memory");
}
#endif
