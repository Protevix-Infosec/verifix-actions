#!/usr/bin/env bash
# Unit tests for the scan.yml step scripts. Runs the exact run: text from
# .github/workflows/scan.yml (see lib.sh). Needs bash, jq, yq v4, GNU tar,
# coreutils and network access to github.com (one test downloads the pinned
# rules asset to prove a wrong pin is refused).
#
# Usage: bash tests/unit.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
wf="${repo}/.github/workflows/scan.yml"
fx="${here}/fixtures"
T="$(mktemp -d)"
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
export SCAN_JOB_ID="11111111-2222-4333-8444-555555555555"
export COMMIT_SHA="0123456789abcdef0123456789abcdef01234567"
export GITHUB_RUN_ATTEMPT=1

extract_step "${wf}" scan platform "${T}/platform.sh" || exit 1
extract_step "${wf}" scan fetch "${T}/fetch.sh" || exit 1
extract_step "${wf}" scan scan "${T}/scan.sh" || exit 1
extract_step "${wf}" report body "${T}/body.sh" || exit 1
split_step "${T}/fetch.sh" "${T}/fetch-lib.sh" "${T}/fetch-main.sh" || exit 1
split_step "${T}/scan.sh" "${T}/scan-lib.sh" "${T}/scan-main.sh" || exit 1

echo "# AC-1: runner platform gate"
check "platform is the first scan step" \
  test "$(yq '.jobs.scan.steps[0].id' "${wf}")" == "platform"
for combo in "Linux:ARM64" "Linux:ARM" "macOS:X64" "macOS:ARM64" "Windows:X64" ":" "linux:x64"; do
  RUNNER_OS="${combo%%:*}" RUNNER_ARCH="${combo##*:}" bash "${T}/platform.sh" > "${T}/log" 2>&1
  expect_code "platform ${combo} refused" unsupported_runner_arch "${T}/log" $?
done
RUNNER_OS=Linux RUNNER_ARCH=X64 bash "${T}/platform.sh" > "${T}/log" 2>&1
check "platform Linux:X64 accepted" test $? -eq 0
fetch_idx="$(yq '.jobs.scan.steps | to_entries | map(select(.value.id == "fetch")) | .[0].key' "${wf}")"
co_idx="$(yq '.jobs.scan.steps | to_entries | map(select(.value.uses // "" | test("^actions/checkout@"))) | .[0].key' "${wf}")"
check "no download step before the platform gate" test "${fetch_idx}" -gt 0
check "checkout comes after the platform gate" test "${co_idx}" -gt 0

echo "# AC-2, AC-3: fetch_verified"
# Runs one fetch_verified call in a fresh RUNNER_TEMP. Prints the log path.
run_fetch() {
  local rt="$1"
  shift
  mkdir -p "${rt}"
  RUNNER_TEMP="${rt}" bash -c 'source "$1"; shift; fetch_verified "$@"' _ "${T}/fetch-lib.sh" "$@" > "${rt}.log" 2>&1
}
rules_url="https://github.com/Protevix-Infosec/verifix-actions/releases/download/rules-2026.12.1/verifix-rules-2026.12.1.tar"
rules_sha="7fca7bad40aa981e4b502f60c0c88a7179cd2b6fb7b990a19afdbb368b5e30a5"
wrong_sha="$(printf '%064d' 0)"
run_fetch "${T}/f1" rules "${rules_url}" "${wrong_sha}" "${T}/f1/out.tar" 2097152
expect_code "wrong rules pin refused" rules_hash_mismatch "${T}/f1.log" $?
check "wrong pin leaves no destination file" test ! -e "${T}/f1/out.tar"
run_fetch "${T}/f2" opengrep "https://example.com/opengrep" "${wrong_sha}" "${T}/f2/bin" 1000
expect_code "non-github URL refused" opengrep_url_invalid "${T}/f2.log" $?
run_fetch "${T}/f3" opengrep "http://github.com/x/y" "${wrong_sha}" "${T}/f3/bin" 1000
expect_code "http URL refused" opengrep_url_invalid "${T}/f3.log" $?
run_fetch "${T}/f4" rules "https://github.com/a/../b" "${wrong_sha}" "${T}/f4/x" 1000
expect_code "dot-dot URL refused" rules_url_invalid "${T}/f4.log" $?
run_fetch "${T}/f5" rules "${rules_url}" "ABC" "${T}/f5/x" 1000
expect_code "malformed pin refused" rules_pin_invalid "${T}/f5.log" $?
run_fetch "${T}/f6" rules "${rules_url}" "${rules_sha}" "${T}/f6/out.tar" 1000
expect_code "over max_bytes refused" rules_download_failed "${T}/f6.log" $?
run_fetch "${T}/f7" rules "${rules_url}" "${rules_sha}" "${T}/f7/out.tar" 2097152
check "right pin accepted" test $? -eq 0 -a -f "${T}/f7/out.tar"
# Order inside the step text: the hash check precedes every chmod and tar.
first_line() { grep -n -m 1 -E "$1" "${T}/fetch.sh" | cut -d : -f 1; }
check "sha256sum precedes chmod in the fetch step" test "$(first_line 'sha256sum')" -lt "$(first_line 'chmod ')"
check "sha256sum precedes tar in the fetch step" test "$(first_line 'sha256sum')" -lt "$(first_line '(^| )tar ')"
check "main: opengrep fetched before install" \
  test "$(grep -n -m1 'fetch_verified opengrep' "${T}/fetch-main.sh" | cut -d: -f1)" -lt "$(grep -n -m1 '^install_opengrep' "${T}/fetch-main.sh" | cut -d: -f1)"
check "main: rules fetched before extraction" \
  test "$(grep -n -m1 'fetch_verified rules' "${T}/fetch-main.sh" | cut -d: -f1)" -lt "$(grep -n -m1 '^extract_rules' "${T}/fetch-main.sh" | cut -d: -f1)"
check "opengrep pin is the engines.json linux-x64 value" \
  grep -q '"46e8133cc490f9f50518061590ce2f6be5a08afaeda034471c0ceda4b3899808"' "${T}/fetch-main.sh"
check "rules pin is the rules-bundle.json value" grep -q "\"${rules_sha}\"" "${T}/fetch-main.sh"

echo "# AC-5: extract_rules refuses unsafe or inconsistent bundles"
base="${T}/base"
mkdir -p "${base}"
tar -xf "${T}/f7/out.tar" -C "${base}"
# run_extract <tar>: prints the log path; the destination is fresh each time.
n_ex=0
run_extract() {
  n_ex=$((n_ex + 1))
  local rt="${T}/x${n_ex}"
  mkdir -p "${rt}"
  RUNNER_TEMP="${rt}" bash -c 'source "$1"; extract_rules "$2" "$3"' _ "${T}/fetch-lib.sh" "$1" "${rt}/rules" > "${rt}.log" 2>&1
  EX_RC=$?
  EX_LOG="${rt}.log"
  EX_DEST="${rt}/rules"
}
# variant <name>: a fresh copy of the published bundle's files.
variant() {
  rm -rf "${T}/v-$1"
  cp -a "${base}" "${T}/v-$1"
  echo "${T}/v-$1"
}

run_extract "${T}/f7/out.tar"
check "published asset is accepted" test "${EX_RC}" -eq 0
check "published asset: rules dir holds YAML" test -f "${EX_DEST}/rules/verifix/python/verifix-python-sql-format.yml"
check "published asset: extracted tree is read-only" test -z "$(find "${EX_DEST}" -perm /222 -print -quit)"
check "published asset: licenses and meta/bundle.json present" test -f "${EX_DEST}/meta/bundle.json" -a -d "${EX_DEST}/licenses"
v="$(variant rebuilt)"; make_bundle "${v}" "${T}/rebuilt.tar"; run_extract "${T}/rebuilt.tar"
check "rebuilt consistent bundle is accepted (control)" test "${EX_RC}" -eq 0

# Absolute name, appended with -P so tar keeps the leading slash.
v="$(variant abs)"; make_bundle "${v}" "${T}/abs.tar"
(cd "${v}" && tar -rPf "${T}/abs.tar" --transform 's,^,/tmp/,' meta/ruleset.json)
run_extract "${T}/abs.tar"; expect_code "absolute path refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
check "absolute path: nothing extracted" test ! -e "${EX_DEST}"
v="$(variant dotdot)"; make_bundle "${v}" "${T}/dotdot.tar"
(cd "${v}" && tar -rPf "${T}/dotdot.tar" --transform 's,^,rules/../../,' meta/ruleset.json)
run_extract "${T}/dotdot.tar"; expect_code "dot-dot path refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
v="$(variant dot)"; make_bundle "${v}" "${T}/dot.tar"
(cd "${v}" && tar -rf "${T}/dot.tar" --transform 's,^,rules/./,' meta/ruleset.json)
run_extract "${T}/dot.tar"; expect_code "dot segment refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
v="$(variant sym)"; ln -s /etc/passwd "${v}/rules/link.yml"; write_manifest "${v}"
(cd "${v}" && tar -cf "${T}/sym.tar" --owner=0 --group=0 MANIFEST.sha256 rules meta fixtures licenses)
run_extract "${T}/sym.tar"; expect_code "symlink refused" rules_archive_entry_type "${EX_LOG}" "${EX_RC}"
v="$(variant hard)"; make_bundle "${v}" "${T}/hard.tar"
ln "${v}/meta/ruleset.json" "${v}/meta/hard.json"
(cd "${v}" && tar -rf "${T}/hard.tar" meta/ruleset.json meta/hard.json)
run_extract "${T}/hard.tar"; expect_code "hardlink refused" rules_archive_entry_type "${EX_LOG}" "${EX_RC}"
v="$(variant fifo)"; make_bundle "${v}" "${T}/fifo.tar"; mkfifo "${v}/rules/pipe.yml"
(cd "${v}" && tar -rf "${T}/fifo.tar" rules/pipe.yml)
run_extract "${T}/fifo.tar"; expect_code "FIFO refused" rules_archive_entry_type "${EX_LOG}" "${EX_RC}"
v="$(variant dir)"; make_bundle "${v}" "${T}/dir.tar"
(cd "${v}" && tar -rf "${T}/dir.tar" --no-recursion rules)
run_extract "${T}/dir.tar"; expect_code "directory entry refused" rules_archive_entry_type "${EX_LOG}" "${EX_RC}"
v="$(variant many)"; mkdir -p "${v}/fixtures/many"
for i in $(seq 1 470); do echo "${i}" > "${v}/fixtures/many/f${i}.txt"; done
make_bundle "${v}" "${T}/many.tar"
run_extract "${T}/many.tar"; expect_code "more than 500 entries refused" rules_archive_too_many_entries "${EX_LOG}" "${EX_RC}"
v="$(variant big)"; head -c 4200000 /dev/zero > "${v}/fixtures/big.bin"; make_bundle "${v}" "${T}/big.tar"
run_extract "${T}/big.tar"; expect_code "more than 4 MiB refused" rules_archive_too_large "${EX_LOG}" "${EX_RC}"
v="$(variant name)"; mkdir -p "${v}/other"; echo x > "${v}/other/x.yml"; make_bundle "${v}" "${T}/name.tar"
run_extract "${T}/name.tar"; expect_code "top-level name outside the pattern refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
v="$(variant space)"; echo x > "${v}/rules/a b.yml"; make_bundle "${v}" "${T}/space.tar"
run_extract "${T}/space.tar"; expect_code "name with a space refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
v="$(variant bslash)"; echo x > "${v}/rules/a\\b.yml"; make_bundle "${v}" "${T}/bslash.tar"
run_extract "${T}/bslash.tar"; expect_code "name with a backslash refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
v="$(variant nl)"; echo x > "${v}/rules/a"$'\n'"b.yml"; make_bundle "${v}" "${T}/nl.tar"
run_extract "${T}/nl.tar"; expect_code "name with a newline refused" rules_archive_name "${EX_LOG}" "${EX_RC}"
v="$(variant dup)"; make_bundle "${v}" "${T}/dup.tar"; (cd "${v}" && tar -rf "${T}/dup.tar" meta/ruleset.json)
run_extract "${T}/dup.tar"; expect_code "duplicate entry refused" rules_archive_duplicate "${EX_LOG}" "${EX_RC}"
v="$(variant tamper)"; write_manifest "${v}"; echo "# tampered" >> "${v}/rules/verifix/python/verifix-python-sql-format.yml"
tar_tree "${v}" "${T}/tamper.tar"
run_extract "${T}/tamper.tar"; expect_code "manifest hash mismatch refused" rules_manifest_mismatch "${EX_LOG}" "${EX_RC}"
v="$(variant extra)"; write_manifest "${v}"; echo "x: 1" > "${v}/rules/extra.yml"; tar_tree "${v}" "${T}/extra.tar"
run_extract "${T}/extra.tar"; expect_code "file not in the manifest refused" rules_manifest_file_set "${EX_LOG}" "${EX_RC}"
v="$(variant missing)"; write_manifest "${v}"; rm "${v}/licenses/gitlab/NOTICE-modifications"; tar_tree "${v}" "${T}/missing.tar"
run_extract "${T}/missing.tar"; expect_code "manifest entry without a file refused" rules_manifest_mismatch "${EX_LOG}" "${EX_RC}"
v="$(variant mtrav)"; write_manifest "${v}"
printf '%s  ../../../etc/passwd\n' "$(sha256sum /etc/passwd | cut -d ' ' -f 1)" >> "${v}/MANIFEST.sha256"; tar_tree "${v}" "${T}/mtrav.tar"
run_extract "${T}/mtrav.tar"; expect_code "manifest path traversal refused before sha256sum" rules_manifest_invalid "${EX_LOG}" "${EX_RC}"
v="$(variant mdup)"; write_manifest "${v}"; head -n 1 "${v}/MANIFEST.sha256" >> "${v}/MANIFEST.sha256"; tar_tree "${v}" "${T}/mdup.tar"
run_extract "${T}/mdup.tar"; expect_code "duplicate manifest line refused" rules_manifest_invalid "${EX_LOG}" "${EX_RC}"
v="$(variant nomf)"; write_manifest "${v}"; rm "${v}/MANIFEST.sha256"; tar_tree "${v}" "${T}/nomf.tar"
run_extract "${T}/nomf.tar"; expect_code "missing manifest refused" rules_manifest_missing "${EX_LOG}" "${EX_RC}"
v="$(variant ver)"; printf '{"verifix":"verifix-rules-2026.12.2","gitlab":"gitlab-sast-rules-83144bd2+verifix.1"}\n' > "${v}/meta/ruleset.json"
make_bundle "${v}" "${T}/ver.tar"
run_extract "${T}/ver.tar"; expect_code "ruleset version mismatch refused" rules_version_mismatch "${EX_LOG}" "${EX_RC}"
v="$(variant verx)"; printf '{"verifix":"verifix-rules-2026.12.1","gitlab":"gitlab-sast-rules-83144bd2+verifix.1","extra":1}\n' > "${v}/meta/ruleset.json"
make_bundle "${v}" "${T}/verx.tar"
run_extract "${T}/verx.tar"; expect_code "ruleset with an extra key refused" rules_version_mismatch "${EX_LOG}" "${EX_RC}"
v="$(variant json)"; echo '{}' > "${v}/rules/verifix/x.json"; make_bundle "${v}" "${T}/json.tar"
run_extract "${T}/json.tar"; expect_code "non-YAML file under rules refused" rules_bundle_layout "${EX_LOG}" "${EX_RC}"
v="$(variant idx)"; echo '{"rules":[{"id":"../x"}]}' > "${v}/meta/rule-index.json"; make_bundle "${v}" "${T}/idx.tar"
run_extract "${T}/idx.tar"; expect_code "malformed rule index refused" rules_index_invalid "${EX_LOG}" "${EX_RC}"
: > "${T}/empty.tar"; run_extract "${T}/empty.tar"
check "empty archive refused" test "${EX_RC}" -ne 0
head -c 4096 /dev/urandom > "${T}/junk.tar"; run_extract "${T}/junk.tar"
check "non-tar archive refused" test "${EX_RC}" -ne 0

echo "# AC-8: engine failures give engine_error with no findings"
# scan_with <stub> [timeout seconds]: runs the whole scan step (functions,
# then main) with the stub as the engine and the published rules bundle.
# Sets SC_RC, SC_LOG, SC_OUT (the results file).
n_sc=0
scan_with() {
  n_sc=$((n_sc + 1))
  local d="${T}/s${n_sc}" to="${2:-900}"
  mkdir -p "${d}/rt/verifix-engine" "${d}/ws/src"
  cp "${fx}/stubs/$1" "${d}/rt/verifix-engine/opengrep"
  chmod 0555 "${d}/rt/verifix-engine/opengrep"
  cp -a "${base}" "${d}/rt/verifix-rules"
  printf 'print("hello")\n' > "${d}/ws/src/app.py"
  : > "${d}/github_output"
  RUNNER_TEMP="${d}/rt" GITHUB_WORKSPACE="${d}/ws" GITHUB_OUTPUT="${d}/github_output" \
    VFX_PROBE_SECRET="probe" GITHUB_TOKEN="probe" \
    bash -c 'source "$1"; OPENGREP_TIMEOUT_S="$3"; source "$2"' _ "${T}/scan-lib.sh" "${T}/scan-main.sh" "${to}" \
    > "${d}.log" 2>&1
  SC_RC=$?
  SC_LOG="${d}.log"
  SC_OUT="${d}/rt/verifix-out/verifix-results-1.json"
  SC_GHO="${d}/github_output"
}
expect_status() {
  local name="$1" engine_status="$2"
  if [[ "${SC_RC}" -eq 0 && -f "${SC_OUT}" ]] && jq -e --arg s "${engine_status}" '
      .scan_status == "engine_error" and .findings == []
      and .engines == [{engine: "opengrep", version: "1.33.1", status: $s}]' "${SC_OUT}" > /dev/null; then
    pass "${name}"
  else
    flunk "${name}"
    sed 's/^/#   /' "${SC_LOG}" | head -n 10
  fi
}
scan_with crash.sh; expect_status "crash (exit 2) is engine_error/error" error
check "crash: engine stderr never reaches the log" bash -c '! grep -q VFXSTDERR_CANARY "$1"' _ "${SC_LOG}"
scan_with exit3.sh; expect_status "exit 3 with valid JSON is engine_error/error" error
scan_with garbage.sh; expect_status "garbage output is engine_error/error" error
check "garbage: engine stdout never reaches the log" bash -c '! grep -q VFXSTDERR_CANARY "$1"' _ "${SC_LOG}"
scan_with empty.sh; expect_status "empty output is engine_error/error" error
scan_with truncated.sh; expect_status "truncated JSON is engine_error/error" error
scan_with not-object.sh; expect_status "non-object JSON is engine_error/error" error
scan_with no-results.sh; expect_status "missing results is engine_error/error" error
scan_with wrong-version.sh; expect_status "other engine version is engine_error/error" error
scan_with fatal-error.sh; expect_status "fatal engine error is engine_error/error" error
scan_with fatal-error-exit0.sh; expect_status "error without level, exit 0, is engine_error/error" error
scan_with warn-error.sh; expect_status "a per-file error is engine_error/incomplete" incomplete
scan_with skipped.sh; expect_status "a skipped file is engine_error/incomplete" incomplete
scan_with unknown-rule.sh; expect_status "unknown rule id is engine_error/error" error
scan_with outside-path.sh; expect_status "path outside the checkout is engine_error/error" error
scan_with dotdot-path.sh; expect_status "path with .. is engine_error/error" error
scan_with control-path.sh; expect_status "path with a bidi control is engine_error/error" error
scan_with bad-lines.sh; expect_status "end line before start line is engine_error/error" error
scan_with too-many.sh; expect_status "over 50,000 results is engine_error/error" error
scan_with hang.sh 2; expect_status "hang past the timeout is engine_error/timeout" timeout
scan_with env-probe.sh; check "engine runs with a clean environment, empty HOME, outside src" \
  jq -e '.scan_status == "ok"' "${SC_OUT}"

echo "# AC-7: the results file has only the ADR-0032 closed fields"
scan_with ok-findings.sh
check "ok-findings: scan_status ok, exit 1 accepted" jq -e '.scan_status == "ok" and .engines[0].status == "ok"' "${SC_OUT}"
check "results top-level keys are exactly the v2 set" jq -e \
  'keys == ["commit_sha", "engines", "findings", "kind", "scan_job_id", "scan_status", "version"] and .version == 2 and .kind == "scan"' "${SC_OUT}"
check "every finding has exactly the six item keys" jq -e \
  'all(.findings[]; keys == ["end_line", "engine", "match_sha256", "path", "rule_id", "start_line"])' "${SC_OUT}"
check "identical items are sent once, in canonical order" jq -e '
  [.findings[] | [.path, .start_line, .rule_id]] == [["app.py", 9, "verifix-python-sql-format"], ["pkg/run.py", 3, "python_exec_rule-subprocess-popen-shell-true"]]' "${SC_OUT}"
check "match_sha256 hashes the collapsed text; no text means null" jq -e --arg h \
  "$(printf '%s' 'cur.execute(q) VFXSNIPPET_CANARY' | sha256sum | cut -d ' ' -f 1)" \
  '.findings[0].match_sha256 == $h and .findings[1].match_sha256 == null' "${SC_OUT}"
check "no snippet, message or stderr text in the results file" \
  bash -c '! grep -qE "VFXSNIPPET_CANARY|VFXMESSAGE_CANARY|VFXSTDERR_CANARY|cur\.execute" "$1"' _ "${SC_OUT}"
check "no snippet, message or stderr text in the log" \
  bash -c '! grep -qE "VFXSNIPPET_CANARY|VFXMESSAGE_CANARY|VFXSTDERR_CANARY" "$1"' _ "${SC_LOG}"
check "artifact_name output is set" grep -qx 'artifact_name=verifix-results-1.json' "${SC_GHO}"

echo "# Parity with Verifix readOpengrepResult (rule_id, path, lines, match_sha256)"
jq '{rules: [.[] | {id: .}]}' "${fx}/parity/rule-ids.json" > "${T}/parity-index.json"
check "parity rule ids equal the published bundle's rule index" \
  test "$(jq -c '[.rules[].id] | sort' "${base}/meta/rule-index.json")" == "$(jq -c 'sort' "${fx}/parity/rule-ids.json")"
n_cases="$(jq '.cases | length' "${fx}/parity/cases.json")"
check "parity: expected.json covers every case" test "$(jq '.cases | length' "${fx}/parity/expected.json")" == "${n_cases}"
root="$(jq -r '.repoRoot' "${fx}/parity/cases.json")"
for i in $(seq 0 $((n_cases - 1))); do
  name="$(jq -r --argjson i "${i}" '.cases[$i].name' "${fx}/parity/cases.json")"
  jq -c --argjson i "${i}" '{version: "1.33.1", errors: [], paths: {scanned: []}, results: [.cases[$i].result]}' \
    "${fx}/parity/cases.json" > "${T}/p-in.json"
  mkdir -p "${T}/prt"
  if RUNNER_TEMP="${T}/prt" bash -c 'source "$1"; project_findings "$2" "$3" "$4" "$5"' _ "${T}/scan-lib.sh" \
      "${T}/p-in.json" "${root}" "${T}/parity-index.json" "${T}/p-out.json" > /dev/null 2>&1; then
    got="$(jq -c '.[0] | {rule_id, path, start_line, end_line, match_sha256}' "${T}/p-out.json")"
  else
    got='{"error":true}'
  fi
  want="$(jq -c --argjson i "${i}" '.cases[$i] | del(.name)' "${fx}/parity/expected.json")"
  if [[ "${got}" == "${want}" ]]; then pass "parity ${name}"; else flunk "parity ${name}: got ${got} want ${want}"; fi
done

echo "# Report job: closed v2 artifact check and the v2 callback body"
nonce="$(printf 'A%.0s' $(seq 1 43))"
mkdir -p "${T}/ev"
jq -n --arg n "${nonce}" --arg s "${SCAN_JOB_ID}" --arg c "${COMMIT_SHA}" \
  '{action: "verifix-scan", client_payload: {nonce: $n, scan_job_id: $s, commit_sha: $c}}' > "${T}/ev/event.json"
n_body=0
# body_with <results file>: runs the report body step on it. Sets BD_RC, BD_LOG, BD_OUT.
body_with() {
  n_body=$((n_body + 1))
  local d="${T}/b${n_body}"
  mkdir -p "${d}/verifix-in"
  cp "$1" "${d}/verifix-in/verifix-results-1.json"
  RUNNER_TEMP="${d}" GITHUB_EVENT_PATH="${T}/ev/event.json" ARTIFACT_NAME="verifix-results-1.json" \
    ARTIFACT_DIGEST="sha256:$(sha256sum "$1" | cut -d ' ' -f 1)" \
    bash "${T}/body.sh" > "${d}.log" 2>&1
  BD_RC=$?
  BD_LOG="${d}.log"
  BD_OUT="${d}/verifix-callback-body.json"
}
good="${SC_OUT}"
body_with "${good}"
check "valid results give a body" test "${BD_RC}" -eq 0 -a -f "${BD_OUT}"
check "body v2 has exactly the ADR-0032 section 1 fields" jq -e '
  keys == ["artifact_digest", "commit_sha", "engines", "findings", "kind", "nonce", "scan_job_id", "scan_status", "version"]
  and .version == 2 and .kind == "scan" and .scan_status == "ok"' "${BD_OUT}"
check "the nonce is printed only in its add-mask command" \
  test "$(grep -F "${nonce}" "${BD_LOG}")" == "::add-mask::${nonce}"
check "body carries the same findings" test "$(jq -c .findings "${BD_OUT}")" == "$(jq -c .findings "${good}")"
scan_with crash.sh; body_with "${SC_OUT}"
check "engine_error results give an engine_error body" jq -e '.scan_status == "engine_error" and .findings == [] and .engines[0].status == "error"' "${BD_OUT}"
bad() {
  local name="$1" prog="$2"
  jq -c "${prog}" "${good}" > "${T}/bad.json"
  body_with "${T}/bad.json"
  expect_code "report refuses ${name}" artifact_schema_invalid "${BD_LOG}" "${BD_RC}"
}
bad "an extra top-level field" '. + {message: "x"}'
bad "body version 1" '.version = 1'
bad "kind verify" '.kind = "verify"'
bad "a snippet field in an item" '.findings[0].snippet = "x"'
bad "a message field in an item" '.findings[0].message = "x"'
bad "a missing item field" '.findings[0] |= del(.match_sha256)'
bad "another engine id" '.findings[0].engine = "bandit"'
bad "a bad rule id" '.findings[0].rule_id = "../x"'
bad "an absolute path" '.findings[0].path = "/etc/passwd"'
bad "a dot-dot path" '.findings[0].path = "a/../b.py"'
bad "a backslash path" '.findings[0].path = "a\\b.py"'
bad "a URI path" '.findings[0].path = "file:x.py"'
bad "a control character in a path" '.findings[0].path = "a\u0007.py"'
bad "line 0" '.findings[0].start_line = 0'
bad "end before start" '.findings[0].end_line = 1 | .findings[0].start_line = 2'
bad "a non-hex match hash" '.findings[0].match_sha256 = "XYZ"'
bad "duplicate items" '.findings += [.findings[0]]'
bad "findings with engine_error" '.scan_status = "engine_error" | .engines[0].status = "error"'
bad "scan_status disagreeing with the engine" '.engines[0].status = "timeout"'
bad "scan_status unsupported" '.scan_status = "unsupported"'
bad "an engine version off the pin" '.engines[0].version = "1.33.2"'
bad "two engine entries" '.engines += [.engines[0]]'
bad "another scan job id" '.scan_job_id = "11111111-2222-4333-8444-000000000000"'
bad "another commit" '.commit_sha = "ffffffffffffffffffffffffffffffffffffffff"'

finish
