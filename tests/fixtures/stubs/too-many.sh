#!/bin/bash
# Engine stub for tests/unit.sh (AC-8). Called with the Opengrep scan arguments; the last one is the target.
t="${@: -1}"; jq -n -c --arg t "$t" "{version: \"1.33.1\", errors: [], paths: {scanned: []}, results: [range(0; 50001) as \$i | {check_id: \"r.verifix-python-sql-format\", path: (\$t + \"/app.py\"), start: {line: (\$i + 1)}, end: {line: (\$i + 1)}}]}"; exit 1
