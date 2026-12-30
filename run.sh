#!/bin/bash
# run.sh <Godot.app> lights|effects <outdir> [forward_plus|mobile]: Godot 4.8 draws the scene, saves its pictures in <outdir> and quits.
# effects: one picture for each effect, ONLY=ssao,ssil,...: just those. LIMIT: seconds until it's stopped (default 240).
H=$(cd "$(dirname "$0")" && pwd); mkdir -p "$3"; O=$(cd "$3" && pwd); m=${4:-forward_plus}; export SHOTS=$O SHOT=$O/$m.png
perl -e 'alarm shift; exec @ARGV' "${LIMIT:-240}" "$1/Contents/MacOS/Godot" --path "$H/$2/project" --rendering-method "$m" --fixed-fps 60 -- -ApplePersistenceIgnoreState YES > "$O/log.txt" 2>&1
echo "exit $?, $(ls "$O"/*.png 2>/dev/null | wc -l | tr -d ' ') pictures, $(grep -c 'pipeline compile failed' "$O/log.txt") pipelines failed"
