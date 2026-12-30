# Depth and stencil from heaps on Haswell (s112)

Shaders on Haswell don't find what the pass before them drew into a depth texture from a heap. On Ivy Bridge the cause was that a view of such a
texture has an id of its own, and the kernel driver looks up what is left to write out by that id. Haswell's driver looks the same in its
disassembly, but nothing here has run on a Haswell GPU yet.

    clang -arch x86_64 -fobjc-arc -Wall -Wextra -dynamiclib -framework Foundation -framework Metal haswell-resolve.m -o haswell-resolve.dylib
    codesign -f -s - haswell-resolve.dylib
    L=$PWD/haswell-resolve.dylib; cd ../../build
    DYLD_INSERT_LIBRARIES=$L RESOLVE_LOG=1 RESOLVE_HEAP=1 ./s112-intel-heap-depth-reads Intel                         # as it is now
    DYLD_INSERT_LIBRARIES=$L RESOLVE_LOG=1 RESOLVE_HEAP=1 RESOLVE_HEAP_VIEW=1 ./s112-intel-heap-depth-reads Intel      # views get the texture's id
    DYLD_INSERT_LIBRARIES=$L RESOLVE_LOG=1 RESOLVE_HEAP_VIEW=1 ./s115-stencil-parts-from-heaps Intel
    DYLD_INSERT_LIBRARIES=$L RESOLVE_LOG=1 RESOLVE_SAMPLES=1 ./s121-multisampled-stencil-reads Intel                   # the pass's sample count for stencil
    DYLD_INSERT_LIBRARIES=$L RESOLVE_LOG=1 RESOLVE_HEAP_VIEW=1 RESOLVE_SAMPLES=1 ./s108-* Intel

The lines that start with `hsw-resolve:` say what it found and changed.
