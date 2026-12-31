#!/usr/bin/env python3
"""Scoreboard and coverage of the whole project, without UVM. Linux or WSL, Verilator 5.020 or later.

    python3 tools/coverage.py                     everything, about 16 minutes on 2 cores
    python3 tools/coverage.py --only engine,nets  some scopes: core, unit, engine, programs, nets

Rebuilds the testbenches with line, branch and toggle coverage, runs them, and writes
out/coverage/<date>-<time>/coverage.md and coverage.json:
  - scoreboard: how many values each testbench compared, and the mismatches
  - code coverage of rtl/ per file, for each scope and merged over all scopes
  - functional coverage of mac_engine_tb (its FCOV lines), merged over its groups
  - every line and branch no scope reached
Testbenches, assertions and models are excluded from the code figures. A point counts as covered if any
instance of the module reached it. Coverage says what was exercised, not that it was checked.
Exit code 1 if a run fails or a scoreboard reports a mismatch.
"""
import argparse
import collections
import datetime
import glob
import json
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENGINE = ['rtl/prim/npu_clk_gate.sv', 'rtl/npu/cmd_fifo.sv', 'rtl/npu/pe_array.sv', 'rtl/npu/ppu.sv', 'rtl/npu/mac_engine.sv']
SVA = ['tb/sva/npu_sva_pkg.sv', 'tb/sva/mac_engine_sva.sv', 'tb/sva/mac_engine_bind.sv']
DPI = 'tb/uvm/common/npu_dpi_pkg.sv'
PKG = 'rtl/top/npu_pkg.sv'
GROUPS = 'ABCDE'
# Verilator's own main() does not write the coverage file
MAIN = '''#include "verilated.h"
#include "verilated_cov.h"
#include "V{top}.h"
int main(int argc, char** argv, char**) {{
    VerilatedContext ctx; ctx.commandArgs(argc, argv);
    V{top} top{{&ctx, ""}};
    while (!ctx.gotFinish()) {{ top.eval(); if (!top.eventsPending()) break; ctx.time(top.nextTimeSlot()); }}
    top.final(); ctx.coveragep()->write("coverage.dat"); return 0;
}}
'''
VLT = '`verilator_config\n' + ''.join(f'coverage_off -file "{p}"\n' for p in (
    '*/tb/*', 'tb/*', '*_tb.sv', '*tb_dump.v', '*npu_stub.sv', '*core_tb_top.sv', '*dtcm_model.sv', '*npu_top_chk.sv',
    '*_sva.sv', '*npu_sva_pkg.sv', '*npu_dpi_pkg.sv'))


def number(pattern, text):
    """The first group as int; 0 if the run crashed before it printed the line."""
    m = re.search(pattern, text)
    return int(m[1]) if m else 0


class Runner:
    def __init__(self, out):
        self.out, self.failed, self.score, self.fcov = out, [], [], collections.Counter()
        with open(os.path.join(out, 'cov.vlt'), 'w') as f:
            f.write(VLT)
        self.ref_o = os.path.join(out, 'npu_ref.o')
        subprocess.run(['gcc', '-std=c99', '-O1', '-c', '-Imodel/c', '-o', self.ref_o, 'model/c/npu_ref.c'], cwd=ROOT, check=True)

    def build(self, name, top, args, opt='-O0'):
        d = os.path.join(self.out, 'build', name)
        os.makedirs(d)
        with open(os.path.join(d, 'main.cpp'), 'w') as f:
            f.write(MAIN.format(top=top))
        cmd = ['verilator', '--cc', '--exe', '--build', '--timing', '--assert', '--coverage-line', '--coverage-toggle',
               '-Wno-fatal', '-Wno-lint', '-Wno-style', '-j', '2', '--output-split', '1500',
               '-MAKEFLAGS', f'OPT_FAST={opt} OPT_SLOW=-O0 OPT_GLOBAL=-O0', '--top-module', top, '--Mdir', d,
               os.path.join(d, 'main.cpp'), os.path.join(self.out, 'cov.vlt')] + args
        with open(d + '.log', 'w') as log:
            if subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT).returncode:
                sys.exit(f'coverage.py: build of {name} failed, see {d}.log')
        return os.path.join(d, 'V' + top)

    def run(self, scope, name, exe, args):
        """One simulation in a directory of its own; keeps coverage.dat, SCOREBOARD, NET and FCOV lines."""
        d = os.path.join(self.out, scope, name)
        os.makedirs(d)
        with open(os.path.join(d, 'sim.log'), 'w') as log:
            subprocess.run([exe] + args, cwd=d, stdout=log, stderr=subprocess.STDOUT)
        with open(os.path.join(d, 'sim.log'), errors='replace') as f:
            text = f.read()
        ok = 'RESULT: PASS' in text and 'SVA: FAIL' not in text and os.path.exists(os.path.join(d, 'coverage.dat'))
        self.last_ok = ok
        if not ok:
            self.failed.append(f'{scope}/{name}')
        for m in re.finditer(r'^FCOV (\S+) (\d+)', text, re.M):
            self.fcov[m[1]] += int(m[2])
        print(f"  {scope}/{name}: {'ok' if ok else 'FAILED, see ' + os.path.relpath(d, ROOT)}", flush=True)
        return text

    # ---- scopes ---------------------------------------------------------------------------------------
    def unit(self):
        e = self.build('dtcm', 'dtcm_dp_tb', [PKG, 'rtl/mem/dtcm_dp.sv', 'tb/directed/dtcm_dp_tb.sv'])
        for n, a in (('dtcm_empty', []), ('dtcm_fixture', [f'+DTCM={ROOT}/tb/directed/dtcm_init.hex'])):
            t = self.run('unit', n, e, a)
            self.add('dtcm_dp_tb', n, 'values written by the test', number(r'dtcm_dp_tb: (\d+) checks', t), 'checks', 0 if self.last_ok else 'FAILED')
        for depth in (8, 5):
            e = self.build(f'fifo{depth}', 'cmd_fifo_tb', [f'-GDEPTH={depth}', PKG, 'rtl/npu/cmd_fifo.sv', 'tb/directed/cmd_fifo_tb.sv'])
            t = self.run('unit', f'fifo_depth{depth}', e, [])
            self.add('cmd_fifo_tb', f'DEPTH {depth}', 'SystemVerilog queue', number(r'cmd_fifo_tb: (\d+) checks', t), 'checks', 0 if self.last_ok else 'FAILED')
        e = self.build('ppu', 'ppu_tb', [PKG, 'rtl/npu/ppu.sv', DPI, 'tb/directed/ppu_tb.sv', self.ref_o])
        t = self.run('unit', 'ppu', e, [])
        m = re.search(r'SCOREBOARD ppu_tb vectors=(\d+) bytes=(\d+) mismatches=(\d+)', t)
        self.add('ppu_tb', f'{m[1]} vectors', 'npu_ref (C) and hand values', int(m[2]), 'result bytes', int(m[3]))

    def engine(self):
        tot = collections.Counter()
        for g in GROUPS:
            e = self.build('engine_' + g, 'mac_engine_tb', ['+define+TB_SPLIT', f'+define+TB_GROUP_{g}', PKG] + ENGINE + SVA
                           + [DPI, 'tb/directed/dtcm_model.sv', 'tb/directed/mac_engine_tb.sv', self.ref_o])
            t = self.run('engine', 'group_' + g, e, [])
            for k, v in re.findall(r'(\w+)=(\d+)', re.search(r'^SCOREBOARD mac_engine_tb.*', t, re.M)[0]):
                tot[k] += int(v)
        for k, unit in (('status', 'npu_status reads'), ('accumulators', 'READ_RESULT values'),
                        ('buffer_quads', 'WBUF/IBUF quads'), ('dtcm_words', 'DTCM words')):
            self.add('mac_engine_tb', f"{tot['tests']} tests", 'npu_ref (C) and hand values', tot[k], unit, tot['mismatches'])

    def top_files(self, tb):
        return ['-f', 'rtl/rtl.f'] + SVA + ['tb/sva/npu_top_sva.sv', tb, 'tb/directed/npu_top_chk.sv']

    def programs(self):
        e = self.build('programs', 'npu_top_tb', self.top_files('tb/directed/npu_top_tb.sv'), '-O1')
        n = bad = 0
        for f in sorted(glob.glob(os.path.join(ROOT, 'tb/directed/prog/t_*.itcm.hex'))):
            p = f[:-len('.itcm.hex')]
            args = [f'+ITCM={f}', f'+DTCM={p}.dtcm.hex']
            if os.path.exists(p + '.plusargs'):
                args += open(p + '.plusargs').read().split()
            self.run('programs', os.path.basename(p), e, args)
            n += 1
            bad += not self.last_ok
        self.add('npu_top_tb', 'tb/directed/prog', 'tables in the program (hand, gen_data.py)', n, 'self-checking programs', bad)

    def nets(self):
        e = self.build('nets', 'npu_net_tb', self.top_files('tb/net/npu_net_tb.sv'), '-O2')
        raw = os.path.join(ROOT, 'data/MNIST/raw')
        big = os.path.exists(os.path.join(raw, 't10k-images-idx3-ubyte'))
        for net, n in (('mnist', 1000 if big else 100), ('person', 100)):
            d = os.path.join(self.out, 'pack', net)
            subprocess.run([sys.executable, 'model/py/pack_weights.py', '--net', net, '--images', str(n), '--out', d]
                           + (['--mnist-dir', raw] if big and net == 'mnist' else []), cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
            for fw, extra in (('read', []), ('cpu', ['+N_BATCH=1'])):
                t = self.run('nets', f'{net}_{fw}', e, [f'+ITCM={ROOT}/tb/net/fw/{fw}.itcm.hex', f'+NET0={d}'] + extra)
                m = re.search(r'^NET \S+ images=(\d+) logits=(\d+) mismatches=(\d+)', t, re.M)
                self.add('npu_net_tb', f'{net}, firmware {fw}, {m[1]} images',
                         'golden_int8.py' if net == 'mnist' else 'testvec_expected.npz (numpy golden)', int(m[2]), 'logits', int(m[3]))

    def core(self):
        """rv32i_check calls iverilog and vvp. Two small stand-ins on PATH make it run a Verilator build
        with coverage instead; its own checks and its verdict stay as they are."""
        shim, dat = os.path.join(self.out, 'shim'), os.path.join(self.out, 'core')
        os.makedirs(shim)
        os.makedirs(dat)
        with open(os.path.join(self.out, 'main_core.cpp'), 'w') as f:
            f.write(MAIN.format(top='tb_dump'))
        with open(os.path.join(shim, 'iverilog'), 'w') as f:
            f.write(f'''#!/bin/bash
defs=(); srcs=()
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; -g*) ;; -D*) defs+=("+define+${{1#-D}}");; *) srcs+=("$1");; esac; shift; done
if [ ! -x {self.out}/build/core/Vtb_dump ]; then
  verilator --cc --exe --build --timing --coverage-line --coverage-toggle -Wno-fatal -Wno-lint -Wno-style -j 2 \\
    -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" --top-module tb_dump --Mdir {self.out}/build/core "${{defs[@]}}" \\
    {self.out}/main_core.cpp {self.out}/cov.vlt "${{srcs[@]}}" > {self.out}/build/core.log 2>&1 || exit 1
fi
echo built > "$out"
''')
        with open(os.path.join(shim, 'vvp'), 'w') as f:
            f.write(f'''#!/bin/bash
shift 2
{self.out}/build/core/Vtb_dump "$@"
mv coverage.dat "$(mktemp {dat}/XXXXXXXX.dat)"
''')
        for n in ('iverilog', 'vvp'):
            os.chmod(os.path.join(shim, n), 0o755)
        os.makedirs(os.path.join(self.out, 'build'), exist_ok=True)
        log = os.path.join(dat, 'run_all.log')
        with open(log, 'w') as f:
            subprocess.run([sys.executable, 'tools/rv32i_check/run_all.py'], cwd=ROOT, stdout=f, stderr=subprocess.STDOUT,
                           env={**os.environ, 'PATH': shim + os.pathsep + os.environ['PATH']})
        text = open(log).read()
        m = re.search(r'total (\d+), passed (\d+)', text)
        ok = 'RESULT: PASS' in text
        if not ok:
            self.failed.append('core')
        print(f"  core: {'ok' if ok else 'FAILED, see ' + log}", flush=True)
        # the simulator of the next ordinary run must not find the stand-in's output
        for p in glob.glob(os.path.join(ROOT, 'tools/rv32i_check/build/sim.vvp')):
            os.remove(p)
        traces = glob.glob(os.path.join(ROOT, 'tools/rv32i_check/build/*.ref_trace.txt'))
        rec = sum(sum(1 for _ in open(t)) for t in traces)
        self.add('rv32i_check', f'{m[1]} tests', 'RefISS (Python)', int(m[1]), 'tests', int(m[1]) - int(m[2]))
        self.add('rv32i_check', f'{len(traces)} programs with a trace', 'RefISS (Python)', rec, 'reference retire records', 0 if ok else None)

    def add(self, tb, what, golden, n, unit, bad=0):
        self.score.append(dict(testbench=tb, stimulus=what, golden=golden, compared=n, unit=unit, mismatches=bad))


# ---- code coverage ---------------------------------------------------------------------------------------

def read_dat(files):
    """{(type, file, line, column, object): hits}, summed over instances and files."""
    pts = collections.Counter()
    for fn in files:
        with open(fn, errors='replace') as f:
            for l in f:
                if l.startswith('C '):
                    i = l.rindex("' ")
                    d = dict((x.split('\x02') + [''])[:2] for x in l[3:i].split('\x01') if x)
                    src = d.get('f', '').replace('\\', '/')
                    if 'rtl/' not in src:
                        continue
                    kind = d.get('page', '').split('/')[0].replace('v_', '')
                    pts[kind, 'rtl/' + src.split('rtl/')[-1], int(d.get('l', 0)), d.get('n'), d.get('o', '')] += int(l[i + 2:])
    return pts


def table(pts):
    t = collections.defaultdict(lambda: {k: [0, 0] for k in ('line', 'branch', 'toggle')})
    for (kind, f, *_), c in pts.items():
        t[f][kind][0] += c > 0
        t[f][kind][1] += 1
    return t


def total(t, prefix=''):
    r = {k: [0, 0] for k in ('line', 'branch', 'toggle')}
    for f, v in t.items():
        if f.startswith(prefix):
            for k in r:
                r[k][0] += v[k][0]
                r[k][1] += v[k][1]
    return r


def pct(a):
    return f'{100 * a[0] / a[1]:.1f} % ({a[0]}/{a[1]})' if a[1] else '-'


def main():
    names = ('core', 'unit', 'engine', 'programs', 'nets')
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--only', help='comma-separated: ' + ', '.join(names))
    a = ap.parse_args()
    todo = a.only.split(',') if a.only else list(names)
    if set(todo) - set(names):
        ap.error('unknown scope ' + ', '.join(set(todo) - set(names)))
    if not shutil.which('verilator'):
        sys.exit('coverage.py: verilator is not on PATH')
    out = os.path.join(ROOT, 'out', 'coverage', datetime.datetime.now().strftime('%Y-%m-%d-%H%M%S'))
    os.makedirs(out)
    r, scopes = Runner(out), {}
    for s in todo:
        print(s, flush=True)
        getattr(r, s)()
        scopes[s] = read_dat(glob.glob(os.path.join(out, s, '**', '*.dat'), recursive=True))
    merged = collections.Counter()
    for p in scopes.values():
        merged.update({k: 0 for k in p if k not in merged})
        for k, c in p.items():
            merged[k] += c

    md = ['# Scoreboard and coverage', '',
          'Commit ' + subprocess.run(['git', 'rev-parse', 'HEAD'], cwd=ROOT, capture_output=True, text=True).stdout.strip()
          + (' with uncommitted changes' if subprocess.run(['git', 'diff', '--quiet', 'HEAD'], cwd=ROOT).returncode else '')
          + ', scopes: ' + ', '.join(todo), '', '## Scoreboard', '',
          '| Testbench | Stimulus | Golden | Compared | Unit | Mismatches |', '|---|---|---|---|---|---|']
    md += [f"| `{s['testbench']}` | {s['stimulus']} | {s['golden']} | {s['compared']:,} | {s['unit']} | {s['mismatches']} |" for s in r.score]
    md += ['', '## Code coverage per scope', '', '| Scope | Line | Branch | Toggle |', '|---|---|---|---|']
    for s, p in list(scopes.items()) + [('**all merged**', merged)]:
        t = total(table(p))
        md.append(f"| {s} | {pct(t['line'])} | {pct(t['branch'])} | {pct(t['toggle'])} |")
    md += ['', '## Code coverage per block, all scopes merged', '', '| Block | Line | Branch | Toggle |', '|---|---|---|---|']
    tm = table(merged)
    for d in ('rtl/core', 'rtl/npu', 'rtl/mem', 'rtl/prim', 'rtl/top'):
        t = total(tm, d + '/')
        md.append(f"| `{d}` | {pct(t['line'])} | {pct(t['branch'])} | {pct(t['toggle'])} |")
    md += ['', '| File | Line | Branch | Toggle |', '|---|---|---|---|']
    md += [f"| `{f}` | {pct(v['line'])} | {pct(v['branch'])} | {pct(v['toggle'])} |" for f, v in sorted(tm.items())]
    miss = sorted((k[1], k[2], k[0], k[4]) for k, c in merged.items() if c == 0 and k[0] != 'toggle')
    md += ['', '## Lines and branches no scope reached', ''] + [f'- `{f}:{l}` {kind} ({o})' for f, l, kind, o in miss]
    if r.fcov:
        hit = sum(v > 0 for v in r.fcov.values())
        md += ['', f'## Functional coverage of mac_engine_tb: {hit} of {len(r.fcov)} bins', '',
               '| Group | Bins hit | Not hit |', '|---|---|---|']
        grp = collections.defaultdict(list)
        for b, c in r.fcov.items():
            grp[b.split('.')[0]].append((b, c))
        for g, bs in grp.items():
            md.append(f"| {g} | {sum(c > 0 for _, c in bs)}/{len(bs)} | {', '.join(b for b, c in bs if not c) or 'none'} |")
    with open(os.path.join(out, 'coverage.md'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(md) + '\n')
    with open(os.path.join(out, 'coverage.json'), 'w', encoding='utf-8') as f:
        json.dump(dict(scoreboard=r.score, functional=r.fcov, scopes={s: total(table(p)) for s, p in scopes.items()},
                       merged={f: v for f, v in tm.items()}, unreached=miss, failed=r.failed), f, indent=1)
    shutil.rmtree(os.path.join(out, 'build'), ignore_errors=True)
    print('\n'.join(md[:md.index('## Lines and branches no scope reached')]))
    bad = r.failed or any(s['mismatches'] for s in r.score)
    print(f"\n{os.path.relpath(out, ROOT)}/coverage.md\nCOVERAGE RUN: {'FAIL ' + ', '.join(r.failed) if bad else 'PASS'}")
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
