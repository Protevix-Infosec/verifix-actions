#!/bin/bash
# Engine stub for tests/unit.sh (AC-8). Called with the Opengrep scan arguments; the last one is the target.
t="${@: -1}"; echo "{\"version\":\"1.33.1\",\"results\":[],\"errors\":[],\"paths\":{\"scanned\":[],\"skipped\":[{\"path\":\"$t/big.py\",\"reason\":\"exceeded_size_limit\"}]}}"
