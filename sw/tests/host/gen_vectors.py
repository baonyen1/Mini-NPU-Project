#!/usr/bin/env python3
"""Writes test vectors "acc M S y" for requant.h; y comes from the golden model golden_int8.requant.

    python3 gen_vectors.py > vectors.txt

acc stays in the range that find_ms allows (|acc| * M + 2^(S-1) fits in int32), as for a real network.
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', '..', 'model', 'py'))
import golden_int8 as g  # noqa: E402

rng = np.random.default_rng(20270101)
rows = []


def add(acc, m, s):
    limit = (2**31 - 1 - 2**(s - 1)) // m
    acc = np.unique(np.clip(np.asarray(acc, np.int64), -limit, limit))
    rows.extend((int(a), m, s, int(y)) for a, y in zip(acc, g.requant(acc.astype(np.int32), m, s)))


# the layers of both networks, their edges: clamp at 0, clamp at 127, and results exactly half way
for m, s in ((768, 20), (7891, 21), (1, 1), (1, 31), (3, 31), (1000, 10), (2**20, 31)):
    steps = np.arange(-2, 131)
    half = ((2 * steps + 1) * 2**(s - 1)) // m                      # y changes near (n + 1/2) * 2^S / M
    add(np.concatenate([half + d for d in (-2, -1, 0, 1, 2)]), m, s)
    add([-2**31, 2**31 - 1, 0, -1, 1], m, s)                        # clipped to the largest allowed
for _ in range(400):                                                # random M and S, every S from 1 to 31
    s = int(rng.integers(1, 32))
    m = int(rng.integers(1, 2**int(rng.integers(1, 21))))
    top = min((2**31 - 1 - 2**(s - 1)) // m, 200 * 2**s // m + 1)
    add(rng.integers(-top, top + 1, 40), m, s)
for r in rows:
    print(*r)
