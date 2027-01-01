# Tests

Small programs, each about one bug: it draws or computes something and compares the result with what the CPU says. They test what is installed, so
install this branch's files with OCLP 3.0.0-rc.6 (or newer) first. Then:

    ./build.sh && ./run.sh

- `./run.sh Intel`, `./run.sh AMD` or `./run.sh NVIDIA` runs every test on that GPU. Without a name, each test takes the GPU its bug is about.
- `PASS`, `FAIL` or `SKIP` with the reason, one line per test, and a sum at the end. `SKIP` is fine: this GPU or macOS can't do what the test needs.
- One test alone: `build/<name> Intel`. Many take `VERBOSE=1`, which lists everything that is wrong and not just the first.
- A plain rc.6 without this branch's files is no place for them: many fail there, and a few can hang the GPU.
- `INSTALLED=1 ./apps.sh` starts real apps and browsers and looks for crashes and compiler errors; `tools/fetch-apps.sh` downloads some.

A few tests need Xcode's `metal` compiler and skip without it. What each bug is, and the switch that turns its fix off: [FIXES.md](../FIXES.md).
