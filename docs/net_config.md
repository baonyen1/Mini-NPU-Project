# Network image in the DTCM

How a network is laid out in the DTCM, so that one firmware runs every network (spec 2026-12-23, D27 and W3). Writer: `model/py/pack_weights.py`. Readers: `sw/net/net.h` (firmware), `tb/net/fw/net.h` (verification firmware) and `tb/net/npu_net_tb.sv` (testbench). Change all of them together.

**Status:** proposed by plan 2027-01-01, Task 7, written by Claude at Bảo's request and used by both firmwares. Tấn, who owns `sw/`, has not reviewed it yet.

All fields are 32-bit little-endian words. All addresses are byte addresses in the core's memory map. Every block starts at a multiple of 16. The network starts at `DTCM_BASE` (`0x0004_0000`) and must end below `0x0005_0000`; the stack grows down from `0x0006_0000`.

## Header, 16 bytes at `0x0004_0000`

| Offset | Field | Meaning |
|---|---|---|
| 0 | `magic` | `0x4E505531` |
| 4 | `n_layers` | 1 to 7 |
| 8 | `logit_addr` | int32 results of the last layer |
| 12 | `ctl_addr` | control block |

## Layer `n`, 32 bytes at `0x0004_0010 + 32 n`

| Offset | Field | Meaning |
|---|---|---|
| 0 | `P` | positions that share the weights; 1 for a fully connected layer |
| 4 | `K` | inputs per position, a multiple of 4, at most 1024 |
| 8 | `n_out` | outputs per position, a multiple of 4 (padded with zero rows) |
| 12 | `w` | weights: tile t starts at `w + 4 K t` |
| 16 | `par` | parameter blocks: tile t at `par + 32 t` |
| 20 | `in` | inputs: position p starts at `in + 4 K p` |
| 24 | `out` | results: quad `p · n_out/4 + t`, 16 bytes each (64 bytes in the last layer) |
| 28 | `flags` | bit 0: last layer, keeps int32 results |

Weights, inputs and int8 results use the quad format of spec §6.2, so the output of a layer is the input of the next without any copying. A parameter block is `bias[0..3]`, `M`, `S` and two zero words, the format `STORE_RESULT` reads (spec 2026-12-23, 8.3). In the last layer `M = S = 0` and only the bias is used. A result block of the last layer holds output i of image j in word `4j + i`.

## Control block, 16 bytes

| Offset | Field | Writer | Meaning |
|---|---|---|---|
| 0 | `mailbox` | testbench 1 or 2, firmware 0 | 1: the next batch is loaded; 2: stop |
| 4 | `cycles` | firmware | `mcycle` difference over the last batch |
| 8 | `busy` | firmware | `npu_busy_cyc` difference |
| 12 | `instret` | firmware | `minstret` difference |

Sequence of a batch: the firmware runs the layers, writes the three counters, stores `0x10` (BATCH_DONE) to SIM_CTRL and polls `mailbox`. The testbench checks the logits, writes the next inputs and then the mailbox. After the last batch the firmware stores 1 (PASS) to SIM_CTRL. `sw/net` stores 2 (FAIL) at once, before BATCH_DONE, if the table is invalid (wrong `magic`, `n_layers`, `P`, `K` or `n_out`) or if `npu_status` has an error bit after a batch; `tb/net/fw` checks `npu_status` only at the end.

## Files written by `pack_weights.py`

`dtcm.hex` (128 KB image with batch 0), `x_batches.hex` (inputs of every batch), `golden.hex` (int32 logits: batch, image, real output), `labels.hex`, `meta.hex` (number of batches, real outputs, input words per batch, index of a weight word that changes a logit when its signs flip) and `net.json` (addresses, MAC count, SHA-256 of the export).

| Network | Bytes used of 65,536 | MAC per image | Results per image |
|---|---|---|---|
| MNIST | 57,456 | 52,544 | 108 |
| person_crop | 59,824 | 251,936 | 2,708 |
