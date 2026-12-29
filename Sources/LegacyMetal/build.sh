#!/usr/bin/env bash
# build.sh: builds LegacyMetalCompat, IntelTextureAtomics and GeForceAIRCompat from source and regenerates the payload files in Universal-Binaries/
# that load them, for OCLP 3.0.0's "slimmed 3802" patch sets (Apple's own Metal, the old drivers and their 3802 compiler):
#   12.7.6-3802 and 12.7.6-3802-24 AppleIntelHD5000GraphicsMTLDriver.bundle/Contents/MacOS/ (Haswell)
#   11.7.10-3802 and 11.7.10-3802-24 AppleIntelHD4000GraphicsMTLDriver.bundle/Contents/MacOS/ (Ivy Bridge)
#                         libMTLIntelCompilerPlugin_real.dylib (+ weak load of IntelTextureAtomics.dylib), IntelTextureAtomics.dylib
#   12.0 Beta 6-3802 and 12.0 Beta 6-3802-24 GeForceAIRPlugin.bundle/Contents/MacOS/ (Kepler)
#                         GeForceAIRPlugin_real.dylib (+ weak load of GeForceAIRCompat.dylib), GeForceAIRCompat.dylib
#   all of these and 12.0 Beta 6-3802-25: the GPU's MTLDriver.bundle/Contents/MacOS/
#                         the MTLDriver (+ weak load of LegacyMetalCompat.dylib; Intel's calls PatchSamplerObject through a pointer,
#                         tools/redirect_sampler_call.py), LegacyMetalCompat.dylib
#   12.7.6-GCN-Extended-24 and -25 AMDMTLBronzeDriver.bundle/Contents/MacOS/ (GCN 1-3 without AVX2)
#                         AMDMTLBronzeDriver with the texture descriptor's offsets of that macOS (tools/fix_bronze_texture_descriptor.py)
# The stock inputs come from git (STOCK_REF, default: the merge base with origin/HEAD, the upstream default branch), never from
# the patched files in the working tree, so re-running it gives the same output. PAYLOAD=0 builds into build/ only.
# Everything is ad-hoc signed; release signing happens as for the rest of the payload. Needs Xcode command-line tools.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
UB=$ROOT/Universal-Binaries B=$HERE/build EXTENSIONS=System/Library/Extensions
HASWELL_SETS=("12.7.6-3802" "12.7.6-3802-24") HASWELL=$EXTENSIONS/AppleIntelHD5000GraphicsMTLDriver.bundle/Contents/MacOS
IVY_BRIDGE_SETS=("11.7.10-3802" "11.7.10-3802-24") IVY_BRIDGE=$EXTENSIONS/AppleIntelHD4000GraphicsMTLDriver.bundle/Contents/MacOS
KEPLER_SETS=("12.0 Beta 6-3802" "12.0 Beta 6-3802-24") KEPLER=$EXTENSIONS/GeForceAIRPlugin.bundle/Contents/MacOS
BRONZE_DARWINS="24 25" BRONZE=$EXTENSIONS/AMDMTLBronzeDriver.bundle/Contents/MacOS/AMDMTLBronzeDriver
DRIVERS=("AppleIntelHD5000GraphicsMTLDriver/12.7.6-3802" "AppleIntelHD5000GraphicsMTLDriver/12.7.6-3802-24"
    "AppleIntelHD4000GraphicsMTLDriver/11.7.10-3802" "AppleIntelHD4000GraphicsMTLDriver/11.7.10-3802-24"
    "GeForceMTLDriver/12.0 Beta 6-3802" "GeForceMTLDriver/12.0 Beta 6-3802-24" "GeForceMTLDriver/12.0 Beta 6-3802-25")  # <driver>/<set>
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
stock kepler-plugin "$KEPLER/$KEPLER_PLUGIN" "${KEPLER_SETS[@]}"
for darwin in $BRONZE_DARWINS; do stock "bronze-$darwin" "$BRONZE" "12.7.6-GCN-Extended-$darwin"; done
folder() { echo "$EXTENSIONS/$1.bundle/Contents/MacOS"; }  # <driver>
for entry in "${DRIVERS[@]}"; do driver=${entry%%/*} set=${entry#*/}; stock "$driver-$set" "$(folder "$driver")/$driver" "$set"; done

# only the Command Line Tools need their libc++ headers named
[[ "$(xcode-select -p)" == *CommandLineTools* ]] && export CPLUS_INCLUDE_PATH=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1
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
clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -dynamiclib -O2 -Wall -Wextra -Wno-unused-parameter \
    -framework Foundation -framework IOKit -framework Metal -install_name @loader_path/LegacyMetalCompat.dylib \
    "$HERE"/LegacyMetalCompat/*.m -o "$B/LegacyMetalCompat.dylib" &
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
for entry in "${DRIVERS[@]}"; do weak "${entry/\//-}" LegacyMetalCompat.dylib; done
cd "$B"
for driver in AppleIntelHD*-3802 AppleIntelHD*-3802-24; do python3 -I "$HERE/tools/redirect_sampler_call.py" "$driver" "$driver"; done
for darwin in $BRONZE_DARWINS; do
    cp "stock/bronze-$darwin" "bronze-$darwin"
    codesign --remove-signature "bronze-$darwin"
    python3 -I "$HERE/tools/fix_bronze_texture_descriptor.py" "bronze-$darwin" "$darwin"
done
codesign -f -s - LegacyMetalCompat.dylib "${DRIVERS[@]/\//-}" IntelTextureAtomics.dylib GeForceAIRCompat.dylib GeForceAIRCompat-test.dylib \
    haswell-plugin ivy-bridge-plugin kepler-plugin $(printf 'bronze-%s ' $BRONZE_DARWINS) 2>/dev/null
if [ "${PAYLOAD:-1}" = 1 ]; then
    install_plugin() {  # <patched plugin> <its path in a set> <adapter> <set>...
        local set
        for set in "${@:4}"; do cp "$1" "$UB/$set/$2"; cp "$3" "$UB/$set/$(dirname "$2")/"; done
    }
    install_plugin haswell-plugin "$HASWELL/$INTEL_PLUGIN" IntelTextureAtomics.dylib "${HASWELL_SETS[@]}"
    install_plugin ivy-bridge-plugin "$IVY_BRIDGE/$INTEL_PLUGIN" IntelTextureAtomics.dylib "${IVY_BRIDGE_SETS[@]}"
    install_plugin kepler-plugin "$KEPLER/$KEPLER_PLUGIN" GeForceAIRCompat.dylib "${KEPLER_SETS[@]}"
    for entry in "${DRIVERS[@]}"; do
        driver=${entry%%/*} set=${entry#*/}
        cp "$driver-$set" "$UB/$set/$(folder "$driver")/$driver"
        cp LegacyMetalCompat.dylib "$UB/$set/$(folder "$driver")/"
    done
    for darwin in $BRONZE_DARWINS; do cp "bronze-$darwin" "$UB/12.7.6-GCN-Extended-$darwin/$BRONZE"; done
fi
shasum -a 256 LegacyMetalCompat.dylib "${DRIVERS[@]/\//-}" IntelTextureAtomics.dylib GeForceAIRCompat.dylib haswell-plugin ivy-bridge-plugin kepler-plugin $(printf 'bronze-%s ' $BRONZE_DARWINS)
