#!/bin/bash
# Stands in for verify/regression/regression.sh in the jobs of tests/job.sh. It
# runs no code of the repository: it notes its arguments in VFX_NET and gives the
# result that a test put there as regression.result, or three green tests.
printf '%s\n' "$@" > "${VFX_NET}/regression.argv"
if [[ -e "${VFX_NET}/regression.result" ]]; then
  cp "${VFX_NET}/regression.result" "$5"
else
  echo '{"status":"passed","passed":3,"failed":0,"skipped":1}' > "$5"
fi
