# Firmware build (Linux/WSL, needs riscv64-unknown-elf-gcc and python3).
#   make -C sw TEST=hello    sw/tests/hello -> sw/build/hello/{hello.elf,hello.dis,itcm.hex,dtcm.hex}
#   make -C sw test          every firmware test, simulated on npu_top with Verilator
#   make -C sw clean
RV_PREFIX ?= riscv64-unknown-elf-
CC        := $(RV_PREFIX)gcc
ARCH      := -march=rv32im_zicsr_zifencei_zbb -mabi=ilp32
CFLAGS    := $(ARCH) -std=gnu99 -O2 -Wall -Wextra -Werror -ffreestanding -fno-builtin -I.
# --no-relax: nothing sets gp, so no gp-relative addressing. -lgcc: helpers the compiler may call.
LDFLAGS   := -nostdlib -nostartfiles -Wl,-T,link.ld -Wl,--no-relax -Wl,--fatal-warnings
TEST      ?= hello
TESTS     := hello boot boot_fail npu_h_encodings npu_driver
COMMON    := crt0.S link.ld $(wildcard *.h)

.PHONY: all test clean
.SECONDARY:
all: build/$(TEST)/itcm.hex

build/%.elf: $(COMMON)
	mkdir -p $(@D)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ crt0.S tests/$(*F)/main.c -lgcc

define TEST_RULE
build/$(1)/$(1).elf: tests/$(1)/main.c
build/$(1)/itcm.hex: build/$(1)/$(1).elf tools/mkhex.py
	$(RV_PREFIX)objdump -d $$< > build/$(1)/$(1).dis
	python3 tools/mkhex.py $$< build/$(1) --prefix $(RV_PREFIX)
endef
$(foreach t,$(TESTS),$(eval $(call TEST_RULE,$(t))))

test: $(TESTS:%=build/%/itcm.hex)
	bash run_tests.sh verilator

clean:
	rm -rf build
