#!/bin/bash
# build.sh: shapes.metal for macOS 12's language version and for the newest one that OCLP's old compilers take, and the runner
cd "$(dirname "$0")" && mkdir -p build && clang -w -arch x86_64 -arch arm64 -mmacosx-version-min=12.0 -fobjc-arc -framework Foundation -framework Metal -o build/shapes shapes.m &&
  xcrun -sdk macosx metal -std=macos-metal2.4 -o build/shapes24.metallib shapes.metal && xcrun -sdk macosx metal -std=metal3.1 -o build/shapes31.metallib shapes.metal && echo "built: build/shapes build/shapes24.metallib <GPU>"
