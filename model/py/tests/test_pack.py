"""Unit tests of pack_weights (plan 2027-01-01, Task 7): the memory format of docs/net_config.md, for
both networks. The last test runs the packed image through the C golden model npu_ref command by command."""
import ctypes
import os
import sys

import numpy as np
import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)

import golden_int8 as g  # noqa: E402
import pack_weights as pw  # noqa: E402
from test_golden_int8 import build_npu_ref  # noqa: E402

NETS = ('mnist', 'person')
BASE = pw.DTCM_BASE


@pytest.fixture(scope='module', params=NETS)
def packed(request):
    net = pw.load_net(request.param)
    x, logit, y = pw.load_images(net, 100)
    lay = pw.layout(net)
    return dict(net=net, x=x, logit=logit, y=y, lay=lay, mem=pw.pack(net, x[:4], lay))


def u32(mem, off, n=1):
    return mem[off:off + 4 * n].view('<u4')


def test_table_fields(packed):
    mem, net, lay = packed['mem'], packed['net'], packed['lay']
    magic, n, logit, ctl = (int(v) for v in u32(mem, 0, 4))
    assert (magic, n) == (0x4E505531, len(net['layers']))
    assert ctl == BASE + 256 and logit == BASE + lay['buf'][-1]
    prev_out = None
    for i, l in enumerate(net['layers']):
        P, K, n_out, w, par, inp, out, flags = (int(v) for v in u32(mem, 16 + 32 * i, 8))
        assert (P, K, n_out) == (l['P'], l['K'], l['n_out'])
        assert (w, par) == (BASE + lay['w'][i], BASE + lay['par'][i])
        assert prev_out is None or inp == prev_out            # a layer reads what the one before wrote
        assert flags == (1 if i == n - 1 else 0)
        prev_out = out
    assert prev_out == logit


def test_roundtrip(packed):
    """Weights and biases read back from the image, lane by lane, without the packer's transposes."""
    mem, net, lay = packed['mem'], packed['net'], packed['lay']
    rng = np.random.default_rng(5)
    for i, l in enumerate(net['layers']):
        for _ in range(500):
            o, k = int(rng.integers(l['n_out'])), int(rng.integers(l['K']))
            off = lay['w'][i] + 4 * l['K'] * (o // 4) + 16 * (k // 4) + 4 * (o % 4) + k % 4
            assert np.int8(mem[off:off + 1].view(np.int8)[0]) == l['w'][o, k]
        for o in range(l['n_out']):
            assert u32(mem, lay['par'][i] + 32 * (o // 4) + 4 * (o % 4)).view('<i4')[0] == l['b'][o]
        for t in range(l['n_out'] // 4):
            assert u32(mem, lay['par'][i] + 32 * t + 16, 4).tolist() == [l['M'], l['S'], 0, 0]


def test_alignment(packed):
    assert all(off % 16 == 0 for _, off, _ in packed['lay']['blocks'])


def test_no_overlap(packed):
    end = pw.HEADER_BYTES + pw.LAYER_BYTES * len(packed['net']['layers'])
    for name, off, n in packed['lay']['blocks']:
        assert off >= end, name
        end = off + n


def test_fits_lower_half(packed):
    assert packed['lay']['size'] <= 65536
    assert not packed['mem'][packed['lay']['size']:].any()     # nothing above the network


def test_images_layout(packed):
    x, mem, off = packed['x'], packed['mem'], packed['lay']['buf'][0]
    rng = np.random.default_rng(6)
    for _ in range(1000):
        j, k = int(rng.integers(4)), int(rng.integers(x.shape[1]))
        assert np.int8(mem[off + 16 * (k // 4) + 4 * j + k % 4].astype(np.int8)) == x[j, k]


def test_images_match_the_export(packed):
    """testvec_input.mem and testvec_expected.npz hold the same 100 inputs. For person_crop both are already
    in the order the first layer needs: 64 patches of 8x8 pixels, patches in Z order (see export_person/README.md)."""
    ref = np.load(os.path.join(packed['net']['dir'], 'testvec_expected.npz'))['input']
    assert np.array_equal(packed['x'], ref.reshape(len(ref), -1))


def test_forward_numpy_matches_golden(packed):
    got = pw.forward_numpy(packed['net']['layers'], packed['x'])[:, :packed['net']['n_real']]
    assert np.array_equal(got, packed['logit'])


def test_weight_word_that_matters(packed):
    """The word chosen for the negative test really changes a logit, seen through npu_ref."""
    net, lay, x = packed['net'], packed['lay'], packed['x']
    word = pw.weight_word_that_matters(net, lay, x[:4])
    mem = packed['mem'].copy()
    mem[4 * word:4 * word + 4] ^= 0x80
    assert (run_npu_ref(mem, net, store=False) != packed['logit'][:4]).any()


def test_layout_rejects_a_network_that_does_not_fit():
    big = dict(name='big', n_real=4, layers=[dict(P=1, K=1024, n_out=64, w=None, b=None, M=1, S=1)])
    with pytest.raises(SystemExit):
        pw.layout(big)


def run_npu_ref(mem, net, store):
    """What the firmware does, on the C model: logits [4][n_real]. store: STORE_RESULT for hidden layers,
    else READ_RESULT and golden_int8.requant."""
    lib = build_npu_ref()
    u = ctypes.c_uint32
    lib.npu_ref_mem_write.argtypes, lib.npu_ref_cmd.argtypes = [u] * 2, [u] * 4
    lib.npu_ref_mem_read.argtypes, lib.npu_ref_read.argtypes = [u], [u]
    lib.npu_ref_mem_read.restype = lib.npu_ref_read.restype = lib.npu_ref_status.restype = u
    lib.npu_ref_reset()
    for w, v in enumerate(mem.view('<u4').tolist()):
        if v:
            lib.npu_ref_mem_write(w, v)

    def rd(addr):
        return lib.npu_ref_mem_read((addr - BASE) // 4)

    logit = np.zeros((4, 64), np.int32)
    for i in range(rd(BASE + 4)):
        P, K, n_out, w, par, inp, out, flags = (rd(BASE + 16 + 32 * i + 4 * f) for f in range(8))
        for t in range(n_out // 4):
            lib.npu_ref_cmd(0, w + 4 * K * t, K, 0)
            for p in range(P):
                q = p * (n_out // 4) + t
                lib.npu_ref_cmd(1, inp + 4 * K * p, K, 0)
                lib.npu_ref_cmd(2, 0, K, 1)
                if store and not flags & 1:
                    lib.npu_ref_cmd(4, out + 16 * q, par + 32 * t, 0)
                    continue
                acc = np.array([lib.npu_ref_read(n) for n in range(16)], np.uint32).view(np.int32).reshape(4, 4)
                acc = acc + np.array([rd(par + 32 * t + 4 * r) for r in range(4)], np.uint32).view(np.int32)[:, None]
                if flags & 1:
                    logit[:, 4 * q:4 * q + 4] = acc.T
                else:
                    y = g.requant(acc, rd(par + 32 * t + 16), rd(par + 32 * t + 20)).T.astype(np.uint8)
                    for j in range(4):
                        lib.npu_ref_mem_write((out - BASE) // 4 + 4 * q + j, int(y[j].copy().view('<u4')[0]))
    assert lib.npu_ref_status() & 0x1F00 == 0
    return logit[:, :net['n_real']]


@pytest.mark.parametrize('store', (False, True), ids=('READ_RESULT', 'STORE_RESULT'))
def test_npu_ref_forward(packed, store):
    assert np.array_equal(run_npu_ref(packed['mem'], packed['net'], store), packed['logit'][:4])
