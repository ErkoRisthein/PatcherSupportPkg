#!/bin/bash
# careful-run.sh <seconds> <command...>: runs a command that might hang a GPU and ends it at the first sign (any GPURestart line of the kernel, also
# Signaled or Skipped: after one of those the watchdog may end WindowServer, and with it the login session; NVIDIA's driver writes "GPU hang: ...")
# or after so many seconds.
# Exit code 99: a GPU hung.
seconds=$1; shift
signs=$(mktemp -t careful-run)
/usr/bin/log stream --predicate 'process == "kernel" AND (eventMessage CONTAINS "GPURestart" OR eventMessage CONTAINS "GPU hang")' >"$signs" 2>/dev/null & watcher=$!; disown
trap 'kill $watcher 2>/dev/null; rm -f "$signs"' EXIT
sleep 1
set -m
"$@" & command=$!
hangs() { grep -qE "GPURestart[A-Z]|GPU hang:" "$signs"; }  # not the log's first line, which repeats the predicate
for ((tenths = 0; tenths < seconds * 10; tenths += 2)); do
    kill -0 $command 2>/dev/null || break
    hangs && { kill -9 -- -$command 2>/dev/null; echo "careful-run: A GPU HUNG, ended: $*" >&2; exit 99; }
    sleep 0.2
done
kill -0 $command 2>/dev/null && { kill -9 -- -$command 2>/dev/null; echo "careful-run: still running after $seconds s, ended" >&2; exit 98; }
wait $command; result=$?
sleep 0.5; hangs && { echo "careful-run: A GPU HUNG during: $*" >&2; exit 99; }
exit $result
