/* net.h - the network as it lies in the DTCM (docs/net_config.md). model/py/pack_weights.py writes it, the
 * firmware reads it. tb/net/fw/net.h and tb/net/npu_net_tb.sv describe the same bytes: change all together. */
#ifndef NET_H
#define NET_H
#include <stdint.h>

#define DTCM_BASE   0x00040000u         /* spec D34; the table is at the start of the DTCM */
#define NET_MAGIC   0x4E505531u         /* first word of a valid table */
#define NET_LAYERS  7u                  /* most layers that fit in the table */
#define NET_KMAX    1024u               /* most inputs of one tile, the size of the engine's buffers */
#define LAYER_LAST  1u                  /* flags, bit 0: keep the int32 results, no requantization */

/* One layer: the same weights are applied at P positions, each with K inputs and n_out outputs.
 * A fully connected layer has P = 1. K and n_out are multiples of 4. */
typedef struct {
    uint32_t P, K, n_out;
    uint32_t w;                         /* weights:    tile t at w + 4 K t */
    uint32_t par;                       /* parameters: tile t at par + 32 t (param_t) */
    uint32_t in;                        /* inputs:     position p at in + 4 K p */
    uint32_t out;                       /* results:    see save_hidden and save_last in main.c */
    uint32_t flags;
} layer_t;

/* One tile of a layer */
typedef struct {
    int32_t bias[4];
    int32_t M, S;                       /* requant.h */
    int32_t reserved[2];
} param_t;

/* Hand-over between firmware and testbench after each batch of 4 images */
typedef struct {
    volatile uint32_t mailbox;          /* testbench: 1 = next batch is loaded, 2 = stop; firmware: back to 0 */
    volatile uint32_t cycles, busy, instret;    /* firmware: cost of the last batch */
} ctl_t;

typedef struct {
    uint32_t magic, n_layers;
    uint32_t logit_addr;                /* used by the testbench only */
    uint32_t ctl_addr;
    layer_t  layer[];
} net_t;
#endif
