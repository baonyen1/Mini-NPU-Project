#!/usr/bin/env python3
"""Turns a firmware ELF into the two files that the memories read with $readmemh.

    python3 mkhex.py hello.elf build/hello --prefix riscv64-unknown-elf-

itcm.hex  .text, one 32-bit word per line, word 0 = address 0
dtcm.hex  .data (which link.ld gives the constants too) at 0x0005_0000, word 0x4000 of the DTCM. The rest of
          the upper half is filled with A5A5A5A5: real memory does not start at 0, and a variable that nobody
          initialised must not look right by accident. The lower half belongs to the network image.
"""
import argparse
import os
import struct
import subprocess
import sys
import tempfile

DATA_BASE, DTCM_BASE, HALF_WORDS = 0x00050000, 0x00040000, 16384
FILL = 0xA5A5A5A5


def section(objcopy, elf, name):
    """The bytes of one section as 32-bit little-endian words."""
    with tempfile.TemporaryDirectory() as d:
        out = os.path.join(d, 'bin')
        subprocess.run([objcopy, '-O', 'binary', '-j', name, elf, out], check=True)
        with open(out, 'rb') as f:
            raw = f.read()
    raw += b'\0' * (-len(raw) % 4)
    return list(struct.unpack(f'<{len(raw) // 4}I', raw))


def check_sections(objdump, elf):
    """Only .text and .data reach the hex files: stop if the program needs any other section in memory."""
    lines = subprocess.run([objdump, '-h', elf], check=True, capture_output=True, text=True).stdout.splitlines()
    for head, flags in zip(lines, lines[1:]):                       # two lines per section: "<idx> <name> <size> ...", flags
        name = head.split()[1:2]
        if 'ALLOC' in flags and name[0] not in ('.text', '.data', '.bss'):
            sys.exit(f'{elf}: section {name[0]} would not be loaded into any memory')


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('elf')
    ap.add_argument('out')
    ap.add_argument('--name', help='write <name>.itcm.hex instead of itcm.hex')
    ap.add_argument('--require-no-data', action='store_true', help='fail if the program has constants or '
                    'initialised variables, and write no dtcm.hex')
    ap.add_argument('--prefix', default='riscv64-unknown-elf-')
    a = ap.parse_args()
    check_sections(a.prefix + 'objdump', a.elf)
    text, data = (section(a.prefix + 'objcopy', a.elf, s) for s in ('.text', '.data'))
    if a.require_no_data and data:
        sys.exit(f'{a.elf}: {4 * len(data)} bytes of constants or initialised variables, none are allowed here')
    with open(os.path.join(a.out, f'{a.name}.itcm.hex' if a.name else 'itcm.hex'), 'w', newline='\n') as f:
        f.writelines(f'{w:08x}\n' for w in text)
    if not a.require_no_data:
        with open(os.path.join(a.out, 'dtcm.hex'), 'w', newline='\n') as f:
            f.write(f'@{(DATA_BASE - DTCM_BASE) // 4:x}\n')
            f.writelines(f'{w:08x}\n' for w in data + [FILL] * (HALF_WORDS - len(data)))
    print(f'{os.path.basename(a.elf)}: {len(text)} words of code, {len(data)} words of data')


if __name__ == '__main__':
    main()
