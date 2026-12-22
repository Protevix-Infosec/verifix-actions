# Shared helpers for tests/unit.sh and tests/e2e.sh. Sourced, not run.
#
# The tests never copy logic out of scan.yml: they extract a step's exact
# `run:` text with yq (mikefarah v4, as on the runner image) and run it. A
# script with a "# ---- verifix: main ----" line is split there: the part
# above defines functions and constants, the part below is the step's work.

MAIN_MARKER='# ---- verifix: main ----'

# extract_step <workflow> <job> <step id> <out file>
extract_step() {
  local wf="$1" job="$2" id="$3" out="$4"
  JOB="${job}" ID="${id}" yq -e '.jobs[strenv(JOB)].steps[] | select(.id == strenv(ID)) | .run' "${wf}" > "${out}" \
    || { echo "lib: step ${job}/${id} not found" >&2; return 1; }
}

# split_step <script> <lib out> <main out>
split_step() {
  local script="$1" lib="$2" main="$3"
  [[ "$(grep -cxF "${MAIN_MARKER}" "${script}")" == "1" ]] \
    || { echo "lib: ${script} needs exactly one main marker" >&2; return 1; }
  awk -v m="${MAIN_MARKER}" '$0 == m { exit } { print }' "${script}" > "${lib}"
  awk -v m="${MAIN_MARKER}" 'f { print } $0 == m { f = 1 }' "${script}" > "${main}"
}

# A tiny TAP-like reporter.
TESTS_PASSED=0
TESTS_FAILED=0
pass() { TESTS_PASSED=$((TESTS_PASSED + 1)); echo "ok - $1"; }
flunk() { TESTS_FAILED=$((TESTS_FAILED + 1)); echo "not ok - $1"; }
check() {
  local name="$1"
  shift
  if "$@"; then pass "${name}"; else flunk "${name}"; fi
}
finish() {
  echo "# passed ${TESTS_PASSED}, failed ${TESTS_FAILED}"
  [[ "${TESTS_FAILED}" -eq 0 && "${TESTS_PASSED}" -gt 0 ]]
}

# expect_code <name> <code> <log file> <exit status>: the script failed and
# printed exactly the fixed error line for <code>.
expect_code() {
  local name="$1" code="$2" log="$3" rc="$4"
  if [[ "${rc}" -ne 0 ]] && grep -qxF "::error::verifix: ${code}" "${log}"; then
    pass "${name}"
  else
    flunk "${name} (exit ${rc}, wanted ${code})"
    sed 's/^/#   /' "${log}" | head -n 20
  fi
}

# make_bundle <src dir> <tar out>: a bundle in the published layout. Writes
# MANIFEST.sha256 over every other regular file, then a tar of regular files
# only, sorted, owner 0/0, mtime 0.
make_bundle() {
  local src="$1" out="$2"
  (
    cd "${src}" || exit 1
    rm -f MANIFEST.sha256
    find . -type f -print | sed 's|^\./||' | LC_ALL=C sort | xargs -r sha256sum > "${TMPDIR:-/tmp}/manifest.$$"
    mv "${TMPDIR:-/tmp}/manifest.$$" MANIFEST.sha256
    find . -type f -print | sed 's|^\./||' | LC_ALL=C sort \
      | tar --create --file "${out}" --no-recursion --owner=0 --group=0 --numeric-owner \
          --mtime='1970-01-01 00:00:00Z' --format=ustar --files-from=-
  )
}
