# Which shaders does a compiler refuse?

Only builds pipelines; nothing is drawn or run, so it can't hang a GPU. `GPU=iris` picks the GPU by a part of its name, `LIMIT=30` is the time per function in seconds.

    bash build.sh
    python3 idioms.py && build/idioms            # 183 everyday expressions, one shader each; prints the ones that fail
    build/idioms nofast                          # the same without fast math
    python3 llvmnames.py && build/idioms         # LLVM's own number functions, called by name (shaders don't write these; SHOW=1 prints each before it's built, FIRST=n starts at n)
    bash list.sh > list.txt                      # macOS's own shader libraries
    bash sweep.sh compute list.txt out           # all their compute functions
    bash sweep.sh render list.txt out            # all their vertex and fragment functions, with a vertex function made to fit
    grep -hv '	ok' out/*.tsv
    bash spirv-cross.sh ~/spirv-cross && bash many.sh ~/spirv-cross/list.txt out.txt; grep -v ': ok' out.txt    # what MoltenVK's translator writes for nearly every feature
    bash tint.sh ~/tint && LIMIT=120 bash many.sh ~/tint/list.txt out.txt; tr ';' '\n' < out.txt | grep -v ': ok'    # what Chrome's translator writes for WebGPU

Expected failures, on any GPU of this age: visible functions that aren't linked, bfloat ("Invalid value"), tile and imageblock functions and `llvm.agx*` (Apple GPUs only), kernels with
`stage_in` but no descriptor, fragment functions that read the color attachment.

## Do they calculate the right numbers?

`values/` runs about 2,000 everyday expressions, for all types and lanes, each as a kernel, a vertex and a fragment function with 256 inputs, and compares the results with an M3's (`values/m3.tar.xz`).
There are no loops in them, so they don't hang a GPU either. Needs python3 with numpy for the comparison.

    bash values/build.sh
    bash values/all.sh Intel out                 # prints what doesn't build; GPU by a part of its name
    cd values && tar -xf m3.tar.xz && python3 compare.py out m3     # prints what differs, K V F by default

Expected differences: `fmod` of exact multiples with halves (fast math), and `select(0, x - y, x > y)` of ints where the subtraction overflows, on AMD.

## shapes/

How programs are put together, where `values/` has single expressions: structs by value, unions, bit fields, packed vectors, tables in the constant address space, pointers that
move, switches, templates, functions that aren't inlined, early ways out of loops, threadgroup memory. 31 kernels, each run over the same 512 threads of edge values and random ones.

    shapes/build.sh && shapes/build/shapes shapes/build/shapes24.metallib <GPU> > out.txt      # BUILD=1: only build the functions
    diff reference.txt out.txt

A float that is a NaN is written as 7fc00000. Arithmetic on `int` may overflow, which C++ leaves open: look at the kernel before calling a difference a fault.
