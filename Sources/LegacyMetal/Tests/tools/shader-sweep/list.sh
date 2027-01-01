#!/bin/bash
# list.sh: every different shader library of this macOS, one path per line (compared by content)
find /System/Library /System/Applications /System/iOSSupport -name '*.metallib' -type f 2>/dev/null | while IFS= read -r f; do echo "$(shasum -a 256 < "$f" | cut -c1-64) $f"; done | sort -u -k1,1 | cut -d' ' -f2-
