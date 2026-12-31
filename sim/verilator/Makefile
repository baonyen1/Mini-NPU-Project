# Verilator targets (run under Linux or WSL; Verilator is not installed natively on Windows).
#   make lint             -Wall lint of the engine-side RTL: dtcm_dp, cmd_fifo, and mac_engine (with rtl/prim) in D0 and D1
#   make test_dtcm_dp     build tb/directed/dtcm_dp_tb.sv and run it twice:
#                         once with an empty memory, once with the +DTCM backdoor fixture
#   make test_cmd_fifo    build tb/directed/cmd_fifo_tb.sv (Task 11 stage 1) and run it at DEPTH 8 and 5
#   make test_ppu         build tb/directed/ppu_tb.sv (rtl/npu/ppu.sv alone against npu_ref) and run it
#   make test_mac_engine  build tb/directed/mac_engine_tb.sv with the npu_ref DPI model and run all tests (D0).
#                         The suite is built in five groups (run_mac_d0_A .. run_mac_d0_E), one after the
#                         other, because one build of everything runs out of memory with 7 GB of RAM.
#                         MAC_ARGS="+SEEDS=200" is passed to the simulation.
#   make test_npu_top     the assembly programs of tb/directed/prog on npu_top
#   make test_nets        MNIST and person_crop on npu_top against the golden logits (tb/net/run_nets.sh)
#   make test_mac_engine_d1  the same suite against D1 (GATING_EN = 1)
#                         (QuestaSim runs the suite in one piece: sim/questa/run_mac_directed.sh)
VERILATOR ?= verilator
ROOT      := ../..
PKG       := $(ROOT)/rtl/top/npu_pkg.sv
DTCM      := $(ROOT)/rtl/mem/dtcm_dp.sv
TB        := $(ROOT)/tb/directed/dtcm_dp_tb.sv
FIXTURE   := $(ROOT)/tb/directed/dtcm_init.hex
FIFO      := $(ROOT)/rtl/npu/cmd_fifo.sv
FIFO_TB   := $(ROOT)/tb/directed/cmd_fifo_tb.sv
ENGINE    := $(ROOT)/rtl/prim/npu_clk_gate.sv $(FIFO) $(ROOT)/rtl/npu/pe_array.sv $(ROOT)/rtl/npu/ppu.sv $(ROOT)/rtl/npu/mac_engine.sv
SVA       := $(ROOT)/tb/sva/npu_sva_pkg.sv $(ROOT)/tb/sva/mac_engine_sva.sv $(ROOT)/tb/sva/mac_engine_bind.sv
MAC_TB    := $(SVA) $(ROOT)/tb/uvm/common/npu_dpi_pkg.sv $(ROOT)/tb/directed/dtcm_model.sv $(ROOT)/tb/directed/mac_engine_tb.sv
PPU       := $(ROOT)/rtl/npu/ppu.sv
PPU_TB    := $(ROOT)/tb/uvm/common/npu_dpi_pkg.sv $(ROOT)/tb/directed/ppu_tb.sv
NPU_REF   := $(ROOT)/model/c/npu_ref.c
BUILD     := build

.PHONY: lint test_dtcm_dp test_cmd_fifo test_ppu test_mac_engine test_mac_engine_d1 test_npu_top test_nets clean
.SECONDARY:

lint:
	$(VERILATOR) --lint-only -Wall --top-module dtcm_dp $(PKG) $(DTCM)
	$(VERILATOR) --lint-only -Wall --top-module cmd_fifo $(PKG) $(FIFO)
	$(VERILATOR) --lint-only -Wall --top-module ppu $(PKG) $(PPU)
	$(VERILATOR) --lint-only -Wall --top-module mac_engine $(PKG) $(ENGINE)
	$(VERILATOR) --lint-only -Wall --top-module mac_engine -GGATING_EN="1'b1" $(PKG) $(ENGINE)

test_dtcm_dp: $(BUILD)/dtcm_tb/Vdtcm_dp_tb
	./$(BUILD)/dtcm_tb/Vdtcm_dp_tb
	./$(BUILD)/dtcm_tb/Vdtcm_dp_tb +DTCM=$(FIXTURE)

$(BUILD)/dtcm_tb/Vdtcm_dp_tb: $(PKG) $(DTCM) $(TB)
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing -Wall --top-module dtcm_dp_tb --Mdir $(BUILD)/dtcm_tb $(PKG) $(DTCM) $(TB)

test_cmd_fifo: $(BUILD)/fifo_tb/Vcmd_fifo_tb $(BUILD)/fifo_tb5/Vcmd_fifo_tb
	./$(BUILD)/fifo_tb/Vcmd_fifo_tb
	./$(BUILD)/fifo_tb5/Vcmd_fifo_tb

$(BUILD)/fifo_tb/Vcmd_fifo_tb: $(PKG) $(FIFO) $(FIFO_TB)
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing -Wall --top-module cmd_fifo_tb --Mdir $(BUILD)/fifo_tb $(PKG) $(FIFO) $(FIFO_TB)

# the same test at a depth that is not a power of two (see the header of cmd_fifo_tb.sv)
$(BUILD)/fifo_tb5/Vcmd_fifo_tb: $(PKG) $(FIFO) $(FIFO_TB)
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing -Wall -GDEPTH=5 --top-module cmd_fifo_tb --Mdir $(BUILD)/fifo_tb5 $(PKG) $(FIFO) $(FIFO_TB)

test_ppu: $(BUILD)/ppu_tb/Vppu_tb
	./$(BUILD)/ppu_tb/Vppu_tb

$(BUILD)/ppu_tb/Vppu_tb: $(PKG) $(PPU) $(PPU_TB) $(BUILD)/npu_ref_c.o
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing -Wall --top-module ppu_tb --Mdir $(BUILD)/ppu_tb \
	    $(PKG) $(PPU) $(PPU_TB) $(abspath $(BUILD)/npu_ref_c.o)

MAC_GROUPS := A B C D E

test_mac_engine: $(MAC_GROUPS:%=run_mac_d0_%)
	@echo "mac_engine_tb D0: all groups PASS"

test_mac_engine_d1: $(MAC_GROUPS:%=run_mac_d1_%)
	@echo "mac_engine_tb D1: all groups PASS"

run_mac_d0_%: $(BUILD)/mac_tb_d0_%/Vmac_engine_tb
	./$< $(MAC_ARGS)

run_mac_d1_%: $(BUILD)/mac_tb_d1_%/Vmac_engine_tb
	./$< $(MAC_ARGS)

# npu_ref.c is C: compiled by Verilator's make it would go through g++, the DPI symbols would get C++
# names and the link fails, so it is built with gcc and handed over as an object file. -O0 on the
# generated C++ shortens the build; the test is short, so speed does not matter.
$(BUILD)/npu_ref_c.o: $(NPU_REF) $(ROOT)/model/c/npu_ref.h
	mkdir -p $(BUILD)
	$(CC) -std=c99 -O1 -c -I$(ROOT)/model/c -o $@ $(NPU_REF)

$(BUILD)/mac_tb_d0_%/Vmac_engine_tb: $(PKG) $(ENGINE) $(MAC_TB) $(BUILD)/npu_ref_c.o
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing --assert -Wall -j 2 --output-split 1500 -GGATING_EN="1'b0" \
	    +define+TB_SPLIT +define+TB_GROUP_$* \
	    -MAKEFLAGS "OPT_FAST=-O0 OPT_SLOW=-O0 OPT_GLOBAL=-O0" --top-module mac_engine_tb --Mdir $(BUILD)/mac_tb_d0_$* \
	    $(PKG) $(ENGINE) $(MAC_TB) $(abspath $(BUILD)/npu_ref_c.o)

# D1: the same testbench with GATING_EN = 1 (the testbench parameter reaches mac_engine and its npu_clk_gate)
$(BUILD)/mac_tb_d1_%/Vmac_engine_tb: $(PKG) $(ENGINE) $(MAC_TB) $(BUILD)/npu_ref_c.o
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing --assert -Wall -j 2 --output-split 1500 -GGATING_EN="1'b1" \
	    +define+TB_SPLIT +define+TB_GROUP_$* \
	    -MAKEFLAGS "OPT_FAST=-O0 OPT_SLOW=-O0 OPT_GLOBAL=-O0" --top-module mac_engine_tb --Mdir $(BUILD)/mac_tb_d1_$* \
	    $(PKG) $(ENGINE) $(MAC_TB) $(abspath $(BUILD)/npu_ref_c.o)

# ---- npu_top: the directed programs of tb/directed/prog, with the assertions of tb/sva ----------------
# t_*: must end in RESULT: PASS. neg_*: assertion self-tests, must end in RESULT: FAIL with A-SOC-1 only.
TOP_TB    := $(SVA) $(ROOT)/tb/sva/npu_top_sva.sv $(ROOT)/tb/directed/npu_top_tb.sv $(ROOT)/tb/directed/npu_top_chk.sv
RTL       := $(PKG) $(DTCM) $(ENGINE) $(ROOT)/rtl/mem/itcm.sv $(wildcard $(ROOT)/rtl/core/*.v $(ROOT)/rtl/core/*/*.v) $(ROOT)/rtl/top/npu_top.sv

test_npu_top: $(BUILD)/top_tb/Vnpu_top_tb
	bash run_programs.sh ./$<

$(BUILD)/top_tb/Vnpu_top_tb: $(RTL) $(TOP_TB) $(ROOT)/rtl/rtl.f
	mkdir -p $(BUILD)
	cd $(ROOT) && $(VERILATOR) --binary --timing --assert -Wno-fatal -Wno-lint -j 2 \
	    -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" --top-module npu_top_tb --Mdir sim/verilator/$(BUILD)/top_tb \
	    -f rtl/rtl.f $(patsubst $(ROOT)/%,%,$(TOP_TB))

# ---- whole networks on npu_top (tb/net): one build, the runs are in tb/net/run_nets.sh---------------------
NET_TB    := $(SVA) $(ROOT)/tb/sva/npu_top_sva.sv $(ROOT)/tb/net/npu_net_tb.sv $(ROOT)/tb/directed/npu_top_chk.sv

test_nets:
	bash $(ROOT)/tb/net/run_nets.sh verilator

$(BUILD)/net_tb/Vnpu_net_tb: $(RTL) $(NET_TB) $(ROOT)/rtl/rtl.f
	mkdir -p $(BUILD)
	cd $(ROOT) && $(VERILATOR) --binary --timing --assert -O3 -Wno-fatal -Wno-lint -j 2 \
	    -MAKEFLAGS "OPT_FAST=-O2 OPT_SLOW=-O0" --top-module npu_net_tb --Mdir sim/verilator/$(BUILD)/net_tb \
	    -f rtl/rtl.f $(patsubst $(ROOT)/%,%,$(NET_TB))

clean:
	rm -rf $(BUILD)
