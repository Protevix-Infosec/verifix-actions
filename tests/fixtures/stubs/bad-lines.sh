#!/bin/bash
# Engine stub for tests/unit.sh (AC-8). Called with the Opengrep scan arguments; the last one is the target.
t="${@: -1}"; echo "{\"version\":\"1.33.1\",\"results\":[{\"check_id\":\"r.rules.verifix-python-sql-format\",\"path\":\"$t/app.py\",\"start\":{\"line\":5},\"end\":{\"line\":4}}],\"errors\":[],\"paths\":{\"scanned\":[]}}"; exit 1
