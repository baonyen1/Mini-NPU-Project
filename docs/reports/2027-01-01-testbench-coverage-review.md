# Are the testbenches enough without UVM?

Date: 2027-01-01 · Reviewed: `main` @ `f215262` and `feat/ppu` @ `11bce00` · Coverage measured on `feat/ppu` · Readers: Bảo (Track B), Tấn (Track A)

## 1. Verdict

No: today's testbenches cover the core and the engine well as separate blocks, but they never run the values of K that the two networks need, and no committed test runs a network on `npu_top`. The missing part is small, needs no UVM, and is listed in section 5.

K is the number of int8 elements per row that one command processes.

## 2. What exists

All results in this table are PASS on `feat/ppu`, on Linux. Line and branch figures are from Verilator 5.020, configuration D0.

| Testbench | What it checks | Golden used | Result | Line | Branch |
|---|---|---|---|---|---|
| `tools/rv32i_check` (core on `core_tb_top`) | ISA, hazards, M, Zbb, CSR, custom-0, memory map | RefISS | 1293 of 1293 programs | 93.0 % (200/215) | 80.5 % (66/82) |
| `cmd_fifo_tb` | order, full, empty, wrap, reset; depth 8 and 5 | SystemVerilog queue | 8307 and 8199 checks | not measured alone | not measured alone |
| `dtcm_dp_tb` | byte enables, both ports, backdoor load | values written in the test | 197 and 246 checks | not measured alone | not measured alone |
| `ppu_tb` | bias, requant, ReLU, byte order, latency | `npu_ref`, plus hand values | 10,026 vectors | not measured alone | not measured alone |
| `mac_engine_tb` | 21 older tests, 8 for `STORE_RESULT` | `npu_ref`, plus hand values | 29 of 29, D0 and D1 | 98.2 % (56/57) | 100 % (60/60) |
| `npu_top_tb` with `npu_top_chk` | 9 assembly programs on core, FIFO, engine and DTCM | tables computed by hand or by `gen_data.py` | 9 of 9, D0 and D1 | 63.0 % (172/273) | 61.8 % (89/144) |

How to read the figures:

- The core figure includes the ITCM and DTCM. The engine figure includes the FIFO, PE array, PPU and clock gate. The `npu_top` figure covers everything.
- `mac_engine_tb` was built and run as five subsets because the full build ran out of memory.
- With the 21 older tests alone, the engine reaches 87.7 % line and 86.7 % branch. Except for the state machine's default arm, every miss is `STORE_RESULT` or PPU code. **"21/21" therefore says nothing about the PPU.**
- In the core, most uncovered code is default arms and illegal encodings. The forwarding paths for a return address are also uncovered. They look unreachable, because a jump flushes the next two instructions; this was not proved.
- The models have their own tests: `npu_ref` and `rv_iss` unit tests, 14 pytest tests, and 1264 programs compared between `rv_iss` and RefISS. All pass.

## 3. Gaps, ordered by risk

**G1. K between 68 and 1020 is never executed by the engine tests.** The source of `mac_engine_tb.sv` executes only K = 4 to 64 and K = 1024. The `npu_top` programs use 4, 16, 64 and 1024. Toggle coverage (whether each signal bit was seen changing 0→1 and 1→0) agrees: bits 5 to 7 of the step counter `steps_q` never became 1.

| Network | K of its layers | K never tested |
|---|---|---|
| MNIST | 784, 64, 32 | 784 |
| person_crop | 64, 96, 192, 384, 16 | 96, 192, 384 |

A mutant (a copy of the RTL with one deliberate bug, which a good test must catch) shows the effect. It clears bit 6 of the step count. All 29 engine tests and all 9 `npu_top` programs still pass, but every logit checked on both networks is wrong: 40 of 40 for a MNIST batch, 8 of 8 for a person_crop batch. Line and branch coverage cannot show this gap.

**G2. No committed test runs a network or compiled C code on `npu_top`.** The nine programs are short, hand-written assembly. `BATCH_DONE` is only printed. No test runs a second batch without reset or resets in the middle of a run; `npu_top_chk` even reports an error if reset is released more than once. Both networks depend on tiling, memory layout, software requantisation and many batches.

**G3. `STORE_RESULT` is untested at system level.** The core cannot issue it yet, and `npu_top` carries only two bits of the command code. The engine tests do not cover that path. This affects only the PPU firmware variant.

**G4. No committed non-UVM run has assertions.** `tb/sva` is compiled only by `mac_env`, and it imports `uvm_pkg`. In addition, A-SOC-1, the rule that the core must not overwrite a buffer that a queued load still needs, is specified but not written. Firmware that breaks this rule would give wrong logits with no message pointing to the cause.

**G5. Nothing has been run on QuestaSim since the RTL changed.** The FIFO and engine logs on Bảo's machine date from 2026-11-05. The `npu_top` logs are from 2026-11-10 and cover 8 programs, without `t_high`. All pass, and all predate the 128 KB DTCM and the PPU. Verilator has only 0 and 1, so it cannot show an uninitialised value (X).

The `mac_env` results of 2026-11-10 also belong to that older RTL and do not cover the current design.

**G6. CI runs only the core regression.** A push that breaks the engine, DTCM, PPU, models or `npu_top` still shows green.

**G7. Core programs are shorter than 512 bytes.** PC bits 9 and above never changed, while the ITCM holds 16 KB. The core regression also uses `npu_stub`, not the real engine.

## 4. What the scratch probes showed

**These probes are not in the repo and are not project evidence.** They show where to look and suggest that the tests in section 5 will pass.

| Probe | Result |
|---|---|
| Engine, every K from 4 to 1024 in steps of 4 | no mismatch |
| Engine, 60 seeds of 150 random commands, K up to 1024 | no mismatch |
| C firmware on `npu_top`, MNIST, 100 images | 0 of 1000 logits wrong |
| C firmware on `npu_top`, person_crop, 100 images | 0 of 200 logits wrong |

The firmware result holds for two variants: a plain `READ_RESULT` loop, and one that loads the next tile while the core stores results. A CPU-only variant ran 3 batches of each network without a mismatch. Each batch of 4 images was a separate simulation, and the firmware itself did the comparison. No probe found an RTL bug.

A corrupted weight can stay invisible. While writing this review, four different weight words were corrupted, one per run, in a MNIST batch. Only one changed any logit (30 of 40 wrong). The negative test in T1 must therefore use a weight known to matter.

## 5. Minimum set to add

| # | Test | Owner | Done when | Priority |
|---|---|---|---|---|
| T1 | Network run on `npu_top` against golden logits (plan Tasks 7, 8, 9) | Bảo: packing, testbench. Tấn: firmware | MNIST 1,000 images and person_crop 100 images give 0 mismatches, with several batches per simulation; one corrupted weight that matters gives `RESULT: FAIL` | 1 |
| T2 | K sweep and multi-seed random test in `mac_engine_tb` | Bảo | every K = 4 to 1024 in steps of 4 passes; 60 seeds with K up to 1024 pass; the bit-6 mutant fails | 1 |
| T3 | Assertions without `uvm_pkg`, bound in `mac_engine_tb` and `npu_top_tb`; write A-SOC-1 | Bảo | all runs report 0 failures; a program that breaks the A-SOC-1 rule ends in `RESULT: FAIL` | 2 |
| T4 | One command for all non-UVM checks, also used by CI | Bảo; Tấn reviews the core part | returns non-zero if any check fails; one broken engine line turns CI red | 2 |
| T5 | Everything on QuestaSim at the final RTL commit | both | every log ends `RESULT: PASS` and records the commit; `dtcm_dp_tb` gets a run script, which `sim/questa` lacks | 1, last step |
| T6 | `STORE_RESULT` from the core (plan Tasks 5, 6) | Tấn: core. Both: test | `t_store_result` passes and the older programs keep their cycle counts | 1 if the PPU variant is reported, otherwise later |

T1 also closes most of G7 if the firmware is linked across a larger part of the ITCM. If time is short, do T2 first: it is the smallest change and closes the most specific gap.

## 6. What the report may claim

| May be claimed today | May not be claimed yet |
|---|---|
| The core passes 1293 programs against RefISS | "The NPU is fully verified" |
| The engine passes 29 directed tests against `npu_ref` in Verilator, for K = 4 to 64 and 1024 | The engine is verified for every legal K |
| The PPU matches `npu_ref` on 10,026 vectors | The PPU works from firmware |
| Nine assembly programs pass on `npu_top` in Verilator | MNIST or person_crop runs bit-exactly on the RTL |
| The coverage figures in section 2, with tool and commit | QuestaSim or UVM results for the current RTL |
| | Any speed-up; the probe cycle counts are preliminary |

## 7. Limits of this review

- QuestaSim was not run. The QuestaSim statements come from existing logs.
- Coverage was measured in D0 only, with scratch builds that have no committed target. The engine build used a modified copy of the assertions and a stub of `uvm_pkg`.
- Line, branch and toggle coverage show what was exercised, not whether the result was checked. No functional coverage was measured outside UVM.
- `npu_ref` and the RTL can share a misreading of the spec. Hand values and `golden_int8.py` reduce this risk but do not remove it.
- The person_crop export used by the probes is not in the repo.
- Synthesis, timing and power were not reviewed.
