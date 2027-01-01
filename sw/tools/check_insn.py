#!/usr/bin/env python3
"""Checks the machine code behind npu.h (spec 6.1): python3 check_insn.py npu_h_encodings.dis

1. Each wrapper must become exactly the instruction word of the spec.
2. The compiler must not merge two READ_RESULT of the same index, and must not move a store in front of a
   READ_RESULT. Both are legal optimisations if npu_read is not declared volatile with a "memory" clobber;
   the program would then read old results or overwrite a buffer that the engine still reads.
"""
import re
import sys

WORDS = {                                  # a0 = first argument, a1 = second
    'f_load_w':      0x00B5000B,           # funct3 000, rs1 = a0, rs2 = a1, rd = x0
    'f_load_i':      0x00B5100B,           # funct3 001
    'f_compute_add': 0x0005200B,           # funct3 010, funct7 = 0
    'f_compute_clr': 0x0205200B,           # funct3 010, funct7 = 1
    'f_read':        0x0005350B,           # funct3 011, rd = a0
}
ORDER = {
    'two_reads':       ['COMPUTE', 'READ_RESULT', 'COMPUTE', 'READ_RESULT'],
    'read_then_store': ['LOAD_WEIGHT', 'READ_RESULT', 'store'],
}
CUSTOM = {0: 'LOAD_WEIGHT', 1: 'LOAD_INPUT', 2: 'COMPUTE', 3: 'READ_RESULT'}


def functions(path):
    """{function name: [instruction words]} from an objdump -d listing."""
    out, name = {}, None
    with open(path) as f:
        for line in f:
            if m := re.match(r'[0-9a-f]+ <(\w+)>:', line):
                name = m[1]
                out[name] = []
            elif name and (m := re.match(r'\s+[0-9a-f]+:\s+([0-9a-f]{8})\s', line)):
                out[name].append(int(m[1], 16))
    return out


def kind(word):
    if word & 0x7F == 0x0B:
        return CUSTOM.get(word >> 12 & 7, 'reserved')
    return 'store' if word & 0x7F == 0x23 else None


def main():
    code, bad = functions(sys.argv[1]), 0
    for name, want in WORDS.items():
        got = [w for w in code.get(name, []) if kind(w) not in (None, 'store')]
        if got != [want]:
            bad += 1
            print(f"{name}: expected {want:08x}, found {' '.join(f'{w:08x}' for w in got) or 'nothing'}")
    for name, want in ORDER.items():
        got = [k for w in code.get(name, []) if (k := kind(w))]
        if got != want:
            bad += 1
            print(f"{name}: expected {' -> '.join(want)}, found {' -> '.join(got) or 'nothing'}")
    print(f'check_insn: {len(WORDS) + len(ORDER) - bad} of {len(WORDS) + len(ORDER)} functions right')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
