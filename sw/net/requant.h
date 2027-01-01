/* requant.h - brings an int32 sum back to the 0..127 range of the next layer (spec 9.3).
 *
 *     y = clamp((acc * M + 2^(S-1)) >> S, 0, 127)
 *
 * M / 2^S is the scale factor of the layer; adding half of 2^S rounds to nearest. Clamping negative values
 * to 0 is also the ReLU. golden_int8.requant and the PPU compute the same. No RISC-V code here, so that the
 * PC can test it (sw/tests/host). */
#ifndef REQUANT_H
#define REQUANT_H
#include <stdint.h>

static inline int32_t requant(int32_t acc, int32_t M, int32_t S)
{
    /* unsigned: wraps at 2^32 like the hardware; overflow of signed numbers is undefined in C */
    uint32_t scaled = (uint32_t)acc * (uint32_t)M + (1u << (S - 1));
    int32_t  y = (int32_t)scaled >> S;          /* gcc shifts signed numbers arithmetically */

    if (y < 0)   return 0;
    if (y > 127) return 127;
    return y;
}
#endif
