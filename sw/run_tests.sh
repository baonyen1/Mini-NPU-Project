#!/usr/bin/env bash
# Firmware tests: builds are done by `make -C sw test`, which then calls this script.
#   bash sw/run_tests.sh verilator       Linux/WSL
# A program passes if the testbench (tb/directed/npu_top_tb.sv, with the assertions of tb/sva) says so; a
# program that must fail has to fail for the expected reason. Logs: sw/build/logs.
set -u
cd "$(dirname "$0")/.."
SIM=${1:-verilator}; B=sw/build; L=$B/logs; status=0
mkdir -p "$L"
[ "$SIM" = verilator ] || { echo "usage: run_tests.sh verilator"; exit 2; }
TB=sim/verilator/build/top_tb/Vnpu_top_tb
make -C sim/verilator build/top_tb/Vnpu_top_tb > "$L/build_tb.log" 2>&1 || { tail -n 20 "$L/build_tb.log"; exit 1; }

report() {   # <0|1 ok> <name> <text> [log]
    if [ "$1" = 1 ]; then echo "ok    $2 ($3)"; else echo "WRONG $2: $3"; [ -n "${4:-}" ] && tail -n 6 "$4"; status=1; fi
}
# simulate <log> <plusargs...>: $fatal aborts the simulator, so its exit code says nothing; the log does.
simulate() { local log=$1; shift; rm -f "$log"; (timeout 300 "$TB" "$@" > "$log" 2>&1; exit 0) 2> /dev/null; }
image() { echo "+ITCM=$B/$1/itcm.hex +DTCM=$B/$1/dtcm.hex"; }

# passes <name> [text the program must print]
passes() {
    local log=$L/$1.log ok=0; simulate "$log" $(image "$1")
    grep -q "^RESULT: PASS" "$log" && { [ -z "${2:-}" ] || grep -qx "$2" "$log"; } && ok=1
    report $ok "$1" "$(sed -n 's/^npu_top_tb: .*\(cycles=[0-9]*\)$/\1/p' "$log" | tail -n 1)" "$log"
}
# ends_in_fail <name> <plusargs...>: main returned non-zero; a timeout or an assertion does not count
ends_in_fail() {
    local name=$1 log=$L/$1.log ok=0; shift; simulate "$log" "$@"
    grep -q "^npu_top_tb: GATING_EN=0 SIM_CTRL FAIL" "$log" && ! grep -qE "^SVA: FAIL|npu_top_chk: ERROR" "$log" && ok=1
    report $ok "$name" "SIM_CTRL FAIL expected" "$log"
}

passes hello OK
passes boot
ends_in_fail boot_fail $(image boot_fail)
python3 sw/tools/check_insn.py $B/npu_h_encodings/npu_h_encodings.dis > "$L/check_insn.log" && ok=1 || ok=0
report $ok npu_h_encodings "$(tail -n 1 "$L/check_insn.log")" "$L/check_insn.log"
passes npu_driver

if [ $status = 0 ]; then echo "SW TESTS: PASS"; else echo "SW TESTS: FAIL"; fi
exit $status
