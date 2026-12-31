#!/usr/bin/env bash
# Runs tb/directed/dtcm_dp_tb.sv on QuestaSim twice: empty memory, and the +DTCM backdoor fixture. Git Bash on
# Windows or Linux, vlog/vsim on PATH. Logs go to out/ (gitignored). Exit 0 only if both print RESULT: PASS.
set -u
cd "$(dirname "$0")"
ROOT=../..
mkdir -p out; rm -rf out/work_dtcm
vlib out/work_dtcm >/dev/null
vlog -sv -work out/work_dtcm "$ROOT/rtl/top/npu_pkg.sv" "$ROOT/rtl/mem/dtcm_dp.sv" "$ROOT/tb/directed/dtcm_dp_tb.sv" \
     > out/dtcm_vlog.log 2>&1 || { cat out/dtcm_vlog.log; exit 1; }
status=0
for run in empty fixture; do
    plus=""; [ $run = fixture ] && plus="+DTCM=$ROOT/tb/directed/dtcm_init.hex"
    vsim -c -lib out/work_dtcm dtcm_dp_tb $plus -do "run -all; quit -f" > out/dtcm_$run.log 2>&1
    echo "$run: $(grep -E "RESULT:|Fatal|Error" out/dtcm_$run.log | head -n 1)"
    grep -q "RESULT: PASS" out/dtcm_$run.log || status=1
done
exit $status
