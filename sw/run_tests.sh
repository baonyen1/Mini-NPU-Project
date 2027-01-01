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
for f in sw/net/main.c sw/net/requant.h; do gcc -fpreprocessed -E -P "$f"; done > "$L/no_sizes.log"      # no comments
ok=0; grep -q "int main" "$L/no_sizes.log" && ok=1
grep -nE "\b(784|576|256|64|32|10)[uUlL]*\b|\b0x0*4[0-9a-fA-F]{4}[uUlL]*\b" "$L/no_sizes.log" && ok=0
report $ok no_network_sizes "no layer size or network address in sw/net"

# Mistakes in the DTCM image must end in FAIL before the firmware reports a result (BATCH_DONE). Each image
# differs from the good one in one word only, and the good one is tried first.
python3 model/py/pack_weights.py --net mnist --images 4 --out "$B/mnist4" > "$L/pack.log" 2>&1 || { cat "$L/pack.log"; exit 1; }
GOOD=$B/mnist4/dtcm.hex
simulate "$L/good_table.log" "+ITCM=$B/net/read.itcm.hex" "+DTCM=$GOOD" +TIMEOUT_CYC=30000
ok=0; grep -q "^BATCH_DONE" "$L/good_table.log" && ok=1
report $ok good_table "BATCH_DONE" "$L/good_table.log"

# bad_table <name> <word> <value, 8 hex digits> [variant]
bad_table() {
    local name=$1 log=$L/$1.log img=$B/mnist4/$1.hex
    sed "$(($2 + 1))s/.*/$3/" "$GOOD" > "$img"
    cmp -s "$GOOD" "$img" && { report 0 "$name" "the image was not changed"; return; }
    ends_in_fail "$name" "+ITCM=$B/net/${4:-read}.itcm.hex" "+DTCM=$img"
    grep -q "^BATCH_DONE" "$log" && report 0 "$name" "reported results before the error"
}
bad_table bad_magic    0 00000000
bad_table no_layers    1 00000000
bad_table many_layers  1 00000008
bad_table p_zero       4 00000000       # layer 0: P, K, n_out, w are words 4 to 7
bad_table k_zero       5 00000000
bad_table k_6          5 00000006
bad_table k_6_cpu      5 00000006 cpu
bad_table k_1028       5 00000404
bad_table n_out_zero   6 00000000
bad_table n_out_62     6 0000003e
# an address that only the engine can judge: the command is sent, dropped, and npu_status tells
w=$(sed -n 8p "$GOOD"); bad_table w_misaligned 7 "$(printf %08x $((0x$w + 4)))"
grep -q "npu_top_chk: summary .*pushes=0 " "$L/w_misaligned.log" && report 0 w_misaligned "no command reached the engine"

# whole networks against the golden logits
FW=$B/net NET_LOGS=$L/nets bash tb/net/run_nets.sh verilator | tee "$L/nets.log"
grep -q "^NETS: PASS" "$L/nets.log" || status=1

if [ $status = 0 ]; then echo "SW TESTS: PASS"; else echo "SW TESTS: FAIL"; fi
exit $status
