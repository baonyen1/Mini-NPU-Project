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


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('elf')
    ap.add_argument('out')
    ap.add_argument('--prefix', default='riscv64-unknown-elf-')
    a = ap.parse_args()
    text, data = (section(a.prefix + 'objcopy', a.elf, s) for s in ('.text', '.data'))
    with open(os.path.join(a.out, 'itcm.hex'), 'w', newline='\n') as f:
        f.writelines(f'{w:08x}\n' for w in text)
    with open(os.path.join(a.out, 'dtcm.hex'), 'w', newline='\n') as f:
        f.write(f'@{(DATA_BASE - DTCM_BASE) // 4:x}\n')
        f.writelines(f'{w:08x}\n' for w in data + [FILL] * (HALF_WORDS - len(data)))
    print(f'{os.path.basename(a.elf)}: {len(text)} words of code, {len(data)} words of data')


if __name__ == '__main__':
    main()
