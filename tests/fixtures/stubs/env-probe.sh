#!/bin/bash
# Engine stub for tests/unit.sh (AC-8). Called with the Opengrep scan arguments; the last one is the target.
if [[ -n "${GITHUB_TOKEN:-}${VFX_PROBE_SECRET:-}${GITHUB_WORKSPACE:-}" || "$PWD" == *"/src"* || "$HOME" != *"/verifix-run."* ]]; then exit 2; fi; echo "{\"version\":\"1.33.1\",\"results\":[],\"errors\":[],\"paths\":{\"scanned\":[]}}"
