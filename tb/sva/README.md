# tb/sva

SVA assertion modules bound to the DUT (spec §10.6).

| File | What it holds |
|---|---|
| `npu_sva_pkg.sv` | how a failure is reported without UVM: a printed `SVA: FAIL <ID>` line and a counter that every testbench adds to its verdict |
| `mac_engine_sva.sv` | A-MAC-1..6 on the engine, with a cover per property |
| `mac_engine_bind.sv` | binds `mac_engine_sva` into every `mac_engine`; a testbench instantiates `mac_engine_bind` once. With `+define+SVA_UVM` it also binds the coverage probe of `mac_env` |
| `npu_top_sva.sv` | A-SOC-1 (no store into a buffer a queued LOAD reads) and A-SOC-2 (no access to the destination of a queued `STORE_RESULT`, no store to its parameters), and `npu_top_sva_bind` |

With `+define+SVA_UVM` (set in `tb/uvm/mac_env/mac_dv.f`) failures are `UVM_ERROR`. `tb/directed/prog/neg_war.S` breaks A-SOC-1 on purpose and must fail. A-SOC-2 has no such test yet: the core cannot issue `STORE_RESULT` before plan 2027-01-01, Task 5.

Verilator 5.020 has no `##1` in cover properties, so three covers are QuestaSim only.
