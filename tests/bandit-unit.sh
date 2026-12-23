#!/usr/bin/env bash
# Unit tests for verify/bandit/bandit.sh with a stub in place of Bandit, and
# format checks of the lock file. Needs bash, jq, coreutils and /usr/bin/python3;
# no network.
#
# Usage: bash tests/bandit-unit.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
script="${repo}/verify/bandit/bandit.sh"
lock="${repo}/requirements/bandit-1.9.4.lock.txt"
T="$(mktemp -d)"
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
split_step "${script}" "${T}/lib.sh" "${T}/main.sh" || exit 1
unset GITHUB_WORKSPACE

n=0
# fresh: a new RUNNER_TEMP with a stub venv, and a target with three files.
fresh() {
  n=$((n + 1))
  D="${T}/$n"
  RT="${D}/rt"
  SCRIPT="${script}"
  mkdir -p "${RT}/verifix-bandit/bin" "${D}/src/pkg"
  cp "${here}/fixtures/bandit/stub-python.sh" "${RT}/verifix-bandit/bin/python"
  chmod 755 "${RT}/verifix-bandit/bin/python"
  echo 'VFXCANARY = 1' | tee "${D}/src/a.py" "${D}/src/pkg/b.py" > "${D}/src/VFXCANARY.py"
  echo '["a.py","pkg/b.py"]' > "${D}/covered.json"
}
# run_stub <mode> [target]: the whole script, as a workflow would call it.
run_stub() {
  echo "$1" > "${RT}/verifix-bandit/bin/mode"
  RUNNER_TEMP="${RT}" VFX_PROBE_SECRET=x PYTHONPATH="${D}/src" bash "${SCRIPT}" run "${2:-${D}/src}" \
    "${D}/covered.json" "${D}/out.json" > "${D}/log" 2>&1
  RC=$?
}
no_canary() { ! grep -qF -e VFXCANARY -e "${D}" "${D}/log"; }
# own_limits <text>: from here to the next fresh, run_stub uses a copy of the
# script with this limits.json.
own_limits() {
  mkdir -p "${D}/tool/verify/bandit"
  cp "${script}" "${repo}/verify/bandit/bandit.ini" "${D}/tool/verify/bandit/"
  printf '%s' "$1" > "${D}/tool/verify/limits.json"
  SCRIPT="${D}/tool/verify/bandit/bandit.sh"
}
# limits <files> <name bytes> <total bytes> <seconds>: as JSON.
limits() {
  printf '{"skipped_files":%s,"skipped_name_bytes":%s,"skipped_total_bytes":%s,"skipped_seconds":%s}\n' "$@"
}
# failed_with <name> <code>: the code is all the log holds, and the document
# names covered files only.
failed_with() {
  check "$1: $2, and nothing else in the log" test "${RC}:$(cat "${D}/log")" == "1:::error::verifix: $2"
  check "$1: the document says error, and names no other file" jq -e '. == {engine: "bandit", engine_version: "1.9.4",
    run_status: "error", files: [{path: "a.py", status: "error", results: []}, {path: "pkg/b.py", status: "error", results: []}],
    skipped: null}' "${D}/out.json"
}

echo "# Pinned files"
check "bandit.ini is byte-identical to the Verifix one (SHA-256 of its LF bytes)" test \
  "$(sha256sum < "${repo}/verify/bandit/bandit.ini")" == "ba6e0a0ffd9d4c1db682913872fcd0c4550398ae9f680f59a0b519ffd4095a50  -"
check "every lock line is one name==version with one SHA-256, a comment or blank" bash -c \
  '! grep -qvE "^([a-z0-9-]+==[0-9][0-9.]* --hash=sha256:[0-9a-f]{64}|#.*|)$" "$1"' _ "${lock}"
check "the lock holds Bandit 1.9.4 and its six dependencies, once each" test \
  "$(grep -oE '^[a-z0-9-]+==' "${lock}" | sort | tr -d '=' | paste -sd ' ')" \
  == "bandit markdown-it-py mdurl pygments pyyaml rich stevedore"
check "the lock pins the Bandit version the script expects" test \
  "$(sed -n 's/^bandit==\([^ ]*\) .*/\1/p' "${lock}")" == "$(sed -n 's/^BANDIT_VERSION="\(.*\)"$/\1/p' "${script}")"
check "every pin names its wheel" test "$(grep -cE '^# [A-Za-z0-9_.-]+\.whl, uploaded 20[0-9-]+$' "${lock}")" \
  -eq "$(grep -c -- --hash= "${lock}")"
check "neither scan.yml nor the caller template mentions the script" bash -c '! grep -rq "verify/bandit" "$1/.github/workflows/scan.yml" "$1/templates"' _ "${repo}"

echo "# A clean run and a run with results"
fresh
run_stub clean
check "clean: exit 0" test "${RC}" -eq 0
check "clean: exact document" jq -e '. == {engine: "bandit", engine_version: "1.9.4", run_status: "ok", files: [
  {path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}],
  skipped: {count: 0, paths: []}}' "${D}/out.json"
check "clean: one log line" test "$(cat "${D}/log")" == "verifix: bandit 1.9.4 ok, 2 covered files, 0 results, 0 skipped files"
check "the arguments are exactly those of engines.json" test "$(cat "${RT}/verifix-bandit/bin/argv")" \
  == "$(printf '%s\n' -I "${RT}/verifix-bandit/bin/bandit" -r -f json -q --ignore-nosec --ini "${repo}/verify/bandit/bandit.ini" \
    "$(tail -n 1 "${RT}/verifix-bandit/bin/argv")")"
check "the target is a link in the private directory" bash -c '[[ "$(tail -n 1 "$1/argv")" == */verifix-bandit-work.*/target ]]' \
  _ "${RT}/verifix-bandit/bin"
check "the environment holds only the four fixed variables" test \
  "$(grep -vE '^(PWD|SHLVL|_|OLDPWD)=' "${RT}/verifix-bandit/bin/env" | cut -d = -f 1 | LC_ALL=C sort | paste -sd ' ')" \
  == "HOME LANG PATH PIP_CONFIG_FILE"
check "the working directory is private and empty" bash -c \
  '[[ "$(wc -l < "$1")" -eq 1 && "$(cat "$1")" == */verifix-bandit-work.*/cwd ]]' _ "${RT}/verifix-bandit/bin/cwd"
check "the private directory is removed" test "$(ls "${RT}")" == "verifix-bandit"

fresh
run_stub findings
check "findings: exit 0" test "${RC}" -eq 0
check "findings: only id, CWE and line, duplicates merged, unknown CWE null" jq -e '.run_status == "ok" and (.files == [
  {path: "a.py", status: "scanned", results: [{check_id: "B101", cwe: null, line: 1}, {check_id: "B608", cwe: 89, line: 3}]},
  {path: "pkg/b.py", status: "scanned", results: [{check_id: "B602", cwe: 78, line: 9}]}])' "${D}/out.json"
check "findings: no source or message in the document" bash -c '! grep -q VFXCANARY "$1"' _ "${D}/out.json"
check "findings: counts only in the log" test "$(cat "${D}/log")" == "verifix: bandit 1.9.4 ok, 2 covered files, 3 results, 0 skipped files"
fresh
echo '["a.py"]' > "${D}/covered.json"
run_stub uncovered-finding
check "a result in a file that is not covered is not reported" jq -e \
  '.files == [{path: "a.py", status: "scanned", results: []}]' "${D}/out.json"
fresh
run_stub literal-warnings
check "Python warnings about odd literals are not an engine error" test "${RC}" -eq 0

echo "# AC-5: an engine problem is never zero findings"
while read -r mode code; do
  fresh
  mkdir "${D}/src/.github"
  echo 'x = 1' > "${D}/src/.github/VFXCANARY.py"
  run_stub "${mode}"
  expect_code "${mode} is ${code}" "${code}" "${D}/log" "${RC}"
  check "${mode}: the document says error, with no results and skipped files unknown" jq -e '.run_status == "error" and .files == [
    {path: "a.py", status: "error", results: []}, {path: "pkg/b.py", status: "error", results: []}]
    and has("skipped") and .skipped == null' "${D}/out.json"
  check "${mode}: no name, path or source in the log" no_canary
done << 'MODES'
exit-2 bandit_crashed
segfault bandit_crashed
killed bandit_killed
uncovered-not-scanned bandit_file_not_scanned
traceback bandit_internal_error
empty bandit_output_invalid
garbage bandit_output_invalid
truncated bandit_output_invalid
two-documents bandit_output_invalid
not-object bandit_output_invalid
no-results bandit_output_invalid
no-errors bandit_output_invalid
no-metrics bandit_output_invalid
skipped bandit_file_skipped
skipped-with-findings bandit_file_skipped
not-scanned bandit_file_not_scanned
nothing-scanned bandit_file_not_scanned
findings-exit-0 bandit_exit_mismatch
clean-exit-1 bandit_exit_mismatch
outside-path bandit_output_invalid
unlisted-path bandit_output_invalid
bad-check-id bandit_output_invalid
line-0 bandit_output_invalid
line-text bandit_output_invalid
bad-cwe bandit_output_invalid
results-object bandit_output_invalid
line-fraction bandit_output_invalid
line-huge bandit_output_invalid
internal-error bandit_internal_error
internal-error-after-warnings bandit_internal_error
internal-error-with-findings bandit_internal_error
other-warning bandit_internal_error
other-python-warning bandit_internal_error
MODES

# fn <function> [args...]: one function of the script, in its own shell.
fn() { RUNNER_TEMP="${RT}" bash -c 'source "$1"; [[ -z "${LIMIT:-}" ]] || eval "${LIMIT}"; shift; "$@"' _ "${T}/lib.sh" "$@"; }
fresh
echo hang > "${RT}/verifix-bandit/bin/mode"
mkdir -p "${D}/w/home"
check "a run over the time limit is a timeout" test \
  "$(LIMIT='BANDIT_TIMEOUT_S=1' fn run_bandit "${RT}/verifix-bandit" /dev/null "${D}/w")" == "bandit_timeout"
echo '{"errors":[],"results":[],"metrics":{}}' > "${D}/raw"
check "output over the size limit is invalid" test \
  "$(LIMIT='BANDIT_MAX_OUTPUT_BYTES=20' fn check_output "${D}/raw" /x "${D}/covered.json" 0)" == "bandit_output_invalid"
check "the limits are 600 seconds and 256 MiB" test "$(fn eval 'echo "${BANDIT_TIMEOUT_S} ${BANDIT_MAX_OUTPUT_BYTES}"')" == "600 268435456"
fresh
run_stub limits
check "the engine runs with 8 GiB of address space and files of at most 256 MiB" test \
  "${RC}:$(cat "${RT}/verifix-bandit/bin/limits")" == "0:8388608 262144"
# A limit that cannot be set stops the engine: it never runs without one. Root
# may raise a hard limit, so this needs another user.
if [[ "$(id -u)" -ne 0 ]]; then
  for low in "ulimit -v 4000000" "ulimit -f 100000"; do
    fresh
    echo clean > "${RT}/verifix-bandit/bin/mode"
    mkdir -p "${D}/w/home"
    got="$(LIMIT="${low}" fn run_bandit "${RT}/verifix-bandit" /dev/null "${D}/w" 2> /dev/null)"
    check "under '${low}' the engine is not started" test \
      "${got}" == "bandit_crashed" -a ! -e "${RT}/verifix-bandit/bin/argv"
  done
else
  echo "# skipped as root: a limit that cannot be set"
fi
# flood <mode>: that much output against a limit of 1 MiB. Sets RC and W.
flood() {
  fresh
  echo "$1" > "${RT}/verifix-bandit/bin/mode"
  W="${D}/w"
  mkdir -p "${W}/home"
  RC="$(LIMIT='BANDIT_MAX_OUTPUT_BYTES=1048576' fn run_bandit "${RT}/verifix-bandit" /dev/null "${W}" 2> /dev/null)"
}
flood flood-stdout
check "standard output is cut at the limit" test "${RC}:$(stat -c %s "${W}/raw.json")" == "0:1048576"
check "and is invalid" test \
  "$(LIMIT='BANDIT_MAX_OUTPUT_BYTES=1048576' fn check_output "${W}/raw.json" /x "${D}/covered.json" 0)" == "bandit_output_invalid"
flood flood-stderr
check "standard error is cut at the limit, and the engine's error line is lost" test \
  "${RC}:$(stat -c %s "${W}/stderr"):$(grep -c ERROR "${W}/stderr")" == "0:1048576:0"
LIMIT='BANDIT_MAX_OUTPUT_BYTES=1048576' fn check_stderr "${W}/stderr" > /dev/null 2>&1
check "so standard error at the limit is not clean" test $? -ne 0
# At the limit the file may have been cut, even where what is left looks right.
fresh
printf '[warnings]\tWARNING\tinvalid decimal literal\n' > "${D}/err"
size="$(stat -c %s "${D}/err")"
LIMIT="BANDIT_MAX_OUTPUT_BYTES=$((size + 1))" fn check_stderr "${D}/err" > /dev/null 2>&1
check "standard error one byte below the limit is clean" test $? -eq 0
LIMIT="BANDIT_MAX_OUTPUT_BYTES=${size}" fn check_stderr "${D}/err" > /dev/null 2>&1
check "whole lines of standard error at the limit are not" test $? -ne 0
echo '["a.py"]' > "${D}/covered.json"
echo '{"errors":[],"results":[],"metrics":{"/x/a.py":{}}}' > "${D}/raw"
size="$(stat -c %s "${D}/raw")"
check "a whole document one byte below the limit is valid" test \
  "$(LIMIT="BANDIT_MAX_OUTPUT_BYTES=$((size + 1))" fn check_output "${D}/raw" /x "${D}/covered.json" 0)" == "ok"
check "a whole document at the limit is not" test \
  "$(LIMIT="BANDIT_MAX_OUTPUT_BYTES=${size}" fn check_output "${D}/raw" /x "${D}/covered.json" 0)" == "bandit_output_invalid"

echo "# Files that Bandit did not list"
for d in .github .tox/x/lib __pycache__ .gitlab CVS .svn .bzr .hg .eggs; do
  fresh
  mkdir -p "${D}/src/${d}"
  echo 'x = 1' > "${D}/src/${d}/tool.py"
  run_stub clean
  check "an uncovered file under ${d}, which Bandit excludes, does not fail the run" test "${RC}" -eq 0
  check "and it is named and counted" jq -e --arg f "${d}/tool.py" '.skipped == {count: 1, paths: [$f]}' "${D}/out.json"
  rm "${D}/out.json"
  echo "[\"${d}/tool.py\"]" > "${D}/covered.json"
  run_stub clean
  expect_code "a covered file under ${d}" bandit_file_not_scanned "${D}/log" "${RC}"
  check "and its document does not say what was skipped" jq -e '.run_status == "error" and has("skipped") and .skipped == null' "${D}/out.json"
done
fresh
mkdir -p "${D}/src/.github/dir.py" "${D}/src/my.github.io"
odd=($'\xff.py' $'\xed\xa0\x80.py' $'a\nVFXCANARY.py' $'\x1b[2J.py' $'\xc2\x85.py' $'\xe2\x80\xae.py' 'back\xff.py' 'q"%s.py' $'caf\xc3\xa9.py' '-rf .pyw' .py)
for f in "${odd[@]}"; do echo 'x = 1' > "${D}/src/.github/${f}"; done
echo 'x = 1' | tee "${D}/src/.github/listed.py" "${D}/src/.github/notes.txt" > "${D}/src/my.github.io/x.py"
run_stub lists-excluded
check "odd names: the run is ok" test "${RC}" -eq 0
check "every skipped file is named, odd names escaped, and one that the engine listed is not" jq -e '.skipped == {count: 12, paths: (([
  "\\xff.py", "\\xed\\xa0\\x80.py", "a\\x0aVFXCANARY.py", "\\x1b[2J.py", "\\xc2\\x85.py", "\\xe2\\x80\\xae.py", "back\\x5cxff.py",
  "q\"%s.py", "caf\u00e9.py", "-rf .pyw", ".py"] | map(".github/" + .)) + ["my.github.io/x.py"] | sort)}' "${D}/out.json"
check "and the log only counts them" test "$(cat "${D}/log")" \
  == "verifix: bandit 1.9.4 ok, 2 covered files, 0 results, 12 skipped files"

echo "# Limits on the skipped files: the values in verify/limits.json"
check "limits.json holds the four values" jq -e '. == {skipped_files: 1000, skipped_name_bytes: 1024,
  skipped_total_bytes: 262144, skipped_seconds: 30}' "${repo}/verify/limits.json"
fresh
mkdir "${D}/src/.github" "${D}/src/verify"
# A limits.json in the scanned repository has no effect.
limits 9000 9000 900000 60 | tee "${D}/src/limits.json" > "${D}/src/verify/limits.json"
(cd "${D}/src/.github" && seq -f 'VFXCANARY-%04g.py' 1000 | xargs touch)
run_stub clean
check "1000 skipped files are all named" jq -e '.run_status == "ok" and .skipped == {count: 1000,
  paths: [range(1; 1001) | tostring | ".github/VFXCANARY-" + "0" * (4 - length) + . + ".py"]}' "${D}/out.json"
check "and none is named in the log" no_canary
rm "${D}/out.json"
touch "${D}/src/.github/VFXCANARY-1001.py"
# No environment variable raises a limit.
file="${D}/src/limits.json"
SKIPPED_FILES=9000 BANDIT_SKIPPED_FILES=9000 VERIFIX_SKIPPED_FILES=9000 \
  LIMITS="${file}" BANDIT_LIMITS="${file}" VERIFIX_LIMITS="${file}" run_stub clean
failed_with "1001 skipped files" bandit_skipped_limit
# 256 names of 1023 bytes, and a separator for each, are 262144 bytes.
fresh
part="$(printf 'd%.0s' $(seq 200))"
long="${D}/src/.github/${part}/${part}/${part}/${part}"
mkdir -p "${long}"
(cd "${long}" && seq -f "%03g-VFXCANARY-${part::194}.py" 256 | xargs touch)
run_stub clean
check "names of 262144 bytes in total are all listed" jq -e '.run_status == "ok" and .skipped.count == 256
  and (.skipped.paths | unique | length == 256 and all(.[]; utf8bytelength == 1023))' "${D}/out.json"
rm "${D}/out.json"
mv "${long}/256-VFXCANARY-${part::194}.py" "${long}/256-VFXCANARY-${part::194}.pyw"
run_stub clean
failed_with "names of 262145 bytes in total" bandit_skipped_limit
rm "${D}/out.json" "${long}"/0* "${long}"/1*
run_stub clean
check "a name of 1024 bytes is listed" jq -e '.run_status == "ok" and ([.skipped.paths[] | utf8bytelength] | max) == 1024' "${D}/out.json"
rm "${D}/out.json"
mv "${long}/255-VFXCANARY-${part::194}.py" "${long}/255-VFXCANARY-${part::194}xx.py"
run_stub clean
failed_with "a name of 1025 bytes" bandit_skipped_limit
fresh
mkdir "${D}/src/.github"
/usr/bin/python3 -I -c '
import os, sys
os.chdir(sys.argv[1])
odd = [b"\xff", b"\n", b"\\", b"\x1b[2J", b"\xe2\x80\xae", b"\xc3\xa9", b"\"", b" "]
for i in range(20000):
    open(b"VFXCANARY%d" % i + odd[i % 8] * 40 + b".py", "w").close()
' "${D}/src/.github"
check "20000 odd names: the files are there" test "$(find "${D}/src/.github" -type f -printf x | wc -c)" -eq 20000
start=${SECONDS}
run_stub clean
check "20000 odd names: the run ends in under 15 seconds" test $((SECONDS - start)) -lt 15
failed_with "20000 odd names" bandit_skipped_limit
check "20000 odd names: the document is under 64 KiB" test "$(stat -c %s "${D}/out.json")" -lt 65536

echo "# How the bytes are counted, with small limits"
# Name, its bytes before escaping, and the bytes of the escaped name plus 1.
while IFS=$'\t' read -r name bytes total; do
  # With limits of <name bytes> <total bytes>.
  one_name() {
    fresh
    own_limits "$(limits 1 "$1" "$2" 30)"
    mkdir "${D}/src/.github"
    touch "${D}/src/.github/$(printf '%b' "${name}")"
    run_stub clean
  }
  one_name "${bytes}" "${total}"
  check "${name}: ${bytes} bytes, and ${total} in the list, pass at these limits" jq -e --argjson total "${total}" \
    '.run_status == "ok" and .skipped.count == 1 and (.skipped.paths[0] | utf8bytelength + 1) == $total' "${D}/out.json"
  one_name "$((bytes - 1))" "${total}"
  failed_with "${name}: one byte over the name limit" bandit_skipped_limit
  one_name "${bytes}" "$((total - 1))"
  failed_with "${name}: one byte over the total limit" bandit_skipped_limit
done << 'NAMES'
x.py	12	13
\0303\0251.py	13	14
\0377.py	12	16
\0342\0200\0256.py	14	24
a\\b.py	14	18
\0042.py	12	13
NAMES
for total in 26 25; do
  fresh
  own_limits "$(limits 2 12 "${total}" 30)"
  mkdir "${D}/src/.github"
  touch "${D}/src/.github/x.py" "${D}/src/.github/y.py"
  run_stub clean
  if [[ "${total}" -eq 26 ]]; then
    check "two names have a separator each" jq -e '.skipped == {count: 2, paths: [".github/x.py", ".github/y.py"]}' "${D}/out.json"
  else
    failed_with "two names, one byte over the total limit" bandit_skipped_limit
  fi
done
fresh
own_limits "$(limits 1 1 1 30)"
run_stub clean
check "files that the engine listed are not limited" jq -e '.run_status == "ok" and .skipped == {count: 0, paths: []}' "${D}/out.json"
fresh
own_limits "$(limits 1 1024 1024 30)"
mkdir "${D}/src/.github"
touch "${D}/src/.github/VFXCANARY.py" "${D}/src/VFXCANARY2.py"
run_stub clean
failed_with "a file that should be listed, next to a skipped one at the limit" bandit_file_not_scanned

echo "# The time limit, and a listing that goes wrong"
# listing <name> <code> <limits> <variable> <script>: runs verify_target with
# <script> in place of SYSTEM_FIND or SYSTEM_PYTHON. The script records its
# process id; it must be gone soon, although each could run for 30 seconds. The
# runs share the time: listing starts one, and listed checks them all.
listings=()
listing() {
  fresh
  echo clean > "${RT}/verifix-bandit/bin/mode"
  mkdir -p "${D}/w/home" "${D}/src/.github"
  echo "$3" > "${D}/limits.json"
  printf '#!/bin/bash\n%s\n' "$5" > "${D}/stub"
  chmod 755 "${D}/stub"
  listings+=("${D}"$'\t'"$2"$'\t'"$1")
  {
    start=${SECONDS}
    LIMIT="$4='${D}/stub'" fn verify_target "${RT}/verifix-bandit" /dev/null "${D}/src" "${D}/covered.json" \
      "${D}/out.json" "${D}/w" "${D}/limits.json" > "${D}/log" 2>&1
    echo "$? $((SECONDS - start))" > "${D}/end"
  } &
}
listed() {
  local item name code took
  wait
  for item in "${listings[@]}"; do
    IFS=$'\t' read -r D code name <<< "${item}"
    read -r RC took < "${D}/end"
    failed_with "${name}" "${code}"
    check "${name}: it ended early" test "${took}" -lt 20
    # shellcheck disable=SC2016
    check "${name}: and so did its process" bash -c '[[ -s "$1" ]] && for _ in $(seq 20); do
      grep -q "^State:[[:space:]]*[RSDT]" "/proc/$(cat "$1")/status" 2> /dev/null || exit 0; sleep 0.1; done; exit 1' _ "${D}/w/pid"
  done
}
three_seconds="$(limits 1000 1024 262144 3)"
roomy="$(limits 1000 1024 262144 30)"
# The working directory of find is the target, next to the private directory.
find_pid='echo $$ > "$(dirname "$PWD")/w/pid"; '
# Only the comparison is replaced: reading limits.json uses Python too.
python_pid='[[ "$*" == *subprocess* ]] || exec /usr/bin/python3 "$@"; echo $$ > "$HOME/../pid"; '
listing "find is slow" bandit_skipped_limit "${three_seconds}" SYSTEM_FIND \
  "${find_pid}"'printf "./a.py\0./.github/VFXCANARY.py\0"; exec sleep 30'
listing "find ends its output, but not itself" bandit_skipped_limit "${three_seconds}" SYSTEM_FIND \
  "${find_pid}"'printf "./.github/VFXCANARY.py\0"; exec sleep 30 >&-'
listing "names without end" bandit_skipped_limit "${three_seconds}" SYSTEM_FIND \
  "${find_pid}"'while (( SECONDS < 30 )); do printf "./a.py\0./pkg/b.py\0./VFXCANARY.py\0"; done'
listing "the comparison is slow" bandit_skipped_limit "${three_seconds}" SYSTEM_PYTHON \
  "${python_pid}"'exec sleep 30'
listing "over a limit while find still walks" bandit_skipped_limit "$(limits 1 1024 1024 30)" SYSTEM_FIND \
  "${find_pid}"'printf "./.github/VFXCANARY.py\0./.github/x.py\0"; exec sleep 30'
listing "not listed while find still walks" bandit_file_not_scanned "${roomy}" SYSTEM_FIND \
  "${find_pid}"'printf "./new.py\0"; exec sleep 30'
listing "find fails after some names" bandit_file_not_scanned "${roomy}" SYSTEM_FIND \
  "${find_pid}"'printf "./.github/VFXCANARY.py\0"; exit 1'
listing "find is killed after some names" bandit_file_not_scanned "${roomy}" SYSTEM_FIND \
  "${find_pid}"'printf "./.github/VFXCANARY.py\0"; kill -KILL $$'
listing "find stops inside a name" bandit_file_not_scanned "${roomy}" SYSTEM_FIND \
  "${find_pid}"'printf "./.github/VFXCANARY.py"'
listing "the comparison is killed" bandit_file_not_scanned "${roomy}" SYSTEM_PYTHON \
  "${python_pid}"'echo "[]"; kill -KILL $$'
listing "the comparison crashes" bandit_file_not_scanned "${roomy}" SYSTEM_PYTHON \
  "${python_pid}"'echo "[]"; kill -SEGV $$'
listing "the comparison does not run" bandit_file_not_scanned "${roomy}" SYSTEM_PYTHON \
  "${python_pid}"'exit 1'
listing "the comparison ignores SIGTERM" bandit_file_not_scanned "${three_seconds}" SYSTEM_PYTHON \
  "${python_pid}"'trap "" TERM; exec sleep 30'
# The parent of timeout is the subshell of check_listed.
listing "the subshell is killed" bandit_file_not_scanned "${roomy}" SYSTEM_PYTHON \
  "${python_pid}"'read -r _ _ _ parent _ < "/proc/${PPID}/stat"; kill -KILL "${parent}"'
listed

echo "# limits.json is refused unless it is exactly as expected"
# bad_limits <name>: runs with the limits.json that is in place.
bad_limits() {
  run_stub clean
  check "limits.json, $1: refused" test "${RC}:$(cat "${D}/log")" == "1:::error::verifix: bandit_limits_invalid"
  check "limits.json, $1: the engine did not run and nothing is written" test ! -e "${RT}/verifix-bandit/bin/argv" -a ! -e "${D}/out.json"
}
while IFS=$'\t' read -r name text; do
  fresh
  own_limits "${text}"
  bad_limits "${name}"
done << 'LIMITS'
empty
not JSON	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30
an array	[1000,1024,262144,30]
an array of pairs	[["skipped_files",1000],["skipped_name_bytes",1024],["skipped_total_bytes",262144],["skipped_seconds",30]]
null	null
in an array	[{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}]
an extra key	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30,"x":1}
a missing key	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144}
a key twice	{"skipped_files":1000,"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
another key	{"files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
a string	{"skipped_files":"1000","skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
null as a value	{"skipped_files":null,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
true as a value	{"skipped_files":true,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
an object as a value	{"skipped_files":{},"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
zero	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":0}
negative	{"skipped_files":1000,"skipped_name_bytes":-1,"skipped_total_bytes":262144,"skipped_seconds":30}
a fraction	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":0.5}
a whole float	{"skipped_files":1000.0,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
an exponent	{"skipped_files":1e3,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
Infinity	{"skipped_files":Infinity,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
too many files	{"skipped_files":100001,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}
too long a name	{"skipped_files":1000,"skipped_name_bytes":65537,"skipped_total_bytes":262144,"skipped_seconds":30}
too many bytes	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":16777217,"skipped_seconds":30}
too many seconds	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":601}
two documents	{"skipped_files":1000,"skipped_name_bytes":1024,"skipped_total_bytes":262144,"skipped_seconds":30}{}
LIMITS
fresh
own_limits "$(limits 100000 65536 16777216 600)"
run_stub clean
check "limits.json, the highest values: accepted" test "${RC}" -eq 0
fresh
own_limits "$(limits "$(printf '9%.0s' $(seq 5000))" 1024 262144 30)"
bad_limits "a number of 5000 digits"
fresh
own_limits ""
rm "${D}/tool/verify/limits.json"
bad_limits "missing"
ln -s "${repo}/verify/limits.json" "${D}/tool/verify/limits.json"
bad_limits "a link"
rm "${D}/tool/verify/limits.json"
mkdir "${D}/tool/verify/limits.json"
bad_limits "a directory"

echo "# A list that cannot be made or used is an error, never an empty list"
fresh
echo '{"errors":[],"results":[],"metrics":{}}' > "${D}/raw"
mkdir "${D}/empty"
check "a target without Python files gives an empty list" test \
  "$(fn check_listed "${D}/raw" "${D}/empty" "${D}" 1000 1024 262144 30)" == "[]"
fn check_listed "${D}/raw" "${D}/gone" "${D}" 1000 1024 262144 30 > /dev/null 2>&1
check "a target that cannot be walked fails" test $? -ne 0
for list in "" "null" "[][]" "[1"; do
  printf '%s' "${list}" > "${D}/list"
  fn write_result "${D}/raw" /x "${D}/covered.json" "${D}/list" "${D}/result" > /dev/null 2>&1
  check "a list of skipped files that reads '${list}' is refused" test $? -ne 0
done
echo '[]' > "${D}/list"
fn write_result "${D}/raw" /x "${D}/covered.json" "${D}/list" "${D}/result" > /dev/null 2>&1
check "and an empty one is not" test $? -eq 0
for f in new.py new.pyw .py pkg/git.py $'\xff.py' $'a\nb.py' ' .py'; do
  fresh
  echo 'x = 1' > "${D}/src/${f}"
  run_stub clean
  expect_code "an uncovered $(printf '%q' "${f}") that is not listed" bandit_file_not_scanned "${D}/log" "${RC}"
done
fresh
mkdir "${D}/src/dir.py"
ln -s pkg "${D}/src/dirlink.py"
echo x | tee "${D}/src/README.md" > "${D}/src/a.PY"
run_stub clean
check "directories and other files need not be listed" test "${RC}" -eq 0

echo "# Files that may never end"
# special <name> <setup function>
special() {
  fresh
  "$2"
  run_stub clean
  expect_code "$1" bandit_special_file "${D}/log" "${RC}"
  check "$1: the engine did not run, and the document says error" bash -c \
    '[[ ! -e "$1" ]] && jq -e ".run_status == \"error\" and has(\"skipped\") and .skipped == null
      and all(.files[]; .status == \"error\" and .results == [])" "$2"' \
    _ "${RT}/verifix-bandit/bin/argv" "${D}/out.json"
}
s_fifo2() { mkfifo "${D}/src/pkg/f.py"; }
special "a FIFO" s_fifo2
s_zero() { ln -s /dev/zero "${D}/src/z.py"; }
special "a link to a device" s_zero
s_zerow() { ln -s /dev/zero "${D}/src/z.pyw"; }
special "a .pyw link to a device" s_zerow
s_stdin() { ln -s /dev/stdin "${D}/src/z.py"; }
special "a link to standard input" s_stdin
# The engine's standard input is /dev/null, so the search must see it that way
# too, whatever the caller's standard input is.
fresh
s_stdin
run_stub clean < "${D}/covered.json"
expect_code "a link to standard input, when the caller's is a regular file" bandit_special_file "${D}/log" "${RC}"
s_twice() { mkfifo "${D}/pipe"; ln -s ../pipe "${D}/src/one"; ln -s one "${D}/src/z.py"; }
special "a link to a link to a FIFO outside the target" s_twice
s_socket() {
  /usr/bin/python3 -I -c 'import os, socket, sys; os.chdir(sys.argv[1]); socket.socket(socket.AF_UNIX).bind("s.py")' "${D}/src"
}
special "a socket" s_socket
fresh
mkfifo "${D}/src/pipe"
ln -s /dev/null "${D}/src/null.txt"
run_stub clean
check "a FIFO or device that is not named like Python does not matter" test "${RC}" -eq 0

echo "# AC-3: versions"
for mode in old-bandit longer-version old-python next-python version-fails; do
  fresh
  run_stub "${mode}"
  expect_code "run refuses ${mode}" bandit_version "${D}/log" "${RC}"
  check "${mode}: no document" test ! -e "${D}/out.json"
done
for out in "cpython 3.11 linux x86_64" "cpython 3.13 linux x86_64" "pypy 3.12 linux x86_64" "cpython 3.12 linux aarch64" ""; do
  printf '#!/bin/bash\necho "%s"\n' "${out}" > "${D}/py"
  chmod 755 "${D}/py"
  fn check_python "${D}/py" "${D}" > "${D}/log" 2>&1
  expect_code "install refuses Python '${out}'" bandit_python_version "${D}/log" $?
done
fn check_python "${D}/none" "${D}" > "${D}/log" 2>&1
expect_code "install refuses a missing Python" bandit_python_version "${D}/log" $?

echo "# Refused input"
# refuse <name> <code> <setup function>: setup runs with D and RT set.
refuse() {
  fresh
  TARGET="${D}/src"
  "$3"
  run_stub clean "${TARGET}"
  expect_code "$1" "$2" "${D}/log" "${RC}"
  check "$1: engine not run, no name in the log" bash -c '[[ ! -e "$1" ]]' _ "${RT}/verifix-bandit/bin/argv"
  check "$1: nothing written" test "$(jq -c . "${D}/out.json" 2> /dev/null)" == "${OUT:-}"
  no_canary || flunk "$1: a name or path in the log"
}
while IFS=$'\t' read -r name list; do
  s_list() { printf '%s' "${list}" > "${D}/covered.json"; }
  refuse "covered list: ${name}" bandit_covered_list_invalid s_list
done << 'LISTS'
empty array	[]
empty file	
not an array	{"a.py":1}
a string	"a.py"
two documents	["a.py"]["pkg/b.py"]
truncated	["a.py"
not a string	["a.py",1]
null	[null]
empty path	[""]
duplicate	["a.py","a.py"]
absolute	["/etc/VFXCANARY.py"]
parent	["../src/a.py"]
inner parent	["pkg/../a.py"]
dot	["./a.py"]
double slash	["pkg//b.py"]
trailing slash	["a.py/"]
backslash	["pkg\\b.py"]
drive letter	["C:a.py"]
newline	["a.py\npkg/b.py"]
NUL	["a.py\u0000.py"]
escape character	["\u001b[2Ja.py"]
C1 control character	["a\u0085.py"]
bidirectional override	["a\u202e.py"]
zero-width space	["a\u200b.py"]
line separator	["a\u2028.py"]
paragraph separator	["a\u2029.py"]
noncharacter U+FDD0	["a\ufdd0.py"]
noncharacter U+FFFE	["a\ufffe.py"]
replacement character	["a\ufffd.py"]
not Python	["a.py","README.md"]
upper-case suffix	["a.PY"]
LISTS
s_long() { jq -n '["\("a" * 1022).py"]' > "${D}/covered.json"; }
refuse "covered list: over 1024 bytes" bandit_covered_list_invalid s_long
s_latin1() { printf '["\351.py"]' > "${D}/covered.json"; }
refuse "covered list: not UTF-8" bandit_covered_list_invalid s_latin1
s_nolist() { rm "${D}/covered.json"; }
refuse "covered list: missing" bandit_covered_list_invalid s_nolist

s_missing() { echo '["a.py","VFXCANARY_gone.py"]' > "${D}/covered.json"; }
refuse "covered file: missing" bandit_covered_file_invalid s_missing
s_link() { ln -s a.py "${D}/src/l.py"; echo '["l.py"]' > "${D}/covered.json"; }
refuse "covered file: a symlink" bandit_covered_file_invalid s_link
s_linkdir() { ln -s pkg "${D}/src/ld"; echo '["ld/b.py"]' > "${D}/covered.json"; }
refuse "covered file: below a symlinked directory" bandit_covered_file_invalid s_linkdir
s_linkout() { mkdir "${D}/o"; cp "${D}/src/a.py" "${D}/o"; ln -s ../o "${D}/src/o"; echo '["o/a.py"]' > "${D}/covered.json"; }
refuse "covered file: below a link that leaves the target" bandit_covered_file_invalid s_linkout
s_dir() { mkdir "${D}/src/d.py"; echo '["d.py"]' > "${D}/covered.json"; }
refuse "covered file: a directory" bandit_covered_file_invalid s_dir
s_fifo() { mkfifo "${D}/src/f.py"; echo '["f.py"]' > "${D}/covered.json"; }
refuse "covered file: a FIFO" bandit_covered_file_invalid s_fifo

s_notarget() { TARGET="${D}/none"; }
refuse "target: missing" bandit_target_invalid s_notarget
s_filetarget() { TARGET="${D}/src/a.py"; }
refuse "target: a file" bandit_target_invalid s_filetarget
s_overtemp() { TARGET="${D}"; echo '["src/a.py"]' > "${D}/covered.json"; }
refuse "target: contains the runner's temp directory" bandit_target_invalid s_overtemp
s_root() { TARGET=/; }
refuse "target: the root directory" bandit_target_invalid s_root
if [[ "$(id -u)" -ne 0 ]]; then
  s_unreadable() { mkdir -m 000 "${D}/src/no"; }
  refuse "target: a directory that cannot be listed" bandit_target_unreadable s_unreadable
else
  echo "# skipped as root: a directory that cannot be listed"
fi
s_out() { echo '{"old":1}' > "${D}/out.json"; }
OUT='{"old":1}' refuse "output file exists" bandit_output_exists s_out
s_outlink() { ln -s nowhere "${D}/out.json"; }
refuse "output path is a dangling link" bandit_output_exists s_outlink

echo "# Usage and the temp directory"
for args in "" "scan" "install x" "run a b" "run a b c d"; do
  fresh
  # shellcheck disable=SC2086
  RUNNER_TEMP="${RT}" bash "${script}" ${args} > "${D}/log" 2>&1
  expect_code "usage: '${args}'" bandit_usage "${D}/log" $?
done
fresh
env -u RUNNER_TEMP bash "${script}" install > "${D}/log" 2>&1
expect_code "no RUNNER_TEMP" bandit_temp_invalid "${D}/log" $?
RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${D}" bash "${script}" install > "${D}/log" 2>&1
expect_code "RUNNER_TEMP inside the workspace" bandit_temp_invalid "${D}/log" $?
RUNNER_TEMP="${RT}" bash "${script}" install > "${D}/log" 2>&1
expect_code "install refuses to reuse an environment" bandit_venv_exists "${D}/log" $?
check "and leaves it alone" test -x "${RT}/verifix-bandit/bin/python"
fresh
rm -rf "${RT}/verifix-bandit"
ln -s nowhere "${RT}/verifix-bandit"
RUNNER_TEMP="${RT}" bash "${script}" install > "${D}/log" 2>&1
expect_code "install refuses a dangling link as the environment" bandit_venv_exists "${D}/log" $?

echo "# The private directory and the engine process"
fresh
run_stub clean < "${D}/covered.json"
check "stdin is empty, the target is a link and the private directory is 0700" test \
  "$(cat "${RT}/verifix-bandit/bin/facts")" == "$(printf '%s\n' /dev/null link 700)"
fresh
echo '["pkg/b.py","a.py"]' > "${D}/covered.json"
run_stub clean
check "files are listed in sorted order" jq -e '[.files[].path] == ["a.py", "pkg/b.py"]' "${D}/out.json"
fresh
mkdir "${D}/src/rt"
mv "${RT}/verifix-bandit" "${D}/src/rt/"
rmdir "${RT}"
ln -s src/rt "${RT}"
run_stub clean
expect_code "RUNNER_TEMP that is a link into the target is refused" bandit_target_invalid "${D}/log" "${RC}"
for mode in hang-ignoring-term hang-with-child; do
  fresh
  echo "${mode}" > "${RT}/verifix-bandit/bin/mode"
  mkdir -p "${D}/w/home"
  start=${SECONDS}
  got="$(LIMIT='BANDIT_TIMEOUT_S=1' fn run_bandit "${RT}/verifix-bandit" /dev/null "${D}/w")"
  check "${mode}: a timeout, ended before the engine would end by itself" test \
    "${got}" == "bandit_timeout" -a $((SECONDS - start)) -lt 25
done
# A killed child may stay a zombie until it is reaped.
sleep 1
check "the timeout also kills the engine's child processes" bash -c \
  'pid="$(cat "$1")"; [[ -n "${pid}" ]] && ! grep -q "^State:[[:space:]]*[RSD]" "/proc/${pid}/status" 2> /dev/null' \
  _ "${RT}/verifix-bandit/bin/child"
fn check_stderr "${T}/no-such-file" > /dev/null 2>&1
check "a standard error file that cannot be read is not clean" test $? -ne 0

echo "# AC-2: the install commands, with a stub in place of Python and pip"
# fake <mode>: D/python stands in for the system Python and, copied by its own
# "-m venv", for the environment's python. Every call is appended to D/calls.
fake() {
  fresh
  cat > "${D}/python" << 'PY'
#!/bin/bash
d="$(dirname "$0")"
[[ -f "$d/root" ]] && d="$(cat "$d/root")"
echo "$*" >> "$d/calls"
case "$*" in
  "-I -c "*) echo "cpython 3.12 linux x86_64" ;;
  "-I -m venv "*) mkdir -p "$4/bin" && cp "$0" "$4/bin/python" && echo "$d" > "$4/bin/root" ;;
  *" -m pip install "*) case "$(cat "$d/mode")" in pip-fails) exit 1 ;; pip-hangs) exec sleep 30 ;; esac ;;
  *" -m pip check "*) [[ "$(cat "$d/mode")" != check-fails ]] ;;
  *" --version") printf 'bandit %s\n  python version = 3.12.3 (main)\n' "$(cat "$d/version")" ;;
esac
PY
  chmod 755 "${D}/python"
  echo "$1" > "${D}/mode"
  echo 1.9.4 > "${D}/version"
  mkdir "${D}/home"
}
# install_fake: install_bandit with the fake, sets RC.
install_fake() {
  LIMIT="${LIMIT:-}" fn install_bandit "${D}/python" "${D}/lock" "${D}/venv" "${D}/home" > "${D}/log" 2>&1
  RC=$?
}
fake ok
install_fake
check "install: succeeds with the fake" test "${RC}" -eq 0
check "install: exactly these calls after the version probe, with these arguments" test \
  "$(sed -n '/^-I -m venv /,$p' "${D}/calls")" == "$(printf '%s\n' \
  "-I -m venv ${D}/venv" \
  "-I -m pip install --require-hashes --only-binary=:all: --no-deps --isolated --index-url https://pypi.org/simple/ --no-input --no-cache-dir --disable-pip-version-check -r ${D}/lock" \
  "-I -m pip check --isolated --disable-pip-version-check" \
  "-I ${D}/venv/bin/bandit --version")"
for case in "pip-fails bandit_install_failed" "check-fails bandit_lock_incomplete"; do
  fake "${case% *}"
  install_fake
  expect_code "install: ${case% *}" "${case#* }" "${D}/log" "${RC}"
done
fake ok
echo 1.9.3 > "${D}/version"
install_fake
expect_code "install: another Bandit version" bandit_version "${D}/log" "${RC}"
fake pip-hangs
start=${SECONDS}
LIMIT='BANDIT_INSTALL_TIMEOUT_S=1' install_fake
expect_code "install: pip over the time limit" bandit_install_failed "${D}/log" "${RC}"
check "install: and pip was stopped" test $((SECONDS - start)) -lt 25
fake ok
mkdir "${D}/venv"
install_fake
expect_code "install_bandit refuses an existing environment" bandit_venv_exists "${D}/log" "${RC}"
fake ok
ln -s nowhere "${D}/venv"
install_fake
expect_code "install_bandit refuses a dangling link" bandit_venv_exists "${D}/log" "${RC}"
finish
