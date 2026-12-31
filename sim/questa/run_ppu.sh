#!/usr/bin/env bash
# Plan 2027-01-01, Task 3: runs tb/directed/ppu_tb.sv (rtl/npu/ppu.sv alone against npu_ref) on QuestaSim,
# from Git Bash on Windows or from Linux. Logs go to out/ (gitignored).
# Needs vlog/vsim on PATH (Windows: C:\questasim64_10.7c\win64) and gcc. Exit 0 only on RESULT: PASS.
set -u
cd "$(dirname "$0")"
ROOT=../..
mkdir -p out; rm -rf out/work_ppu
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) LIB=out/npu_ref.dll ;; *) LIB=out/npu_ref.so ;; esac
gcc -std=c99 -O1 -shared -fPIC -I"$ROOT/model/c" -o "$LIB" "$ROOT/model/c/npu_ref.c" || exit 1
vlib out/work_ppu >/dev/null
vlog -sv -work out/work_ppu "$ROOT/rtl/top/npu_pkg.sv" "$ROOT/rtl/npu/ppu.sv" \
     "$ROOT/tb/uvm/common/npu_dpi_pkg.sv" "$ROOT/tb/directed/ppu_tb.sv" \
     > out/ppu_vlog.log 2>&1 || { cat out/ppu_vlog.log; exit 1; }
vsim -c -lib out/work_ppu -sv_lib "${LIB%.*}" ppu_tb -do "run -all; quit -f" > out/ppu_vsim.log 2>&1
grep -E "^# (FAIL|RESULT|ppu_tb:|\*\* (Error|Fatal))" out/ppu_vsim.log | sed 's/^# //'
grep -q "RESULT: PASS" out/ppu_vsim.log
