#!/usr/bin/env bash
# Tests of verify/opengrep/opengrep.sh with a stub in place of Opengrep, and the
# comparison of its shared part with the scan step of scan.yml. tests/unit.sh
# tests the shared functions themselves, and tests/e2e.sh runs the script with
# the real engine. Needs bash, jq, perl, yq v4 and coreutils; no network.
# tests/verify-unit.sh runs this file.
#
# Usage: bash tests/verify-opengrep.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
script="${repo}/verify/opengrep/opengrep.sh"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
unset GITHUB_WORKSPACE

echo "# The shared part is the text of the scan step in scan.yml"
begin='# ---- begin: shared with scan.yml ----'
end='# ---- end: shared with scan.yml ----'
extract_step "${repo}/.github/workflows/scan.yml" scan scan "${T}/step.sh" || exit 1
split_step "${T}/step.sh" "${T}/step-lib.sh" "${T}/step-main.sh" || exit 1
check "scan.yml: one line starts the function write_results, which is not shared" test \
  "$(grep -c '^# write_results <' "${T}/step-lib.sh")" -eq 1
awk '/^# write_results </ { exit } { print }' "${T}/step-lib.sh" > "${T}/step-shared"
check "opengrep.sh: each marker line is there once, in order" test \
  "$(grep -nxF -e "${begin}" -e "${end}" "${script}" | cut -d : -f 2-)" == "${begin}"$'\n'"${end}"
# shared <script>: the lines between the markers.
shared() { awk -v b="${begin}" -v e="${end}" '$0 == e { exit } f { print } $0 == b { f = 1 }' "$1"; }
shared "${script}" > "${T}/shared"
check "the shared part is byte-identical" cmp "${T}/step-shared" "${T}/shared"
check "it has the limits and all the functions" test "$(grep -cE '^(OPENGREP_[A-Z_]+|MAX_FINDINGS)=|^[a-z_]+\(\) \{' "${T}/shared")" -eq 15
check "above it there are only comments" bash -c '! awk -v b="$2" "\$0 == b { exit } { print }" "$1" | grep -qv "^#"' _ "${script}" "${begin}"
check "nothing below it redefines a shared function or pin" bash -c '
  ! awk -v e="$2" "f { print } \$0 == e { f = 1 }" "$1" | grep -E "^[a-z_]+\(\)|^ *OPENGREP_[A-Z_]+=" \
    | grep -qvE "^(covered_results|scan_status)\(\)"' _ "${script}" "${end}"
sed 's/^MAX_FINDINGS=50000$/MAX_FINDINGS=50001/' "${script}" > "${T}/changed.sh"
shared "${T}/changed.sh" > "${T}/changed"
check "one changed byte is noticed" bash -c '! cmp -s "$1" "$2"' _ "${T}/step-shared" "${T}/changed"

n=0
# fresh <mode>: a new RUNNER_TEMP with the stub, a small rule index, and a
# target with three files.
fresh() {
  n=$((n + 1))
  D="${T}/$n"
  RT="${D}/rt"
  SCRIPT="${script}"
  mkdir -p "${RT}/verifix-engine" "${RT}/verifix-rules/rules" "${RT}/verifix-rules/meta" "${D}/src/pkg"
  cp "${here}/fixtures/verify/opengrep-stub.sh" "${RT}/verifix-engine/opengrep"
  chmod 755 "${RT}/verifix-engine/opengrep"
  echo "$1" > "${RT}/verifix-engine/mode"
  echo '{"rules":[{"id":"verifix-python-sql-format"},{"id":"python_exec_rule-subprocess-popen-shell-true"}]}' \
    > "${RT}/verifix-rules/meta/rule-index.json"
  echo 'VFXCANARY = 1' | tee "${D}/src/a.py" "${D}/src/pkg/b.py" > "${D}/src/VFXCANARY.py"
  echo '["pkg/b.py","a.py"]' > "${D}/covered.json"
}
# run [seconds]: the whole script.
run() {
  RUNNER_TEMP="${RT}" VFX_PROBE_SECRET=x timeout 120 bash "${SCRIPT}" "${D}/src" "${D}/covered.json" "${D}/out.json" "${1:-900}" \
    > "${D}/log" 2> "${D}/stderr"
  RC=$?
}
# outputs: the names of the output files that are there.
outputs() { find "${D}" -maxdepth 1 -name 'out*' -printf '%f '; }
# clean_up <name>: nothing but the log line, and no private file is left.
clean_up() {
  check "$1: standard error is empty, and nothing is left behind" test \
    "$(cat "${D}/stderr"):$(ls "${RT}" | paste -sd ' '):$(outputs)" == ":verifix-engine verifix-rules:out.json "
}
# is <name> <files jq> <log line>: an ok document with exactly these files.
is() {
  check "$1: exit 0, and this log line" test "${RC}:$(cat "${D}/log")" == "0:verifix: opengrep ok, $3"
  check "$1: the exact document" jq -e "$2"' as $files
    | . == {engine: "opengrep", engine_version: "1.33.1", run_status: "ok", files: $files}' "${D}/out.json"
  clean_up "$1"
}
# is_not_ok <name> <status>: exit 0, and a document with this status, in which
# no file was scanned.
is_not_ok() {
  check "$1: exit 0, and this log line" test "${RC}:$(cat "${D}/log")" \
    == "0:::warning::verifix: opengrep $2, reported without results"
  check "$1: the exact document" jq -e --arg status "$2" --slurpfile covered "${D}/covered.json" '. == {engine: "opengrep",
    engine_version: "1.33.1", run_status: $status,
    files: ($covered[0] | sort | map({path: ., status: "not_scanned", results: []}))}' "${D}/out.json"
  clean_up "$1"
}

echo "# A run that is ok"
fresh clean
run
is clean '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]' \
  "2 covered files, 0 not scanned, 0 results"
check "the engine gets the arguments of scan.yml" test "$(cat "${RT}/verifix-engine/argv")" == "$(printf '%s\n' scan --json --quiet \
  --disable-version-check --disable-nosem --no-git-ignore --x-ignore-semgrepignore-files --config "${RT}/verifix-rules/rules" "${D}/src")"
check "the engine gets nothing from the environment" test \
  "$(grep -vE '^(PWD|SHLVL|_|OLDPWD)=' "${RT}/verifix-engine/env" | cut -d = -f 1 | LC_ALL=C sort | paste -sd ' ')" \
  == "HOME LANG PATH XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME"
fresh findings
run
is findings '[{path: "a.py", status: "scanned", results: [
    {rule_id: "python_exec_rule-subprocess-popen-shell-true", start_line: 3, end_line: 4},
    {rule_id: "verifix-python-sql-format", start_line: 3, end_line: 4}]},
  {path: "pkg/b.py", status: "scanned", results: [{rule_id: "verifix-python-sql-format", start_line: 9, end_line: 10}]}]' \
  "2 covered files, 0 not scanned, 3 results"
check "findings: no source, message or uncovered name" bash -c '! grep -q VFXCANARY "$1"/out.json "$1"/log' _ "${D}"
fresh uncovered-findings
run
is "results only in files that are not covered" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]' \
  "2 covered files, 0 not scanned, 0 results"
fresh uncovered-result-not-scanned
run
check "a result in an uncovered file says nothing about the covered ones" jq -e \
  '.run_status == "ok" and [.files[] | [.status, .results]] == [["scanned", []], ["scanned", []]]' "${D}/out.json"

echo "# Scanned is what Opengrep lists as scanned, not what has no results"
fresh not-scanned
run
is "a covered file that Opengrep does not list" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "not_scanned", results: []}]' \
  "2 covered files, 1 not scanned, 0 results"
for mode in nothing-scanned relative-names; do
  fresh "${mode}"
  run
  is "${mode}" '[{path: "a.py", status: "not_scanned", results: []}, {path: "pkg/b.py", status: "not_scanned", results: []}]' \
    "2 covered files, 2 not scanned, 0 results"
done
fresh clean
echo '["docs/readme.md","a.py"]' > "${D}/covered.json"
run
is "a covered file that is not there" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "docs/readme.md", status: "not_scanned", results: []}]' \
  "2 covered files, 1 not scanned, 0 results"

echo "# A problem is never a run without results"
while read -r mode status; do
  fresh "${mode}"
  run
  is_not_ok "${mode}" "${status}"
done << 'MODES'
result-not-scanned error
no-paths error
paths-null error
no-scanned error
scanned-null error
scanned-text error
scanned-object error
scanned-number error
bad-uncovered error
unknown-rule-uncovered error
outside error
fatal error
other-version error
two-documents error
no-such-mode error
crash error
empty error
killed timeout
skipped incomplete
warning incomplete
MODES
# Some stubs of tests/unit.sh, which has all of them.
for case in "garbage error" "truncated error" "too-many error"; do
  fresh clean
  cp "${here}/fixtures/stubs/${case% *}.sh" "${RT}/verifix-engine/opengrep"
  run
  is_not_ok "stub ${case% *}" "${case#* }"
done
fresh clean
rm "${RT}/verifix-engine/opengrep"
run
is_not_ok "no engine" error
fresh findings
rm "${RT}/verifix-rules/meta/rule-index.json"
run
is_not_ok "no rule index" error
# The checks before the engine runs: a file it would skip or misread.
fresh clean
printf 'x = 1\0\n' > "${D}/src/other.py"
run
is_not_ok "a source file with a NUL byte" incomplete
check "a source file with a NUL byte: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
fresh clean
head -c 1000001 /dev/zero | tr '\0' '/' > "${D}/src/other.js"
run
is_not_ok "a source file over the size limit" incomplete
check "a source file over the size limit: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
fresh clean
printf '#!/bin/tool\n# coding: latin-1\nx = 1\n' > "${D}/src/other.py"
run
is_not_ok "a Python file that declares another encoding" incomplete
check "a Python file that declares another encoding: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
# A check that fails, in a copy of the script, is an error and never ok.
for part in sizes contents; do
  fresh clean
  SCRIPT="${D}/opengrep.sh"
  sed "s/\"\$(check_target_${part} \"\${target}\")\"/\"\$(false)\"/" "${script}" > "${SCRIPT}"
  check "check_target_${part} is replaced in the copy (control)" grep -qF 'status="$(false)" || status="error"' "${SCRIPT}"
  run
  is_not_ok "check_target_${part} fails" error
  check "check_target_${part} fails: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
done

echo "# At most 2,000 results in the covered files"
fresh "many 2000"
run
check "2,000 results: ok, and all are there" jq -e '.run_status == "ok" and ([.files[].results[]] | length) == 2000' "${D}/out.json"
fresh "many 2001"
run
is_not_ok "2,001 results" error
fresh "many-uncovered 2001"
run
is "2,001 results in a file that is not covered" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]' \
  "2 covered files, 0 not scanned, 0 results"

for mode in flood flood-ignoring-signal; do
  fresh "${mode}"
  run
  is_not_ok "${mode}, 400 MB of output" error
  check "${mode}: the engine could write only 1 KiB more than is allowed" test "$(cat "${RT}/verifix-engine/size")" -eq $((268435456 + 1024))
done
fresh flood
export POSIXLY_CORRECT=1
run
unset POSIXLY_CORRECT
is_not_ok "flood with POSIXLY_CORRECT" error
check "flood with POSIXLY_CORRECT: the same limit" test "$(cat "${RT}/verifix-engine/size")" -eq $((268435456 + 1024))
# A hard limit below the one that the script sets, so "ulimit" fails.
fresh clean
(ulimit -f 1000; run; exit "${RC}")
RC=$?
is_not_ok "the limit cannot be set" error
check "the limit cannot be set: the engine did not run" test ! -e "${RT}/verifix-engine/argv"

echo "# The time that is left"
for mode in hang hang-ignoring-term; do
  fresh "${mode}"
  start=${SECONDS}
  run 2
  took=$((SECONDS - start))
  is_not_ok "${mode}, 2 seconds" timeout
  check "${mode}: the engine ran and was stopped" test -e "${RT}/verifix-engine/argv" -a "${took}" -lt 20
done
fresh clean
run 0
is_not_ok "0 seconds" timeout
check "0 seconds: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
# timeout_of <seconds> [slow]: sets GOT to the limit that the engine gets, with a
# timeout command that records it. With "slow", the checks before it take 3 seconds.
timeout_of() {
  fresh clean
  mkdir "${D}/bin"
  sed "s|^      timeout --kill-after=10 |      ${D}/bin/timeout --kill-after=10 |
    s|^  status=\"\$(check_target_sizes |  ${2:+sleep 3; }&|" "${script}" > "${D}/opengrep.sh"
  printf '#!/bin/bash\necho "$*" > "%s/timeout.argv"\nexec /usr/bin/timeout "$@"\n' "${D}" > "${D}/bin/timeout"
  chmod 755 "${D}/bin/timeout"
  SCRIPT="${D}/opengrep.sh"
  run "$1"
  GOT="$(cut -d ' ' -f 2 "${D}/timeout.argv")"
}
timeout_of 5000
check "more seconds do not raise the limit of 900" test "${GOT}" -eq 900
timeout_of 600
check "fewer seconds lower it, less what the checks before took" test "${GOT}" -le 600 -a "${GOT}" -ge 590
timeout_of 600 slow
check "slow checks before the engine lower it by their time" test "${GOT}" -le 597 -a "${GOT}" -ge 587
check "the limit is 900 seconds" grep -qxF OPENGREP_TIMEOUT_S=900 "${T}/shared"

echo "# Refused: no document"
# refuse <name> <code> [arguments]: the log has only this code.
refuse() {
  local name="$1" code="$2"
  shift 2
  [[ $# -gt 0 ]] || set -- "${D}/src" "${D}/covered.json" "${D}/out.json" 900
  RUNNER_TEMP="${RT}" bash "${script}" "$@" > "${D}/log" 2>&1
  RC=$?
  check "${name}: ${code}, and nothing else in the log" test "${RC}:$(cat "${D}/log")" == "1:::error::verifix: ${code}"
  check "${name}: the engine did not run, and there is no new file" test ! -e "${RT}/verifix-engine/argv" -a ! -f "${D}/out.json" \
    -a "$(ls "${RT}" | paste -sd ' ')" == "verifix-engine verifix-rules"
}
fresh clean
refuse "three arguments" opengrep_usage "${D}/src" "${D}/covered.json" "${D}/out.json"
refuse "five arguments" opengrep_usage "${D}/src" "${D}/covered.json" "${D}/out.json" 9 9
for value in "" -1 01 1.5 x 100000 "1 " $'1\n'; do
  refuse "'${value//$'\n'/\\n}' seconds" opengrep_usage "${D}/src" "${D}/covered.json" "${D}/out.json" "${value}"
done
refuse "no target" opengrep_target_invalid "${D}/none" "${D}/covered.json" "${D}/out.json" 9
refuse "a file as the target" opengrep_target_invalid "${D}/src/a.py" "${D}/covered.json" "${D}/out.json" 9
refuse "RUNNER_TEMP inside the target" opengrep_target_invalid "${D}" "${D}/covered.json" "${D}/out.json" 9
for list in '[]' '{}' '"a.py"' '[1]' '[""]' '["a.py","a.py"]' '["a.py"' '["a.py"]["b.py"]' ''; do
  printf '%s' "${list}" > "${D}/covered.json"
  refuse "covered list '${list}'" opengrep_covered_list_invalid
done
refuse "no covered list" opengrep_covered_list_invalid "${D}/src" "${D}/none" "${D}/out.json" 9
fresh clean
ln -s nowhere "${D}/out.json"
refuse "the output is a dangling link" opengrep_output_exists
fresh clean
ln -s nowhere "${D}/out.json.part"
refuse "the .part file is a dangling link" opengrep_output_exists
fresh clean
refuse "no directory for the output" opengrep_result_failed "${D}/src" "${D}/covered.json" "${D}/none/out.json" 0
fresh clean
echo keep > "${D}/out.json"
run
expect_code "the output exists" opengrep_output_exists "${D}/log" "${RC}"
check "the output exists: it is not changed" test "$(cat "${D}/out.json")" == "keep"
fresh clean
RUNNER_TEMP="${D}/none" bash "${script}" "${D}/src" "${D}/covered.json" "${D}/out.json" 9 > "${D}/log" 2>&1
expect_code "no RUNNER_TEMP directory" opengrep_temp_invalid "${D}/log" $?
fresh clean
RUNNER_TEMP="${RT}" bash "${script}" "${D}/src" "${D}/covered.json" "${D}/out.json" 9 > /dev/full 2> /dev/null
RC=$?
check "a log that is full: fails, and leaves nothing" test "${RC}" -ne 0 -a -z "$(outputs)"
finish
