# STORE_RESULT and the post-processing unit: task report

Date: 2027-01-01 · Branch: `feat/ppu`, commits `be0bf04`, `f4b1b26`, `4cb4491` on base `1027996` · Plan: `docs/superpowers/plans/2027-01-01-mini-npu-ppu-and-measurement.md`, Tasks 2, 3 and 4 · Code author: Claude, at Bảo's request

> **For Bảo.** Claude wrote all the code described here, and you are graded on explaining it. Read [`docs/mac_engine.md` §8](../mac_engine.md#8-store_result-and-the-ppu-2027-01-01) beside the RTL, then try section 8 without looking at the answers.
>
> **For Tấn.** You did not write or change anything here, but the shared interface changes. Section 7 lists what needs your signature or your edit.

## 1. Scope and result

The engine has a fifth command, `STORE_RESULT`. It takes the 16 accumulators, adds the bias, rescales to int8, applies ReLU and writes the 16 bytes to the DTCM. Hidden layers no longer need 16 `READ_RESULT` instructions and a software loop per tile.

| Task | What | Commit | State | Evidence |
|---|---|---|---|---|
| 2 | `STORE_RESULT` in the C golden model `npu_ref` | `be0bf04` | done | 8 new C tests; 12,000 values against `golden_int8.requant` |
| 3 | `rtl/npu/ppu.sv` on its own | `f4b1b26` | done | 10,026 vectors, 18 cycles from start to done |
| 4 | PPU in `mac_engine`, write path in `dtcm_dp` | `4cb4491` | **RTL written, "done" tests incomplete** | 21 old and 8 new directed tests pass in Verilator, D0 and D1; plan step 6 (`mac_regress`) not run |

An executed `STORE_RESULT` keeps the engine busy for 24 cycles; the bound is 32. The four older commands keep their encoding and their measured cycle counts. There is **no speed-up figure**: the core cannot issue the command yet.

"The PPU spec" below means `2026-12-23-mini-npu-two-workloads.md`. It is in the claude.ai project and is not committed in this repo.

## 2. How to reproduce

From the repo root, on Linux or WSL:

```bash
make -C model/c test                           # npu_ref and rv_iss unit tests
python3 -m pytest model/py/tests -v            # npu_ref against golden_int8
make -C sim/verilator lint                     # -Wall, five configurations
make -C sim/verilator test_ppu                 # PPU alone against npu_ref
make -C sim/verilator test_dtcm_dp test_cmd_fifo
python3 tools/rv32i_check/run_all.py           # core regression
make -C model/c xcheck                         # after run_all.py
make -j6 -C sim/verilator test_mac_engine      # D0; test_mac_engine_d1 for D1
```

The last command ran out of memory in g++ on the 7 GB machine used here. Its tests were therefore built and run as five subsets of the same file. Those subset builds, and the Verilator build used for the `npu_top` programs, have no committed target.

On QuestaSim (**not run yet**):

```bash
bash sim/questa/run_ppu.sh
bash sim/questa/run_mac_directed.sh            # GATING=1 in front for D1
bash sim/questa/run_npu_top.sh
python run.py --target mac_regress
```

## 3. What was built

**Command.** The first address names the destination quad (16 bytes). The second names a 32-byte parameter block: four biases, the multiplier `M`, the shift `S` and two reserved words. They travel on the existing wires `cmd_addr` and `cmd_k`.

**Arithmetic.** For row i (neuron) and column j (image), every step is mod 2^32 and only the last shift is signed:

```
a = acc[i][j] + bias[i]
p = low 32 bits of a * M
y = clamp((p + 2^(S-1)) >>> S, 0, 127)      stored in byte 4j + i
```

That byte order is what `LOAD_INPUT` expects, so the next layer reads the quad unchanged.

**Sequence.** Check both addresses (state CHECK, 1 cycle), read the block (PARAM, 3), compute (POST, 19), write (STORE, 1): 24 busy cycles. A bad `S` ends after 4 cycles and a bad address after 1; neither writes anything.

**Errors.** A misaligned address sets `err_align`. An address outside the DTCM sets `err_addr`. `S` outside 1 to 31 sets the new sticky bit 12 of `npu_status`, `err_param`.

## 4. Design decisions

| Decision | Reason | What the alternative costs |
|---|---|---|
| Parameters come from a block in the DTCM | They stay with their command in the queue | CSRs for `M` and `S` save memory, but a CSR write acts at once while commands wait in the FIFO, so a queued command could use the next layer's values |
| The engine writes through its own memory port (port B), 128 bits at once | One write per tile, and the core does not wait | Returning packed words to the core leaves `dtcm_dp` alone, but the PPU spec estimates about 8 instructions per tile |
| One lane, one 32-bit multiplier | The PPU spec expects weight loading to be the bottleneck once the PPU exists | Four lanes save 12 cycles per tile and need four multipliers |
| Keep only the low 32 bits of the product | They are identical for signed and unsigned operands; RTL, model and firmware can share one rule | A 64-bit product needs a wider datapath and gives different results on overflow |
| Check `S` as a whole 32-bit word | `S` = 33 must be an error | Checking 5 bits is smaller, but 33 would silently act as 1 |
| Test for `STORE_RESULT` before the K rules | `cmd_k` holds an address here, so "K > 1024" would reject every valid block | None; this order is required |
| Run the PPU on the gated clock `clk_mac` | It works only while the engine is busy, when that clock already runs | The free clock would also work, but its flops would be clocked while the engine is idle |
| One command at a time, PPU included | Port B is never read and written together, and a queued `LOAD_INPUT` always sees the new quad | Overlap could hide the PPU cycles, but needs a copy of the accumulators and hazard checks |
| Both memory ports write in one process, port B last | A collision on one word has a defined result | Two processes leave the order to the simulator. Whether FPGA block RAM accepts this style was not checked |

## 5. Files changed

Claude wrote every line; no file in `rtl/core` changed.

| Owner | Files |
|---|---|
| Track B: model | `model/c/npu_ref.c`, `npu_ref.h`, `tests/test_npu_ref.c`; `model/py/tests/test_golden_int8.py` |
| Track B: RTL | `rtl/npu/ppu.sv` (new), `mac_engine.sv`, `cmd_fifo.sv` (68 bits wide); `rtl/mem/dtcm_dp.sv` |
| Track B: tests | `tb/directed/ppu_tb.sv` (new), `mac_engine_tb.sv`, `dtcm_dp_tb.sv`, `dtcm_model.sv`, `cmd_fifo_tb.sv`; `tb/sva/`; `tb/uvm/mac_env/` (widths and scope only) |
| Joint | `rtl/top/npu_pkg.sv`, `rtl/top/npu_top.sv`, `rtl/rtl.f` |
| Scripts, docs | `sim/verilator/Makefile`, `sim/questa/run_ppu.sh` (new), `run_mac_directed.sh`; `docs/mac_engine.md`, `docs/glossary.md`, the plan, `CLAUDE.md` |

## 6. Verification

Tools: Verilator 5.020, Icarus Verilog 12, gcc. All runs were on Linux.

| Check | Tool | Verdict line |
|---|---|---|
| `make -C model/c test` | gcc | `npu_ref: all tests passed`, `all rv_iss tests passed` |
| `make -C model/c xcheck` | gcc | `xcheck: 1264 programs, 517000 retire records identical to RefISS` |
| `python3 -m pytest model/py/tests` | Python, gcc | `14 passed in 0.81s` |
| `make -C sim/verilator lint` | Verilator | no warning printed |
| `test_ppu` | Verilator | `ppu_tb: 10026 vectors, start to done 18 cycles, ...` `RESULT: PASS` |
| `test_dtcm_dp` | Verilator | `197 checks` and `246 checks`, `RESULT: PASS` twice |
| `test_cmd_fifo` | Verilator | `8307 checks` and `8199 checks`, `RESULT: PASS` twice |
| `mac_engine_tb`, five subsets, D0 and D1 | Verilator | `RESULT: PASS` in all 10 runs |
| `npu_top`, 9 older programs, D0 and D1 | Verilator | `RESULT: PASS` in all 18 runs, same cycle count in D0 and D1 |
| `python3 tools/rv32i_check/run_all.py` | Icarus | `total 1293, passed 1293, known failures 0` `RESULT: PASS` |

The random engine test reports `1500 commands, 572 STORE_RESULT, 492 quads written`. It compares the whole DTCM with the model every 100 commands.

**Mutation tests** (break the design on purpose; a test must then fail):

| Target | Killed | Survived |
|---|---|---|
| `mac_engine.sv` | 13 of 13 | none |
| `ppu.sv` | 9 of 10 | 1 |
| `npu_ref.c` | 8 of 8 | none |

The survivor removes the reset of `v1_q`, the bit that marks the first pipeline stage as valid. It is judged harmless. After a reset the stray bit can write only byte 0 of the result register, it never raises `done`, and the next operation overwrites the byte. For `ppu.sv` and `npu_ref.c` only a summary was kept, not a log per mutant.

### Not run, not proven

- **QuestaSim was not run**, although it is the project's reference simulator.
- **`mac_env` was adapted but neither compiled nor run.** It never issues `STORE_RESULT`, so UVM evidence covers the four older commands only, and predates this change.
- **The committed assertions have not been compiled as they stand.** For Verilator the file was bound with a stub of `uvm_pkg`, `default disable iff` was rewritten per property, and cover properties containing `##1` were removed. `run_mac_directed.sh` does not compile `tb/sva`; only `mac_env` does.
- **Unknown-value checks have no effect here.** The testbench looks for X and Z, which Verilator does not simulate.
- **No end-to-end run.** The core turns this instruction into ILLEGAL, and `npu_top` widens its 2-bit `cmd_op` with zeros.
- **One assertion in the PPU spec (8.5) is missing**: the core must not touch the destination quad while the command is queued.
- No synthesis, so no claim about area or clock frequency.

## 7. Open points

| # | Point | Owner |
|---|---|---|
| 1 | Sign the change to §6 and §7.1. The PPU spec asks for both signatures **before** RTL is written; the RTL now exists on the branch without Tấn's | Tấn, Bảo |
| 2 | Commit the PPU spec. The original spec in this repo still shows a 2-bit `cmd_op`, a read-only port B and no `err_param` | Bảo |
| 3 | Run the four QuestaSim commands of section 2, with the unmodified assertions. Until then Task 4 is not done | Bảo |
| 4 | Task 5: let the core issue the command. `npu_top.sv` and `npu_top_chk.sv` still declare `cmd_op` as 2 bits (added to the task's file list on 2027-01-01). If they stay so, code 4 is cut to 0, which is `LOAD_WEIGHT` | Tấn, Bảo |
| 5 | Tie the new `dtcm_dp` inputs `b_we` and `b_wdata` to 0 in `core_tb_top.sv`. They are unconnected; the regression passes in Icarus | Tấn |
| 6 | Do not run `tools/finish_task.*` on `feat/ppu`: both scripts end with `git push origin HEAD:main`, which would publish the PPU before Task 6 | both |
| 7 | Write the missing assertion on the destination quad | Bảo |

## 8. Questions to be ready for

1. **Why is `STORE_RESULT` tested before the K rules?** Its `cmd_k` is an address, always larger than 1024. The K rules would reject every valid command with `err_k`.
2. **Why does the multiplier not need to know the sign?** The low 32 bits of a product are the same for signed and unsigned operands. Only the final right shift must be signed.
3. **What happens if the product overflows?** It wraps mod 2^32, the same way in RTL and model. `find_ms` picks `M` and `S` so that real network data do not reach that case.
4. **Where do the 24 cycles go?** 1 to check, 3 to read the parameters, 19 to compute and 1 to write. The PPU itself needs 18 cycles from start to done, and its state includes the cycle in which `done` is seen.
5. **Why does a bad `S` cost 4 cycles and a bad address only 1?** Addresses arrive with the command. `S` is known only after the block has been read from memory.
6. **How do the tests catch rows and columns being swapped?** The data are asymmetric. The layout case of `ppu_tb` has 16 different results, computed without `npu_ref`, so any swapped byte shows. The mutant that swaps i and j fails.
7. **Can the next layer load the quad too early?** No. The engine runs one command at a time, so a queued `LOAD_INPUT` starts after the write (`t_str_then_ldi`).
8. **What if the core reads the destination while the command is queued?** It may get old data. Software must first issue a `READ_RESULT`, which waits until the engine is idle.
9. **Is `npu_ref` an independent check, given that Claude wrote both?** Partly. It is checked against hand values, a second formula using 64-bit division, and `golden_int8.py`, which predates this work. A misreading of the spec could still be shared.
10. **How much faster is MNIST now?** Unknown. It needs Task 5, the firmware and the Task 10 measurements.
