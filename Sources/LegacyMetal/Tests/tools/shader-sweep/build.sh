#!/bin/bash
# build.sh: builds the three programs and the reader into build/
cd "$(dirname "$0")" && mkdir -p build || exit 1
for f in idioms ownfuncs render many; do clang -arch x86_64 -mmacosx-version-min=12.0 -fobjc-arc -O1 -Wall -Wno-unguarded-availability-new -framework Foundation -framework Metal -o build/$f $f.m || exit 1; done
clang -arch x86_64 -O1 -o build/plan plan.c
