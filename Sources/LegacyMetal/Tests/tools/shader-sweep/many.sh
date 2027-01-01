#!/bin/bash
# many.sh <list> <out>: build/many for the whole list, goes on in a new process after a crash or a hang of the compiler
T=${T:-$(cd "$(dirname "$0")" && pwd)/build}; : > "$2"; first=0; export MTL_SHADER_CACHE_SIZE=0
while ! tail -1 "$2" | grep -q '	END$'; do
  nice -n 15 "$T/many" "$1" $first >> "$2" 2>> "$2.err"; r=$?; last=$(tail -1 "$2" | cut -f1); [ "$last" = -1 ] && break
  case "$last" in ''|*[!0-9]*) echo "stopped: no number in the last line (exit $r)"; exit 1;; esac
  [ $r = 3 ] || echo " (ended with $r)" >> "$2"; first=$((last + 1))
done
echo "$(grep -oE ': ok( without rasterization| with 1s)?(;|$)' "$2" | wc -l | tr -d ' ') functions of $(grep -cE '^[0-9]+	' "$2") libraries built; in $(sed -E 's/: ok( without rasterization| with 1s)?(;|$)//g' "$2" | grep -cE '^[0-9]+	.*(: |NO LIBRARY)') something was refused"
