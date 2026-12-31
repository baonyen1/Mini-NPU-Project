#!/usr/bin/env bash
# Builds the network firmware variants into <variant>.itcm.hex (one 32-bit word per line, word 0 = address 0).
# Needs riscv64-unknown-elf-gcc (Ubuntu: gcc-riscv64-unknown-elf); run it after editing main.c, net.h,
# crt0.S or link.ld. The hex files are committed, so a simulation needs no RISC-V compiler. ELF and listings: out/ (ignored).
set -euo pipefail
cd "$(dirname "$0")"
P=${RV_PREFIX:-riscv64-unknown-elf-}
mkdir -p out
for v in read cpu ppu; do
    "${P}gcc" -march=rv32im_zicsr_zifencei_zbb -mabi=ilp32 -O2 -Wall -Wextra -Werror -std=gnu99 \
        -ffreestanding -fno-builtin -nostdlib -nostartfiles -Wl,-T,link.ld -Wl,--no-relax \
        "-DVARIANT_${v^^}" -o "out/$v.elf" crt0.S main.c
    # Everything must be in .text: the DTCM image is the network alone, the same for every variant.
    if "${P}objdump" -h "out/$v.elf" | awk '$2 ~ /^\.(data|rodata|sdata|srodata|bss|sbss)/ && $3 != "00000000"' | grep .; then
        echo "build.sh: $v has a data section" >&2; exit 1
    fi
    "${P}nm" "out/$v.elf" | grep -qi "^00000000 t _start$" || { echo "build.sh: $v: _start is not at 0" >&2; exit 1; }
    "${P}objdump" -d "out/$v.elf" > "out/$v.dis"
    "${P}objcopy" -O binary -j .text "out/$v.elf" "out/$v.bin"
    od -An -v -t x4 -w4 --endian=little "out/$v.bin" | tr -d ' ' > "$v.itcm.hex"
    echo "$v: $(wc -l < "$v.itcm.hex") words"
done
