# sw: firmware

Bare-metal C for the RV32 core: it runs MNIST and person_crop on the MAC engine, or on the core alone.

| Layer | File | What it does |
|---|---|---|
| Boot | `crt0.S` | stack, zero `.bss`, call `main`, turn its return value into PASS or FAIL |
| | `link.ld` | which part of the program goes to which memory |
| Driver | `npu.h` | one function per engine instruction, error bits |
| | `csr.h` | cycle, instruction and engine-busy counters |
| | `sim.h` | testbench: print, end of a batch |
| Network | `net/net.h` | the table that describes a network (`docs/net_config.md`) |
| | `net/requant.h` | int32 sum to the 0..127 input of the next layer |
| | `net/main.c` | every batch, layer, tile and position |

## Build and test

On Linux or WSL, with `gcc-riscv64-unknown-elf`, `verilator`, `gcc`, `python3-numpy`:

```bash
make -C sw test              # builds everything, runs it on npu_top; last line: SW TESTS: PASS
make -C sw net               # sw/build/net/{read,cpu}.itcm.hex
make -C sw TEST=hello        # one test program of sw/tests
```

Changing a flag on the command line (`make -C sw net CFLAGS="..."`) or in the Makefile rebuilds everything. Logs are in `sw/build/logs`.

`read` uses the engine and fetches every sum with READ_RESULT. `cpu` uses the core only and is the reference for the speed-up. There is no variant with STORE_RESULT yet: the core cannot issue it (plan 2027-01-01 PPU, Task 5).

## Rules

- Constants and variables go to the DTCM: the core reads 0 from the ITCM.
- Network firmware has no constants or initialised variables, because the testbench loads the network over the whole DTCM. The build stops if there are any.
- Only `npu_read` waits for the engine. Do not overwrite a buffer that a LOAD still has to read.

`smoke/t.S` is the input of the toolchain check of week 1 (`docs/smoke/results.md`, S5).
