# Mini-NPU: plan PPU và đo riêng từng mạng

> **Ai viết code:** các task không ghi **[support]** là phần được chấm. Hai bạn tự viết, hoặc cho phép Claude viết từng task (CLAUDE.md mục 1). Đánh dấu tiến độ bằng `- [ ]`.

**Mục tiêu:** engine có lệnh `STORE_RESULT` chạy qua PPU, và mỗi mạng (MNIST, person_crop) có một bộ số đo riêng trên RTL.

**Kiến trúc:** engine 4×4×4 giữ nguyên. PPU một làn nằm sau bộ tích lũy, đọc tham số và ghi kết quả qua port B của DTCM. Một firmware đọc bảng cấu hình trong DTCM để chạy mọi mạng.

**Công cụ:** SystemVerilog/Verilog, C99, Python 3 + numpy, Verilator, QuestaSim, `riscv-none-elf-gcc`.

**Spec:** `specs/2026-12-23-mini-npu-two-workloads.md` (mục 4, 5.1, 8) và `specs/2026-10-04-mini-npu-design.md`.

## Ràng buộc chung

- DTCM 128 KB, base `0x0004_0000`; mạng ở nửa dưới, `.data`/`.rodata`/`.bss`/stack từ `0x0005_0000`, `sp` = `0x0006_0000`.
- Engine 4×4×4, int8, bốn lệnh cũ: không đổi mã hóa, ngữ nghĩa hay số chu kỳ.
- `y = clamp((((acc + bias) mod 2^32) × M mod 2^32 + 2^(S−1)) >>> S, 0, 127)`, phép cộng làm tròn cũng mod 2^32.
- Mã C không chứa địa chỉ hay kích thước riêng của mạng nào.
- `main` luôn nộp được. PPU nằm trên nhánh `feat/ppu` cho đến khi qua Task 6. Quy định của repo là push thẳng `main`, nên hai bạn cần đồng ý ngoại lệ này.
- Không sửa file của track kia; không sửa giá trị kỳ vọng để test qua.

## Thứ tự và người làm

```
Task 1 (DTCM) ─┬─► Task 2 ─► Task 3 ─► Task 4 ─┐
               │             Task 5 (Tấn) ─────┴─► Task 6 (PPU trong npu_top) ─┐
               └─► Task 13 cũ (hello) ─► Task 8 ─► Task 9 ─────────────────────┴─► Task 10 (đo)
                              Task 7 ──────┘
```

| Task | Việc | Người | Cần PPU? |
|---|---|---|---|
| 1 | Áp dụng DTCM 128 KB | Bảo + Tấn | |
| 2 | `STORE_RESULT` trong `npu_ref` | Bảo | |
| 3 | `ppu.sv` chạy riêng | Bảo | |
| 4 | Port B ghi được, PPU vào `mac_engine` | Bảo | |
| 5 | Core đẩy lệnh mới; `rv_iss`, `rv32i_check` | Tấn | |
| 6 | Test hệ thống bằng assembly | Cả hai | có |
| 7 | `pack_weights.py` cho mọi mạng | Bảo | |
| 8 | Firmware chung | Tấn | chỉ bản C |
| 9 | Testbench chạy mạng | Bảo | |
| 10 | Đo từng mạng, xuất bảng **[support]** | Cả hai chạy | bản C |

Tasks 7, 8, 9 không chờ PPU: chúng cho ra W1, W8 và bản A, B trước.

## Tiến độ (cập nhật 2027-01-01)

Claude viết Task 2, 3, 4 theo yêu cầu của Bảo, trên nhánh `feat/ppu`. Báo cáo: `docs/reports/2027-01-01-ppu-store-result.md`.

| Task | Trạng thái |
|---|---|
| 1 | Code đã có trên nhánh; Bước 4 và 5 (QuestaSim) chưa chạy, Tấn chưa ký |
| 2 | Xong |
| 3 | Xong (Verilator) |
| 4 | RTL xong, test trực tiếp qua trên Verilator; **Bước 6 `mac_regress` chưa chạy** |
| 5 (Tấn) | Chưa bắt đầu. Bản vá tham khảo 4 dòng RTL đã chạy thử được, xem báo cáo |
| 7 | Xong |
| 9 | Xong trên Verilator, dùng firmware kiểm thử `tb/net/fw` |
| 8 (Tấn) | Claude viết bản A và B theo yêu cầu của Bảo, nhánh `feat/firmware`, plan `2027-01-01-mini-npu-firmware.md`; Tấn chưa review. Bản C chờ Task 5, 6 |
| 6, 10 | Chưa bắt đầu |

**Không chạy `tools/finish_task.*` khi đang ở `feat/ppu`:** script push thẳng lên `main`.

Xong mỗi task thì viết một báo cáo trong `docs/reports/` bằng documentation subagent (CLAUDE.md mục 9).

## Điểm cần soi khi review

1. **Đảo i và j:** kết quả đúng số nhưng sai chỗ. Bắt bằng dữ liệu không đối xứng (Task 2, 3, 4).
2. **Luật K áp nhầm cho `STORE_RESULT`:** địa chỉ tham số lớn hơn KMAX nên lệnh bị bỏ với `err_k` (Task 4).
3. **Lệnh lỗi vẫn ghi DTCM** (Task 2, 4).
4. **Lớp sau đọc dữ liệu cũ:** `LOAD_INPUT` ngay sau `STORE_RESULT` cùng địa chỉ (Task 4, 6).
5. **Dữ liệu sót giữa hai batch** (Task 9).

---

### Task 1: DTCM 128 KB

**File:** hai bản vá trong `Claude outputs/dtcm_128kb/`. Chép cả spec 2026-12-23 từ Project vào `docs/superpowers/specs/` trong cùng commit, vì hiện repo chưa có.

- [ ] **Bước 1:** Tấn đọc `2_phan_cua_Tan.patch`; cả hai ký D34 và phần đổi §6, §7.1.
- [ ] **Bước 2:** `git pull`, rồi áp dụng cả hai bản vá bằng một lệnh `git apply` (xem `HUONG_DAN.md`).
- [ ] **Bước 3:** `python tools/rv32i_check/run_all.py` → `total 1293, passed 1293`, `RESULT: PASS`.
- [ ] **Bước 4:** `bash sim/questa/run_npu_top.sh` và `bash sim/questa/run_mac_directed.sh` → mọi dòng `RESULT: PASS`.
- [ ] **Bước 5:** `python run.py --target mac_regress` → 0 lỗi. Phần này **chưa ai chạy** với kích thước mới.
- [ ] **Bước 6:** commit `feat(mem): DTCM 128 KB at 0x0004_0000 (D34)`.

### Task 2: `STORE_RESULT` trong `npu_ref`

**File:** sửa `model/c/npu_ref.h`, `model/c/npu_ref.c`, `model/c/tests/test_npu_ref.c`.

**Giao tiếp tạo ra:**
```c
enum { ..., NPU_OP_ILLEGAL = 3, NPU_OP_STR = 4 };
#define NPU_ST_ERR_PARAM (1u << 12)      /* thêm vào NPU_ERR_MASK */
void npu_ref_cmd(uint32_t op, uint32_t addr, uint32_t k, uint32_t clr);
/* op = NPU_OP_STR: addr = địa chỉ đích, k = địa chỉ khối tham số, clr bỏ qua */
```

- [x] **Bước 1: viết test hỏng.** Tên và điều phải đúng:
  - `test_str_layout`: 16 acc khác nhau, `bias` = {10, 20, 30, 40}, M = 1, S = 1; byte `4j + i` = `clamp((acc[i][j] + bias[i] + 1) >> 1, 0, 127)`.
  - `test_str_mnist_values`: M = 768, S = 20: 100000 → 73; −50000 → 0; 200000 → 127.
  - `test_str_wrap`: `acc + bias` và tích đều tràn 2^32; so với giá trị tính tay bằng `uint32_t`.
  - `test_str_errors`: đích lệch 4 → `ERR_ALIGN`; tham số lệch 4 → `ERR_ALIGN`; đích ở byte cuối + 1 → `ERR_ADDR`; tham số ở quad cuối (chỉ còn 16 byte) → `ERR_ADDR`; S = 0 và S = 32 → `ERR_PARAM`. Mỗi ca: đúng một bit lỗi, toàn DTCM không đổi.
  - `test_str_keeps_acc`: `npu_ref_read(0..15)` trước và sau giống nhau.
- [x] **Bước 2:** `make -C model/c test` → hỏng vì chưa có `NPU_OP_STR`.
- [x] **Bước 3:** cài đặt. Tính bằng `uint32_t`, chỉ dịch số học ở bước cuối. Nhánh `STR` phải đứng **trước** các luật về K.
- [x] **Bước 4:** `make -C model/c test` → `npu_ref: all tests passed`.
- [x] **Bước 5:** thêm `test_store_result_matches_golden` vào `model/py/tests/test_golden_int8.py`: 10.000 bộ (acc, bias, M, S) ngẫu nhiên có seed, trong phạm vi `find_ms` cho phép, so với `golden_int8.requant`. Chạy `python -m pytest model/py/tests -v` → PASS.
- [x] **Bước 6:** commit `feat(model): STORE_RESULT in npu_ref`.

### Task 3: `ppu.sv` chạy riêng

**File:** tạo `rtl/npu/ppu.sv`, `tb/directed/ppu_tb.sv`; thêm `test_ppu` vào `sim/verilator/Makefile`, `ppu.sv` vào `rtl/rtl.f`.

**Giao tiếp tạo ra:**
```
module ppu (
  input  logic clk, rst_n,
  input  logic start,                  // 1 chu kỳ; các ngõ vào dưới giữ nguyên đến done
  input  logic [15:0][31:0] acc,       // acc[4*i + j]
  input  logic [3:0][31:0]  bias,
  input  logic [31:0] m,
  input  logic [4:0]  s,               // 1..31, engine đã kiểm
  output logic done,                   // 1 chu kỳ, quad hợp lệ cùng lúc
  output logic [127:0] quad            // byte 4j + i
);
```

- [x] **Bước 1: viết test hỏng.** `ppu_tb` gọi `npu_ref` qua DPI làm golden:
  - 10.000 vector ngẫu nhiên có seed, S đều trong 1..31.
  - Ca biên: kết quả âm, đúng 127, vượt 127, đúng nửa đơn vị làm tròn, S = 1, S = 31, tích tràn.
  - Hai lệnh liền nhau: `start` ngay sau `done`.
  - `done` đến trong 24 chu kỳ kể từ `start`.
- [x] **Bước 2:** chạy `make -C sim/verilator test_ppu` → hỏng vì thiếu module.
- [x] **Bước 3:** viết `ppu.sv`: một bộ nhân 32 bit, pipeline theo spec 8.4.
- [x] **Bước 4:** `RESULT: PASS`; `verilator --lint-only -Wall` không có cảnh báo mới.
- [x] **Bước 5:** commit `feat(npu): single-lane post-processing unit`.

### Task 4: PPU trong `mac_engine`, port B ghi được

**File:** sửa `rtl/top/npu_pkg.sv`, `rtl/npu/mac_engine.sv`, `rtl/mem/dtcm_dp.sv`, `rtl/top/npu_top.sv`, `tb/directed/{mac_engine_tb,dtcm_dp_tb,dtcm_model,npu_top_chk}.sv`, `tb/sva/mac_engine_sva.sv`, `tb/uvm/mac_env/mac_cmd_if.sv` (chỉ độ rộng), `docs/mac_engine.md`.

**Giao tiếp tạo ra:** `npu_op_e` rộng 3 bit, `OP_STR = 3'd4`; `ST_ERR_PARAM = 12`; `mac_engine` thêm `output logic b_we`, `output logic [127:0] b_wdata`; `dtcm_dp` thêm hai ngõ vào cùng tên.

- [x] **Bước 1: viết test hỏng.**
  - `dtcm_dp_tb`: port B ghi quad rồi port A đọc đủ 4 word; port A ghi word khác trong cùng chu kỳ không bị mất.
  - `mac_engine_tb`: `t_str_layout`, `t_str_errors`, `t_str_keeps_acc` (như Task 2); `t_str_param_addr_not_k` (tham số ở `DTCM_BASE + 0x800` không gây `err_k`); `t_str_then_ldi` (LDI đọc đúng quad vừa ghi, hai lệnh liền nhau trong FIFO); `t_str_latency` (≤ 32 chu kỳ); 500 lệnh trộn ngẫu nhiên so với `npu_ref`, so cả nội dung DTCM.
- [x] **Bước 2:** `make -C sim/verilator test_dtcm_dp test_mac_engine` → hỏng.
- [x] **Bước 3:** cài đặt. FSM thêm các trạng thái đọc tham số, chờ PPU, ghi. Mở rộng `ERR_W` và `ST_ERR_MASK` cho bit 12.
- [x] **Bước 4:** thêm assertion: không có `b_we` cùng lúc với một lần đọc port B; `b_we` chỉ ở trạng thái ghi; `STORE_RESULT` về IDLE trong 32 chu kỳ. Assertion A-MAC-3 và A-MAC-5 phải nói rõ chúng áp dụng cho lệnh nào.
- [x] **Bước 5:** 21 test cũ và test mới đều PASS, `t_latency` của lệnh cũ không đổi.
- [ ] **Bước 6:** `python run.py --target mac_regress` → 0 lỗi cho bốn lệnh cũ.
- [x] **Bước 7:** commit `feat(npu): STORE_RESULT through the PPU`.

### Task 5: core và model của core (Tấn)

**File:** sửa `rtl/core/RISC_V_Top.v`, `rtl/core/StageMemory/StageMemory_Top.v`, `rtl/top/{npu_stub,core_tb_top,npu_top}.sv`, `tb/directed/npu_top_chk.sv`, `model/c/rv_iss.c/.h`, `model/c/tests/test_rv_iss.c`, `tools/rv32i_check/{run,tests_custom,test_refiss}.py`, `docs/core_isa.md`.

**Giao tiếp:** `cmd_op` rộng 3 bit. funct3 `100` → `cmd_op` = 4, `cmd_addr` = rs1, `cmd_k` = rs2. funct3 `101`, `110`, `111` → `cmd_op` = 3.

- [ ] **Bước 1:** đổi kỳ vọng của funct3 `100` theo spec 8.3 trong các test (đây là đổi spec, không phải nới test), thêm `custom_store_result_push` và test hazard: `rs1`, `rs2` vừa được tính ở 1, 2, 3 lệnh trước và ngay sau một lệnh load.
- [ ] **Bước 2:** `python tools/rv32i_check/run_all.py` → các test đó hỏng.
- [ ] **Bước 3:** cài đặt. `Control.v` và `Hazard_Unit.v` dự kiến không phải sửa.
  - **Bẫy:** dây `cmd_op` trong `npu_top.sv` và cổng `cmd_op`, thanh ghi `p_op` trong `npu_top_chk.sv` vẫn rộng 2 bit. Nếu chỉ mở rộng core, mã 4 bị cắt thành 0, tức là `LOAD_WEIGHT`. Đổi cả ba sang `CMD_OP_W` và bỏ phép ép kiểu ở `u_mac_engine`.
  - Trong `core_tb_top.sv`, nối `b_we` và `b_wdata` của `dtcm_dp` về 0.
- [ ] **Bước 4:** `run_all.py`, `make -C model/c test`, `make -C model/c xcheck` → PASS.
- [ ] **Bước 5:** commit `feat(core): push STORE_RESULT`.

### Task 6: `STORE_RESULT` trong `npu_top`

**File:** tạo `tb/directed/prog/t_store_result.S`; sửa `t_errors.S` (ca ILLEGAL dùng funct3 `101`), `common.inc` (macro `NPU_STR dst, par`).

- [ ] **Bước 1:** viết `t_store_result`: tính một tile, `STORE_RESULT`, `LOAD_INPUT` từ chính địa chỉ đích, `COMPUTE`, `READ_RESULT`; so 16 byte và 16 acc với giá trị tính sẵn; `npu_status` không có lỗi.
- [ ] **Bước 2:** `bash sim/questa/run_npu_top.sh` → mọi chương trình `RESULT: PASS`, chu kỳ của test cũ không đổi.
- [ ] **Bước 3:** gộp `feat/ppu` vào `main`, commit `test(top): STORE_RESULT end to end`.

### Task 7: `pack_weights.py` cho mọi mạng

**File:** tạo `model/py/pack_weights.py`, `model/py/tests/test_pack.py`, `model/py/export_person/` (chép từ `person_crop/export/`), `docs/net_config.md`.

**Bảng cấu hình (đề xuất, hai bạn chốt):** mọi trường là `uint32` little-endian, ở đầu DTCM.

| Offset | Trường |
|---|---|
| 0, 4, 8, 12 | `magic` = `0x4E505531`, `n_layers`, `logit_addr`, `mailbox` |
| 16 + 32n | lớp n: `P`, `K`, `n_out`, `w_addr`, `par_addr`, `in_addr`, `out_addr`, `flags` (bit 0 = lớp cuối, giữ int32) |

Bảng 5 lớp dài 176 byte, vừa vùng 256 byte. Khối tham số 32 byte mỗi tile theo spec 8.3; lớp cuối đặt M = S = 0 và firmware chỉ dùng bias.

**Lệnh:** `python model/py/pack_weights.py --net {mnist,person} --out build/<net>/` → `dtcm.hex` (batch 0 đã nạp), `x_batches.hex`, `golden.hex`, `labels.hex`, `meta.hex`, `net.json` (địa chỉ, số MAC, SHA-256 của bộ export).

- [x] **Bước 1: viết test hỏng:** `test_roundtrip` (đọc ngược `dtcm.hex` ra đúng trọng số); `test_alignment` (mọi địa chỉ chia hết 16); `test_no_overlap`; `test_fits_lower_half` (≤ 65.536 byte); `test_images_match_the_export` (thay cho `test_person_patch_order`: `.npz` đã lưu sẵn theo thứ tự Z nên không dựng lại được từ ảnh); `test_npu_ref_forward` (chạy ảnh batch 0 qua `npu_ref` bằng chính `dtcm.hex`, logit khớp golden, cho cả hai mạng).
- [x] **Bước 2:** `python -m pytest model/py/tests -v` → hỏng. **Bước 3:** cài đặt. **Bước 4:** PASS.
- [x] **Bước 5:** commit `feat(model): pack any network into a DTCM image`.

### Task 8: firmware chung (Tấn)

**Cần trước:** Task 13 của plan Phase 2 (`crt0.S`, `link.ld`, `npu.h`, `sim.h`, `hello`), với địa chỉ mới và **`.rodata` trong DTCM**.

**File:** tạo `sw/net/main.c`, `sw/net/net.h` (struct của Task 7), `sw/net/requant.h`; sửa `sw/npu.h` (thêm `npu_store(dst, par)`, funct3 `100`, có clobber `"memory"`), `sw/Makefile`.

**Ba bản, chọn lúc biên dịch:** `VARIANT=cpu` (A), `VARIANT=read` (B), `VARIANT=ppu` (C). Vòng lặp lớp, tile, vị trí dùng chung; chỉ phần tính một tile khác nhau.

- [ ] **Bước 1:** test host cho `requant()` với vector từ `golden_int8`, gồm cả ca biên của Task 3 → hỏng, rồi cài đặt, rồi PASS.
- [ ] **Bước 2:** viết bản B. Mỗi batch: đọc `mcycle` và `npu_busy_cyc`, chạy mạng, đọc lại, ghi hai hiệu số vào vùng `.data`, in ra bằng `sim_putc`, ghi `BATCH_DONE`, chờ `mailbox`.
- [ ] **Bước 3:** chạy một batch MNIST bằng Task 9 → 48 logit khớp. **Đây là mốc quan trọng nhất của plan.**
- [ ] **Bước 4:** viết bản A, rồi bản C sau Task 6. Cùng logit ở cả ba bản.
- [ ] **Bước 5:** `grep -nE "784|0x0004" sw/net/*.c` không có kết quả. Commit `feat(sw): table-driven network firmware`.

### Task 9: testbench chạy mạng

**File:** `tb/net/npu_net_tb.sv`, `tb/net/run_nets.sh`, firmware kiểm thử `tb/net/fw/`.

**Giao tiếp:** `+ITCM`, `+NET0=<dir>`, `+NET1=<dir>`, `+N_BATCH=<n>`, `+ORDER_SEED=<n>` (tùy chọn). Khi có `BATCH_DONE`: đọc logit bằng backdoor, so với `golden.hex`, nạp batch kế tiếp từ `x_batches.hex`, ghi `mailbox` = 1, hoặc 2 sau batch cuối. Mỗi mạng in một dòng `NET … mismatches=… cycles_per_batch=… busy_per_batch=…`.

- [x] **Bước 1:** test âm: sửa một byte trọng số trong bản sao `dtcm.hex` → testbench phải báo FAIL. Test này chứng minh phép so có tác dụng.
- [x] **Bước 2:** MNIST 1 batch, rồi 1.000 ảnh (250 batch) → `RESULT: PASS` (W1).
- [x] **Bước 3:** person_crop 100 ảnh (25 batch) → `RESULT: PASS` (W8).
- [x] **Bước 4:** đảo thứ tự batch → logit từng ảnh không đổi.
- [x] **Bước 5:** MNIST, reset, nạp person_crop trong cùng một lần mô phỏng → vẫn khớp.
- [x] **Bước 6:** commit `test(top): run a whole network against the golden logits`.

### Task 10: đo từng mạng **[support]**

**File:** tạo `tools/measure_nets.py`; kết quả ở `docs/results/<net>.md` và `docs/results/nets.csv`.

**Lệnh:** `python tools/measure_nets.py --net person --variants cpu,read,ppu`

| Mạng | A (cpu) | B (read) | C (ppu) |
|---|---|---|---|
| MNIST | 100 ảnh | 1.000 ảnh | 1.000 ảnh |
| person_crop | 4 ảnh | 100 ảnh | 100 ảnh |

- [ ] **Bước 1:** script chạy từng cặp (mạng, bản) thành một lần mô phỏng riêng; dừng và báo lỗi nếu có logit lệch, không ghi số.
- [ ] **Bước 2:** tính các số ở spec 5.1. MAC mỗi ảnh: MNIST 52.544, person_crop 251.936.
- [ ] **Bước 3:** kiểm W3: SHA-256 của `itcm.hex` và mã commit RTL giống nhau giữa hai mạng trong cùng một bản.
- [ ] **Bước 4:** mỗi file kết quả ghi: số ảnh, commit, seed, phiên bản mô phỏng, và câu "không tính thời gian nạp ảnh bằng backdoor".
- [ ] **Bước 5:** commit `data: per-network cycle measurements`.

## Chưa nằm trong plan này

- Mạng khuôn mặt (O10) và lịch mới (O11): chờ chốt. Khi có trọng số khuôn mặt, chỉ cần thêm `--net face` ở Task 7 và một dòng ở Task 10.
