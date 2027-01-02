# LegacyMetal

Sources for the graphics fixes in `Universal-Binaries` that OpenCore Legacy Patcher 3.0.0 installs for old GPUs:

| GPUs | Patch sets | What is added |
|---|---|---|
| Haswell (Intel HD 5000, Iris, Iris Pro) | `12.7.6-3802`, `12.7.6-3802-24` | shader compiler fixes, driver fixes |
| Haswell | `12.7.6`, `12.7.6-23`, `12.7.6-23.4` | framebuffer: power saving that doesn't hang the GPU |
| Ivy Bridge (Intel HD 4000) | `11.7.10-3802`, `11.7.10-3802-24` | shader compiler fixes, driver fixes |
| Broadwell (HD 5300 to Iris Pro 6200) | `12.7.6-31001`, `-24`, `-25` | WebGL and WebGPU in browsers, Vulkan apps |
| Skylake (HD 500 series) | `12.5`, `12.5-24`, `12.5-25`, `12.5-GCN-SKL-22` to `-25` | newer Metal calls, Vulkan apps |
| Ivy Bridge on macOS 12 | `11.7.10-3802-21` | shader compiler fixes |
| NVIDIA Kepler (GeForce 600 and 700 series, such as GT 650M and GT 750M) | `12.0 Beta 6-3802`, `-24`, `-25` | shader compiler fixes, driver fixes |
| NVIDIA Kepler on macOS 12 | `12.0 Beta 6` | shader compiler fixes |
| AMD GCN 1-3 on Macs without AVX2 (Mac Pro 2013 and others) | `12.7.6-GCN-Extended-22` to `-25` | shader compiler fixes, driver fixes; full speed on macOS 15 and 26 (`-24`, `-25`) |
| AMD Polaris (RX 400 and 500) on Macs without AVX2 | `12.5`, `12.5-24`, `12.5-25`, `12.5-GCN-SKL-22` to `-25`; compiler in `12.5`, `12.5-GCN-25` | shader compiler fixes, driver fixes |
| AMD Vega and Navi on Macs without AVX2 | `12.5`, `12.5-24`, `12.5-25`; compiler in `12.5`, `12.5-25` | shader compiler fixes, newer Metal calls |
| Any of these, on Macs from before 2016 | `LegacyMetal` | Chrome, Brave and Electron apps draw on the GPU again |

OCLP 3.0.0-rc.6 doesn't install `LegacyMetal` yet. Macs with two GPUs don't need it. On the others, Chrome, Brave and Electron apps from Chromium 152 on keep drawing in software until OCLP does.

The fixes were tested on macOS 15 and 26, and Haswell's on macOS 14 as well. The other sets for macOS 12 to 14, and those for Broadwell, Skylake, AMD Polaris, Vega and Navi, and Kepler's for macOS 26 are built from the same sources, but haven't run on such Macs. What was tested on what: [FIXES.md](FIXES.md#known-limitations).

Each fix, the bug behind it, its test and its off switch: [FIXES.md](FIXES.md).

| Folder | Becomes | Runs in |
|---|---|---|
| `LegacyMetalCompat/` | `LegacyMetalCompat.dylib`, one copy per driver | every app that uses the GPU |
| `ForceFeedback/` | a stand-in for `ForceFeedback.framework` that passes every call on to Apple's | Chromium apps |
| `BronzeCompat/` | `AMDBronzeCompat.dylib` | every app that uses the AMD GPU |
| `IntelAdapter/` | `IntelTextureAtomics.dylib` | Metal's compiler service |
| `NVIDIAAdapter/` | `GeForceAIRCompat.dylib` | Metal's compiler service |
| `AMDAdapter/`, `libAMDIL902/` | `AMDTextureAtomics.dylib`, a patched `libAMDIL902.dylib` | Metal's compiler service |
| `tools/` | small changes to the driver files themselves | |

The drivers and compiler plugins load these libraries through a weak load command, so a missing library changes nothing.
macOS keeps Apple's `ForceFeedback` in the shared cache only, so the stand-in replaces no file: deleting it brings Apple's back.

## Build

    ./build.sh

It takes the original files from git, never from the working tree, and writes the patched ones to `Universal-Binaries/`. With Xcode 26
the output is byte-identical to the committed files. `PAYLOAD=0 ./build.sh` only builds into `build/`.

## Test

The tests, the shader fuzzer and the scripts that check real apps and browsers are on the branch
[legacy-metal-tests](https://github.com/ErkoRisthein/PatcherSupportPkg/tree/legacy-metal-tests/Sources/LegacyMetal/Tests), to keep this folder small.
On a Mac with the fixes installed: `cd Tests && ./build.sh && ./run.sh`.
