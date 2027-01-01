#!/bin/bash
# spirv-cross.sh <folder>: fetches SPIRV-Cross's reference shaders in MSL (what MoltenVK's translator writes, 1,426 files; its own license, so not copied here), compiles them
# with Xcode's metal (at low priority, a few minutes) and lists the libraries in <folder>/list.txt. Then: build/many <folder>/list.txt > out.txt; grep -v ': ok' out.txt
T=$(cd "$(dirname "$0")" && pwd)/build; mkdir -p "$1" && cd "$1" || exit 1; export T HERE=$PWD LLVM=${LLVM:-/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib}
[ -d src ] || { git clone -q --depth 1 --filter=blob:none --sparse https://github.com/KhronosGroup/SPIRV-Cross.git src && git -C src sparse-checkout set reference; } || exit 1
mkdir -p msl lib err; find src/reference -path '*msl*' -type f ! -name '*.ios*' | while IFS= read -r f; do n=$(echo "$f" | sed -E 's#^src/reference/##; s#shaders-msl#msl#; s#[/ ]#__#g'); cp "$f" "msl/$n.metal"; done
one() { n=$(basename "$1" .metal); if xcrun -sdk macosx metal -w -o "lib/$n.metallib" "msl/$n.metal" > "err/$n.txt" 2>&1; then rm "err/$n.txt"; "$T/plan" "$LLVM" "lib/$n.metallib" > "lib/$n.plan" 2> /dev/null; fi; }
export -f one; find msl -name '*.metal' -print0 | sort -z | nice -n 19 xargs -0 -n 1 -P "${JOBS:-2}" bash -c 'one "$0"'
find "$HERE/lib" -name '*.metallib' | sort > list.txt; echo "$(wc -l < list.txt) libraries; refused by Xcode's front end, see err/: $(find err -type f | wc -l)"
