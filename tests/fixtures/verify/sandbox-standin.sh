#!/bin/bash
# Stands in for verify/sandbox/sandbox.sh in the jobs of tests/job.sh. It changes
# nothing on the machine: it notes each call in VFX_NET and runs what a test put
# there as sandbox.setup or sandbox.probe. Without that every check has passed.
echo "$1" >> "${VFX_NET}/sandbox.calls"
if [[ -e "${VFX_NET}/sandbox.$1" ]]; then
  # shellcheck source=/dev/null
  source "${VFX_NET}/sandbox.$1"
fi
echo "verifix: sandbox $1 passed"
