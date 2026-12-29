#!/usr/bin/env bash
# build.sh: builds LegacyMetalCompat, IntelTextureAtomics and GeForceAIRCompat from source and regenerates the payload files in Universal-Binaries/
# that load them, for OCLP 3.0.0's "slimmed 3802" patch sets (Apple's own Metal, the old drivers and their 3802 compiler):
#   12.7.6-3802 and 12.7.6-3802-24 AppleIntelHD5000GraphicsMTLDriver.bundle/Contents/MacOS/ (Haswell)
#   11.7.10-3802 and 11.7.10-3802-24 AppleIntelHD4000GraphicsMTLDriver.bundle/Contents/MacOS/ (Ivy Bridge)
#                         libMTLIntelCompilerPlugin_real.dylib (+ weak load of IntelTextureAtomics.dylib), IntelTextureAtomics.dylib
#   12.7.6, 12.7.6-23 and 12.7.6-23.4 AppleIntelFramebufferAzul.kext/Contents/Info.plist (Haswell; tools/relax_haswell_rc6.py)
#   12.0 Beta 6-3802 and 12.0 Beta 6-3802-24 GeForceAIRPlugin.bundle/Contents/MacOS/ (Kepler)
#                         GeForceAIRPlugin_real.dylib (+ weak load of GeForceAIRCompat.dylib), GeForceAIRCompat.dylib
#   all of these and 12.0 Beta 6-3802-25: the GPU's MTLDriver.bundle/Contents/MacOS/
#                         the MTLDriver (+ weak load of LegacyMetalCompat.dylib; Intel's calls PatchSamplerObject through a pointer,
#                         tools/redirect_calls.py), LegacyMetalCompat.dylib
#   12.7.6-GCN-Extended-24 and -25 AMDMTLBronzeDriver.bundle/Contents/MacOS/ (GCN 1-3 without AVX2)
#                         AMDMTLBronzeDriver with the texture descriptor's offsets of that macOS (tools/fix_bronze_texture_descriptor.py) and
#                         right viewport state (tools/fix_bronze_driver.py) (+ weak loads of the libraries), AMDBronzeCompat.dylib, LegacyMetalCompat.dylib
#   12.7.6-GCN-Extended-22 and -23 AMDShared.bundle/Contents/ (their shader compiler; -23 is also installed on macOS 15 and 26)
#                         MacOS/AMDSharedOriginal.dylib (+ weak load of AMDTextureAtomics.dylib), MacOS/AMDTextureAtomics.dylib,
#                         MacOS/AMDShared (tools/pass_bitcode_through.py), PlugIns/libAMDIL902.dylib (libAMDIL902/make_parser_fix.py)
# The stock inputs come from git (STOCK_REF, default: the merge base with origin/HEAD, the upstream default branch), never from
# the patched files in the working tree, so re-running it gives the same output. PAYLOAD=0 builds into build/ only.
# Everything is ad-hoc signed; release signing happens as for the rest of the payload. Needs Xcode command-line tools.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
UB=$ROOT/Universal-Binaries B=$HERE/build EXTENSIONS=System/Library/Extensions
FORCE_FEEDBACK=System/Library/Frameworks/ForceFeedback.framework/Versions/A
HASWELL_SETS=("12.7.6-3802" "12.7.6-3802-24") HASWELL=$EXTENSIONS/AppleIntelHD5000GraphicsMTLDriver.bundle/Contents/MacOS
FRAMEBUFFER_SETS=("12.7.6" "12.7.6-23" "12.7.6-23.4") FRAMEBUFFER=$EXTENSIONS/AppleIntelFramebufferAzul.kext/Contents/Info.plist
IVY_BRIDGE_SETS=("11.7.10-3802" "11.7.10-3802-24") IVY_BRIDGE=$EXTENSIONS/AppleIntelHD4000GraphicsMTLDriver.bundle/Contents/MacOS
KEPLER_SETS=("12.0 Beta 6-3802" "12.0 Beta 6-3802-24") KEPLER=$EXTENSIONS/GeForceAIRPlugin.bundle/Contents/MacOS
BRONZE_DARWINS="24 25" BRONZE_LAYOUT_CALLS=10 BRONZE=$EXTENSIONS/AMDMTLBronzeDriver.bundle/Contents/MacOS/AMDMTLBronzeDriver
AMD_COMPILER_SETS=("12.7.6-GCN-Extended-22" "12.7.6-GCN-Extended-23") AMD_COMPILER=$EXTENSIONS/AMDShared.bundle/Contents
DRIVERS=("AppleIntelHD5000GraphicsMTLDriver/12.7.6-3802" "AppleIntelHD5000GraphicsMTLDriver/12.7.6-3802-24"
    "AppleIntelHD4000GraphicsMTLDriver/11.7.10-3802" "AppleIntelHD4000GraphicsMTLDriver/11.7.10-3802-24"
    "GeForceMTLDriver/12.0 Beta 6-3802" "GeForceMTLDriver/12.0 Beta 6-3802-24" "GeForceMTLDriver/12.0 Beta 6-3802-25")  # <driver>/<set>
COMPAT_DRIVERS="AppleIntelHD5000GraphicsMTLDriver AppleIntelHD4000GraphicsMTLDriver GeForceMTLDriver AMDMTLBronzeDriver"
INTEL_PLUGIN=libMTLIntelCompilerPlugin_real.dylib KEPLER_PLUGIN=GeForceAIRPlugin_real.dylib
rm -rf "$B"; mkdir -p "$B/stock"
STOCK=${STOCK_REF:-$(git -C "$ROOT" merge-base HEAD origin/HEAD)}
stock() {  # <file name in build/stock> <path in each set> <set>...: takes the file from the first set; the others must have the same
    local name=$1 path=$2 first=$3 set
    git -C "$ROOT" show "$STOCK:Universal-Binaries/$first/$path" > "$B/stock/$name"
    for set in "${@:4}"; do
        [ "$(git -C "$ROOT" rev-parse "$STOCK:Universal-Binaries/$set/$path")" = "$(git -C "$ROOT" rev-parse "$STOCK:Universal-Binaries/$first/$path")" ] ||
            { echo "$path differs between $first and $set" >&2; exit 1; }
    done
}
stock haswell-plugin "$HASWELL/$INTEL_PLUGIN" "${HASWELL_SETS[@]}"
stock ivy-bridge-plugin "$IVY_BRIDGE/$INTEL_PLUGIN" "${IVY_BRIDGE_SETS[@]}"
for set in "${FRAMEBUFFER_SETS[@]}"; do stock "framebuffer-$set.plist" "$FRAMEBUFFER" "$set"; done
stock kepler-plugin "$KEPLER/$KEPLER_PLUGIN" "${KEPLER_SETS[@]}"
for darwin in $BRONZE_DARWINS; do stock "bronze-$darwin" "$BRONZE" "12.7.6-GCN-Extended-$darwin"; done
stock amd-compiler "$AMD_COMPILER/MacOS/AMDSharedOriginal.dylib" "${AMD_COMPILER_SETS[@]}"
for set in "${AMD_COMPILER_SETS[@]}"; do stock "amd-wrapper-${set##*-}" "$AMD_COMPILER/MacOS/AMDShared" "$set"; done
stock libAMDIL902.dylib "$AMD_COMPILER/PlugIns/libAMDIL902.dylib" "${AMD_COMPILER_SETS[@]}"
folder() { echo "$EXTENSIONS/$1.bundle/Contents/MacOS"; }  # <driver>
for entry in "${DRIVERS[@]}"; do driver=${entry%%/*} set=${entry#*/}; stock "$driver-$set" "$(folder "$driver")/$driver" "$set"; done

source "$HERE/Common/cxx-headers.sh"
adapter() {  # <output> <bundle> <sources and flags>...
    clang++ -arch x86_64 -mmacosx-version-min=13.0 -std=c++17 -dynamiclib -O2 -Wall -Wl,-no_warn_inits -I"$HERE/Common" \
        -install_name "/System/Library/Extensions/$2/Contents/MacOS/${1/-test/}" "${@:3}" -o "$B/$1"
}
"$HERE/NVIDIAAdapter/make_tbd.sh"  # its libLLVM link stub, from the functions nvair.cpp uses
adapter IntelTextureAtomics.dylib AppleIntelHD5000GraphicsMTLDriver.bundle "$HERE/IntelAdapter/intelatomics.cpp" "$HERE/IntelAdapter/libLLVM3802.tbd" &
adapter GeForceAIRCompat.dylib GeForceAIRPlugin.bundle "$HERE/NVIDIAAdapter/nvair.cpp" "$HERE/NVIDIAAdapter/libLLVM3802.tbd" &
# for DYLD_INSERT_LIBRARIES with Tests/tools/localcc.dylib (interposes PassManager::run)
adapter GeForceAIRCompat-test.dylib GeForceAIRPlugin.bundle -DNVAIR_INTERPOSE -Wl,-not_for_dyld_shared_cache \
    "$HERE/NVIDIAAdapter/nvair.cpp" "$HERE/NVIDIAAdapter/libLLVM3802.tbd" &
# what the shader compilers' adapters and patches are made from: apps' shader caches are keyed on it (LegacyMetalCompat/ShaderCacheKey.m)
ADAPTERS=$(cd "$HERE" && find IntelAdapter NVIDIAAdapter AMDAdapter libAMDIL902 Common tools -type f ! -name '.*' ! -name '*.tbd' | LC_ALL=C sort | tr '\n' '\0' | xargs -0 cat | shasum -a 256 | cut -c1-32)
for driver in $COMPAT_DRIVERS; do  # a copy for each driver, build/<driver>/LegacyMetalCompat.dylib: they differ in their class names
    mkdir -p "$B/$driver"
    clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -dynamiclib -O2 -Wall -Wextra -Wno-unused-parameter -I"$HERE/Common" -DLEGACY_METAL_ADAPTERS="\"$ADAPTERS\"" -DLEGACY_METAL_DRIVER="\"$driver\"" \
        -framework Foundation -framework IOKit -framework Metal -install_name @loader_path/LegacyMetalCompat.dylib \
        "$HERE"/LegacyMetalCompat/*.m -o "$B/$driver/LegacyMetalCompat.dylib" &
done
clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -dynamiclib -O2 -Wall -Wextra -fvisibility=hidden -Wl,-no_warn_inits -DLEGACY_METAL_DRIVER='"ForceFeedback"' -framework Foundation -framework IOKit \
    -install_name "/$FORCE_FEEDBACK/ForceFeedback" -compatibility_version 1.0.0 -current_version 1.0.2 \
    "$HERE/ForceFeedback/ForceFeedback.m" "$HERE"/LegacyMetalCompat/{ModelCheck,ImportStubs,Environment}.m -o "$B/ForceFeedback" &
clang -arch x86_64 -mmacosx-version-min=13.0 -dynamiclib -O2 -Wall -Wl,-no_warn_inits \
    -install_name /System/Library/Extensions/AMDShared.bundle/Contents/MacOS/AMDTextureAtomics.dylib "$HERE/AMDAdapter/texatomic.c" \
    "$HERE/AMDAdapter/sihazard.c" "$HERE/AMDAdapter/SCLib.tbd" "$HERE/AMDAdapter/libAMDIL902.tbd" -lc++ -o "$B/AMDTextureAtomics.dylib" &
clang -arch x86_64 -mmacosx-version-min=13.0 -dynamiclib -fobjc-arc -O2 -Wall -Wl,-no_warn_inits -I"$HERE/Common" \
    -install_name /System/Library/Extensions/AMDMTLBronzeDriver.bundle/Contents/MacOS/AMDBronzeCompat.dylib \
    -framework Foundation -framework Metal "$HERE/BronzeCompat/BronzeCompat.m" -o "$B/AMDBronzeCompat.dylib" &
for job in $(jobs -p); do wait "$job"; done

weak() {  # <stock file> <dylib beside it>
    cp "$B/stock/$1" "$B/$1.unsigned"
    codesign --remove-signature "$B/$1.unsigned"
    case $1 in GeForceMTLDriver-*) python3 -I "$HERE/tools/fix_kepler_driver.py" "$B/$1.unsigned" ;; esac
    python3 -I "$HERE/tools/add_weak_dylib.py" "$B/$1.unsigned" "$B/$1" "@loader_path/$2"
}
weak haswell-plugin IntelTextureAtomics.dylib
weak ivy-bridge-plugin IntelTextureAtomics.dylib
weak kepler-plugin GeForceAIRCompat.dylib
weak amd-compiler AMDTextureAtomics.dylib
for darwin in $BRONZE_DARWINS; do
    weak "bronze-$darwin" AMDBronzeCompat.dylib
    python3 -I "$HERE/tools/add_weak_dylib.py" "$B/bronze-$darwin" "$B/bronze-$darwin" @loader_path/LegacyMetalCompat.dylib
done
for entry in "${DRIVERS[@]}"; do weak "${entry/\//-}" LegacyMetalCompat.dylib; done
cd "$B"
for set in "${FRAMEBUFFER_SETS[@]}"; do python3 -I "$HERE/tools/relax_haswell_rc6.py" "stock/framebuffer-$set.plist" "framebuffer-$set.plist"; done
SAMPLER_PATCH=__ZN10CHAL_INTEL11ChalContext18PatchSamplerObjectEPKNS_20tagArgumentPatchInfoERK16sSamplerArgumentPNS_20tagCHALCommandPacketEPK16sTextureArgument
for driver in AppleIntelHD*-3802 AppleIntelHD*-3802-24; do python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" $SAMPLER_PATCH 1; done
for darwin in $BRONZE_DARWINS; do
    python3 -I "$HERE/tools/fix_bronze_texture_descriptor.py" "bronze-$darwin" "$darwin"
    python3 -I "$HERE/tools/fix_bronze_driver.py" "bronze-$darwin"
    python3 -I "$HERE/tools/redirect_calls.py" "bronze-$darwin" "bronze-$darwin" _AddrComputeSurfaceInfo "$BRONZE_LAYOUT_CALLS"
done
python3 -I "$HERE/libAMDIL902/make_parser_fix.py" stock/libAMDIL902.dylib libAMDIL902.dylib
for wrapper in amd-wrapper-22 amd-wrapper-23; do
    cp "stock/$wrapper" "$wrapper"
    codesign --remove-signature "$wrapper"
    python3 -I "$HERE/tools/pass_bitcode_through.py" "$wrapper" "$wrapper"
done
codesign -f -s - ForceFeedback */LegacyMetalCompat.dylib "${DRIVERS[@]/\//-}" IntelTextureAtomics.dylib GeForceAIRCompat.dylib GeForceAIRCompat-test.dylib \
    AMDTextureAtomics.dylib AMDBronzeCompat.dylib libAMDIL902.dylib \
    haswell-plugin ivy-bridge-plugin kepler-plugin amd-compiler amd-wrapper-22 amd-wrapper-23 $(printf 'bronze-%s ' $BRONZE_DARWINS) 2>/dev/null
if [ "${PAYLOAD:-1}" = 1 ]; then
    install_plugin() {  # <patched plugin> <its path in a set> <adapter> <set>...
        local set
        for set in "${@:4}"; do cp "$1" "$UB/$set/$2"; cp "$3" "$UB/$set/$(dirname "$2")/"; done
    }
    install_plugin haswell-plugin "$HASWELL/$INTEL_PLUGIN" IntelTextureAtomics.dylib "${HASWELL_SETS[@]}"
    for set in "${FRAMEBUFFER_SETS[@]}"; do cp "framebuffer-$set.plist" "$UB/$set/$FRAMEBUFFER"; done
    install_plugin ivy-bridge-plugin "$IVY_BRIDGE/$INTEL_PLUGIN" IntelTextureAtomics.dylib "${IVY_BRIDGE_SETS[@]}"
    install_plugin kepler-plugin "$KEPLER/$KEPLER_PLUGIN" GeForceAIRCompat.dylib "${KEPLER_SETS[@]}"
    for entry in "${DRIVERS[@]}"; do
        driver=${entry%%/*} set=${entry#*/}
        cp "$driver-$set" "$UB/$set/$(folder "$driver")/$driver"
        cp "$driver/LegacyMetalCompat.dylib" "$UB/$set/$(folder "$driver")/"
    done
    mkdir -p "$UB/LegacyMetal/$FORCE_FEEDBACK" && cp ForceFeedback "$UB/LegacyMetal/$FORCE_FEEDBACK/"
    for darwin in $BRONZE_DARWINS; do
        cp "bronze-$darwin" "$UB/12.7.6-GCN-Extended-$darwin/$BRONZE"
        cp AMDBronzeCompat.dylib AMDMTLBronzeDriver/LegacyMetalCompat.dylib "$UB/12.7.6-GCN-Extended-$darwin/$(dirname "$BRONZE")/"
    done
    for set in "${AMD_COMPILER_SETS[@]}"; do
        cp amd-compiler "$UB/$set/$AMD_COMPILER/MacOS/AMDSharedOriginal.dylib"
        cp "amd-wrapper-${set##*-}" "$UB/$set/$AMD_COMPILER/MacOS/AMDShared"
        cp AMDTextureAtomics.dylib "$UB/$set/$AMD_COMPILER/MacOS/"
        cp libAMDIL902.dylib "$UB/$set/$AMD_COMPILER/PlugIns/"
    done
fi
shasum -a 256 */LegacyMetalCompat.dylib "${DRIVERS[@]/\//-}" IntelTextureAtomics.dylib GeForceAIRCompat.dylib haswell-plugin ivy-bridge-plugin kepler-plugin $(printf 'bronze-%s ' $BRONZE_DARWINS)
