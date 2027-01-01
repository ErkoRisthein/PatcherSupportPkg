#!/bin/bash
# all.sh <GPU> <out folder> [stage...]: runs all expressions as kernels (K), vertex functions (V) and fragment functions (F), three files at a time
cd "$(dirname "$0")" || exit 1; gpu=$1; out=$2; shift 2; mkdir -p "$out"
for stage in ${@:-K V F}; do ls src/*.metal | xargs -P "${JOBS:-3}" -I{} ./run "$gpu" "$stage" "$out" {} > "$out/log-$stage.txt" 2>&1; done; grep -h BAD "$out"/log-*.txt
