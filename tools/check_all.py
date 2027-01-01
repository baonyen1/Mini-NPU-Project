#!/usr/bin/env python3
"""One command for every check that needs no UVM (coverage review 2027-01-01, gap G6).

    python3 tools/check_all.py                    Linux or WSL: Icarus, Verilator, gcc, RISC-V binutils
    python  tools/check_all.py --sim questa       Windows with Git Bash, or Linux: vlog/vsim and gcc on PATH
    python3 tools/check_all.py --only nets,ppu    some checks; --list shows them
    python3 tools/check_all.py --d1               also the clock-gated configuration (GATING_EN = 1)

Exit code 0 only if every selected check passes. A missing tool is a failure, not a skip. Logs and
summary.json (commit, dirty flag, tool versions, verdict and time of every check) go to
out/check_all/<date>-<time>-<sim>/. This tool only starts the project's own scripts and reads their exit
codes; each script decides what PASS means for its testbench.
"""
import argparse
import datetime
import json
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable
V = ['make', '-C', 'sim/verilator']


def checks(sim, d1):
    """[(name, what it proves, command, extra environment)]"""
    model = [
        ('core', '1293 programs of the scalar core against RefISS', [PY, 'tools/rv32i_check/run_all.py'], {}),
        ('models', 'unit tests of npu_ref and rv_iss', ['make', '-C', 'model/c', 'test'], {}),
        ('xcheck', 'rv_iss against RefISS (needs the programs of "core")', ['make', '-C', 'model/c', 'xcheck'], {}),
        ('golden', 'golden_int8, STORE_RESULT and pack_weights', [PY, '-m', 'pytest', '-q', 'model/py/tests'], {}),
    ]
    if sim == 'verilator':
        rtl = [
            ('lint', 'verilator -Wall on the engine side', V + ['lint'], {}),
            ('dtcm', 'dtcm_dp_tb', V + ['test_dtcm_dp'], {}),
            ('fifo', 'cmd_fifo_tb, DEPTH 8 and 5', V + ['test_cmd_fifo'], {}),
            ('ppu', 'ppu_tb against npu_ref', V + ['test_ppu'], {}),
            ('engine', 'mac_engine_tb against npu_ref, with assertions', V + ['test_mac_engine'], {}),
            ('programs', 'assembly programs on npu_top, with assertions', V + ['test_npu_top'], {}),
            ('nets', 'MNIST and person_crop on npu_top against the golden logits', V + ['test_nets'], {}),
            ('firmware', 'sw/: boot, driver, and both networks with the product firmware (needs the RISC-V gcc)',
             ['make', '-C', 'sw', 'test'], {}),
        ]
        if d1:
            rtl.append(('engine_d1', 'mac_engine_tb with clock gating', V + ['test_mac_engine_d1'], {}))
        return model + rtl
    q = 'sim/questa/'
    rtl = [
        ('dtcm', 'dtcm_dp_tb', ['bash', q + 'run_dtcm_dp.sh'], {}),
        ('fifo', 'cmd_fifo_tb, DEPTH 8 and 5', ['bash', q + 'run_cmd_fifo.sh'], {}),
        ('ppu', 'ppu_tb against npu_ref', ['bash', q + 'run_ppu.sh'], {}),
        ('engine', 'mac_engine_tb against npu_ref, with assertions', ['bash', q + 'run_mac_directed.sh'], {}),
        ('programs', 'assembly programs on npu_top, with assertions', ['bash', q + 'run_npu_top.sh'],
         {} if d1 else {'GATING': '0'}),
        ('nets', 'MNIST and person_crop on npu_top against the golden logits', ['bash', 'tb/net/run_nets.sh', 'questa'], {}),
    ]
    if d1:
        rtl.append(('engine_d1', 'mac_engine_tb with clock gating', ['bash', q + 'run_mac_directed.sh'], {'GATING': '1'}))
    return rtl          # the model and core checks need make, Icarus and binutils: run them in WSL


def output(cmd):
    try:
        r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=60)
        return (r.stdout + r.stderr).strip().split('\n')[0]
    except (OSError, subprocess.SubprocessError):
        return None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--sim', choices=('verilator', 'questa'), default='verilator')
    ap.add_argument('--only', help='comma-separated check names')
    ap.add_argument('--d1', action='store_true')
    ap.add_argument('--list', action='store_true')
    a = ap.parse_args()

    todo = checks(a.sim, a.d1)
    if a.only:
        want = a.only.split(',')
        unknown = set(want) - {c[0] for c in todo}
        if unknown:
            ap.error(f"unknown check(s) {', '.join(sorted(unknown))}; --list shows the names")
        todo = [c for c in todo if c[0] in want]
    if a.list:
        for name, what, cmd, _ in todo:
            print(f"{name:10} {what}\n{'':10}   {' '.join(cmd)}")
        return 0

    stamp = datetime.datetime.now().strftime('%Y-%m-%d-%H%M%S')
    out = os.path.join(ROOT, 'out', 'check_all', f'{stamp}-{a.sim}')
    os.makedirs(out)
    results = []
    for name, what, cmd, env in todo:
        print(f'{name:10} {what} ... ', end='', flush=True)
        t0 = time.time()
        exe = shutil.which(cmd[0])                 # finds Git Bash's bash.exe before WSL's, if it is first on PATH
        with open(os.path.join(out, name + '.log'), 'w', encoding='utf-8', errors='replace') as log:
            if exe is None:
                log.write(f'{cmd[0]} is not on PATH\n')
                rc = 127
            else:
                log.write('$ ' + ' '.join(cmd) + '\n')
                log.flush()
                rc = subprocess.run([exe] + cmd[1:], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
                                    env={**os.environ, **env}).returncode
        sec = round(time.time() - t0, 1)
        results.append(dict(check=name, passed=rc == 0, exit_code=rc, seconds=sec, command=' '.join(cmd), env=env))
        print(f"{'PASS' if rc == 0 else f'FAIL (exit {rc})'}  {sec} s", flush=True)

    tools = {'verilator': ['verilator', '--version'], 'iverilog': ['iverilog', '-V'], 'gcc': ['gcc', '--version']} \
        if a.sim == 'verilator' else {'vsim': ['vsim', '-version'], 'gcc': ['gcc', '--version']}
    ok = bool(results) and all(r['passed'] for r in results)
    summary = dict(sim=a.sim, commit=output(['git', 'rev-parse', 'HEAD']),
                   dirty=bool(output(['git', 'status', '--porcelain', '--untracked-files=no'])),
                   tools={k: output(v) for k, v in tools.items()}, passed=ok, checks=results)
    with open(os.path.join(out, 'summary.json'), 'w', encoding='utf-8') as f:
        json.dump(summary, f, indent=1)
    failed = [r['check'] for r in results if not r['passed']]
    print(f"\nlogs: {os.path.relpath(out, ROOT)}")
    print(f"CHECK_ALL: {'PASS' if ok else 'FAIL: ' + ', '.join(failed)} ({len(results)} checks, {a.sim})")
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
