#!/usr/bin/env bash
# Tests of verify/body/results.py, which builds the results file of a verify job
# (Verifix ADR-0035 section 4). tests/fixtures/verify/results/ has the exact
# bytes for every state, every Bandit code and every status of the regression run.
# Needs bash, jq, coreutils and /usr/bin/python3; no network. tests/verify-unit.sh
# runs this file.
#
# Usage: bash tests/verify-results.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
golden="${here}/fixtures/verify/results"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT
export LC_ALL=C

job="11111111-2222-4333-8444-555555555555"
commit="0123456789abcdef0123456789abcdef01234567"
printf '{"stand-in":"bundle"}\n' > "${T}/bundle.json"
sha="$(sha256sum < "${T}/bundle.json")"
sha="${sha%% *}"
mkdir "${T}/cwd"

# opengrep_doc <status> <files> and bandit_doc <status> <code> <count> <files>:
# the interim documents, as opengrep.sh and bandit.sh write them.
opengrep_doc() {
  jq -n -c --arg status "$1" --argjson files "$2" \
    '{engine: "opengrep", engine_version: "1.33.1", run_status: $status, files: $files}'
}
bandit_doc() {
  jq -n -c --arg status "$1" --argjson code "$2" --argjson count "$3" --argjson files "$4" \
    '{engine: "bandit", engine_version: "1.9.4", run_status: $status, error_code: $code, files: $files, skipped_count: $count}'
}
# entries <status>: the two covered files with this status and no results.
entries() {
  printf '[{"path":"app/db.py","status":"%s","results":[]},{"path":"app/run.py","status":"%s","results":[]}]' "$1" "$1"
}
opengrep_ok="$(opengrep_doc ok "$(entries scanned)")"
bandit_ok="$(bandit_doc ok null 0 "$(entries scanned)")"

n=0
# state: a new state directory after an applied patch and two clean engine runs.
state() {
  n=$((n + 1))
  D="${T}/$n"
  S="${D}/state"
  SCRIPT="${repo}/verify/body/results.py"
  BUNDLE="${T}/bundle.json"
  mkdir -p "${S}/engines"
  echo '["app/run.py","app/db.py"]' > "${S}/covered.json"
  echo bandit > "${S}/cross_engine"
  echo ok | tee "${S}/checked" > "${S}/applied"
  echo "${opengrep_ok}" > "${S}/engines/opengrep.json"
  echo "${bandit_ok}" > "${S}/engines/bandit.json"
  echo 0 | tee "${S}/engines/opengrep.exit" > "${S}/engines/bandit.exit"
}
# results [arguments]: runs the script as verify.sh does.
results() {
  [[ $# -gt 0 ]] || set -- "${job}" "${commit}" "${sha}" "${S}" "${BUNDLE}" "${D}/out.json"
  (cd "${T}/cwd" && env -i PATH=/usr/bin:/bin LANG=C.UTF-8 timeout 60 /usr/bin/python3 -I -B "${SCRIPT}" "$@") > "${D}/log" 2> "${D}/stderr"
  RC=$?
}
# is <name> <golden file> <log line>: exit 0, exactly these bytes, this line and
# nothing else.
is() {
  if [[ "${RC}" -eq 0 ]] && cmp -s "${golden}/$2.json" "${D}/out.json" && [[ "$(cat "${D}/log")" == "verifix: $3" \
    && ! -s "${D}/stderr" && ! -e "${D}/out.json.part" ]]; then
    pass "$1"
  else
    flunk "$1 (exit ${RC}, wanted $2.json)"
    { cat "${D}/log" "${D}/stderr"; head -c 600 "${D}/out.json"; echo; } 2>&1 | sed 's/^/#   /'
  fi
}
# outputs: the names of the output files that are there.
outputs() { find "${D}" -maxdepth 1 -name 'out*' -printf '%f '; }
# refused <name> <code>: exit 1, only this code in the log, and no file.
refused() {
  check "$1: $2, and no file" test "${RC}:$(cat "${D}/log" "${D}/stderr"):$(outputs)" == "1:::error::verifix: $2:"
}
opengrep_error="verify ok, opengrep error, bandit ok"
no_result="verify ok, opengrep ok, bandit error"

echo "# Every state"
state
rm -r "${S}"
BUNDLE="${D}/none"
results
is "no bundle and no state directory" bundle-fetch-failed "verify failed, bundle_fetch_failed"
state
echo x > "${D}/other.json"
BUNDLE="${D}/other.json"
results
is "another bundle than the dispatched one, whatever the state says" bundle-fetch-failed "verify failed, bundle_fetch_failed"
state
ln -s "${T}/bundle.json" "${D}/link"
BUNDLE="${D}/link"
results
is "a link to the bundle" bundle-fetch-failed "verify failed, bundle_fetch_failed"
state
mkfifo "${D}/fifo"
BUNDLE="${D}/fifo"
results
is "a FIFO as the bundle" bundle-fetch-failed "verify failed, bundle_fetch_failed"
for code in bundle_fetch_failed bundle_rejected apply_failed; do
  state
  echo "${code}" > "${S}/failure"
  results
  is "failure marker ${code}, also when everything else is there" "${code//_/-}" "verify failed, ${code}"
  rm -r "${S}/engines" "${S}/applied" "${S}/covered.json" "${S}/cross_engine" "${D}/out.json"
  results
  is "failure marker ${code}, and nothing else" "${code//_/-}" "verify failed, ${code}"
done
state
results
is "both engines ok, nothing found" ok-clean "verify ok, opengrep ok, bandit ok"
state
opengrep_doc ok '[{"path":"app/db.py","status":"scanned","results":[{"rule_id":"verifix-python-sql-format","start_line":4,"end_line":6},
  {"rule_id":"python_sql_rule-hardcoded-sql-expression","start_line":9,"end_line":9}]},{"path":"app/run.py","status":"not_scanned","results":[]}]' \
  > "${S}/engines/opengrep.json"
bandit_doc ok null 2 '[{"path":"app/db.py","status":"scanned","results":[{"check_id":"B608","cwe":89,"line":4},{"check_id":"B101","cwe":null,"line":7}]},
  {"path":"app/run.py","status":"scanned","results":[]}]' > "${S}/engines/bandit.json"
results
is "both engines ok, with results, a file not scanned and skipped files" ok-results "verify ok, opengrep ok, bandit ok"
state
echo none > "${S}/cross_engine"
results
is "no cross engine: Bandit is not_run, whatever files are there" cross-engine-none "verify ok, opengrep ok, bandit not_run"
for status in error timeout incomplete; do
  state
  opengrep_doc "${status}" "$(entries not_scanned)" > "${S}/engines/opengrep.json"
  results
  is "Opengrep ${status}" "opengrep-${status}" "verify ok, opengrep ${status}, bandit ok"
done
state
rm -r "${S}/engines"
results
is "applied, but no engine has run" engines-missing "verify ok, opengrep error, bandit error"

echo "# Every Bandit code"
bandit_status() {
  case "$1" in
    bandit_timeout) echo timeout ;;
    bandit_file_skipped | bandit_file_not_scanned) echo incomplete ;;
    *) echo error ;;
  esac
}
# The codes are read from the header of bandit.sh, so a new one is noticed here.
run_codes="$(sed -n '/^# Otherwise it is the code in the log, one of:$/,/^#$/p' "${repo}/verify/bandit/bandit.sh" \
  | tail -n +2 | grep -oE 'bandit_[a-z_]+')"
check "bandit.sh lists ten codes for a document" test "$(wc -l <<< "${run_codes}")" -eq 10
install_codes="bandit_temp_invalid bandit_python_version bandit_venv_exists bandit_venv_failed bandit_install_failed bandit_lock_incomplete bandit_version"
check "these are all codes that an install can end with" test \
  "$(sed -n -e '/^check_temp()/,/^}/p' -e '/^check_python()/,/^}/p' -e '/^check_bandit()/,/^}/p' -e '/^install_bandit()/,/^}/p' \
    "${repo}/verify/bandit/bandit.sh" | grep -oE 'fail "bandit_[a-z_]+"' | grep -oE 'bandit_[a-z_]+' | sort -u)" \
  == "$(tr ' ' '\n' <<< "${install_codes}" | sort)"
for code in ${run_codes}; do
  state
  bandit_doc error "\"${code}\"" null "$(entries error)" > "${S}/engines/bandit.json"
  echo 1 > "${S}/engines/bandit.exit"
  results
  is "document with ${code}" "${code//_/-}" "verify ok, opengrep ok, bandit $(bandit_status "${code}")"
done
for code in ${install_codes} bandit_timeout; do
  state
  # The recorded code wins over any document.
  echo "${code}" > "${S}/engines/bandit.code"
  results
  is "no run, ${code}" "${code//_/-}" "verify ok, opengrep ok, bandit $(bandit_status "${code}")"
done
for code in bandit_crashed bandit_no_result bandit_other "" "bandit_timeout VFXCANARY"; do
  state
  echo "${code}" > "${S}/engines/bandit.code"
  results
  is "'${code}' is not a code for no run" bandit-no-result "${no_result}"
done
regression_status="passed failed baseline_failed flaky isolation_failed setup_error timeout output_capped no_tests"
check "there is a file for each state, code and status of the regression run, and no other" test "$(ls "${golden}")" == "$({
  tr ' ' '\n' <<< "${install_codes}"
  printf '%s\n' "${run_codes}" bandit_no_result bundle_fetch_failed bundle_rejected apply_failed \
    ok_clean ok_results cross_engine_none opengrep_error opengrep_timeout opengrep_incomplete engines_missing
  printf 'regression_%s\n' ${regression_status}
} | tr _ - | sort | sed 's/$/.json/')"

echo "# The fixtures follow ADR-0035 section 4"
for file in "${golden}"/*.json; do
  check "${file##*/}: closed fields, and no contradiction" jq -e --arg sha "${sha}" '
    . as $body | .engines[0].status as $o | .engines[1].status as $b
    | keys == ["bundle_sha256", "commit_sha", "cross_engine", "differential", "engines", "failure_code", "kind", "regression",
        "rescan", "scan_job_id", "verify_status", "version"]
    and .version == 2 and .kind == "verify" and .differential == null
    and (.regression == null or (.verify_status == "ok" and (.regression | keys == ["failed", "passed", "skipped", "status"])))
    and .bundle_sha256 == (if .failure_code == "bundle_fetch_failed" then null else $sha end)
    and [.engines[] | [.engine, .version]] == [["opengrep", "1.33.1"], ["bandit", "1.9.4"]]
    and (.verify_status == "failed") == (.failure_code != null)
    and (.verify_status == "ok" or ($o == "not_run" and $b == "not_run"))
    and ($o == "not_run") == (.rescan == null) and ($b == "not_run") == (.cross_engine == null)
    and ($o == "ok" or .rescan == null or all(.rescan.files[]; .status == "not_scanned" and .results == []))
    and (.cross_engine == null or ($b == "ok") == (.cross_engine.error_code == null and .cross_engine.skipped_count != null
          and all(.cross_engine.files[]; .status == "scanned")))
    and all(.rescan, .cross_engine; . == null or [.files[].path] == ["app/db.py", "app/run.py"])
    and ($body | tostring | test("VFXCANARY") | not)' "${file}"
done

echo "# The regression run"
null_counts='"passed":null,"failed":null,"skipped":null'
# regression <document> [exit marker]: a state with this result, and the script with
# its last argument. Without a second value the exit marker is 0.
regression() {
  state
  mkdir "${S}/regression"
  printf '%s\n' "$1" > "${S}/regression/result.json"
  echo "${2-0}" > "${S}/regression/exit"
  with_regression
}
with_regression() { results "${job}" "${commit}" "${sha}" "${S}" "${BUNDLE}" "${D}/out.json" regression; }
# reports <name> <status> <counts>: the clean body with exactly this object.
reports() {
  local want
  want="$(sed "s/\"regression\":null/\"regression\":{\"status\":\"$2\",$3}/" "${golden}/ok-clean.json")"
  check "regression: $1" test "${RC}:$(cat "${D}/out.json"):$(cat "${D}/log" "${D}/stderr")" == \
    "0:${want}:verifix: verify ok, opengrep ok, bandit ok, regression $2"
}
for status in ${regression_status}; do
  case "${status}" in
    passed) counts='"passed":1,"failed":0,"skipped":0' ;;
    failed) counts='"passed":0,"failed":1,"skipped":1000000' ;;
    isolation_failed) counts="${null_counts}" ;;
    *) counts='"passed":3,"failed":null,"skipped":1000000' ;;
  esac
  regression "{\"status\":\"${status}\",${counts}}"
  is "regression: ${status}" "regression-${status//_/-}" "verify ok, opengrep ok, bandit ok, regression ${status}"
  regression "{\"status\":\"${status}\",${counts}}"
  rm "${D}/out.json"
  results
  is "regression ${status}, but not asked for" ok-clean "verify ok, opengrep ok, bandit ok"
done
counts='"passed":null,"failed":2,"skipped":0'
regression "{\"status\":\"failed\",${counts}}"
reports "failed, and passed is null" failed "${counts}"
# What Verifix would refuse, and what is no valid result: never a pass or a failure.
while IFS= read -r document; do
  regression "${document}"
  reports "not used: ${document}" setup_error "${null_counts}"
done << 'DOCUMENTS'
{"status":"passed","passed":0,"failed":0,"skipped":1}
{"status":"passed","passed":null,"failed":0,"skipped":0}
{"status":"passed","passed":1,"failed":null,"skipped":0}
{"status":"passed","passed":1,"failed":1,"skipped":0}
{"status":"failed","passed":1,"failed":0,"skipped":0}
{"status":"failed","passed":1,"failed":null,"skipped":0}
{"status":"isolation_failed","passed":0,"failed":null,"skipped":null}
{"status":"timeout","passed":-1,"failed":null,"skipped":null}
{"status":"timeout","passed":1000001,"failed":null,"skipped":null}
{"status":"timeout","passed":true,"failed":null,"skipped":null}
{"status":"timeout","passed":1.0,"failed":null,"skipped":null}
{"status":"timeout","passed":"1","failed":null,"skipped":null}
{"status":"ok","passed":1,"failed":0,"skipped":0}
{"status":null,"passed":1,"failed":0,"skipped":0}
{"status":["passed"],"passed":1,"failed":0,"skipped":0}
{"status":"passed","passed":1,"failed":0}
{"status":"passed","passed":1,"failed":0,"skipped":0,"more":0}
{"status":"failed","status":"passed","passed":1,"failed":0,"skipped":0}
[]
null

DOCUMENTS
good='{"status":"passed","passed":1,"failed":0,"skipped":0}'
for marker in "" 1 143 "0 " $'0\n0'; do
  regression "${good}" "${marker}"
  reports "exit marker '${marker//$'\n'/\\n}'" setup_error "${null_counts}"
done
for file in exit result.json; do
  regression "${good}"
  rm "${D}/out.json" "${S}/regression/${file}"
  with_regression
  reports "no file ${file}" setup_error "${null_counts}"
  regression "${good}"
  rm "${D}/out.json"
  mv "${S}/regression/${file}" "${D}/moved"
  ln -s "${D}/moved" "${S}/regression/${file}"
  with_regression
  reports "${file} is a link" setup_error "${null_counts}"
done
state
with_regression
reports "the stage never ran" setup_error "${null_counts}"
regression "${good}"
echo apply_failed > "${S}/failure"
rm "${D}/out.json"
with_regression
is "regression: null after a failure" apply-failed "verify failed, apply_failed"

echo "# An Opengrep document that is not exactly right is an error"
# bad_doc <engine> <golden file> <log line>: reads "<name>|<jq program>" lines;
# each program breaks the clean document.
bad_doc() {
  local name program
  while IFS='|' read -r name program; do
    state
    jq -c "${program}" "${S}/engines/$1.json" > "${D}/doc" || { flunk "$1: ${name}: the change failed"; continue; }
    if cmp -s "${D}/doc" "${S}/engines/$1.json"; then flunk "$1: ${name}: nothing changed"; continue; fi
    mv "${D}/doc" "${S}/engines/$1.json"
    results
    is "$1: ${name}" "$2" "$3"
  done
}
result='{rule_id: "a", start_line: 1, end_line: 1}'
bad_doc opengrep opengrep-error "${opengrep_error}" << CASES
an extra field|.x = 1
a missing field|del(.engine)
another engine|.engine = "bandit"
another version|.engine_version = "1.33.2"
an unknown status|.run_status = "clean"
a status that is not text|.run_status = ["ok"]
status not_run|.run_status = "not_run"
an array|[.]
null|null
files null|.files = null
no files|.files = []
a covered file missing|.files |= .[:1]
another file|.files[1].path = "app/VFXCANARY.py"
a file more|.files += [.files[0] + {path: "z.py"}]
a file twice|.files[1] = .files[0]
files in another order|.files |= reverse
a file with an extra field|.files[0].x = 1
a file without results|.files[0] |= del(.results)
results null|.files[0].results = null
results an object|.files[0].results = {}
file status error|.files[0].status = "error"
file status null|.files[0].status = null
a result in a file that was not scanned|.files[0] |= (.status = "not_scanned" | .results = [${result}])
an error that has a scanned file|.run_status = "error"
a timeout with results|.run_status = "timeout" | .files[0].results = [${result}]
a result that is text|.files[0].results = ["x"]
a result with an extra field|.files[0].results = [${result} + {match: "VFXCANARY"}]
a result without a line|.files[0].results = [${result} | del(.end_line)]
a rule id with a space|.files[0].results = [${result} | .rule_id = "a b"]
a rule id with a line feed at its end|.files[0].results = [${result} | .rule_id = "a\n"]
an empty rule id|.files[0].results = [${result} | .rule_id = ""]
a rule id of 257 characters|.files[0].results = [${result} | .rule_id = "a" * 257]
line 0|.files[0].results = [${result} | .start_line = 0]
a line that is text|.files[0].results = [${result} | .start_line = "1"]
a line that is true|.files[0].results = [${result} | .start_line = true]
a fraction|.files[0].results = [${result} | .end_line = 1.5]
a line above 2147483647|.files[0].results = [${result} | .end_line = 2147483648]
the end before the start|.files[0].results = [${result} | .start_line = 2]
2,001 results|.files[0].results = [range(1; 1001) as \$i | ${result} | .end_line = \$i] | .files[1].results = [range(1; 1002) as \$i | ${result} | .end_line = \$i]
CASES
echo "# A Bandit document that is not exactly right has no result"
result='{check_id: "B608", cwe: 89, line: 1}'
bad_doc bandit bandit-no-result "${no_result}" << CASES
an extra field|.x = 1
a missing field|del(.error_code)
another engine|.engine = "opengrep"
another version|.engine_version = "1.9.3"
an unknown status|.run_status = "timeout"
null|null
ok with a code|.error_code = "bandit_timeout"
ok without a count|.skipped_count = null
a negative count|.skipped_count = -1
a count that is true|.skipped_count = true
a count above the limit|.skipped_count = 1001
files null|.files = null
a covered file missing|.files |= .[1:]
another file|.files[1].path = "app/VFXCANARY.py"
a file more|.files += [.files[0] + {path: "z.py"}]
files in another order|.files |= reverse
ok with a file in error|.files[0].status = "error"
file status not_scanned|.files[0].status = "not_scanned"
a check id in lower case|.files[0].results = [${result} | .check_id = "b608"]
a check id with four digits|.files[0].results = [${result} | .check_id = "B6080"]
a check id with a line feed at its end|.files[0].results = [${result} | .check_id = "B608\n"]
cwe 0|.files[0].results = [${result} | .cwe = 0]
cwe 100000|.files[0].results = [${result} | .cwe = 100000]
cwe as text|.files[0].results = [${result} | .cwe = "89"]
no cwe|.files[0].results = [${result} | del(.cwe)]
line 0|.files[0].results = [${result} | .line = 0]
a line above 2147483647|.files[0].results = [${result} | .line = 2147483648]
a fraction|.files[0].results = [${result} | .line = 1.5]
a result with source text|.files[0].results = [${result} + {code: "VFXCANARY"}]
2,001 results|.files[0].results = [range(1; 1001) as \$i | ${result} | .line = \$i] | .files[1].results = [range(1; 1002) as \$i | ${result} | .line = \$i]
CASES
# error_doc <jq program>: a document of a failed run, changed, with exit code 1.
error_doc() {
  state
  bandit_doc error '"bandit_crashed"' null "$(entries error)" | jq -c "$1" > "${S}/engines/bandit.json"
  echo 1 > "${S}/engines/bandit.exit"
  results
}
error_doc '.'
is "bandit: a document of a failed run (control)" bandit-crashed "${no_result}"
while IFS='|' read -r name program; do
  error_doc "${program}"
  is "bandit: a failed run, ${name}" bandit-no-result "${no_result}"
done << 'CASES'
with an unknown code|.error_code = "bandit_other"
with an install code|.error_code = "bandit_install_failed"
with the code bandit_no_result|.error_code = "bandit_no_result"
without a code|.error_code = null
with a code that is an array|.error_code = ["bandit_crashed"]
with a count|.skipped_count = 0
with a scanned file|.files[0].status = "scanned"
with a result|.files[0].results = [{check_id: "B608", cwe: 89, line: 1}]
CASES

echo "# The exit code of an engine script must agree with its document"
for value in 1 2 137 "" "0 " none; do
  state
  if [[ "${value}" == "none" ]]; then rm "${S}/engines/bandit.exit"; else echo "${value}" > "${S}/engines/bandit.exit"; fi
  results
  is "bandit: an ok document and exit code '${value}'" bandit-no-result "${no_result}"
  state
  if [[ "${value}" == "none" ]]; then rm "${S}/engines/opengrep.exit"; else echo "${value}" > "${S}/engines/opengrep.exit"; fi
  results
  is "opengrep: an ok document and exit code '${value}'" opengrep-error "${opengrep_error}"
done
for value in 0 2 137 none; do
  state
  bandit_doc error '"bandit_timeout"' null "$(entries error)" > "${S}/engines/bandit.json"
  if [[ "${value}" == "none" ]]; then rm "${S}/engines/bandit.exit"; else echo "${value}" > "${S}/engines/bandit.exit"; fi
  results
  is "bandit: an error document and exit code '${value}'" bandit-no-result "${no_result}"
done

echo "# Files that are missing, partial or not plain JSON"
for engine in opengrep bandit; do
  file=bandit-no-result line="${no_result}"
  if [[ "${engine}" == "opengrep" ]]; then file=opengrep-error line="${opengrep_error}"; fi
  # broken <name> <bash program>: runs it in engines/, with F the document.
  broken() {
    state
    (cd "${S}/engines" && F="${engine}.json" bash -c "$2") || flunk "${engine}: $1: the change failed"
    results
    is "${engine}: $1" "${file}" "${line}"
  }
  broken "no document" 'rm "$F"'
  broken "only a .part file" 'mv "$F" "$F.part"'
  broken "an empty document" ': > "$F"'
  broken "a document that is cut off" 'head -c 60 "$F" > x; mv x "$F"'
  broken "two documents" 'cat "$F" "$F" > x; mv x "$F"'
  broken "a field twice" 'sed "s/{/{\"files\":[],/" "$F" > x; mv x "$F"'
  broken "not UTF-8" 'printf "\xff" >> "$F"'
  broken "a byte order mark" '{ printf "\xef\xbb\xbf"; cat "$F"; } > x; mv x "$F"'
  broken "NaN" 'sed "s/\[\]/NaN/" "$F" > x; mv x "$F"'
  broken "deep nesting" '/usr/bin/python3 -c "print(\"[\" * 200000)" > "$F"'
  broken "over 16 MiB" 'head -c 16777217 /dev/zero | tr "\0" " " >> "$F"'
  broken "a link to the document" 'mv "$F" x; ln -s x "$F"'
  broken "a directory" 'rm "$F"; mkdir "$F"'
  broken "a FIFO" 'rm "$F"; mkfifo "$F"'
done

echo "# Values at their limits are kept"
state
long="$(printf 'd%.0s' $(seq 1 1021)).py"
jq -c -n --arg path "${long}" '[$path]' > "${S}/covered.json"
opengrep_doc ok '[]' | jq -c --arg path "${long}" '.files = [{path: $path, status: "scanned", results: [range(1; 2001) as $i
  | {rule_id: ("a" * 256), start_line: $i, end_line: 2147483647}]}]' > "${S}/engines/opengrep.json"
bandit_doc ok null 1000 '[]' | jq -c --arg path "${long}" '.files = [{path: $path, status: "scanned", results: [range(2147481648; 2147483648) as $i
  | {check_id: "B608", cwe: 99999, line: $i}]}]' > "${S}/engines/bandit.json"
results
check "2,000 results for each engine, a path of 1,024 bytes, rule ids of 256 characters, 1,000 skipped files" jq -e --arg path "${long}" '
  [.engines[].status] == ["ok", "ok"] and [.rescan.files[0].path, .cross_engine.files[0].path] == [$path, $path]
  and (.rescan.files[0].results | length) == 2000 and (.cross_engine.files[0].results | length) == 2000
  and .cross_engine.skipped_count == 1000 and .rescan.files[0].results[0].end_line == 2147483647' "${D}/out.json"
check "the largest results file is far below 2 MiB" test "$(stat -c %s "${D}/out.json")" -lt 1048576
state
paths='["Ünï/ø ☃.py","a b.py","z/é.py","日本/x.pyi"]'
echo "${paths}" > "${S}/covered.json"
opengrep_doc ok "$(jq -c 'sort | map({path: ., status: "scanned", results: []})' <<< "${paths}")" > "${S}/engines/opengrep.json"
echo none > "${S}/cross_engine"
results
check "four covered files, with other characters and in byte order" jq -e --argjson paths "${paths}" \
  '.engines[0].status == "ok" and [.rescan.files[].path] == ($paths | sort)' "${D}/out.json"
# The limit on skipped files is the one that bandit.sh had.
state
mkdir -p "${D}/verify/body"
cp "${SCRIPT}" "${D}/verify/body/"
SCRIPT="${D}/verify/body/results.py"
jq '.skipped_files = 5' "${repo}/verify/limits.json" > "${D}/verify/limits.json"
bandit_doc ok null 6 "$(entries scanned)" > "${S}/engines/bandit.json"
results
is "a count above the limit in limits.json" bandit-no-result "${no_result}"
rm "${D}/out.json"
bandit_doc ok null 5 "$(entries scanned)" > "${S}/engines/bandit.json"
results
check "a count at the limit in limits.json" jq -e '.cross_engine.skipped_count == 5' "${D}/out.json"
rm "${D}/out.json" "${D}/verify/limits.json"
results
is "no limits.json" bandit-no-result "${no_result}"

echo "# A state that contradicts itself gives no file"
# broken_state <name> <bash program>: runs it in the state directory.
broken_state() {
  state
  (cd "${S}" && bash -c "$2") || flunk "$1: the change failed"
  results
  refused "$1" verify_state_invalid
}
broken_state "no applied marker and no failure" 'rm applied'
broken_state "an empty applied marker" ': > applied'
broken_state "another applied marker" 'echo yes > applied'
broken_state "no state directory, with the right bundle" 'rm -r ../state'
broken_state "an unknown failure code" 'echo VFXCANARY > failure'
broken_state "an empty failure marker" ': > failure'
broken_state "a failure marker of two lines" 'printf "apply_failed\nx\n" > failure'
broken_state "a failure marker that is a link" 'echo apply_failed > x; ln -s x failure'
broken_state "no cross_engine" 'rm cross_engine'
broken_state "an unknown cross_engine" 'echo semgrep > cross_engine'
# not_covered <name>: "covered", which verify.sh asks before it accepts a bundle,
# refuses the same list, and writes nothing.
not_covered() {
  results covered "${S}"
  refused "$1: also with covered" verify_state_invalid
}
state
results covered "${S}"
check "covered: a good list gives exit 0, no output and no file" test "${RC}:$(cat "${D}/log" "${D}/stderr"):$(outputs)" == "0::"
broken_state "no covered list" 'rm covered.json'
not_covered "no covered list"
broken_state "an empty covered list" 'echo "[]" > covered.json'
not_covered "an empty covered list"
broken_state "five covered files" 'echo "[\"a\",\"b\",\"c\",\"d\",\"e\"]" > covered.json'
not_covered "five covered files"
broken_state "a covered file twice" 'echo "[\"a\",\"a\"]" > covered.json'
not_covered "a covered file twice"
broken_state "a covered list that is an object" 'echo "{\"a\":1}" > covered.json'
not_covered "a covered list that is an object"
for path in '""' '"/a.py"' '"a//b.py"' '"a/"' '"./a.py"' '"a/../b.py"' '".."' '"C:a.py"' '"http://x"' '"a\\b.py"' '"a\nb.py"' '"a\u0000.py"' \
  '"a\u007f.py"' '"a\u202e.py"' '"a\u200b.py"' '"a\u2028.py"' '"a\ufffd.py"' '"a\ufffe.py"' '"a\ud800.py"' 1 null '["a"]' \
  "\"$(printf 'd%.0s' $(seq 1 1025))\"" "\"$(printf 'é%.0s' $(seq 1 513))\""; do
  state
  echo "[${path}]" > "${S}/covered.json"
  results
  refused "covered path ${path:0:30}" verify_state_invalid
  not_covered "covered path ${path:0:30}"
done
# The same characters as in the rule of scan.yml, for every code point.
/usr/bin/python3 -I - "${repo}/verify/body/results.py" > "${T}/python.points" << 'PY'
import sys
source = open(sys.argv[1], encoding="utf-8").read().split("\ntry:\n    main(")[0]
names = {"__file__": sys.argv[1]}
exec(source, names)
for code in range(1, 0x110000):
    if not 0xD800 <= code <= 0xDFFF and chr(code) not in "/\\" and not names["good_path"]("_" + chr(code)):
        print(code)
PY
rule="$(sed -n '/def bad_char:/,/def wire_path:/p' "${repo}/verify/opengrep/opengrep.sh" | sed '$d')"
jq -n "${rule}"' range(1; 1114112) | select(. < 55296 or . > 57343) | select([.] | implode | bad_char)' > "${T}/jq.points"
check "good_path refuses the same code points as the rule of scan.yml" cmp "${T}/python.points" "${T}/jq.points"
check "and that is more than 200 of them" test "$(wc -l < "${T}/jq.points")" -gt 200

echo "# Arguments and output"
usage() {
  local name="$1"
  shift
  state
  results "$@"
  refused "${name}" verify_usage
}
usage "one argument" x
usage "a job id in upper case" "A${job:1}" "${commit}" "${sha}" "${T}/1/state" "${T}/bundle.json" "${T}/new.json"
usage "a job id with a line feed" "${job}"$'\n' "${commit}" "${sha}" "${T}/1/state" "${T}/bundle.json" "${T}/new.json"
usage "a short commit" "${job}" "${commit:1}" "${sha}" "${T}/1/state" "${T}/bundle.json" "${T}/new.json"
usage "a short hash" "${job}" "${commit}" "${sha:1}" "${T}/1/state" "${T}/bundle.json" "${T}/new.json"
usage "an empty hash" "${job}" "${commit}" "" "${T}/1/state" "${T}/bundle.json" "${T}/new.json"
usage "seven arguments" "${job}" "${commit}" "${sha}" "${T}/1/state" "${T}/bundle.json" "${T}/new.json" x
check "no output of a usage error" test ! -e "${T}/new.json"
for name in out.json out.json.part; do
  state
  echo keep > "${D}/${name}"
  results
  expect_code "${name} exists" verify_results_failed "${D}/log" "${RC}"
  check "${name} exists: it is not changed, and there is no other file" test "$(cat "${D}"/out*)" == "keep"
  state
  ln -s nowhere "${D}/${name}"
  results
  expect_code "${name} is a dangling link" verify_results_failed "${D}/log" "${RC}"
  check "${name} is a dangling link: nothing is written through it" test ! -e "${D}/nowhere"
done
state
results "${job}" "${commit}" "${sha}" "${S}" "${BUNDLE}" "${D}/none/out.json"
refused "no directory for the output" verify_results_failed
state
# The log cannot be written here either, so there is no code to look for.
(ulimit -f 0; results; exit "${RC}")
RC=$?
check "a file that cannot be written: fails, and leaves nothing" test "${RC}" -ne 0 -a -z "$(outputs)"
state
(cd "${T}/cwd" && env -i /usr/bin/python3 -I -B "${SCRIPT}" "${job}" "${commit}" "${sha}" "${S}" "${BUNDLE}" \
  "${D}/out.json") > /dev/full 2> /dev/null
RC=$?
check "a log that is full: fails, and leaves nothing" test "${RC}" -ne 0 -a -z "$(outputs)"
# The size limit, at and one byte over, with a lower value in a copy.
size="$(stat -c %s "${golden}/ok-clean.json")"
check "the limit leaves 256 bytes of 2 MiB for the report job" grep -qxF 'MAX_OUTPUT_BYTES = 2097152 - 256' "${repo}/verify/body/results.py"
for case in "0 0" "1 1"; do
  state
  mkdir -p "${D}/verify/body"
  sed "s/^MAX_OUTPUT_BYTES = .*/MAX_OUTPUT_BYTES = $((size - ${case% *}))/" "${SCRIPT}" > "${D}/verify/body/results.py"
  cp "${repo}/verify/limits.json" "${D}/verify/"
  SCRIPT="${D}/verify/body/results.py"
  results
  if [[ "${case}" == "0 0" ]]; then
    is "a file of exactly the size limit" ok-clean "verify ok, opengrep ok, bandit ok"
  else
    refused "a file one byte over the size limit" verify_results_failed
  fi
done
finish
