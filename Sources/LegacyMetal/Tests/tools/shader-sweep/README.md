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

Expected failures, on any GPU of this age: visible functions that aren't linked, bfloat ("Invalid value"), tile and imageblock functions and `llvm.agx*` (Apple GPUs only), kernels with
`stage_in` but no descriptor, fragment functions that read the color attachment.
