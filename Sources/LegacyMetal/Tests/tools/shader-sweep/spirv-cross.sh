#!/bin/bash
# spirv-cross.sh <folder>: fetches SPIRV-Cross's reference shaders in MSL (what MoltenVK's translator writes, 1,426 files; its own license, so not copied here) and compiles them,
# a few minutes. Then: bash many.sh <folder>/list.txt out.txt; grep -v ': ok' out.txt
here=$(cd "$(dirname "$0")" && pwd); mkdir -p "$1/msl" && cd "$1" || exit 1
[ -d src ] || { git clone -q --depth 1 --filter=blob:none --sparse https://github.com/KhronosGroup/SPIRV-Cross.git src && git -C src sparse-checkout set reference; } || exit 1
find src/reference -path '*msl*' -type f ! -name '*.ios*' | while IFS= read -r f; do n=$(echo "$f" | sed -E 's#^src/reference/##; s#shaders-msl#msl#; s#[/ ]#__#g'); cp "$f" "msl/$n.metal"; done
bash "$here/libraries.sh" "$PWD"
