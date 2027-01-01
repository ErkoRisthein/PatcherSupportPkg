#!/bin/bash
# tint.sh <folder>: fetches the reference shaders of Tint (Chrome's translator for WebGPU, 19,080 programs; its own license, so not copied here), packs 25 into a file and compiles them,
# 20 minutes with two jobs. Then: LIMIT=120 bash many.sh <folder>/list.txt out.txt; tr ';' '\n' < out.txt | grep -v ': ok'; <folder>/names.txt has where each came from
here=$(cd "$(dirname "$0")" && pwd); mkdir -p "$1" && cd "$1" || exit 1
[ -d src ] || { git clone -q --depth 1 --filter=blob:none --sparse https://github.com/google/dawn.git src && git -C src sparse-checkout set --no-cone '/test/tint/**/*.expected.msl'; } || exit 1
python3 "$here/tint.py" src/test/tint . && bash "$here/libraries.sh" "$PWD"
