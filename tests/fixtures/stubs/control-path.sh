#!/bin/bash
# Engine stub for tests/unit.sh (AC-8). Called with the Opengrep scan arguments; the last one is the target.
t="${@: -1}"; echo "{\"version\":\"1.33.1\",\"results\":[{\"check_id\":\"r.rules.verifix-python-sql-format\",\"path\":\"$t/a\\u202eyp.py\",\"start\":{\"line\":1},\"end\":{\"line\":1}}],\"errors\":[],\"paths\":{\"scanned\":[]}}"; exit 1
