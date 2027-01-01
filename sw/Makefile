# Firmware build (Linux/WSL, needs riscv64-unknown-elf-gcc and python3).
#   make -C sw TEST=hello    sw/tests/hello -> sw/build/hello/{hello.elf,hello.dis,itcm.hex,dtcm.hex}
#   make -C sw net           sw/net -> sw/build/net/{read,cpu}.{elf,dis,itcm.hex}
#   make -C sw test          every firmware test, simulated on npu_top with Verilator
#   make -C sw clean
RV_PREFIX ?= riscv64-unknown-elf-
CC        := $(RV_PREFIX)gcc
HOSTCC    ?= gcc
ARCH      := -march=rv32im_zicsr_zifencei_zbb -mabi=ilp32
CFLAGS    := $(ARCH) -std=gnu99 -O2 -Wall -Wextra -Werror -ffreestanding -fno-builtin -I.
# --no-relax: nothing sets gp, so no gp-relative addressing. -lgcc: helpers the compiler may call.
LDFLAGS   := -nostdlib -nostartfiles -Wl,-T,link.ld -Wl,--no-relax -Wl,--fatal-warnings
TEST      ?= hello
TESTS     := hello boot boot_fail npu_h_encodings npu_driver
COMMON    := crt0.S link.ld $(wildcard *.h) build/flags

.PHONY: all net test clean FORCE
.SECONDARY:
all: build/$(TEST)/itcm.hex

# build/flags changes only when the compiler or its flags do, so that changing them rebuilds everything
build/flags: FORCE
	@mkdir -p build
	@echo '$(CC) $(CFLAGS) $(LDFLAGS) $(HOSTCC)' | cmp -s - $@ || echo '$(CC) $(CFLAGS) $(LDFLAGS) $(HOSTCC)' > $@

define TEST_RULE
build/$(1)/$(1).elf: tests/$(1)/main.c $(COMMON)
	mkdir -p $$(@D)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $$@ crt0.S $$< -lgcc
build/$(1)/itcm.hex: build/$(1)/$(1).elf tools/mkhex.py
	$(RV_PREFIX)objdump -d $$< > build/$(1)/$(1).dis
	python3 tools/mkhex.py $$< build/$(1) --prefix $(RV_PREFIX)
endef
$(foreach t,$(TESTS),$(eval $(call TEST_RULE,$(t))))

# ---- network firmware: one program in two variants: read uses the engine, cpu does not -------------------------------------
# It must fit in .text and .bss. The testbench loads the network over the whole DTCM, so constants or initial
# values of variables would be lost; --require-no-data stops the build if there are any.
VARIANTS := read cpu

build/net/%.elf: net/main.c net/net.h net/requant.h $(COMMON)
	mkdir -p $(@D)
	$(CC) $(CFLAGS) $(LDFLAGS) -DVARIANT_$(shell echo $* | tr a-z A-Z) -o $@ crt0.S net/main.c -lgcc

build/net/%.itcm.hex: build/net/%.elf tools/mkhex.py
	$(RV_PREFIX)objdump -d $< > build/net/$*.dis
	python3 tools/mkhex.py $< build/net --name $* --require-no-data --prefix $(RV_PREFIX)

net: $(VARIANTS:%=build/net/%.itcm.hex)

build/host/test_requant: tests/host/test_requant.c net/requant.h build/flags
	mkdir -p $(@D)
	$(HOSTCC) -std=gnu99 -O1 -Wall -Wextra -Werror -fsanitize=undefined -fno-sanitize-recover -o $@ $<

test: $(TESTS:%=build/%/itcm.hex) net build/host/test_requant
	bash run_tests.sh verilator

clean:
	rm -rf build
