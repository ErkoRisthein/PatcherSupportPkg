#!/bin/bash
# build.sh: writes the shaders and builds the program for this Mac
cd "$(dirname "$0")" && mkdir -p src && python3 -I expressions.py && clang -mmacosx-version-min=12.0 -fobjc-arc -O1 -Wall -Wno-unguarded-availability-new -framework Foundation -framework Metal -o run run.m
