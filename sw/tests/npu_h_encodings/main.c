/* Compiled, never simulated: sw/tools/check_insn.py reads the machine code of these functions.
 * Arguments arrive in a0 and a1 (RISC-V calling convention), so the expected words are fixed. */
#include "npu.h"

void f_load_w(uint32_t addr, uint32_t k)  { npu_load_w(addr, k); }
void f_load_i(uint32_t addr, uint32_t k)  { npu_load_i(addr, k); }
void f_compute_add(uint32_t k)            { npu_compute(k, 0); }
void f_compute_clr(uint32_t k)            { npu_compute(k, 1); }
int32_t f_read(uint32_t idx)              { return npu_read(idx); }

/* The same index is read after each COMPUTE. To the compiler these look like the same value. */
int32_t two_reads(uint32_t k)
{
    int32_t a, b;
    npu_compute(k, 1);
    a = npu_read(0);
    npu_compute(k, 0);
    b = npu_read(0);
    return a + b;
}

/* The buffer may be overwritten only after the engine has finished (spec 6.3 rule 5). */
int32_t read_then_store(uint32_t *buf, uint32_t k)
{
    int32_t r;
    npu_load_w((uint32_t)buf, k);
    r = npu_read(0);
    buf[0] = 0;
    return r;
}

int main(void) { return 0; }
