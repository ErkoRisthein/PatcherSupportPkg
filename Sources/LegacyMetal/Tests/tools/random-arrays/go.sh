#!/bin/bash
# go.sh <first seed> <last seed> [kernels per seed, 60]: random kernels that fill an array from a buffer, then read and write it at fixed and computed places, in
# loops that can end early too. rk.py writes the same text as MSL and as C++; the C++ is compiled with -O0 and the address and undefined-behaviour checks and its
# results are the reference (s<seed>.want), so nothing that reads or writes outside an array gets to the GPU. run.m compares every value of 32 threads.
# GPU=<part of a name> chooses the GPU, PIXELS=1 draws the same code as fragment functions.
cd "$(dirname "$0")" || exit 1; n=${3:-60}; clang -w -O1 -fobjc-arc -framework Foundation -framework Metal -framework CoreGraphics -o run run.m || exit 1
for s in $(seq "$1" "$2"); do python3 -I rk.py "$s" "$n" "s$s" || exit 1
  clang++ -w -std=c++14 -O0 -fno-strict-aliasing -fsanitize=address,undefined -fno-sanitize-recover=all -fno-sanitize=pointer-overflow,alignment -o "s$s.cpu" "s$s.cpp" && "./s$s.cpu" "s$s.want" || { echo "seed $s: the CPU's copy stopped"; exit 1; }
  ./run "s$s" | sed "s/^/seed $s: /"; [ "${PIPESTATUS[0]}" = 99 ] && { echo "GPU ERROR, stopped"; exit 99; }; done; exit 0
