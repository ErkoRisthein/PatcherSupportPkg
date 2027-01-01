#!/bin/bash
# sweep.sh <compute|render> <list> <out folder> [wrapper...]: builds all functions of each shader library in the list (one path per line), a .tsv for each library. Goes on with the next
# function when the compiler ends the process or never answers. GPU=<part of the name> picks the GPU. It only builds, nothing is drawn or run.
T=$(cd "$(dirname "$0")" && pwd)/build; kind=$1; list=$2; O=$3; shift 3; mkdir -p "$O"; export MTL_SHADER_CACHE_SIZE=0
LLVM=${LLVM:-/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib}
while IFS= read -r lib; do
  n=$(echo "$lib" | sed 's#/System/Library/##; s#/Versions/./#/#; s#/Resources/#/#; s#\.framework##g; s#[/ ]#_#g'); f="$O/$n.$kind.tsv"; : > "$f"; first=0
  [ "$kind" = render ] && "$T/plan" "$LLVM" "$lib" > "$O/$n.plan" 2> "$O/$n.plan.err"
  for ((try = 0; try < 200; try++)); do
    if [ "$kind" = render ]; then nice -n 15 "$@" "$T/render" "$lib" "$O/$n.plan" $first >> "$f" 2> "$f.err"; else nice -n 15 "$@" "$T/ownfuncs" "$lib" $first >> "$f" 2> "$f.err"; fi
    r=$?; tail -1 "$f" | grep -qE 'END|NO LIBRARY' && break
    last=$(tail -1 "$f" | cut -f1); case "$last" in ''|*[!0-9]*) echo "stopped: no function number in the last line (exit $r)" >> "$f"; break;; esac
    echo "	ENDED with $r" >> "$f"; first=$((last + 1))
  done
done < "$list"
