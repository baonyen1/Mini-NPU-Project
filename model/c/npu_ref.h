/* npu_ref.h - untimed golden model of the Mini-NPU MAC engine (spec 6, 10.2).
 * Interface from Phase 1 plan, Task 10. Implementation: npu_ref.c (Bao). */
#ifndef NPU_REF_H
#define NPU_REF_H

#include <stdint.h>

/* Parameters, mirror rtl/top/npu_pkg.sv (spec 4.2). */
#define NPU_KMAX        1024u
#define NPU_DTCM_BASE   0x00040000u
#define NPU_DTCM_BYTES  131072u
#define NPU_DTCM_WORDS  (NPU_DTCM_BYTES / 4u)   /* 32768 */

/* Engine ops, mirror npu_pkg::npu_op_e (spec 7.1; STORE_RESULT: spec 2026-12-23, 8.3). */
enum { NPU_OP_LDW = 0, NPU_OP_LDI = 1, NPU_OP_MAC = 2, NPU_OP_ILLEGAL = 3, NPU_OP_STR = 4 };

/* Parameter block of STORE_RESULT, one per tile: bias[0..3], M, S, two reserved words. */
#define NPU_PARAM_BYTES 32u

/* npu_status layout (spec 6.4). */
#define NPU_ST_BUSY        (1u << 0)
#define NPU_ST_FIFO_EMPTY  (1u << 1)
#define NPU_ST_FIFO_FULL   (1u << 2)
#define NPU_ST_ERR_K       (1u << 8)
#define NPU_ST_ERR_ADDR    (1u << 9)
#define NPU_ST_ERR_ILLEGAL (1u << 10)
#define NPU_ST_ERR_ALIGN   (1u << 11)
#define NPU_ST_ERR_PARAM   (1u << 12)
#define NPU_ERR_MASK       (NPU_ST_ERR_K | NPU_ST_ERR_ADDR | NPU_ST_ERR_ILLEGAL | NPU_ST_ERR_ALIGN | \
                            NPU_ST_ERR_PARAM)

#define NPU_CSR_STATUS     0x7C0u
#define NPU_CSR_BUSY_CYC   0x7C1u

void     npu_ref_reset(void);
void     npu_ref_mem_write(uint32_t word_idx, uint32_t data);  /* word_idx 0..32767 */
uint32_t npu_ref_mem_read(uint32_t word_idx);                  /* word_idx 0..32767; Phase 2 Task 16 */
/* NPU_OP_STR: addr = destination quad, k = address of the parameter block, clr ignored. */
void     npu_ref_cmd(uint32_t op, uint32_t addr, uint32_t k, uint32_t clr);
uint32_t npu_ref_read(uint32_t idx);                           /* uses idx & 0xF */
uint32_t npu_ref_status(void);
void     npu_ref_csr_write(uint32_t addr, uint32_t data);      /* 0x7C0 W1C, 0x7C1 set */
uint32_t npu_ref_csr_read(uint32_t addr);                      /* 0x7C0 status, 0x7C1 busy_cyc, else 0 */

#endif
