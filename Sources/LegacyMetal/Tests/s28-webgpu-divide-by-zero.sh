#!/usr/bin/env bash
# s28-webgpu-divide-by-zero.sh: s28-page.html in the real Safari, against the installed stack only (not in run.sh). WebKit's WebGPU rounds
# up to a multiple of a destroyed texture's format alignment, 0: harmless on Apple silicon, where a division by zero gives 0. On Intel
# processors it traps, the GPU process dies, and every page loses WebGL and WebGPU. A test program that loads the library when it starts
# proves nothing: WebKit's sandbox isn't closed yet then. Stock OCLP: FAIL. Fixed: PASS.
result=$(PAGE=s28-page.html "$(dirname "$0")/tools/safari-page.sh" 20) || { echo "FAIL s28-webgpu-divide-by-zero: ${result#FAIL }"; exit 1; }
echo "PASS s28-webgpu-divide-by-zero: a render pass on a destroyed texture is a validation error, WebGPU stays up"
