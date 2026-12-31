#!/usr/bin/env bash
# Runs every program of tb/directed/prog on the Verilator build of npu_top_tb (make test_npu_top).
#   run_programs.sh <path of Vnpu_top_tb>
# t_* must end in RESULT: PASS. neg_* must end in RESULT: FAIL because of A-SOC-1 and nothing else.
set -u
SIM=$1; PROG=../../tb/directed/prog; LOG=build/top_logs; mkdir -p "$LOG"; status=0
for f in "$PROG"/t_*.itcm.hex "$PROG"/neg_*.itcm.hex; do
    p=$(basename "$f" .itcm.hex); log=$LOG/$p.log
    plus="+ITCM=$f +DTCM=$PROG/$p.dtcm.hex"
    [ -f "$PROG/$p.plusargs" ] && plus="$plus $(tr -d '\015' < "$PROG/$p.plusargs")"
    (timeout 120 "$SIM" $plus > "$log" 2>&1; exit 0) 2> /dev/null      # $fatal aborts
    cyc=$(sed -n 's/^npu_top_tb: .*cycles=\([0-9]*\).*/\1/p' "$log" | tail -n 1)
    ok=0
    case "$p" in
        neg_*) grep -q "^RESULT: FAIL" "$log" && grep -q "^SVA: FAIL A-SOC-1" "$log" &&
               ! grep "^SVA: FAIL" "$log" | grep -qv "A-SOC-1" && ! grep -q "npu_top_chk: ERROR" "$log" && ok=1
               what="fails on A-SOC-1 as expected" ;;
        *)     grep -q "^RESULT: PASS" "$log" && grep -q "npu_top_chk: summary" "$log" &&
               grep -q "npu_top_sva: summary" "$log" && ok=1
               what="RESULT: PASS" ;;
    esac
    if [ $ok = 1 ]; then echo "$p: $what, cycles=$cyc"
    else echo "$p: UNEXPECTED, see sim/verilator/$log"; tail -n 5 "$log"; status=1; fi
done
[ $status = 0 ] && echo "NPU_TOP PROGRAMS: PASS" || echo "NPU_TOP PROGRAMS: FAIL"
exit $status
