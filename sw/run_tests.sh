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

# ---- network firmware --------------------------------------------------------------------------------
# requant.h on the PC against the golden model
python3 sw/tests/host/gen_vectors.py > "$B/host/vectors.txt" && "$B/host/test_requant" < "$B/host/vectors.txt" > "$L/requant.log" && ok=1 || ok=0
report $ok requant "$(tail -n 1 "$L/requant.log")" "$L/requant.log"

# the program must not know any network: no layer sizes, no address behind the start of the DTCM
ok=1; for f in sw/net/main.c sw/net/requant.h; do gcc -fpreprocessed -E -P "$f"; done |    # without comments
    grep -nE "\b(784|576|256|64|32|10)\b|0x0004[0-9a-fA-F]*[1-9a-fA-F]" > "$L/no_sizes.log" && ok=0
report $ok no_network_sizes "no layer size or network address in sw/net" "$L/no_sizes.log"

# a mistake in the DTCM image must end in FAIL, before the firmware reports any result (BATCH_DONE)
python3 model/py/pack_weights.py --net mnist --images 4 --out "$B/mnist4" > "$L/pack.log" 2>&1 || { cat "$L/pack.log"; exit 1; }
NET=+ITCM=$B/net/read.itcm.hex
ends_in_fail no_network $NET                                          # DTCM all 0
sed '6s/.*/00000006/' "$B/mnist4/dtcm.hex" > "$B/mnist4/bad_k.hex"    # layer 0, field K = 6: word 5, line 6
ends_in_fail bad_k $NET "+DTCM=$B/mnist4/bad_k.hex"
for t in no_network bad_k; do
    grep -q "^BATCH_DONE" "$L/$t.log" && report 0 $t "reported results before the error"
done

# whole networks against the golden logits
FW=$B/net bash tb/net/run_nets.sh verilator | tee "$L/nets.log"
grep -q "^NETS: PASS" "$L/nets.log" || status=1

if [ $status = 0 ]; then echo "SW TESTS: PASS"; else echo "SW TESTS: FAIL"; fi
exit $status
