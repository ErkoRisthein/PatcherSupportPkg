#!/usr/bin/env bash
# build.sh: builds LegacyMetalCompat, IntelTextureAtomics and GeForceAIRCompat from source and regenerates the payload files in Universal-Binaries/
# that load them, for OCLP 3.0.0's "slimmed 3802" patch sets (Apple's own Metal, the old drivers and their 3802 compiler):
#   12.7.6-3802 and 12.7.6-3802-24 AppleIntelHD5000GraphicsMTLDriver.bundle/Contents/MacOS/ (Haswell)
#   11.7.10-3802 and 11.7.10-3802-24 AppleIntelHD4000GraphicsMTLDriver.bundle/Contents/MacOS/ (Ivy Bridge)
#                         libMTLIntelCompilerPlugin_real.dylib (+ weak load of IntelTextureAtomics.dylib), IntelTextureAtomics.dylib
#   12.7.6, 12.7.6-23 and 12.7.6-23.4 AppleIntelFramebufferAzul.kext/Contents/Info.plist (Haswell; tools/relax_haswell_rc6.py)
#   12.0 Beta 6-3802 and 12.0 Beta 6-3802-24 GeForceAIRPlugin.bundle/Contents/MacOS/ (Kepler)
#                         GeForceAIRPlugin_real.dylib (+ weak load of GeForceAIRCompat.dylib), GeForceAIRCompat.dylib
#   11.7.10-3802-21 (Ivy Bridge) and 12.0 Beta 6 (Kepler), the sets of macOS 12: the same plugins under their own names
#                         libMTLIntelCompilerPlugin.dylib and GeForceAIRPlugin (+ weak load of the adapter), the adapter
#   all of the 3802 sets above and 12.0 Beta 6-3802-25: the GPU's MTLDriver.bundle/Contents/MacOS/
#                         the MTLDriver (+ weak load of LegacyMetalCompat.dylib; Intel's calls PatchSamplerObject, Ivy Bridge's also the functions that set up samplers, through a pointer,
#                         tools/redirect_calls.py; Haswell's allows more private memory, tools/fix_haswell_scratch.py), LegacyMetalCompat.dylib
#   12.7.6-31001, -24 and -25 (Broadwell), 12.5, 12.5-24, 12.5-25 and 12.5-GCN-SKL-22 to -25 (Skylake), 12.5, 12.5-24 and 12.5-25 (Vega, Navi): the GPU's MTLDriver.bundle/Contents/MacOS/
#                         the MTLDriver (+ weak load of LegacyMetalCompat.dylib), LegacyMetalCompat.dylib
#   12.7.6-GCN-Extended-22 to -25 (GCN 1-3 without AVX2), 12.5, 12.5-24, 12.5-25 and 12.5-GCN-SKL-22 to -25 (Polaris)
#                         AMDMTLBronzeDriver.bundle/Contents/MacOS/AMDMTLBronzeDriver with right viewport state (tools/fix_bronze_driver.py),
#                         its layout calls through a pointer (tools/redirect_calls.py) and, in 12.7.6-GCN-Extended-24 and -25, the texture
#                         descriptor's offsets of that macOS (tools/fix_bronze_texture_descriptor.py) (+ weak loads of the libraries),
#                         AMDBronzeCompat.dylib, LegacyMetalCompat.dylib
#   12.7.6-GCN-Extended-22 and -23 AMDShared.bundle/Contents/ (their shader compiler; -23 is also installed on macOS 15 and 26)
#                         MacOS/AMDSharedOriginal.dylib (+ weak load of AMDTextureAtomics.dylib), MacOS/AMDTextureAtomics.dylib,
#                         MacOS/AMDShared (tools/pass_bitcode_through.py), PlugIns/libAMDIL902.dylib (libAMDIL902/make_parser_fix.py)
#   12.5, 12.5-25 and 12.5-GCN-25 AMDShared.bundle/Contents/ (the shader compiler of Polaris, Vega and Navi; on macOS 26 12.5-GCN-25 is Polaris', 12.5-25 the others')
#                         MacOS/AMDShared (+ weak load of AMDTextureAtomics.dylib), MacOS/AMDTextureAtomics.dylib, PlugIns/libAMDIL902.dylib
#   LegacyMetal ForceFeedback.framework/Versions/A/ForceFeedback, the stand-in that lets Chromium use these GPUs (ForceFeedback/)
# The stock inputs come from git (STOCK_REF, default: the commit before the one that added this folder), never from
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
BRONZE_SETS=("12.7.6-GCN-Extended-22" "12.7.6-GCN-Extended-23" "12.7.6-GCN-Extended-24" "12.7.6-GCN-Extended-25"
    "12.5" "12.5-24" "12.5-25" "12.5-GCN-SKL-22" "12.5-GCN-SKL-23" "12.5-GCN-SKL-24" "12.5-GCN-SKL-25")
BRONZE_LAYOUT_CALLS=10 BRONZE_DEPTH_TABLE_CALLS=3 BRONZE_PACK_CLEAR_CALLS=2 BRONZE_DRAW_CLEAR_CALLS=1 BRONZE_FMASK_DESCRIPTOR_CALLS=1 BRONZE_RESOLVE_CALLS=3 BRONZE=$EXTENSIONS/AMDMTLBronzeDriver.bundle/Contents/MacOS/AMDMTLBronzeDriver
# The Darwin whose texture descriptors the set's driver reads untranslated, at Monterey's offsets. No answer for the rest: impostor.dylib
# translates them in 12.5-25 and 12.5-GCN-SKL, and the sets of macOS 13 and 14 and 12.5-24 stay as they are (FIXES.md, known limitations).
untranslated_texture_descriptors() { case $1 in 12.7.6-GCN-Extended-2[45]) echo "${1##*-}" ;; esac; }
bronze() { echo "bronze-${1#12.7.6-GCN-Extended-}"; }  # <set>: its driver in build/ (bronze-24, bronze-12.5-24); the signature's identifier is this name
BRONZE_FILES=() && for set in "${BRONZE_SETS[@]}"; do BRONZE_FILES+=("$(bronze "$set")"); done
AMD_COMPILER_SETS=("12.7.6-GCN-Extended-22" "12.7.6-GCN-Extended-23") AMD_COMPILER=$EXTENSIONS/AMDShared.bundle/Contents
AMD_UNWRAPPED_COMPILER_SETS=("12.5" "12.5-25" "12.5-GCN-25")  # no wrapper: AMDShared is the plugin itself
DRIVERS=("AppleIntelHD5000GraphicsMTLDriver/12.7.6-3802" "AppleIntelHD5000GraphicsMTLDriver/12.7.6-3802-24"
    "AppleIntelHD4000GraphicsMTLDriver/11.7.10-3802" "AppleIntelHD4000GraphicsMTLDriver/11.7.10-3802-24"
    "GeForceMTLDriver/12.0 Beta 6-3802" "GeForceMTLDriver/12.0 Beta 6-3802-24" "GeForceMTLDriver/12.0 Beta 6-3802-25"
    AppleIntelBDWGraphicsMTLDriver/12.7.6-31001{,-24,-25} AppleIntelSKLGraphicsMTLDriver/12.5{,-24,-25,-GCN-SKL-22,-GCN-SKL-23,-GCN-SKL-24,-GCN-SKL-25}
    AMDRadeonX5000MTLDriver/12.5{,-24,-25} AMDRadeonX6000MTLDriver/12.5{,-24,-25})  # <driver>/<set>
COMPAT_DRIVERS="AppleIntelHD5000GraphicsMTLDriver AppleIntelHD4000GraphicsMTLDriver AppleIntelBDWGraphicsMTLDriver AppleIntelSKLGraphicsMTLDriver GeForceMTLDriver AMDMTLBronzeDriver AMDRadeonX5000MTLDriver AMDRadeonX6000MTLDriver"
INTEL_PLUGIN=libMTLIntelCompilerPlugin_real.dylib KEPLER_PLUGIN=GeForceAIRPlugin_real.dylib
# macOS 12 has no wrappers: the plugins keep their names
IVY_BRIDGE_MONTEREY_SET="11.7.10-3802-21" KEPLER_MONTEREY_SET="12.0 Beta 6" INTEL_MONTEREY_PLUGIN=${INTEL_PLUGIN/_real/} KEPLER_MONTEREY_PLUGIN=GeForceAIRPlugin
rm -rf "$B"; mkdir -p "$B/stock"
STOCK=${STOCK_REF:-$(git -C "$ROOT" log --format=%H -- Sources/LegacyMetal | tail -1)^}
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
stock ivy-bridge-monterey-plugin "$IVY_BRIDGE/$INTEL_MONTEREY_PLUGIN" "$IVY_BRIDGE_MONTEREY_SET"
stock kepler-monterey-plugin "$KEPLER/$KEPLER_MONTEREY_PLUGIN" "$KEPLER_MONTEREY_SET"
for set in "${BRONZE_SETS[@]}"; do stock "$(bronze "$set")" "$BRONZE" "$set"; done
stock amd-compiler "$AMD_COMPILER/MacOS/AMDSharedOriginal.dylib" "${AMD_COMPILER_SETS[@]}"
for set in "${AMD_COMPILER_SETS[@]}"; do stock "amd-wrapper-${set##*-}" "$AMD_COMPILER/MacOS/AMDShared" "$set"; done
stock libAMDIL902.dylib "$AMD_COMPILER/PlugIns/libAMDIL902.dylib" "${AMD_COMPILER_SETS[@]}"
for set in "${AMD_UNWRAPPED_COMPILER_SETS[@]}"; do
    stock "amd-compiler-$set" "$AMD_COMPILER/MacOS/AMDShared" "$set"
    stock "libAMDIL902-$set.dylib" "$AMD_COMPILER/PlugIns/libAMDIL902.dylib" "$set"
done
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
# LegacyMetalCompat: a copy for each driver, build/<driver>/LegacyMetalCompat.dylib. They differ in their class names, so most sources are compiled once.
compile_compat() {  # <source> <driver, or "every">
    clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -I"$HERE/Common" -DLEGACY_METAL_ADAPTERS="\"$ADAPTERS\"" \
        -DLEGACY_METAL_DRIVER="\"$2\"" -c "$1" -o "$B/$2/$(basename "$1" .m).o"
}
export -f compile_compat && export HERE B ADAPTERS
for driver in every $COMPAT_DRIVERS; do mkdir -p "$B/$driver"; done
for source in "$HERE"/LegacyMetalCompat/*.m; do
    if grep -q NAMED_FOR_DRIVER "$source"; then drivers=$COMPAT_DRIVERS; else drivers=every; fi
    for driver in $drivers; do printf '%s\0%s\0' "$source" "$driver"; done
done | xargs -0 -n 2 -P "$(sysctl -n hw.ncpu)" bash -c 'compile_compat "$1" "$2"' _
for driver in $COMPAT_DRIVERS; do
    objects=() && for source in "$HERE"/LegacyMetalCompat/*.m; do
        object=$(basename "$source" .m).o; if [ -f "$B/$driver/$object" ]; then objects+=("$B/$driver/$object"); else objects+=("$B/every/$object"); fi
    done
    clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -dynamiclib -O2 -framework Foundation -framework IOKit -framework Metal \
        -install_name @loader_path/LegacyMetalCompat.dylib "${objects[@]}" -o "$B/$driver/LegacyMetalCompat.dylib" &
done
clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -dynamiclib -O2 -Wall -Wextra -fvisibility=hidden -Wl,-no_warn_inits -DLEGACY_METAL_DRIVER='"ForceFeedback"' -framework Foundation -framework IOKit \
    -install_name "/$FORCE_FEEDBACK/ForceFeedback" -compatibility_version 1.0.0 -current_version 1.0.2 \
    "$HERE/ForceFeedback/ForceFeedback.m" "$HERE"/LegacyMetalCompat/{ModelCheck,ImportStubs,Environment}.m -o "$B/ForceFeedback" &
clang -arch x86_64 -mmacosx-version-min=13.0 -dynamiclib -O2 -Wall -Wl,-no_warn_inits \
    -install_name /System/Library/Extensions/AMDShared.bundle/Contents/MacOS/AMDTextureAtomics.dylib "$HERE/AMDAdapter/texatomic.c" \
    "$HERE/AMDAdapter/sihazard.c" "$HERE/AMDAdapter/SCLib.tbd" "$HERE/AMDAdapter/libAMDIL902.tbd" -lc++ -o "$B/AMDTextureAtomics.dylib" &
clang -arch x86_64 -mmacosx-version-min=13.0 -dynamiclib -fobjc-arc -O2 -Wall -Wl,-no_warn_inits -I"$HERE/Common" \
    -install_name /System/Library/Extensions/AMDMTLBronzeDriver.bundle/Contents/MacOS/AMDBronzeCompat.dylib \
    -framework Foundation -framework IOSurface -framework Metal "$HERE/BronzeCompat/BronzeCompat.m" -o "$B/AMDBronzeCompat.dylib" &
for job in $(jobs -p); do wait "$job"; done

weak() {  # <stock file> <dylib beside it>
    cp "$B/stock/$1" "$B/$1.unsigned"
    codesign --remove-signature "$B/$1.unsigned"
    case $1 in
        GeForceMTLDriver-*) python3 -I "$HERE/tools/fix_kepler_driver.py" "$B/$1.unsigned" ;;
        AppleIntelHD5000GraphicsMTLDriver-*) python3 -I "$HERE/tools/fix_haswell_scratch.py" "$B/$1.unsigned" ;;
        AppleIntelHD4000GraphicsMTLDriver-*)
            python3 -I "$HERE/tools/fix_intel_buffer_rows.py" "$B/$1.unsigned"
            python3 -I "$HERE/tools/fix_ivy_bridge_patch_memory.py" "$B/$1.unsigned" ;;
    esac
    python3 -I "$HERE/tools/add_weak_dylib.py" "$B/$1.unsigned" "$B/$1" "@loader_path/$2"
}
weak haswell-plugin IntelTextureAtomics.dylib
weak ivy-bridge-plugin IntelTextureAtomics.dylib
weak kepler-plugin GeForceAIRCompat.dylib
weak ivy-bridge-monterey-plugin IntelTextureAtomics.dylib
weak kepler-monterey-plugin GeForceAIRCompat.dylib
weak amd-compiler AMDTextureAtomics.dylib
for set in "${AMD_UNWRAPPED_COMPILER_SETS[@]}"; do weak "amd-compiler-$set" AMDTextureAtomics.dylib; done
for driver in "${BRONZE_FILES[@]}"; do
    weak "$driver" AMDBronzeCompat.dylib
    python3 -I "$HERE/tools/add_weak_dylib.py" "$B/$driver" "$B/$driver" @loader_path/LegacyMetalCompat.dylib
done
for entry in "${DRIVERS[@]}"; do weak "${entry/\//-}" LegacyMetalCompat.dylib; done
cd "$B"
for set in "${FRAMEBUFFER_SETS[@]}"; do python3 -I "$HERE/tools/relax_haswell_rc6.py" "stock/framebuffer-$set.plist" "framebuffer-$set.plist"; done
SAMPLER_PATCH=__ZN10CHAL_INTEL11ChalContext18PatchSamplerObjectEPKNS_20tagArgumentPatchInfoERK16sSamplerArgumentPNS_20tagCHALCommandPacketEPK16sTextureArgument
for driver in AppleIntelHD*-3802 AppleIntelHD*-3802-24; do python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" $SAMPLER_PATCH 1; done
for driver in AppleIntelHD5000*-3802 AppleIntelHD5000*-3802-24; do
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" __ZN12SamplerStage23setupInlineSamplerStateEh19sInlineSamplerStateRKb 1
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" \
        __ZN10CHAL_INTEL11ChalContext22PatchImageSurfaceStateEP17MTLIGAccelTexturePNS_34_CHAL_SURFACE_STATE_DESCRIPTOR_G75EPNS_20tagCHALCommandPacketEbjjj 3
done
for driver in AppleIntelHD4000*-3802 AppleIntelHD4000*-3802-24; do
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" __ZN12SamplerStage20bindSamplerToTextureEhhRbRKbS2_ 1
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" __ZN12SamplerStage23setupInlineSamplerStateEhh19sInlineSamplerStateRKbS2_ 1
done
for set in "${BRONZE_SETS[@]}"; do
    driver=$(bronze "$set") darwin=$(untranslated_texture_descriptors "$set")
    [ -z "$darwin" ] || python3 -I "$HERE/tools/fix_bronze_texture_descriptor.py" "$driver" "$darwin"
    python3 -I "$HERE/tools/fix_bronze_driver.py" "$driver"
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" _AddrComputeSurfaceInfo "$BRONZE_LAYOUT_CALLS"
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" _AddrComputeHtileInfo "$BRONZE_DEPTH_TABLE_CALLS"
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" __Z32amdMtlBronzePackClearColorValuesjb13MTLClearColorPj "$BRONZE_PACK_CLEAR_CALLS"
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" \
        __Z24amdMtlBronzeDoColorClearP22BronzeDeviceMembersRecP19BronzeCmdBufInfoRecP16BronzeMtlTexturejjj13MTLClearColorPKjb "$BRONZE_DRAW_CLEAR_CALLS"
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" __ZL19DerefMtlTextureRscDPK16BronzeMtlTexture "$BRONZE_FMASK_DESCRIPTOR_CALLS"
    python3 -I "$HERE/tools/redirect_calls.py" "$driver" "$driver" \
        __Z21amdMtlBronzeDoResolveP21BronzeUBMInterfaceRecP19BronzeCmdBufInfoRecP18_UBM_AARESOLVEINFO "$BRONZE_RESOLVE_CALLS"
done
python3 -I "$HERE/libAMDIL902/make_parser_fix.py" stock/libAMDIL902.dylib libAMDIL902.dylib
for set in "${AMD_UNWRAPPED_COMPILER_SETS[@]}"; do
    python3 -I "$HERE/libAMDIL902/make_parser_fix.py" "stock/libAMDIL902-$set.dylib" "libAMDIL902-$set.dylib"
done
for wrapper in amd-wrapper-22 amd-wrapper-23; do
    cp "stock/$wrapper" "$wrapper"
    codesign --remove-signature "$wrapper"
    python3 -I "$HERE/tools/pass_bitcode_through.py" "$wrapper" "$wrapper"
done
codesign -f -s - ForceFeedback */LegacyMetalCompat.dylib "${DRIVERS[@]/\//-}" IntelTextureAtomics.dylib GeForceAIRCompat.dylib GeForceAIRCompat-test.dylib \
    AMDTextureAtomics.dylib AMDBronzeCompat.dylib libAMDIL902.dylib \
    haswell-plugin ivy-bridge-plugin kepler-plugin ivy-bridge-monterey-plugin kepler-monterey-plugin amd-compiler amd-wrapper-22 amd-wrapper-23 "${BRONZE_FILES[@]}" \
    "${AMD_UNWRAPPED_COMPILER_SETS[@]/#/amd-compiler-}" libAMDIL902-12.5*.dylib 2>/dev/null
if [ "${PAYLOAD:-1}" = 1 ]; then
    install_plugin() {  # <patched plugin> <its path in a set> <adapter> <set>...
        local set
        for set in "${@:4}"; do cp "$1" "$UB/$set/$2"; cp "$3" "$UB/$set/$(dirname "$2")/"; done
    }
    install_plugin haswell-plugin "$HASWELL/$INTEL_PLUGIN" IntelTextureAtomics.dylib "${HASWELL_SETS[@]}"
    for set in "${FRAMEBUFFER_SETS[@]}"; do cp "framebuffer-$set.plist" "$UB/$set/$FRAMEBUFFER"; done
    install_plugin ivy-bridge-plugin "$IVY_BRIDGE/$INTEL_PLUGIN" IntelTextureAtomics.dylib "${IVY_BRIDGE_SETS[@]}"
    install_plugin kepler-plugin "$KEPLER/$KEPLER_PLUGIN" GeForceAIRCompat.dylib "${KEPLER_SETS[@]}"
    install_plugin ivy-bridge-monterey-plugin "$IVY_BRIDGE/$INTEL_MONTEREY_PLUGIN" IntelTextureAtomics.dylib "$IVY_BRIDGE_MONTEREY_SET"
    install_plugin kepler-monterey-plugin "$KEPLER/$KEPLER_MONTEREY_PLUGIN" GeForceAIRCompat.dylib "$KEPLER_MONTEREY_SET"
    for entry in "${DRIVERS[@]}"; do
        driver=${entry%%/*} set=${entry#*/}
        cp "$driver-$set" "$UB/$set/$(folder "$driver")/$driver"
        cp "$driver/LegacyMetalCompat.dylib" "$UB/$set/$(folder "$driver")/"
    done
    mkdir -p "$UB/LegacyMetal/$FORCE_FEEDBACK" && cp ForceFeedback "$UB/LegacyMetal/$FORCE_FEEDBACK/"
    for set in "${BRONZE_SETS[@]}"; do
        cp "$(bronze "$set")" "$UB/$set/$BRONZE"
        cp AMDBronzeCompat.dylib AMDMTLBronzeDriver/LegacyMetalCompat.dylib "$UB/$set/$(dirname "$BRONZE")/"
    done
    for set in "${AMD_COMPILER_SETS[@]}"; do
        cp amd-compiler "$UB/$set/$AMD_COMPILER/MacOS/AMDSharedOriginal.dylib"
        cp "amd-wrapper-${set##*-}" "$UB/$set/$AMD_COMPILER/MacOS/AMDShared"
        cp AMDTextureAtomics.dylib "$UB/$set/$AMD_COMPILER/MacOS/"
        cp libAMDIL902.dylib "$UB/$set/$AMD_COMPILER/PlugIns/"
    done
    for set in "${AMD_UNWRAPPED_COMPILER_SETS[@]}"; do
        cp "amd-compiler-$set" "$UB/$set/$AMD_COMPILER/MacOS/AMDShared"
        cp AMDTextureAtomics.dylib "$UB/$set/$AMD_COMPILER/MacOS/"
        cp "libAMDIL902-$set.dylib" "$UB/$set/$AMD_COMPILER/PlugIns/libAMDIL902.dylib"
    done
    changed_bundles() {
        find "$UB" -path "*.bundle/Contents/MacOS/*" \( -name LegacyMetalCompat.dylib -o -name "*TextureAtomics.dylib" -o -name GeForceAIRCompat.dylib \) |
            sed 's|/Contents/MacOS/.*||' | sort -u
    }
    changed_bundles | tr '\n' '\0' | xargs -0 -n 1 -P 4 codesign -f -s - 2>/dev/null  # last: a bundle's signature covers all of its files
fi
shasum -a 256 */LegacyMetalCompat.dylib "${DRIVERS[@]/\//-}" IntelTextureAtomics.dylib GeForceAIRCompat.dylib haswell-plugin ivy-bridge-plugin kepler-plugin "${BRONZE_FILES[@]}"
