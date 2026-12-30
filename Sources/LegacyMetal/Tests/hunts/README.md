# Programs from the bug hunts on the GTX 770

They were written to look for bugs, not as tests: they print what they find, and some lines only make sense next to a run with OCLP's own
driver. The finds that proved real have tests of their own (n77 to n86). Build one with

    clang -arch x86_64 -mmacosx-version-min=12.0 -fobjc-arc -O1 -I.. -framework Foundation -framework Metal ha.m -o ha

and start it with a part of the GPU's name (default: NVIDIA).

| Program | Checks | Start |
| --- | --- | --- |
| ha.m | 64-bit arithmetic in kernels, 256 pairs of edge values, against the CPU | `ha NVIDIA [part of a case's name...]` |
| hb.m | Fragment functions: sample bias above 15.99, cube gradients with an anisotropic sampler, depth compares with a bias and at a level | `hb NVIDIA` |
| huntb.m | Fragment functions: pointers with negative indices (A), loops left only by a discard (C), compile time of many stores (E), loads behind a discard's bounds check (B) | `ONLY=A huntb NVIDIA` (`ONLY=ACE` is the default; `N`: steps of C's loop; `M`: size of E). With B, a wrong driver could read far outside a buffer. |
| huntb2.m | Fragment functions: writes in loops after a discard, loops that end on an atomic's result, a writing function that returns | `huntb2 NVIDIA` (`N`: steps of the loops) |
| huntb3.m | Fragment functions: addresses of constant buffers that are picked, walked, kept in a struct | `huntb3 NVIDIA` |
| hc.m | 8-, 16- and 32-bit integer expressions: S against the CPU; D0 to D4 (vectors) and B (bool vectors, saturating functions) print a hash each, to compare with another driver's | `HC=S hc NVIDIA` |
| hc2.m | The same, in smaller parts: `D<type 0-4><lanes 2-4>b`, and Bv is B without the overflow functions | `HC=D02b hc2 NVIDIA` |
| hid.m | Shaders with a writable integer texture but no atomics, scissor rect arrays, parallel encoders with visibility results | `hid NVIDIA` |
| mem.m | Whether memory keeps growing with passes that have a visibility buffer | `mem NVIDIA` |
| perf.m | CPU time per draw, before and after a pipeline with a writable integer texture exists | `perf NVIDIA` |
| scis.m | Viewports larger than the target or outside it, with and without a scissor | `scis NVIDIA` |
| vis.m | Visibility results in orders and sizes a driver may not expect | `vis NVIDIA` |
