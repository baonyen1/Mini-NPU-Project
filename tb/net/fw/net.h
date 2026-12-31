/* net.h - what the network firmware reads and writes in the DTCM (docs/net_config.md).
 * Written by model/py/pack_weights.py; change both together. */
#ifndef NET_H
#define NET_H
#include <stdint.h>

#define NET_BASE   0x00040000u          /* DTCM_BASE, spec D34 */
#define NET_MAGIC  0x4E505531u
#define FLAG_LAST  1u                   /* the layer keeps int32 results */

typedef struct {
    uint32_t P, K, n_out;               /* positions, inputs per position, outputs per position */
    uint32_t w, par, in, out;           /* byte addresses */
    uint32_t flags;
} layer_t;

typedef struct {
    int32_t bias[4], M, S, reserved[2]; /* one per tile, spec 2026-12-23, 8.3 */
} param_t;

typedef struct {
    volatile uint32_t mailbox;          /* testbench -> firmware: 1 next batch is loaded, 2 stop */
    uint32_t cycles, busy, instret;     /* firmware -> testbench: this batch */
} ctl_t;

typedef struct {
    uint32_t magic, n_layers, logit_addr, ctl_addr;
    layer_t  layer[];
} net_t;
#endif
