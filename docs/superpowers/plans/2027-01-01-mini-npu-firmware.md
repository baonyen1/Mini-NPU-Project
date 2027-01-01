# Mini-NPU firmware Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** product firmware in `sw/` that runs MNIST and person_crop on `npu_top` with logits equal to the golden model, built in four layers that each have their own test.

**Architecture:** boot (`crt0.S`, `link.ld`), driver (`npu.h`, `sim.h`, `csr.h`), network runtime (`net.h`, `requant.h`, `net/main.c`), one loop for every layer, driven by the table in the DTCM. It slices Task 13 of the Phase 2 plan and Task 8 of `2027-01-01-mini-npu-ppu-and-measurement.md` into four phases.

**Tech Stack:** C (gnu99), RISC-V GCC 13.2, Verilator 5.020, Python 3 + numpy.

**Spec:** `docs/superpowers/specs/2026-10-04-mini-npu-design.md` §6, §9; the 2026-12-23 two-workloads spec (claude.ai project) §4, 5.1; `docs/net_config.md`.

**Author and owner:** the owner of `sw/` is Tấn. Claude writes this at Bảo's request (2027-01-01), on branch `feat/firmware`, based on `feat/ppu`. Merged to `main` on 2027-01-01 at Bảo's request; Tấn's review is still owed.

## Global Constraints

- Flags: `-march=rv32im_zicsr_zifencei_zbb -mabi=ilp32 -O2 -Wall -Wextra -Werror -ffreestanding`.
- ITCM `0x0000_0000`, 16 KB, instructions only: the core reads 0 from it as data, so `.rodata` goes to the DTCM.
- Network image: `0x0004_0000` to `0x0004_FFFF`. `.data`, `.rodata`, `.bss`: from `0x0005_0000`. `sp` starts at `0x0006_0000`.
- `SIM_CTRL` `0x0002_0000`: 1 PASS, 2 FAIL, `0x10` BATCH_DONE. `SIM_PUTC` `0x0002_0004`.
- `y = clamp((((acc + bias) mod 2^32) * M mod 2^32 + 2^(S-1)) >>> S, 0, 127)`.
- No file in `sw/net` holds an address, size or layer count of a particular network.
- READ_RESULT is the only barrier; no store into a buffer that a queued LOAD reads (A-SOC-1).
- No change to `rtl/`, to expected values or to golden files.

## Review Focus

1. **The compiler drops or moves a READ_RESULT:** two reads of the same index must stay two instructions, and a store after a read must stay after it. Task 2, `check_insn.py`.
2. **Uninitialised memory looks like 0 in simulation:** the DTCM model starts at 0, so a missing `.bss` clear would pass. Task 1 fills the unused upper half with `0xA5A5A5A5`.
3. **A dropped command goes unnoticed:** a wrong K or address must end in FAIL, not in wrong logits with PASS. Task 3.
4. **The firmware needs data that the network image overwrites:** `npu_net_tb` loads the whole DTCM, upper half included. Task 3 makes the build fail if network firmware has `.data` or `.rodata`.
5. **No network loaded:** the firmware must report FAIL at once, not run on garbage. Task 3.

---

### Task 1: Boot

**Files:** create `sw/crt0.S`, `sw/link.ld`, `sw/sim.h`, `sw/Makefile`, `sw/tools/mkhex.py`, `sw/run_tests.sh`, `sw/tests/{hello,boot,boot_fail}/main.c`.

**Interfaces, produces:**
- `make -C sw TEST=<name>` builds `sw/build/<name>/{<name>.elf,<name>.dis,itcm.hex,dtcm.hex}`; `make -C sw test` runs everything.
- `mkhex.py <elf> <out dir> [--objcopy <cmd>]`: `dtcm.hex` holds the data sections at `@4000` and `A5A5A5A5` in the rest of the upper half.
- `sim.h`: `void sim_putc(char)`, `void sim_puts(const char *)`, `void sim_puthex(uint32_t)`, `void sim_batch_done(void)`. PASS and FAIL are written by `crt0.S` from the return value of `main`.
- `crt0.S`: `_start` at 0, calls `int main(void)`; 0 gives PASS, anything else FAIL.

- [x] **Step 1: failing tests.** `hello` prints `OK` and returns 0. `boot` returns a distinct non-zero code unless: an initialised global is right and writable, a constant table reads back, every word of a 64-word `.bss` array is 0, `sp` is 16-byte aligned and above `.bss`. `boot_fail` returns 3; the run must end in `SIM_CTRL FAIL`.
- [x] **Step 2:** `make -C sw test` → FAIL (no `crt0.S`).
- [x] **Step 3:** write the files above.
- [x] **Step 4:** `make -C sw test` → `SW TESTS: PASS`. Then remove the `.bss` loop in a scratch copy: `boot` must fail.
- [x] **Step 5:** commit `feat(sw): boot code, linker script, sim.h and test runner`.

### Task 2: Driver

**Files:** create `sw/npu.h`, `sw/csr.h`, `sw/tools/check_insn.py`, `sw/tests/{npu_h_encodings,npu_driver}/main.c`; modify `sw/run_tests.sh`.

**Interfaces, produces:**
```c
void     npu_load_w(uint32_t addr, uint32_t k);      /* funct3 000 */
void     npu_load_i(uint32_t addr, uint32_t k);      /* funct3 001 */
void     npu_compute(uint32_t k, int clr);           /* funct3 010 */
int32_t  npu_read(uint32_t idx);                     /* funct3 011, waits for the engine */
uint32_t npu_errors(void);                           /* npu_status & NPU_ERR_MASK, after a drain */
void     npu_clear_errors(void);
uint32_t csr_mcycle(void), csr_npu_busy(void), csr_minstret(void);
```
`npu_store` (funct3 100) is not written here: the core cannot issue it before Task 5 of the PPU plan, so it could not be tested.

- [x] **Step 1: failing tests.**
  - `check_insn.py` on `npu_h_encodings`: functions whose arguments arrive in a0, a1 must contain `00b5000b`, `00b5100b`, `0005200b`, `0205200b`, `0005350b`. `two_reads` holds two READ_RESULT, one after each COMPUTE. `read_then_store` stores after the READ_RESULT.
  - `npu_driver` on `npu_top`: the 4x4, K = 4 hand case of `t_hand_4x4_k4.S`; a second COMPUTE with clr = 0 doubles it; overwriting the weights after a read changes the next result; K = 6, a misaligned and an out-of-range address each set exactly their error bit and clear again; the busy counter grows.
- [x] **Step 2:** `make -C sw test` → FAIL (no `npu.h`). **Step 3:** implement.
- [x] **Step 4:** PASS. Then drop `volatile` and the `"memory"` clobber of `npu_read` in a scratch copy: `check_insn.py` must fail.
- [x] **Step 5:** commit `feat(sw): engine driver and CSR access`.

### Task 3: Network runtime

**Files:** create `sw/net/{net.h,requant.h,main.c}`, `sw/tests/host/{test_requant.c,gen_vectors.py}`; modify `sw/Makefile`, `sw/run_tests.sh`, `tb/net/run_nets.sh` (`FW` can be set from outside).

**Interfaces, consumes:** Tasks 1 and 2; `docs/net_config.md`. **Produces:** `make -C sw net` → `sw/build/net/{read,cpu}.itcm.hex`; `int32_t requant(int32_t acc, int32_t m, int32_t s)` in `requant.h`, usable on the host.

- [x] **Step 1: failing tests.**
  - host: at least 10,000 `(acc, M, S, y)` from `golden_int8.requant`, with negative values, exact halves, both clamps, `S` = 1 and 31
  - `no_network`: the network firmware with an empty network region ends in `SIM_CTRL FAIL` within 1,000 cycles
  - `bad_k`: the MNIST image with K of layer 0 set to 6 ends in FAIL
  - `FW=sw/build/net bash tb/net/run_nets.sh verilator`: the READ_RESULT runs
- [x] **Step 2:** → FAIL. **Step 3:** implement the `read` variant. The input of a fully connected layer (P = 1) is loaded once, before tile 0, as spec §9.3 says.
- [x] **Step 4:** MNIST one batch first, then all READ_RESULT runs, 0 mismatches.
- [x] **Step 5:** commit `feat(sw): table-driven network firmware`.

### Task 4: CPU-only variant, measurement, integration

**Files:** modify `sw/net/main.c`, `sw/Makefile`, `tools/check_all.py`, `.github/workflows/regression.yml`, `sw/README.md`, `docs/net_config.md`, `CLAUDE.md`, the PPU plan's status table.

- [x] **Step 1:** `run_nets.sh` with `FW=sw/build/net` → FAIL at `mnist_cpu` (no `cpu.itcm.hex`).
- [x] **Step 2:** implement `VARIANT_CPU`. Only the function that computes one tile differs.
- [x] **Step 3:** all nine runs of `run_nets.sh` → `NETS: PASS`.
- [x] **Step 4:** `grep -nE "784|0x0004" sw/net/*` finds nothing; add the grep to `make -C sw test`.
- [x] **Step 5:** `check_all.py` gets a check `firmware`; the whole `check_all.py` → `CHECK_ALL: PASS`.
- [x] **Step 6:** commit `feat(sw): CPU-only variant and firmware checks in check_all`.

### After the last task

One review of the whole branch, one fix pass, then the report `docs/reports/2027-01-01-firmware.md`.
