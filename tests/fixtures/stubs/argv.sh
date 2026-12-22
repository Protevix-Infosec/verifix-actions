#!/bin/bash
# Engine stub for tests/unit.sh (AC-6). Records its arguments, one per line, next to itself.
printf '%s\n' "$@" > "$0.argv"; echo '{"version":"1.33.1","results":[],"errors":[],"paths":{"scanned":[]}}'
