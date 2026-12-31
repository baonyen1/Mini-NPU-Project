"""Packs a quantized network and its test images into DTCM images for npu_top (plan 2027-01-01, Task 7).

    python model/py/pack_weights.py --net mnist  --images 1000 --mnist-dir data/MNIST/raw --out build/mnist
    python model/py/pack_weights.py --net person --images 100 --out build/person

Writes into --out:
    dtcm.hex       the whole 128 KB DTCM, one 32-bit word per line: configuration table, weights,
                   parameter blocks, batch 0; everything after the network is 0
    x_batches.hex  the input region of every batch (4 images each), for the testbench backdoor
    golden.hex     golden logits, int32: batch, image, real output
    labels.hex     true labels, one per image
    meta.hex       n_batches, n_real, input words per batch, index of a weight word that matters
    net.json       the same facts for people and scripts: addresses, MAC count, SHA-256 of the inputs

The memory format is docs/net_config.md. The golden logits do not come from this file: MNIST uses
golden_int8.IntModel, person_crop the exported testvec_expected.npz.
"""
import argparse
import hashlib
import json
import os

import numpy as np

import golden_int8 as g

HERE = os.path.dirname(os.path.abspath(__file__))
DTCM_BASE, DTCM_BYTES = 0x00040000, 131072
NET_BYTES = 65536            # the network must fit in the lower half (spec D34)
MAGIC = 0x4E505531           # "1UPN" in memory, "NPU1" as a number
HEADER_BYTES, LAYER_BYTES, TABLE_BYTES, CTL_BYTES = 16, 32, 256, 16
FLAG_LAST = 1                # the layer keeps int32 results


# ---- networks -----------------------------------------------------------------------------------

def load_net(name):
    """Returns {'name', 'dir', 'n_real', 'layers': [{P, K, n_out, w[n_out][K], b[n_out], M, S}]}.
    The last layer has M = S = 0."""
    if name == 'mnist':
        d = os.path.join(HERE, 'export')
        quant, manifest = g.load_export(d)
        n_real = 10
        layers = [dict(P=1, K=q['w_q'].shape[1], n_out=q['w_q'].shape[0], w=q['w_q'], b=q['b_q'],
                       M=q['M'] or 0, S=q['S'] or 0) for q in quant]
    elif name == 'person':
        d = os.path.join(HERE, 'export_person')
        with open(os.path.join(d, 'manifest.json'), encoding='utf-8') as f:
            manifest = json.load(f)
        n_real = manifest['real_outputs']
        layers = []
        for i, l in enumerate(manifest['layers'], 1):
            w = g.read_mem_int8(os.path.join(d, f'l{i}_weight.mem')).reshape(l['out'], l['K'])
            b = g.read_mem_int32(os.path.join(d, f'l{i}_bias.mem')).reshape(l['out'])
            layers.append(dict(P=l['P'], K=l['K'], n_out=l['out'], w=w, b=b, M=l['M'] or 0, S=l['S'] or 0))
    else:
        raise ValueError(f'unknown network {name!r}')
    for l in layers:
        assert l['K'] % 4 == 0 and 4 <= l['K'] <= 1024 and l['n_out'] % 4 == 0
    for a, b in zip(layers, layers[1:]):
        assert a['P'] * a['n_out'] == b['P'] * b['K'], 'the output of a layer must be the input of the next'
    return dict(name=name, dir=d, n_real=n_real, layers=layers)


def load_images(net, n, mnist_dir=None):
    """The first n test images as int8 [n][inputs], their golden logits [n][n_real] and labels."""
    npz = np.load(os.path.join(net['dir'], 'testvec_expected.npz'))
    size = net['layers'][0]['P'] * net['layers'][0]['K']
    if net['name'] == 'mnist' and mnist_dir:
        with open(os.path.join(mnist_dir, 't10k-images-idx3-ubyte'), 'rb') as f:
            x = g.quantize_input(np.frombuffer(f.read(), np.uint8, offset=16).reshape(-1, size)[:n])
        with open(os.path.join(mnist_dir, 't10k-labels-idx1-ubyte'), 'rb') as f:
            y = np.frombuffer(f.read(), np.uint8, offset=8)[:n]
        quant, _ = g.load_export(net['dir'])
        logit = np.concatenate([g.IntModel(quant).forward(x[i:i + 500])['logit'] for i in range(0, len(x), 500)])
        logit = logit[:, :net['n_real']]
    else:
        x = g.read_mem_int8(os.path.join(net['dir'], 'testvec_input.mem')).reshape(-1, size)[:n]
        logit = npz['logit'][:n, :net['n_real']]
        y = npz['true_label' if 'true_label' in npz else 'label'][:n]
    if len(x) != n:
        raise SystemExit(f"{net['name']}: only {len(x)} images available, {n} asked for"
                         + (' (give --mnist-dir for more than the exported ones)' if net['name'] == 'mnist' else ''))
    return x.astype(np.int8), logit.astype(np.int32), y.astype(np.int64)


def forward_numpy(layers, x):
    """The network in numpy, [n][n_out_last] int32. Used to pick a weight that matters and, in the
    tests, compared with the golden logits; it is not the golden itself."""
    h = np.asarray(x, np.int64)
    for i, l in enumerate(layers):
        acc = h.reshape(len(h), l['P'], l['K']) @ l['w'].astype(np.int64).T + l['b']
        h = acc if i == len(layers) - 1 else g.requant(acc.astype(np.int32), l['M'], l['S']).astype(np.int64)
        h = h.reshape(len(h), -1)
    return h.astype(np.int32)


# ---- memory format (docs/net_config.md) ------------------------------------------------------------

def quads_of_weights(w):
    """[n_out][K] -> bytes: tile t, quad s, word i = w[4t + i][4s .. 4s + 3] (spec 6.2)."""
    n_out, k = w.shape
    return w.reshape(n_out // 4, 4, k // 4, 4).transpose(0, 2, 1, 3).astype(np.int8).tobytes()


def quads_of_inputs(x4):
    """[4 images][n] -> bytes: quad s, word j = x[j][4s .. 4s + 3]."""
    return x4.reshape(4, -1, 4).transpose(1, 0, 2).astype(np.int8).tobytes()


def layout(net):
    """Byte offsets from DTCM_BASE of every block, each 16-byte aligned, in memory order."""
    pos, blocks = TABLE_BYTES, []

    def alloc(name, n):
        nonlocal pos
        off, pos = pos, (pos + n + 15) & ~15
        blocks.append((name, off, n))
        return off

    ls = net['layers']
    out = dict(ctl=alloc('ctl', CTL_BYTES), w=[], par=[])
    for i, l in enumerate(ls):
        out['w'].append(alloc(f'w{i}', l['n_out'] * l['K']))
        out['par'].append(alloc(f'par{i}', l['n_out'] // 4 * 32))
    buf = [alloc('x', 4 * ls[0]['P'] * ls[0]['K'])]
    for i, l in enumerate(ls):
        last = i == len(ls) - 1
        buf.append(alloc('logit' if last else f'act{i}', 4 * l['P'] * l['n_out'] * (4 if last else 1)))
    out.update(buf=buf, size=pos, blocks=blocks)
    if HEADER_BYTES + LAYER_BYTES * len(ls) > TABLE_BYTES:
        raise SystemExit('too many layers for the configuration table')
    if pos > NET_BYTES:
        raise SystemExit(f"{net['name']} needs {pos} bytes, the lower half of the DTCM holds {NET_BYTES}")
    return out


def pack(net, x4, lay=None):
    """The 128 KB DTCM image as uint8, with the four images x4 as batch 0."""
    lay = lay or layout(net)
    mem = np.zeros(DTCM_BYTES, np.uint8)

    def put(off, raw):
        mem[off:off + len(raw)] = np.frombuffer(raw, np.uint8)

    ls = net['layers']
    table = [MAGIC, len(ls), DTCM_BASE + lay['buf'][-1], DTCM_BASE + lay['ctl']]
    for i, l in enumerate(ls):
        table += [l['P'], l['K'], l['n_out'], DTCM_BASE + lay['w'][i], DTCM_BASE + lay['par'][i],
                  DTCM_BASE + lay['buf'][i], DTCM_BASE + lay['buf'][i + 1], FLAG_LAST if i == len(ls) - 1 else 0]
        put(lay['w'][i], quads_of_weights(l['w']))
        par = np.zeros((l['n_out'] // 4, 8), np.int32)
        par[:, :4], par[:, 4], par[:, 5] = l['b'].reshape(-1, 4), l['M'], l['S']
        put(lay['par'][i], par.astype('<i4').tobytes())
    put(0, np.array(table, '<u4').tobytes())
    put(lay['buf'][0], quads_of_inputs(x4))
    return mem


def weight_word_that_matters(net, lay, x4):
    """DTCM word index of a weight word whose sign flip changes a logit of batch 0. Many weights are
    multiplied by 0 (black pixels) or absorbed by the requantization, so one picked blindly may prove nothing."""
    ls = [dict(l) for l in net['layers']]
    base = forward_numpy(ls, x4)[:, :net['n_real']]
    raw = np.frombuffer(quads_of_weights(ls[0]['w']), np.uint8).copy()
    n_out, k = ls[0]['w'].shape
    for word in range(len(raw) // 8, len(raw) // 4):             # from the middle of the first layer on
        bad = raw.copy()
        bad[4 * word:4 * word + 4] ^= 0x80
        w = bad.view(np.int8).reshape(n_out // 4, k // 4, 4, 4).transpose(0, 2, 1, 3).reshape(n_out, k)
        ls[0]['w'] = w
        if (forward_numpy(ls, x4)[:, :net['n_real']] != base).any():
            return lay['w'][0] // 4 + word
    raise SystemExit('no weight word changes the logits of batch 0')


# ---- files --------------------------------------------------------------------------------------------

def write_hex(path, words):
    with open(path, 'w', newline='\n') as f:
        f.writelines(f'{int(w) & 0xFFFFFFFF:08x}\n' for w in words)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--net', required=True, choices=('mnist', 'person'))
    ap.add_argument('--images', type=int, default=100, help='a multiple of 4 (default 100)')
    ap.add_argument('--mnist-dir', help='directory of t10k-images-idx3-ubyte, for more than 100 MNIST images')
    ap.add_argument('--out', required=True)
    a = ap.parse_args()
    if a.images < 4 or a.images % 4:
        raise SystemExit('--images must be a positive multiple of 4 (one batch = 4 images)')

    net = load_net(a.net)
    x, logit, y = load_images(net, a.images, a.mnist_dir)
    lay = layout(net)
    mem = pack(net, x[:4], lay)
    nb = a.images // 4
    x_raw = b''.join(quads_of_inputs(x[4 * b:4 * b + 4]) for b in range(nb))
    x_words = len(x_raw) // 4 // nb
    weak = weight_word_that_matters(net, lay, x[:4])

    os.makedirs(a.out, exist_ok=True)
    write_hex(os.path.join(a.out, 'dtcm.hex'), mem.view('<u4'))
    write_hex(os.path.join(a.out, 'x_batches.hex'), np.frombuffer(x_raw, '<u4'))
    write_hex(os.path.join(a.out, 'golden.hex'), logit.ravel())
    write_hex(os.path.join(a.out, 'labels.hex'), y)
    write_hex(os.path.join(a.out, 'meta.hex'), [nb, net['n_real'], x_words, weak])
    info = dict(net=a.net, images=a.images, batches=nb, n_real=net['n_real'], bytes=lay['size'],
                mac_per_image=int(sum(l['P'] * l['K'] * (net['n_real'] if l is net['layers'][-1] else l['n_out'])
                                      for l in net['layers'])),          # padded outputs not counted
                results_per_image=int(sum(l['P'] * l['n_out'] for l in net['layers'])),
                golden_accuracy=float((logit.argmax(1) == y).mean()),
                blocks={n: dict(addr=hex(DTCM_BASE + o), bytes=s) for n, o, s in lay['blocks']},
                corrupt_word=weak,
                sha256={f: hashlib.sha256(open(os.path.join(net['dir'], f), 'rb').read()).hexdigest()
                        for f in sorted(os.listdir(net['dir'])) if f.endswith('.mem')})
    with open(os.path.join(a.out, 'net.json'), 'w', encoding='utf-8', newline='\n') as f:
        json.dump(info, f, indent=1)
    print(f"{a.net}: {a.images} images, {lay['size']} bytes of {NET_BYTES}, {info['mac_per_image']} MAC/image, "
          f"golden accuracy {100 * info['golden_accuracy']:.2f}% on these images -> {a.out}")


if __name__ == '__main__':
    main()
