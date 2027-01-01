#!/usr/bin/env bash
# Runs MNIST and person_crop on npu_top (tb/net/npu_net_tb.sv) against the golden logits.
#   bash tb/net/run_nets.sh verilator       Linux/WSL
#   bash tb/net/run_nets.sh questa          Git Bash or Linux, vlog/vsim on PATH
# MNIST_IMAGES  number of MNIST images. Default: 1000 if data/MNIST/raw holds the test set, else the 100 of
#               the export. Up to 10000.
# FW            directory of read.itcm.hex and cpu.itcm.hex. Default: the verification firmware tb/net/fw;
#               `make -C sw test` passes the product firmware, sw/build/net.
# NET_LOGS      directory of the logs, default build/nets/logs
# Every run must end as expected, or the script exits with 1.
set -u
cd "$(dirname "$0")/../.."
SIM=${1:-verilator}; B=build/nets; L=${NET_LOGS:-$B/logs}; FW=${FW:-tb/net/fw}; status=0
mkdir -p "$L"
PY=$(command -v python3 || command -v python) || { echo "run_nets.sh: no python"; exit 1; }
RAW=data/MNIST/raw
if [ -f "$RAW/t10k-images-idx3-ubyte" ]; then N=${MNIST_IMAGES:-1000}; SRC="--mnist-dir $RAW"; else N=${MNIST_IMAGES:-100}; SRC=""; fi
"$PY" model/py/pack_weights.py --net mnist  --images "$N" $SRC --out $B/mnist  || exit 1
"$PY" model/py/pack_weights.py --net person --images 100       --out $B/person || exit 1

SVA="tb/sva/npu_sva_pkg.sv tb/sva/mac_engine_sva.sv tb/sva/mac_engine_bind.sv tb/sva/npu_top_sva.sv"
case "$SIM" in
    verilator)
        make -C sim/verilator build/net_tb/Vnpu_net_tb > "$L/build.log" 2>&1 || { tail -n 20 "$L/build.log"; exit 1; }
        simulate() { log=$1; shift; (sim/verilator/build/net_tb/Vnpu_net_tb "$@" > "$log" 2>&1; exit 0) 2> /dev/null; } ;;   # $fatal aborts
    questa)
        rm -rf $B/work; vlib $B/work > /dev/null
        vlog -sv -work $B/work -f rtl/rtl.f $SVA tb/net/npu_net_tb.sv tb/directed/npu_top_chk.sv > "$L/build.log" 2>&1 ||
            { cat "$L/build.log"; exit 1; }
        simulate() { log=$1; shift; vsim -c -lib $B/work npu_net_tb npu_top_chk_bind "$@" -do "run -all; quit -f" 2>&1 |
                     sed 's/^# //' > "$log"; } ;;
    *)  echo "usage: run_nets.sh verilator|questa"; exit 2 ;;
esac

# expect <PASS|FAIL> <name> <plusargs...>
expect() {
    local want=$1 name=$2 log ok=0; shift 2
    log=$L/$name.log; rm -f "$log"
    simulate "$log" "$@"
    if [ "$want" = PASS ]; then
        grep -q "^RESULT: PASS" "$log" && ! grep -qE "^(MISMATCH|SVA: FAIL|\*\* (Error|Fatal))" "$log" && ok=1
    else    # a negative test: it must fail because logits differ, not for another reason
        grep -q "^RESULT: FAIL" "$log" && grep -q "^MISMATCH" "$log" && ! grep -qE "^SVA: FAIL|TIMEOUT|no SIM_CTRL PASS" "$log" && ok=1
    fi
    if [ $ok = 1 ]; then echo "ok    $name (RESULT: $want, as expected)"
    else echo "WRONG $name: expected RESULT: $want, see $log"; tail -n 8 "$log"; status=1; fi
    grep "^NET " "$log" | sed 's/^NET /        /'
}

M=+NET0=$B/mnist; P=+NET0=$B/person; READ=+ITCM=$FW/read.itcm.hex; CPU=+ITCM=$FW/cpu.itcm.hex
expect PASS mnist_read            $READ $M
expect PASS person_read           $READ $P
expect PASS mnist_shuffled        $READ $M +ORDER_SEED=7
expect PASS person_shuffled       $READ $P +ORDER_SEED=7
expect PASS mnist_reset_person    $READ $M +NET1=$B/person +N_BATCH=5
expect FAIL mnist_corrupt_weight  $READ $M +N_BATCH=1 +CORRUPT=1
expect FAIL person_corrupt_weight $READ $P +N_BATCH=1 +CORRUPT=1
expect PASS mnist_cpu             $CPU  $M +N_BATCH=2
expect PASS person_cpu            $CPU  $P +N_BATCH=1
if [ $status = 0 ]; then echo "NETS: PASS"; else echo "NETS: FAIL"; fi
exit $status
