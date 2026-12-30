#!/bin/bash
# run.sh <GPU name> [kernel|vertex|fragment] [command to start the program with...]: compiles every function of Metal's standard library
# for a GPU, four parts at a time, and lists those that fail. Results: build/stdlib-<kind>/. With VALUES=1 it also
# runs them on the same arguments in every kind and compares the results with the CPU's (wrong.txt). After a crash of the compiler service macOS
# can wait 30 seconds before the next compile, so many crashes take long; with the plugin loaded into the process they don't.
gpu=${1:?GPU name}; kind=${2:-kernel}; shift; shift; cd "$(dirname "$0")" && mkdir -p build || exit 2
[ build/compile -nt compile.m ] || clang -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -O1 -Wall -Wextra -framework Foundation -framework Metal -framework CoreGraphics -o build/compile compile.m || exit 2
o=$PWD/build/stdlib-$kind
python3 gen.py "$kind" "$o" 4 || exit 2
rm -f "$o"/[0-3].in; [ -n "$VALUES" ] && { python3 values.py make "$o" || exit 2; }
part() {
    local line=0 begun; : > "$o/$1.log"
    while :; do
        { "${@:2}" "$PWD/build/compile" "$gpu" "$o/$1.metal" $line >> "$o/$1.log" 2>&1; } 2> /dev/null
        tail -3 "$o/$1.log" | grep -qaE '^(END|NOLIB)' && return
        begun=$(grep -a '^BEGIN' "$o/$1.log" | tail -1); [ -n "$begun" ] || return
        echo "CRASH ${begun##* }" >> "$o/$1.log"; begun=${begun#BEGIN }; line=$((${begun%% *} + 1))
    done
}
# a failure can make the next compile in the same process fail as well: each one is tried again alone, and what passes then is OK
again() {
    local line name
    for name in $(grep -aE '^(BAD|CRASH) ' "$o/$1.log" | cut -d' ' -f2); do
        line=$(($(grep -n " void $name(" "$o/$1.metal" | cut -d: -f1) - 1))
        { "${@:2}" "$PWD/build/compile" "$gpu" "$o/$1.metal" $line only > "$o/$1.alone" 2>&1; } 2> /dev/null
        grep -qa "^OK $name\$" "$o/$1.alone" && sed -i '' -E "s/^(BAD|CRASH) $name( .*)?\$/OK $name/" "$o/$1.log"
    done
}
for p in 0 1 2 3; do { part $p "$@"; again $p "$@"; } & done; wait
for p in 0 1 2 3; do awk -F'\t' 'NR == FNR {n = $2 " " $3; for (i = 4; i <= NF; i++) n = n (i > 4 ? ", " : "(") $i; name[$1] = n (NF > 3 ? ")" : ""); next}
    {split($0, w, " ")} w[1] == "BAD" || w[1] == "CRASH" || w[1] == "FRONTEND" {f = w[2]; r = $0; sub(/^[A-Z]+ [^ ]+ ?/, "", r); print w[1] "\t" name[f] "\t" r}' "$o/$p.tsv" "$o/$p.log"; done | LC_ALL=C sort > "$o/failed.txt"
cat "$o"/?.log | grep -aE '^(OK|BAD|CRASH|FRONTEND|NOLIB) ' | cut -d' ' -f1 | sort | uniq -c; echo "the ones that failed: $o/failed.txt"
[ -z "$VALUES" ] || python3 values.py check "$o"
