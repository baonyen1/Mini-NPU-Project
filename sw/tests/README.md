# sw/tests

Run by `make -C sw test` (`sw/run_tests.sh`), which also runs the network firmware.

| Test | What it shows |
|---|---|
| `hello` | a C program starts, reads a constant and prints it |
| `boot` | `main` finds initialised variables, constants, zeroed `.bss` and a valid stack |
| `boot_fail` | a non-zero return value of `main` ends in FAIL |
| `npu_h_encodings` | the wrappers of `npu.h` compile to the instruction words of spec §6.1, and gcc neither drops nor moves a READ_RESULT (`sw/tools/check_insn.py`) |
| `npu_driver` | the driver on the real engine, against results worked out by hand, and the error bits for K, alignment and address |
| `host/` | `requant.h` on the PC against `golden_int8.requant` |
