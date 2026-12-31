# Verification without UVM: scoreboard, coverage and whole networks

Date: 2027-01-01 · Branch: `feat/ppu`, commits `278662b`, `805ed54`, `8614dfa`, `40e1c39` on base `11bce00` · Plan: `docs/superpowers/plans/2027-01-01-mini-npu-ppu-and-measurement.md`, Tasks 7 and 9, plus the gaps of the coverage review of 2027-01-01 · Code author: Claude, at Bảo's request

> **For Bảo.** Claude wrote all the code described here, and you are graded on explaining it. Start with sections 2 and 3, then try section 8 without looking at the answers.
>
> **For Tấn.** None of your files changed. Section 7 lists what waits for you.

## 1. Result

Without UVM, every testbench compares the design with expected values by itself, and all comparisons ended with 0 mismatches on Verilator. The engine runs every legal K from 4 to 1024. MNIST and person_crop run on the full design and give the golden logits bit for bit. **QuestaSim, the project's reference simulator, has not been run on this RTL, and `STORE_RESULT` is still unreachable from the core.**

K is the number of int8 elements per row that one command processes. The gap numbers come from the [coverage review](2027-01-01-testbench-coverage-review.md).

| Gap | What was added | State |
|---|---|---|
| G1: K = 68 to 1020 never executed | `t_k_sweep` (all 256 legal K), `t_rand_seeds` (60 seeds, 150 steps each) | closed |
| G2: no network on `npu_top` | `pack_weights.py`, `npu_net_tb.sv`, test firmware in `tb/net/fw` | closed on Verilator |
| G3: `STORE_RESULT` from the core | nothing committed | **open**, plan Tasks 5 and 6 |
| G4: no assertions outside UVM | `npu_sva_pkg.sv`, `npu_top_sva.sv` (A-SOC-1, A-SOC-2), `neg_war` | closed on Verilator; A-SOC-2 has no negative test |
| G5: nothing on QuestaSim | scripts updated, `run_dtcm_dp.sh` added | **open**, scripts ⚠️ unverified |
| G6: CI runs only the core | `tools/check_all.py`, also called by CI | written; no CI run seen yet |
| G7: core programs shorter than 512 bytes | the network firmware goes further, but stays below 1 KB | **open** |

## 2. Scoreboard

### What the word means here

In UVM the scoreboard is a separate component. Here **each testbench is its own scoreboard**: it computes or loads the expected value, compares it with the design, and counts mismatches. `tools/coverage.py` collects the counts.

### Who the golden model is

| Level | Golden | How independent it is |
|---|---|---|
| Core | `RefISS`, a Python instruction-set simulator | Different language and structure from the RTL, with hand-computed tests. But Claude extended both, so a misreading of the ISA can be shared. The C model `rv_iss` agrees with it on 517,000 retired instructions |
| FIFO, DTCM | SystemVerilog queue; values the test wrote | Simple enough to check by reading |
| PPU, engine | `npu_ref` in C, plus hand values | **Weakest point:** Claude wrote both model and RTL from one spec, so a misreading can be shared. Hand values and `golden_int8.py` reduce this risk |
| Programs | tables in each program, by hand or from `gen_data.py` | Separate from `npu_ref` |
| MNIST | `golden_int8.py` | Python, written before the engine RTL |
| person_crop | `testvec_expected.npz`, exported with the network | Fixed data; `test_pack.py` reproduces it in numpy, and batch 0 through `npu_ref` |

### What was compared

Coverage run, clock gating off (D0):

| Testbench | Stimulus | Golden | Compared | Mismatches |
|---|---|---|---|---|
| `rv32i_check` | 1,293 tests | RefISS | 1,293 tests | 0 |
| `rv32i_check` | 1,264 programs with a trace | RefISS | 517,000 retire records | 0 |
| `dtcm_dp_tb` | empty memory | values written by the test | 197 checks | 0 |
| `dtcm_dp_tb` | preloaded memory | values written by the test | 246 checks | 0 |
| `cmd_fifo_tb` | depth 8 | queue | 8,307 checks | 0 |
| `cmd_fifo_tb` | depth 5 | queue | 8,199 checks | 0 |
| `ppu_tb` | 10,026 vectors | `npu_ref`, hand values | 160,416 result bytes | 0 |
| `mac_engine_tb` | 31 tests | `npu_ref`, hand values | 1,829 `npu_status` reads | 0 |
| `mac_engine_tb` | same | same | 32,801 `READ_RESULT` values | 0 |
| `mac_engine_tb` | same | same | 696,854 buffer quads (16 bytes each) | 0 |
| `mac_engine_tb` | same | same | 3,604,480 DTCM words | 0 |
| `npu_top_tb` | 9 assembly programs | tables in the program | 9 self-checking programs | 0 |
| `npu_net_tb` | MNIST, `READ_RESULT` firmware, 1,000 images | `golden_int8.py` | 10,000 logits | 0 |
| `npu_net_tb` | MNIST, CPU-only firmware, 4 images | `golden_int8.py` | 40 logits | 0 |
| `npu_net_tb` | person_crop, `READ_RESULT` firmware, 100 images | `testvec_expected.npz` | 200 logits | 0 |
| `npu_net_tb` | person_crop, CPU-only firmware, 4 images | `testvec_expected.npz` | 8 logits | 0 |

The DTCM figure is 110 comparisons of the whole memory. They catch a write to the wrong address, which reading only the result would miss.

`dtcm_dp_tb`, `cmd_fifo_tb` and `npu_top_tb` stop at the first mismatch, so their 0 means that the run ended in `RESULT: PASS`.

### From mismatch to failure

1. A mismatch increments a counter. A failed assertion prints `SVA: FAIL <ID>` and increments `npu_sva_pkg::n_fail`.
2. The testbench adds the counters. Any non-zero value gives `RESULT: FAIL` and `$fatal`.
3. The scripts for programs and networks require `RESULT: PASS`. The unit and engine targets require exit code 0. A crash therefore fails too.
4. `check_all.py` prints `CHECK_ALL: FAIL` and returns exit code 1.

Printing alone would not be enough: in `neg_war` the program itself reports PASS, and only the assertion counter turns the run into a FAIL.

### Proof that the comparison works

These negative tests are permanent. Each must fail, for the stated reason only:

| Test | What is broken | Observed |
|---|---|---|
| `neg_war` | the core overwrites a buffer that a queued LOAD still needs | `SVA: FAIL A-SOC-1 t=185000: store to 00041ffc, which a queued or running LOAD [00041000, 00042000) reads`, then `RESULT: FAIL` |
| `mnist_corrupt_weight` | signs flipped in one weight word | 10 of 40 logits wrong, `RESULT: FAIL` |
| `person_corrupt_weight` | same | 8 of 8 logits wrong, `RESULT: FAIL` |

In both weight tests all 4 images were still classified correctly. **Checking accuracy alone would have missed the error**, which is why the testbench compares logits.

Mutants are deliberate RTL bugs, tried in a scratch copy with no log in the repo:

| Mutant | Before this work | Now |
|---|---|---|
| Step count loses bit 6 | all 29 engine tests and 9 programs passed | `t_k_sweep` fails at K = 256 with A-MAC-5 (`command busy for 68 cycles, bound 67`); 9,998 of 10,000 MNIST logits are wrong. The 9 programs still pass |
| `rd_ready` ignores the state machine | not tried | programs and networks fail; A-MAC-2 fires |

## 3. Coverage

- **Line:** was this statement executed?
- **Branch:** was each side of an `if` taken?
- **Toggle:** did each signal bit change between 0 and 1?
- **Functional:** did each situation we listed in advance occur?

### Code coverage

Testbenches, assertions and models are excluded. In the merged figures, a point counts if any scope reached it.

| Scope | Line | Branch | Toggle |
|---|---|---|---|
| core | 90.9 % (200/220) | 80.5 % (66/82) | 77.7 % (7403/9532) |
| unit (FIFO, DTCM, PPU) | 77.5 % (31/40) | 100.0 % (28/28) | 94.6 % (1073/1134) |
| engine | 98.2 % (56/57) | 100.0 % (60/60) | 96.2 % (2074/2155) |
| programs | 61.9 % (172/278) | 61.8 % (89/144) | 72.7 % (8974/12338) |
| nets | 66.9 % (186/278) | 64.6 % (93/144) | 73.7 % (9097/12338) |
| **all merged** | **94.3 % (264/280)** | **91.1 % (133/146)** | **85.9 % (10852/12638)** |

| Block, merged | Line | Branch | Toggle |
|---|---|---|---|
| `rtl/core` | 94.2 % (180/191) | 82.9 % (58/70) | 84.1 % (7515/8938) |
| `rtl/npu` | 98.2 % (55/56) | 100.0 % (58/58) | 96.6 % (2076/2149) |
| `rtl/mem` | 86.2 % (25/29) | 91.7 % (11/12) | 96.3 % (572/594) |
| `rtl/prim` | 100.0 % (1/1) | 100.0 % (2/2) | 83.3 % (5/6) |
| `rtl/top` | 100.0 % (3/3) | 100.0 % (4/4) | 71.9 % (684/951) |

Programs and networks score low alone because they use only the instructions they need. The core suite covers the rest.

### Functional coverage: 94 of 94 bins

A bin is one listed situation. These exist only for `mac_engine_tb`; the other testbenches have none.

| Group | Bins hit | What the bins are |
|---|---|---|
| `cmd` | 25/25 | LOAD_WEIGHT, LOAD_INPUT and COMPUTE, each with 8 classes of K (0, not a multiple of 4, too large, 4, 8–60, 64–508, 512–1020, 1024); 1 illegal command |
| `str` | 34/34 | `STORE_RESULT` with each shift S = 1 to 31; result bytes 0, 127 and between |
| `fsm` | 11/11 | every legal transition of the state machine; any other is an error |
| `err` | 10/10 | each of the 5 error bits set and cleared |
| `fifo` | 9/9 | a push with 0 to 7 commands waiting; a stall on a full FIFO |
| `load` | 3/3 | first quad of the DTCM, last quad, one quad past the end |
| `mac` | 2/2 | COMPUTE that clears, COMPUTE that accumulates |

The rarest bins are K = 0 for LOAD_WEIGHT and for LOAD_INPUT (2 hits each) and `load.last_quad` (4 hits).

### Lines and branches never reached

There are 16 lines and 13 branches:

| Where | Count | Explanation | Does it matter? |
|---|---|---|---|
| `Control.v` | 3 lines, 12 branches | illegal encodings, and default arms of complete `case` statements | **Yes, for decision W2-1:** no test shows what the core does with these encodings |
| `Branch_Comparator`, `Forwarding_Mux:39`, `LSU`, `WriteBack_Mux`, `mac_engine:192` | 5 lines | default arms | No |
| `Forwarding_Mux:37-38`, `Forwarding_Unit:44,55` | 4 lines | forwarding of a return address. A jump flushes the next two instructions, so no instruction seems able to need it | Probably not; argued, **not proved** |
| `dtcm_dp.sv:118-121` | 4 lines | arms of the simulation-only `peek()`. The raw data count 11,079 calls in the network runs, so these lines did run. The zero is a counting artefact, probably from `return` inside the `case` | No |
| `itcm.sv:20` | 1 branch | no `+ITCM` file given | No |

`peek()` and `poke()` are 10 of the 29 lines in `rtl/mem`. The other 19 lines were all reached.

### Toggle holes: 1,786 bits

| Block | Bits | Which | Does it matter? |
|---|---|---|---|
| `rtl/core` | 1,423 | mostly copies of the PC, where bits 0, 1 and 10 to 31 never changed; upper bits of 64-bit counters | **Bits 10 to 13, yes:** the ITCM holds 16 KB, but no program goes past 1 KB |
| `rtl/top` | 267 | 129 are the PPU write port, dead until the core can issue `STORE_RESULT`; the rest are PC and CSR bits | **Yes:** this is gap G3 |
| `rtl/npu` | 73 | reserved status bits, the sign bit of bytes after ReLU, upper bits of the busy counter | No |
| `rtl/mem`, `rtl/prim` | 23 | ITCM address bits 10 to 31; `test_en`, tied off | same as the PC bits |

### What these numbers do not prove

- Coverage shows that code ran, not that its result was checked. That is the scoreboard's job.
- The review measured 98.2 % line and 100 % branch on the engine **while the bit-6 mutant still passed**. The K sweep, not a higher percentage, closed that gap.
- 94 of 94 means the listed situations occurred. It says nothing about a situation nobody listed.
- All figures are D0. Verilator has no X value, so it cannot show an uninitialised signal.

## 4. Networks on the RTL

### Committed evidence

| Run | Images | Logits | Mismatches | Correct labels |
|---|---|---|---|---|
| MNIST, full test set | 10,000 | 100,000 | 0 | 9,743 (97.43 %) |
| person_crop | 100 | 200 | 0 | 78 (78 %) |

- 97.43 % equals the accuracy recorded in the MNIST export.
- 78 % is measured on 100 crops only. The export README gives 79.85 % for the INT8 model on all 4,780 test crops; the RTL did not run those.
- Shuffled batches gave the same totals. In `mnist_reset_person`, both networks passed in one simulation with a reset between them and the same firmware image.

Cycles per batch of 4 images, identical in every batch of a run (CPU-only: 2 MNIST batches, 1 person_crop batch):

| Firmware | MNIST | person_crop |
|---|---|---|
| `READ_RESULT` (engine plus core) | 24,322 | 402,170 |
| of which the engine is busy | 10,026 | 36,222 |
| CPU-only | 2,332,013 | 11,515,683 |

**Conditions:** D0; `mcycle` read by the firmware; gcc 13.2 with `-O2`, not optimised by hand; image loading through the testbench backdoor excluded. Under these conditions the engine firmware takes 95.9 times fewer cycles than the CPU-only firmware on MNIST, and 28.6 times fewer on person_crop. A hand-optimised CPU loop would lower both ratios.

person_crop gains less because it has 2,708 results per image against 108 for MNIST, and in this firmware the core reads and rescales each one.

### Scratch run with the PPU: not project evidence

A private copy with 4 changed RTL lines let the core issue `STORE_RESULT`. It is not committed, no log was kept with the evidence, and the change belongs to Tấn's Task 5.

| Scratch only | MNIST, 1,000 images | person_crop, 100 images |
|---|---|---|
| Mismatches | 0 | 0 |
| Cycles per batch | 11,780 | 54,908 |
| Ratio to `READ_RESULT` firmware, same conditions | 2.06 | 7.32 |

**Do not put these numbers in the project report** until Task 5 is done, tested and signed.

## 5. How to run it

From the repo root, on Linux or WSL:

```bash
python3 tools/check_all.py                  # everything, about 9 minutes on 2 cores
python3 tools/check_all.py --d1             # adds the engine with clock gating
python3 tools/check_all.py --only nets,ppu  # some checks; --list shows the names
MNIST_IMAGES=10000 make -C sim/verilator test_nets   # needs data/MNIST/raw
python3 tools/coverage.py                   # scoreboard and coverage, took 16 minutes here
```

Without `data/MNIST/raw`, as in CI, MNIST runs on the 100 exported images instead of 1,000.

On QuestaSim, from Git Bash (⚠️ unverified, never run):

```bash
python tools/check_all.py --sim questa --d1
```

Verdict lines of the runs behind this report:

| Run | Verdict line | State of the code |
|---|---|---|
| `check_all.py --d1` | `CHECK_ALL: PASS (12 checks, verilator)` | base `11bce00` with this work not yet committed |
| `check_all.py`, fresh clone | `CHECK_ALL: PASS (11 checks, verilator)` | `40e1c39`, MNIST on the 100 exported images |
| `test_nets`, 10,000 images | `NETS: PASS` | after `8614dfa` |
| `coverage.py` | `COVERAGE RUN: PASS` | `8614dfa` plus the counters committed as `40e1c39` |

## 6. Files and decisions

Claude wrote every line, and no file in `rtl/core` changed.

| Owner | Files |
|---|---|
| Track B: tests | `tb/directed/mac_engine_tb.sv`, `ppu_tb.sv`; `tb/sva/`; `tb/net/` (new, with the test firmware); `tb/uvm/mac_env/mac_dv.f` (one define) |
| Track B: model, memory | `model/py/pack_weights.py`, `tests/test_pack.py`, `export_person/` (new); `rtl/mem/dtcm_dp.sv` (`poke()`, simulation only) |
| Joint | `tb/directed/npu_top_chk.sv`, `npu_top_tb.sv`, `prog/neg_war.*`, `prog/build.sh`; `docs/net_config.md` |
| Support | `tools/check_all.py`, `tools/coverage.py`, `sim/verilator/`, `sim/questa/`, `.github/workflows/regression.yml` |
| Docs | `CLAUDE.md`, `docs/mac_engine.md`, `tb/sva/README.md`, the plan |

| Decision | Reason |
|---|---|
| The firmware never sees the golden values | A firmware bug could otherwise make its own check pass. It only reports that a batch is done; the testbench compares |
| A program picks the weight to corrupt | Many weights meet a black pixel or vanish in rounding. In the review, 3 of 4 words tried changed no logit |
| The Verilator engine suite is built in 5 groups | One build needed more than 7 GB of RAM. The tests are the same, and QuestaSim still compiles one piece |
| A missing tool is a failure | A skipped check looks green, and nobody notices that it did not run |
| Both networks use one firmware image | It shows that the hardware and firmware are not built for one network. All sizes come from a table in the DTCM |
| Assertions report through one package | The same properties serve UVM and plain testbenches, so there is one copy to maintain |
| New operands after each K in the sweep | With old data left in the buffers, a LOAD that stops early could still look right |

## 7. Not run, not proven, open points

- **UVM** is outside the current goal (Bảo, 2027-01-01). `mac_env` has not run since the RTL changed, so its older results do not apply to this design.
- **Gated clock (D1):** the engine suite passed. The networks have no D1 run, and `check_all.py --d1` does not add D1 for the programs on Verilator.
- **Reset on `npu_top`:** the only case beyond the first release is the reset between two networks.
- **Another network** (face recognition) has not been run.
- **Synthesis, timing and power** were not studied.

| # | Open point | Owner |
|---|---|---|
| 1 | Run everything on QuestaSim at the final commit and keep the logs | Bảo |
| 2 | Task 5, then Task 6: `STORE_RESULT` from the core, and a negative test for A-SOC-2 | Tấn, then both |
| 3 | Review `docs/net_config.md`: use it for `sw/net` or ask for changes | Tấn |
| 4 | Decide W2-1, then test the illegal encodings | both |
| 5 | Place one core program above 1 KB in the ITCM | Tấn |
| 6 | Get a first green CI run, then show that one broken engine line turns it red | Bảo |
| 7 | Decide about D1. Proposal v2 drops clock gating, but `CLAUDE.md` still lists D0/D1 equivalence on MNIST as "never cut" | both |

## 8. Questions to be ready for

1. **You have no UVM. Where is your scoreboard?** In every testbench. Each one compares the design with a golden model, counts mismatches and turns any of them into `RESULT: FAIL`.
2. **How do you know the scoreboard would notice a bug?** Negative tests that must fail run every time, and two deliberate RTL bugs were caught.
3. **Is `npu_ref` really independent of the RTL?** Only partly, because both come from one reading of the spec. Hand values and the network logits from `golden_int8.py` are the second opinion.
4. **Line coverage was already 98 %. Why add the K sweep?** Coverage does not record which values were used. A counter that lost bit 6 passed every test, because no test used K between 68 and 1020.
5. **Why is merged coverage not 100 %?** What remains is illegal encodings, default arms, a forwarding path that looks unreachable, simulation code, and address bits that short programs never use.
6. **Why compare logits and not only accuracy?** With a corrupted weight all 4 images still got the right label, although 10 of 40 logits were wrong.
7. **Why does person_crop gain less from the engine than MNIST?** It produces about 25 times more results per image, and the core handles each one in software. The PPU is meant to remove that work.
8. **Can you say the NPU is fully verified?** No. The claim is: bit-exact on two networks and every legal K, in Verilator, D0, with `READ_RESULT` firmware. QuestaSim and `STORE_RESULT` from the core are missing.
