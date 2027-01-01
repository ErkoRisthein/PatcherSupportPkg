#!/bin/bash
# libraries.sh <folder>: compiles <folder>/msl/*.metal with Xcode's metal (JOBS at a time, at low priority; goes on where it stopped) and lists the libraries in <folder>/list.txt for many.sh
T=$(cd "$(dirname "$0")" && pwd)/build; cd "$1" || exit 1; export T LLVM=${LLVM:-/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib}
mkdir -p lib err
one() { n=$(basename "$1" .metal); [ -s "lib/$n.plan" ] && exit 0; if xcrun -sdk macosx metal -w -o "lib/$n.metallib" "msl/$n.metal" > "err/$n.txt" 2>&1; then rm "err/$n.txt"; "$T/plan" "$LLVM" "lib/$n.metallib" > "lib/$n.plan" 2> /dev/null; fi; }
export -f one; find msl -name '*.metal' -print0 | sort -z | nice -n 19 xargs -0 -n 1 -P "${JOBS:-2}" bash -c 'one "$0"'
find "$PWD/lib" -name '*.metallib' | sort > list.txt; echo "$(wc -l < list.txt) libraries; refused by Xcode's front end, see err/: $(find err -type f | wc -l)"
