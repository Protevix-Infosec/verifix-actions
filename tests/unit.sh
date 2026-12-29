#!/usr/bin/env bash
# Unit tests for the scan.yml step scripts. Runs the exact run: text from
# .github/workflows/scan.yml (see lib.sh). Needs bash, jq, perl, yq v4, GNU tar,
# coreutils, /usr/bin/python3 and network access to github.com (one test
# downloads the pinned rules asset to prove a wrong pin is refused).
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
extract_step "${wf}" scan validate "${T}/validate-scan.sh" || exit 1
extract_step "${wf}" report validate "${T}/validate-report.sh" || exit 1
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

echo "# Validate: payload v2 of a scan, in the scan job and in the report job"
# Random-looking values, so that a printed one is found. The nonce is only a
# field that must be there: the report job's body step checks its form.
v_nonce="Nq3-xV_9kLm2PzR7sTuWyB4cDeFgHiJ5aKbMnOpQrSA"
n_val=0
# validate_event <job> [NAME=value...]: runs that job's Validate script on the
# event file VD/event.json. Sets VD_RC. The log is VD/log.
new_event() { n_val=$((n_val + 1)); VD="${T}/val${n_val}"; mkdir -p "${VD}/rt"; : > "${VD}/output"; : > "${VD}/env"; }
event_json() {
  jq -n --arg n "${v_nonce}" --arg j "${SCAN_JOB_ID}" --arg c "${COMMIT_SHA}" '
    {action: "verifix-scan", branch: "main", client_payload: {schema_version: 2, kind: "scan", scan_job_id: $j,
     commit_sha: $c, language_profile: "python-3.12", nonce: $n}} | '"$1"
}
validate_event() {
  local job="$1"
  shift
  env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
    GITHUB_EVENT_PATH="${VD}/event.json" GITHUB_EVENT_NAME=repository_dispatch EVENT_ACTION=verifix-scan \
    RUNNER_ENV=github-hosted RUNNER_TEMP="${VD}/rt" GITHUB_OUTPUT="${VD}/output" GITHUB_ENV="${VD}/env" SCHEMA_VERSION=2 \
    LANGUAGE_PROFILE=python-3.12 ARTIFACT_NAME=verifix-results-1.json ARTIFACT_ID=123 \
    ARTIFACT_DIGEST="sha256:$(printf 'a%.0s' {1..64})" "$@" bash "${T}/validate-${job}.sh" > "${VD}/log" 2>&1
  VD_RC=$?
}
# log_is <line>: the whole log is that one fixed line, so no payload value is
# printed, and nothing is written.
log_is() {
  [[ "$(cat "${VD}/log"; echo .)" == "$1"$'\n.' && ! -s "${VD}/output" && ! -s "${VD}/env" && -z "$(ls -A "${VD}/rt")" ]]
}
# accepts_event, refuses_event <name> <code>: both jobs, for an event file that
# is already there, or missing.
accepts_event() {
  local name="$1" job
  shift
  for job in scan report; do
    validate_event "${job}" "$@"
    if [[ "${VD_RC}" -eq 0 ]] && log_is "verifix: inputs valid"; then pass "${job}: ${name}"
    else flunk "${job}: ${name} (exit ${VD_RC})"; sed 's/^/#   /' "${VD}/log" | head -n 5; fi
  done
}
refuses_event() {
  local name="$1" code="$2" job
  shift 2
  for job in ${only_job:-scan report}; do
    validate_event "${job}" "$@"
    if [[ "${VD_RC}" -ne 0 ]] && log_is "::error::verifix: ${code}"; then pass "${job}: ${name}"
    else flunk "${job}: ${name} (exit ${VD_RC}, wanted ${code})"; sed 's/^/#   /' "${VD}/log" | head -n 5; fi
  done
}
# accepts <name> <jq change> [NAME=value...], refuses <name> <code> <jq change> ...
accepts() {
  local name="$1" prog="$2"
  shift 2
  new_event
  event_json "${prog}" > "${VD}/event.json" || { flunk "${name}: no event"; return; }
  accepts_event "accepted: ${name}" "$@"
}
refuses() {
  local name="$1" code="$2" prog="$3"
  shift 3
  new_event
  event_json "${prog}" > "${VD}/event.json" || { flunk "${name}: no event"; return; }
  refuses_event "refused: ${name}" "${code}" "$@"
}
accepts "the payload Verifix sends" .
accepts "schema_version as text" '.client_payload.schema_version = "2"'
accepts "other event fields do not matter" '.sender = {login: "x"} | .kind = "verify"'
for profile in python-3.11 python-3.12 javascript-20 javascript-22 java-17 java-21; do
  accepts "${profile}" ".client_payload.language_profile = \"${profile}\"" "LANGUAGE_PROFILE=${profile}"
done
# The event and the runner.
refuses "another event" event_not_repository_dispatch . GITHUB_EVENT_NAME=push
refuses "another event type" event_type_invalid . EVENT_ACTION=verifix-other
refuses "a self-hosted runner" runner_not_github_hosted . RUNNER_ENV=self-hosted
only_job=scan
refuses "a scan job that can ask for a token" scan_job_has_id_token_access . ACTIONS_ID_TOKEN_REQUEST_URL=x
refuses "a scan job with a request token" scan_job_has_id_token_access . ACTIONS_ID_TOKEN_REQUEST_TOKEN=x
only_job=""
# A bad event file, and a payload that is not an object.
new_event; refuses_event "no event file" event_payload_invalid
new_event; refuses_event "no event path" event_payload_invalid GITHUB_EVENT_PATH=
new_event; mkdir "${VD}/event.json"; refuses_event "an event path that is a directory" event_payload_invalid
new_event; : > "${VD}/event.json"; refuses_event "an empty event file" event_payload_invalid
new_event; echo '{"client_payload": VFXCANARY' > "${VD}/event.json"; refuses_event "an event that is not JSON" event_payload_invalid
new_event; { event_json .; event_json .; } > "${VD}/event.json"; refuses_event "two JSON documents" event_payload_invalid
refuses "the event is an array" event_payload_invalid '[.]'
refuses "no client_payload" event_payload_invalid 'del(.client_payload)'
for value in null '"VFXCANARY"' 7 '[.client_payload]' '(.client_payload | tojson)'; do
  refuses "client_payload is ${value}" event_payload_invalid ".client_payload = ${value}"
done
# The fields: exactly six.
for field in schema_version kind scan_job_id commit_sha language_profile nonce; do
  refuses "${field} missing" payload_fields_invalid "del(.client_payload.${field})"
  refuses "${field} in capitals as a key" payload_fields_invalid \
    ".client_payload |= with_entries(if .key == \"${field}\" then .key |= ascii_upcase else . end)"
done
refuses "an extra field" payload_fields_invalid '.client_payload.extra = "VFXCANARY"'
refuses "an extra null field" payload_fields_invalid '.client_payload.extra = null'
refuses "the two extra fields of a verify payload" payload_fields_invalid \
  '.client_payload |= (.bundle_sha256 = "a" * 64 | .bundle_capability = .nonce)'
refuses "a v1 payload" payload_fields_invalid '.client_payload |= (.schema_version = "1" | del(.kind))' SCHEMA_VERSION=1
refuses "schema version 1 with a kind" schema_version_invalid '.client_payload.schema_version = "1"' SCHEMA_VERSION=1
for value in 1 3 0 2.5 20 true null '"02"' '"2.0"' '" 2"' '"2 "' '"2\n"' '[2]' '"VFXCANARY"'; do
  refuses "schema_version ${value}" schema_version_invalid ".client_payload.schema_version = ${value}"
done
for value in verify VERIFY Verify SCAN Scan scan2 other ''; do
  refuses "kind ${value:-empty}" kind_invalid ".client_payload.kind = \"${value}\""
done
# Each value: wrong type, and text around the right value. A canary is never
# printed, not even as the start of a line.
for field in kind scan_job_id commit_sha language_profile; do
  for change in null 7 '[.]' '{a: .}' '""' '. + "\n"' '"\n" + .' '. + "\r"' '. + " "' '. + "\u0000"' '. + .' ascii_upcase '.[1:]' \
    '. + "\n::notice::VFXCANARY"' '"::notice::VFXCANARY\n" + .' '"VFXCANARY"'; do
    # The test commit and job id: upper case changes the commit only.
    if [[ "${field} ${change}" == "scan_job_id ascii_upcase" ]]; then change='.[:35] + "A"'; fi
    refuses "${field} is ${change}" "${field}_invalid" ".client_payload.${field} |= (${change})"
  done
done
refuses "a job id with a capital in its first group" scan_job_id_invalid '.client_payload.scan_job_id |= "A" + .[1:]' \
  "SCAN_JOB_ID=A${SCAN_JOB_ID:1}"
refuses "a job id with one digit more" scan_job_id_invalid '.client_payload.scan_job_id += "0"' "SCAN_JOB_ID=${SCAN_JOB_ID}0"
refuses "a job id without its first dash" scan_job_id_invalid '.client_payload.scan_job_id |= sub("-"; "")' \
  "SCAN_JOB_ID=${SCAN_JOB_ID/-/}"
refuses "a job id with a letter after f" scan_job_id_invalid '.client_payload.scan_job_id |= .[:35] + "g"'
for profile in python-3.10 python-3x11 javascript-18 java-8 go-1.22 Python-3.12 xpython-3.12 python-3.12x; do
  refuses "language_profile ${profile}" language_profile_invalid ".client_payload.language_profile = \"${profile}\"" \
    "LANGUAGE_PROFILE=${profile}"
done
# The inputs are the dispatched values, compared as text.
for value in 1 02 2.0 '' ' 2' $'2\n' VFXCANARY; do
  refuses "input SCHEMA_VERSION $(printf '%q' "${value}")" schema_version_not_dispatched . "SCHEMA_VERSION=${value}"
done
for value in 11111111-2222-4333-8444-555555555556 '' "${SCAN_JOB_ID}"$'\n' '*' VFXCANARY; do
  refuses "input SCAN_JOB_ID $(printf '%q' "${value}")" scan_job_id_not_dispatched . "SCAN_JOB_ID=${value}"
done
for value in "${COMMIT_SHA^^}" "${COMMIT_SHA:0:39}0" '' "${COMMIT_SHA}"$'\n' '*' VFXCANARY; do
  refuses "input COMMIT_SHA $(printf '%q' "${value}")" commit_sha_not_dispatched . "COMMIT_SHA=${value}"
done
for value in python-3.11 java-17 '' $'python-3.12\n' '*' VFXCANARY; do
  refuses "input LANGUAGE_PROFILE $(printf '%q' "${value}")" language_profile_not_dispatched . "LANGUAGE_PROFILE=${value}"
done
# The outputs of the scan job, which only the report job gets.
only_job=report
for value in '' 0 01 12x $'1\n' VFXCANARY; do
  refuses "artifact id $(printf '%q' "${value}")" artifact_id_invalid . "ARTIFACT_ID=${value}"
done
for value in '' sha256: "$(printf 'A%.0s' {1..64})" VFXCANARY; do
  refuses "artifact digest $(printf '%q' "${value}")" artifact_digest_invalid . "ARTIFACT_DIGEST=${value}"
done
for value in '' verifix-results-2.json ../verifix-results-1.json VFXCANARY; do
  refuses "artifact name $(printf '%q' "${value}")" artifact_name_invalid . "ARTIFACT_NAME=${value}"
done
only_job=""
check "no Validate log holds a canary, the nonce or a job id" \
  bash -c '! grep -rqF --include=log -e VFXCANARY -e "$2" -e "$3" "$1"' _ "${T}" "${v_nonce}" "${SCAN_JOB_ID}"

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
# scan_with <stub> [timeout seconds] [setup function] [dir put first on PATH]:
# runs the whole scan step (functions, then main) with the stub as the engine
# and the published rules bundle. The setup function gets the checkout dir.
# Sets SC_RC, SC_LOG, SC_OUT (the results file).
n_sc=0
scan_with() {
  n_sc=$((n_sc + 1))
  local d="${T}/s${n_sc}" to="${2:-900}" setup="${3:-:}" shim="${4:-}"
  mkdir -p "${d}/rt/verifix-engine" "${d}/ws/src"
  cp "${fx}/stubs/$1" "${d}/rt/verifix-engine/opengrep"
  chmod 0555 "${d}/rt/verifix-engine/opengrep"
  cp -a "${base}" "${d}/rt/verifix-rules"
  printf 'print("hello")\n' > "${d}/ws/src/app.py"
  "${setup}" "${d}/ws/src"
  : > "${d}/github_output"
  PATH="${shim:+${shim}:}${PATH}" RUNNER_TEMP="${d}/rt" GITHUB_WORKSPACE="${d}/ws" GITHUB_OUTPUT="${d}/github_output" \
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

echo "# Target files over Opengrep's size limit fail closed (owner decision 1)"
limit=1000000
over=$((limit + 1))
# tree_case <check function> <name> <wanted output> <setup function>: runs the
# check on a fresh tree. Wanted "fail" means a non-zero exit, nothing printed.
n_sz=0
tree_case() {
  n_sz=$((n_sz + 1))
  local d="${T}/z${n_sz}" got
  mkdir -p "${d}/rt" "${d}/src"
  "$4" "${d}/src"
  got="$(RUNNER_TEMP="${d}/rt" bash -c 'source "$1"; "$3" "$2"' _ "${T}/scan-lib.sh" "${d}/src" "$1" 2> /dev/null)" \
    || got="fail${got}"
  if [[ "${got}" == "$3" ]]; then pass "$2"; else flunk "$2: got ${got}, want $3"; fi
}
size_case() { tree_case check_target_sizes "$@"; }
content_case() { tree_case check_target_contents "$@"; }
# script_file <file> <first line> [mode]: an oversized file with that first line.
script_file() {
  printf '%b\n' "$2" > "$1"
  truncate -s "${over}" "$1"
  chmod "${3:-755}" "$1"
}
z_at_limit() { head -c "${limit}" /dev/zero | tr '\0' '#' > "$1/app.py"; }
z_over() { truncate -s "${over}" "$1/VFXPATH_CANARY.py"; }
z_non_target() {
  local n
  for n in package-lock.json logo.png dist.js.map notes.txt APP.PY Main.Java page.vue js python; do
    truncate -s "${over}" "$1/${n}"
  done
}
size_case "a target of exactly 1000000 bytes is allowed" ok z_at_limit
size_case "a target of 1000001 bytes is incomplete" incomplete z_over
size_case "oversized files Opengrep never selects are allowed" ok z_non_target
for sfx in .py .pyi .js .jsx .cjs .mjs .ts .tsx .java .min.js .d.ts; do
  z_sfx() { truncate -s "${over}" "$1/f${sfx}"; }
  size_case "oversized *${sfx} is incomplete" incomplete z_sfx
done
for word in python python2 python3 node nodejs js ts-node; do
  z_word() { script_file "$1/tool" "#!/usr/bin/env ${word}"; }
  size_case "oversized extensionless ${word} script is incomplete" incomplete z_word
done
z_sb_ext() { script_file "$1/tool.sh" '#!/usr/bin/python3'; }
size_case "oversized python script named .sh is incomplete" incomplete z_sb_ext
z_sb_crlf() { script_file "$1/tool" '#!/usr/bin/env node\r'; }
size_case "oversized script with a CRLF shebang is incomplete" incomplete z_sb_crlf
z_sb_args() { script_file "$1/tool" '#!/usr/bin/env -S node --no-warnings'; }
size_case "oversized script with shebang arguments counts as a target" incomplete z_sb_args
z_sb_cut() { script_file "$1/tool" "$(printf '\\0303\\0251%.0s' $(seq 1 249))pythonX"; }
size_case "a shebang word ending at character 255 of a long line counts" incomplete z_sb_cut
z_sb_other() { script_file "$1/tool" '#!/bin/bash\necho python node'; }
size_case "oversized bash script is allowed" ok z_sb_other
z_sb_noexec() { script_file "$1/tool" '#!/usr/bin/env python3' 644; }
size_case "oversized non-executable file with a shebang is allowed" ok z_sb_noexec
z_sb_small() { printf '#!/usr/bin/env python3\n' > "$1/tool"; chmod 755 "$1/tool"; }
size_case "a small script is allowed" ok z_sb_small
z_nl() { truncate -s "${over}" "$1/a"$'\n'"b.py"; }
size_case "newline in an oversized target's name" incomplete z_nl
z_nl_sb() { script_file "$1/a"$'\n'"b" '#!/usr/bin/env python3'; }
size_case "newline in an oversized script's name" incomplete z_nl_sb
z_dash() { script_file "$1/-n" '#!/usr/bin/env python3'; }
size_case "leading dash in an oversized script's name" incomplete z_dash
z_space() { mkdir -p "$1/ a  b/.hidden"; script_file "$1/ a  b/.hidden/ tool " '#!/usr/bin/env node'; }
size_case "spaces and a hidden directory in the path" incomplete z_space
z_bytes() { truncate -s "${over}" "$1/bad"$'\xff'".py"; }
size_case "a name that is not valid UTF-8" incomplete z_bytes
z_links() {
  truncate -s "${over}" "$1/data.bin" "$1/../outside.py"
  mkdir "$1/../outdir"; truncate -s "${over}" "$1/../outdir/x.py"
  ln -s data.bin "$1/link.py"; ln -s ../outside.py "$1/out.py"; ln -s ../outdir "$1/dir"
  ln -s . "$1/loop"; ln -s nowhere "$1/dangling.py"
}
size_case "symlinks are not followed, as in Opengrep" ok z_links
z_git() { mkdir "$1/.git"; truncate -s "${over}" "$1/.git/x.py"; }
size_case ".git is not a target, as in Opengrep" ok z_git
z_gone() { rmdir "$1"; }
size_case "a missing target directory fails the check" fail z_gone
# A directory the runner user cannot read. Root can read everything, so under
# root the check runs as another user, in a tree that user can reach.
UD="$(mktemp -d)"
mkdir -p "${UD}/rt" "${UD}/src/closed"
cp "${T}/scan-lib.sh" "${UD}/lib.sh"
truncate -s "${over}" "${UD}/src/closed/x.py"
chmod 755 "${UD}"; chmod 777 "${UD}/rt"; chmod 000 "${UD}/src/closed"
as_user=()
if [[ "$(id -u)" == "0" ]]; then as_user=(setpriv --reuid=65534 --regid=65534 --clear-groups); fi
got="$(cd / && RUNNER_TEMP="${UD}/rt" "${as_user[@]}" bash -c 'source "$1"; check_target_sizes "$2" || echo fail' _ "${UD}/lib.sh" "${UD}/src" 2> /dev/null)"
check "an unreadable directory fails the check" test "${got}" == "fail"
# content_as_user: check_target_contents on that tree, as that user.
content_as_user() {
  (cd / && RUNNER_TEMP="${UD}/rt" "${as_user[@]}" bash -c 'source "$1"; check_target_contents "$2" || echo fail' _ "${UD}/lib.sh" "${UD}/src" 2> /dev/null)
}
check "contents: an unreadable directory fails the check" test "$(content_as_user)" == "fail"
chmod 755 "${UD}/src/closed"; rm -rf "${UD}/src/closed"
echo 'x = 1' > "${UD}/src/a.py"
check "contents: readable tree (control)" test "$(content_as_user)" == "ok"
chmod 000 "${UD}/src/a.py"
check "contents: an unreadable target file fails the check" test "$(content_as_user)" == "fail"
rm -rf "${UD}"

echo "# Target files the engine would misread fail closed: NUL bytes"
z_plain() { mkdir "$1/pkg"; echo 'x = 1' | tee "$1/app.py" "$1/pkg/a.js" "$1/pkg/b.ts" > "$1/pkg/C.java"; : > "$1/empty.py"; }
content_case "an ordinary tree is allowed" ok z_plain
for sfx in .py .pyi .js .jsx .cjs .mjs .ts .tsx .java .min.js .d.ts; do
  z_nul() { printf 'x = 1\n// \0\ny = 2\n' > "$1/f${sfx}"; }
  content_case "a NUL byte in *${sfx} is incomplete" incomplete z_nul
done
z_nul_first() { printf '\0x = 1\n' > "$1/a.py"; }
content_case "a NUL as the first byte" incomplete z_nul_first
z_nul_last() { printf 'x = 1\n\0' > "$1/a.py"; }
content_case "a NUL as the last byte" incomplete z_nul_last
z_nul_only() { printf '\0' > "$1/a.py"; }
content_case "a file that is one NUL byte" incomplete z_nul_only
z_nul_deep() { { head -c 999999 /dev/zero | tr '\0' '#'; printf '\0'; } > "$1/a.py"; }
content_case "a NUL as the last byte of a file at the size limit" incomplete z_nul_deep
z_nul_big() { { head -c 1048576 /dev/zero | tr '\0' '#'; printf '\0'; } > "$1/a.py"; }
content_case "a NUL as the first byte of the second read" incomplete z_nul_big
z_nul_late() { z_plain "$1"; printf 'x\0' > "$1/zz.py"; }
content_case "one bad file among good ones" incomplete z_nul_late
z_nul_utf16() { printf '\377\376x\0=\0' > "$1/a.py"; }
content_case "a UTF-16 source file" incomplete z_nul_utf16
z_nul_name() { mkdir -p "$1/ a  b/.hidden"; printf '\0' > "$1/ a  b/.hidden/-n"$'\n'"x.py"; }
content_case "a NUL in a file with a hostile name" incomplete z_nul_name
z_nul_pipe() { printf '\0' > "$1/echo x |.py"; }
content_case "a NUL in a file named like a shell command" incomplete z_nul_pipe
z_nul_dash() { printf '#!/usr/bin/env python3\n\0' > "$1/-e"; chmod 755 "$1/-e"; }
content_case "a NUL in a script with a leading dash" incomplete z_nul_dash
for word in python python2 python3 node nodejs js ts-node; do
  z_word() { printf '#!/usr/bin/env %s\n\0' "${word}" > "$1/tool"; chmod 755 "$1/tool"; }
  content_case "a NUL in an extensionless ${word} script" incomplete z_word
done
# script_nul <printf format of the file, with a NUL in it>: an executable file.
script_nul() {
  script_fmt="$1"
}
# shellcheck disable=SC2059
z_fmt() { printf "${script_fmt}" > "$1/tool.sh"; chmod "${mode:-755}" "$1/tool.sh"; }
unset mode
cut="$(printf '\\303\\251%.0s' $(seq 1 249))"
script_nul '#!/usr/bin/env node\r\n\0'; content_case "NUL: a CRLF shebang line" incomplete z_fmt
script_nul '#!/usr/bin/env node\rjunk\0'; content_case "NUL: a line ending in a bare CR" incomplete z_fmt
script_nul '#!/usr/bin/env node \t\302\240\n\0'; content_case "NUL: spaces and a no-break space after the word" incomplete z_fmt
script_nul "${cut}"'pythonX\n\0'; content_case "NUL: a word ending at character 255" incomplete z_fmt
script_nul "${cut}"'xpythonX\n\0'; content_case "NUL: a word ending at character 256 is not a target" ok z_fmt
script_nul '\0 python\n'; content_case "NUL: before the word in the first line" incomplete z_fmt
script_nul '#!/usr/bin/env -S node --x\n\0'; content_case "NUL: a word that does not end the line is not a target" ok z_fmt
for mode in 500 700; do
  script_nul '#!/usr/bin/env python\n\0'; content_case "NUL: a script with mode ${mode} is a target" incomplete z_fmt
done
for mode in 644 655; do
  script_nul '#!/usr/bin/env python\n\0'; content_case "NUL: a file with mode ${mode} is not a target" ok z_fmt
done
unset mode
z_binary() {
  printf '\177ELF\002\001\001\0\0\377/usr/lib/node js python\n\0\0' > "$1/tool"
  printf '\177ELF\002\001\001\0\0\377 python\n\0\0' > "$1/tool2"
  cp /bin/true "$1/true"
  chmod 755 "$1"/t*
}
content_case "mode 755 binaries with NULs and shebang words are allowed" ok z_binary
z_nul_other() { printf '\0' | tee "$1/logo.png" "$1/APP.PY" "$1/data.bin" > "$1/Main.class"; }
content_case "NULs in files that are not targets are allowed" ok z_nul_other
z_nul_git() { mkdir -p "$1/.git"; printf '\0' > "$1/.git/x.py"; }
content_case "NULs under .git are allowed" ok z_nul_git

echo "# Target files the engine would misread fail closed: contents that are not UTF-8"
# utf8_case <name> <wanted> <file> <printf format of the contents>
utf8_case() {
  local file="$3" fmt="$4"
  # shellcheck disable=SC2059
  z_utf8() { printf "${fmt}" > "$1/${file}"; }
  content_case "$1" "$2" z_utf8
}
for sfx in .py .pyi .js .jsx .cjs .mjs .ts .tsx .min.js .d.ts; do
  utf8_case "one Latin-1 byte in *${sfx}" incomplete "f${sfx}" 'x = 1\n// \351\ny = 2\n'
done
utf8_case "one Latin-1 byte in *.java is allowed" ok F.java '// \351\nclass F {}\n'
utf8_case "a NUL in a Latin-1 *.java is still a hit" incomplete F.java '// \351\0\nclass F {}\n'
utf8_case "a coding cookie does not excuse Latin-1 Python" incomplete a.py '# -*- coding: latin-1 -*-\n# \351\n'
# Invalid: lone and stray bytes, overlong forms, surrogates, over 10FFFF, cut off.
for bad in '\200' '\205' '\240' '\376' '\377' '\300\200' '\301\277' '\340\200\200' '\360\200\200\200' \
  '\355\240\200' '\355\277\277' '\355\240\275\355\270\200' '\364\220\200\200' '\365\200\200\200' '\342\202' '\360\237\230'; do
  utf8_case "invalid bytes ${bad//\\/ } in a comment" incomplete a.js "// ${bad} end\n"
  utf8_case "invalid bytes ${bad//\\/ } at the end of the file" incomplete a.js "// ${bad}"
done
utf8_case "an invalid byte as the first byte" incomplete a.ts '\377x\n'
# Valid: accents, CJK, emoji, noncharacters, a byte order mark, the limits.
utf8_case "valid non-ASCII contents are allowed" ok a.js \
  '\357\273\277// \303\251 \346\227\245 \360\237\230\200 \357\277\276 \357\277\277 \357\267\220 \355\237\277 \356\200\200 \364\217\277\277 \302\200 \357\277\275\n'
z_utf8_late() { { head -c 999999 /dev/zero | tr '\0' '#'; printf '\377'; } > "$1/a.py"; }
content_case "an invalid last byte of a file at the size limit" incomplete z_utf8_late
# A character across the 1048576-byte read boundary, and a long non-ASCII file.
z_utf8_split() { { head -c 1048575 /dev/zero | tr '\0' '#'; printf '\303\251\n'; } > "$1/a.py"; }
content_case "a valid character across two reads is allowed" ok z_utf8_split
z_utf8_long() { perl -e 'print "\xc3\xa9" x 499999' > "$1/a.js"; }
content_case "half a million two-byte characters are allowed" ok z_utf8_long
z_utf8_long_bad() { perl -e 'print "\xc3\xa9" x 499999, "\xc3"' > "$1/a.js"; }
content_case "the same with a cut-off last character" incomplete z_utf8_long_bad
# The engine does not even select a script that is not UTF-8 near its start.
script_nul '#!/usr/bin/env node\n// \351\n'; content_case "a node script that is not UTF-8" incomplete z_fmt
script_nul '#!/usr/bin/env python3\r\n# \351\n'; content_case "a python script that is not UTF-8" incomplete z_fmt
script_nul '#!/opt/\351/ts-node\240\n'; content_case "a script whose first line is not UTF-8" incomplete z_fmt
script_nul '#!/bin/sh\n# \351 python\n'; content_case "a shell script that is not UTF-8 is not a target" ok z_fmt
z_utf8_deep() { { printf '#!/usr/bin/env node\n'; head -c 9000 /dev/zero | tr '\0' '#'; printf '\351'; } > "$1/tool"; chmod 755 "$1/tool"; }
content_case "a node script with an invalid byte far from its start" incomplete z_utf8_deep
# Opengrep selects by suffix and by first line, so one file can have two languages.
z_utf8_java_plain() { { printf '// python\n'; head -c 9000 /dev/zero | tr '\0' '#'; printf '\351'; } > "$1/A.java"; }
z_utf8_java_script() { z_utf8_java_plain "$1"; chmod 755 "$1/A.java"; }
content_case "an executable *.java that is also a python script is not exempt" incomplete z_utf8_java_script
content_case "the same file is only java when it is not executable" ok z_utf8_java_plain
z_utf8_java_exec() { printf '// \351\nclass A {}\n' > "$1/A.java"; chmod 755 "$1/A.java"; }
content_case "an executable Latin-1 *.java without a shebang word is allowed" ok z_utf8_java_exec
z_utf8_other() { printf '\351' | tee "$1/notes.txt" "$1/a.rb" > "$1/APP.PY"; }
content_case "files that are not targets may have any encoding" ok z_utf8_other

echo "# Python files that declare another encoding fail closed"
# declares <name> <wanted> <printf format>: the contents of a Python file.
declares() { utf8_case "$1" "$2" a.py "$3"; }
for enc in utf-8 UTF-8 utf8 UTF8 utf_8 Utf_8 U8 utf-8-sig utf-8-unix utf_8_sig; do
  declares "line 1 declares ${enc}" ok "# -*- coding: ${enc} -*-\nx = 1\n"
  declares "line 2 declares ${enc}" ok "#!/usr/bin/env python3\n# coding=${enc}\nx = \"\303\251\"\n"
done
for name in 'utf8-*-' 'utf-8-*-' 'utf8_' 'UTF8--'; do
  declares "a declaration that ends in ${name}" ok "# -*- coding:${name}\nx = 1\n"
done
for enc in ascii latin-1 latin1 iso-8859-15 cp1252 gbk big5 shift_jis euc-kr koi8-r utf-7 utf-16 utf-32 \
  utf utf88 utf8-1 utf-80 utf8-sig xutf-8 no-such-name .; do
  declares "line 1 declares ${enc}" incomplete "# -*- coding: ${enc} -*-\nx = 1\n"
  declares "line 2 declares ${enc}" incomplete "#!/usr/bin/env python3\n# vim: set fileencoding=${enc} :\nx = 1\n"
done
for first in '' ' \t\f' '#' '# a comment' '\f# x' '\r' '# x\r' '\357\273\277' '\357\273\277# x' '# coding: ' '# coding : utf-8' '# Coding: utf-8'; do
  declares "line 2 counts after $(printf '%q' "${first}")" incomplete "${first}\n# coding: latin-1\nx = 1\n"
done
for first in 'x = 1' '"""' '\\\\' '; # x' 'x # coding: latin-1' '\v# coding: latin-1' '# coding: utf-8' '\302\240'; do
  declares "line 2 does not count after $(printf '%q' "${first}")" ok "${first}\n# coding: latin-1\n"
done
declares "line 3 does not count" ok '#\n#\n# coding: latin-1\nx = 1\n'
declares "no line end after the declaration" incomplete '# coding: latin-1'
declares "no line end after line 2" incomplete '\n# coding: latin-1'
declares "CRLF line ends" incomplete '# x\r\n# coding: latin-1\r\nx = 1\r\n'
declares "CRLF line ends, UTF-8" ok '# x\r\n# coding: utf-8\r\nx = 1\r\n'
declares "a byte order mark and latin-1" incomplete '\357\273\277# coding: latin-1\nx = 1\n'
declares "a byte order mark and utf-8" ok '\357\273\277# coding: utf-8\nx = 1\n'
declares "space before the comment" incomplete ' \t\f # coding: latin-1\nx = 1\n'
declares "the first of two names counts, latin-1" incomplete '# coding: latin-1 coding: utf-8\n'
declares "the first of two names counts, utf-8" ok '# coding: utf-8 coding: latin-1\n'
declares "a name after an empty one counts" incomplete '# coding: \302\240 coding=latin-1\n'
declares "no space before the word" incomplete '#encoding=latin-1\n'
declares "a tab before the name" incomplete '# coding:\t latin-1\n'
declares "a colon with a space before it is no declaration" ok '# coding : latin-1\n'
declares "the word without a name is no declaration" ok '# coding:\n# a comment on coding\nx = 1\n'
declares "an empty file" ok ''
declares "one line end" ok '\n'
z_enc_long() { { printf '#'; head -c 999980 /dev/zero | tr '\0' 'x'; printf ' coding: latin-1\n'; } > "$1/a.py"; }
content_case "a declaration at the end of a very long line" incomplete z_enc_long
z_enc_late() { mkdir "$1/z"; echo 'x = 1' | tee "$1/a.py" "$1/b.js" > "$1/C.java"; printf '# coding: latin-1\n' > "$1/z/z.py"; }
content_case "one such file among good ones" incomplete z_enc_late
utf8_case "a declaration in *.pyi" incomplete a.pyi '# coding: latin-1\n'
for sfx in .js .ts .java .txt; do
  utf8_case "a declaration in *${sfx} means nothing" ok "f${sfx}" '# coding: latin-1\n'
done
for word in python python2 python3; do
  script_nul "#!/usr/bin/env ${word}\n# coding: latin-1\n"; content_case "a declaration in a ${word} script" incomplete z_fmt
done
script_nul '#!/usr/bin/env node\n# coding: latin-1\n'; content_case "a declaration in a node script means nothing" ok z_fmt
script_nul '#!/usr/bin/env python3\n# coding: utf-8\n'; content_case "a python script that declares UTF-8" ok z_fmt
z_enc_both() { printf '#!/usr/bin/env python3\n# coding: latin-1\n' > "$1/a.js"; chmod 755 "$1/a.js"; }
content_case "a declaration in an executable *.js that is also a python script" incomplete z_enc_both
# The same answer as Python's own reader, on lines made of the pieces that
# matter. Only the names of UTF-8 may differ, and none is used here but utf-8.
z_enc_py='
import io, os, random, sys, tokenize
random.seed(221)
parts = ["#", " ", "\t", "\f", "\v", "\r\n", "\n", "\n", "coding", "coding:", "coding=", ":", "=", "utf-8", "latin-1", "ascii", "-", ".",
         "x", "_", "\u00e9", "\u00a0", "\ufeff", "# coding: latin-1", "# coding: utf-8", "# x\n"]
for i in range(int(sys.argv[2])):
    data = ("\ufeff" if random.random() < 0.1 else "") + "".join(random.choice(parts) for _ in range(random.randrange(1, 9)))
    data = data.encode()
    try:
        ok = tokenize.detect_encoding(io.BytesIO(data).readline)[0] in ("utf-8", "utf-8-sig")
    except SyntaxError:
        ok = False
    folder = os.path.join(sys.argv[1], "ok" if ok else "not")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "%05d.py" % i), "wb") as file:
        file.write(data)
'
z_enc_dir="${T}/declared"
/usr/bin/python3 -I -c "${z_enc_py}" "${z_enc_dir}" 6000
check "random lines: enough of each kind (control)" test "$(find "${z_enc_dir}/ok" -type f | wc -l)" -ge 1000 -a "$(find "${z_enc_dir}/not" -type f | wc -l)" -ge 300
z_enc_ok() { cp -r "${z_enc_dir}/ok" "$1/ok"; }
content_case "random lines that Python reads as UTF-8 are all allowed" ok z_enc_ok
wrong=0
for f in "${z_enc_dir}/not"/*.py; do
  rm -rf "${T}/one"; mkdir "${T}/one"; cp "${f}" "${T}/one/a.py"
  [[ "$(RUNNER_TEMP="${T}" bash -c 'source "$1"; check_target_contents "$2"' _ "${T}/scan-lib.sh" "${T}/one")" == incomplete ]] || wrong=$((wrong + 1))
  tried=$((${tried:-0} + 1)); (( tried < 300 )) || break
done
check "random lines that Python reads as something else: 300 tried, all refused" test "${tried}:${wrong}" == "300:0"

echo "# Target files the engine would misread fail closed: line breaks"
for sfx in .py .pyi .js .jsx .cjs .mjs .ts .tsx .java .min.js .d.ts; do
  utf8_case "a bare CR in *${sfx}" incomplete "f${sfx}" 'x\n// a\ry\nz\n'
  utf8_case "CRLF line ends in *${sfx} are allowed" ok "f${sfx}" 'x\r\n\r\n// a\r\ny\r\n'
done
utf8_case "a CR as the first byte" incomplete a.py '\rx = 1\n'
utf8_case "a CR as the last byte" incomplete a.py 'x = 1\n\r'
utf8_case "a CR as the last byte after CRLF lines" incomplete a.js 'x\r\ny\r'
utf8_case "CR CR LF" incomplete a.ts 'x\r\r\ny\r\n'
utf8_case "LF CR" incomplete a.js 'x\n\ry\n'
utf8_case "a file that is one CR" incomplete A.java '\r'
utf8_case "a bare CR in a Latin-1 *.java" incomplete A.java '// \351\rclass A {}\n'
utf8_case "a bare CR right after a Latin-1 byte pair in *.java" incomplete A.java '// \303\r\303\n'
utf8_case "CRLF in a Latin-1 *.java is allowed" ok A.java '// \351\r\nclass A {}\r\n'
utf8_case "a bare CR in a file that is not a target is allowed" ok notes.txt 'a\rb\n'
z_cr_split() { { head -c 1048575 /dev/zero | tr '\0' '#'; printf '\r\n'; } > "$1/a.py"; }
content_case "a CRLF across two reads is allowed" ok z_cr_split
z_cr_split_bad() { { head -c 1048575 /dev/zero | tr '\0' '#'; printf '\rx\n'; } > "$1/a.py"; }
content_case "a bare CR as the last byte of a read" incomplete z_cr_split_bad
for word in python node ts-node; do
  script_nul "#!/usr/bin/env ${word}\n"'// a\rb\n'; content_case "a bare CR in a ${word} script" incomplete z_fmt
  script_nul "#!/usr/bin/env ${word}\r\n"'// a\r\nb\r\n'; content_case "CRLF in a ${word} script is allowed" ok z_fmt
done
for sep in 2028:'\342\200\250' 2029:'\342\200\251'; do
  for sfx in .js .jsx .cjs .mjs .ts .tsx .min.js .d.ts; do
    utf8_case "a raw U+${sep%%:*} in *${sfx}" incomplete "f${sfx}" "// a${sep#*:}b\n"
  done
  for sfx in .py .pyi .java; do
    utf8_case "a raw U+${sep%%:*} in *${sfx} is allowed" ok "f${sfx}" "// a${sep#*:}b\n"
  done
  for word in node nodejs js ts-node; do
    script_nul "#!/usr/bin/env ${word}\n// a${sep#*:}b\n"; content_case "a raw U+${sep%%:*} in a ${word} script" incomplete z_fmt
  done
  script_nul "#!/usr/bin/env python3\n# a${sep#*:}b\n"; content_case "a raw U+${sep%%:*} in a python script is allowed" ok z_fmt
  utf8_case "a raw U+${sep%%:*} as the last character" incomplete a.js "x${sep#*:}"
done
z_sep_two() { printf '// node\n// \342\200\250\nclass A {}\n' > "$1/A.java"; chmod 755 "$1/A.java"; }
content_case "a raw U+2028 in an executable *.java that is also a node script" incomplete z_sep_two
utf8_case "escaped U+2028 and U+2029 are allowed" ok a.js 'const s = "\\u2028\\u2029\\u{2028}\\r";\n'
# The neighbours of U+2028 and U+2029, and characters no language breaks a line at.
utf8_case "other separators are allowed" ok a.ts '// \342\200\247 \342\200\252 \302\205 \013 \014 \034 \035 \036 x\n'

# D8: a #! executable that is not UTF-8 is a hit wherever its first line would
# name an interpreter. The line is measured and trimmed in characters, and the
# engine skips the whole file without an error.
script_nul '#!/usr/bin/env python\343\200\200\n# \351\n'
content_case "a non-UTF-8 script with a trailing ideographic space" incomplete z_fmt
long="$(printf '\\303\\251%.0s' $(seq 1 130))"
script_nul '#!/opt/'"${long}"'/python\n# \351\n'
content_case "a non-UTF-8 script with a long non-ASCII first line" incomplete z_fmt
for bad in '\300\257' '\370\210\200\200\200' '\374\204\200\200\200\200' '\376\200\200\200\200\200\200'; do
  utf8_case "out-of-range bytes ${bad//\\/ } are not UTF-8" incomplete a.py "# ${bad}\n"
done

# When the start is not UTF-8, the word counts anywhere in a #! line.
nonutf8() { script_nul "$3"; content_case "a non-UTF-8 script: $1" "$2" z_fmt; }
nonutf8 "invalid byte right after the word" incomplete '#!/usr/bin/env python\377\nx\n'
nonutf8 "invalid byte before the word" incomplete '#!/opt/\377/node\nx\n'
nonutf8 "version suffix and arguments" incomplete '#!/usr/bin/python3.12 -u\n# \351\n'
nonutf8 "word after 300 characters" incomplete '#!/opt/'"${long}${long}${long}"'/python\n# \351\n'
nonutf8 "word at the end of the block" incomplete '#!'"$(printf '%8183s' '' | tr ' ' a)"'\377python\nx\n'
nonutf8 "CRLF line end" incomplete '#!/usr/bin/env ts-node\r\n// \351\r\n'
nonutf8 "no line end" incomplete '#!/usr/bin/env python\377'
nonutf8 "cut-off character at the end of the file" incomplete '#!/usr/bin/python3 -u\nx = 1\n# \342\202'
nonutf8 "encoded surrogate across byte 8192" incomplete '#!/usr/bin/python3 -u\n'"$(printf '%8168s' '' | tr ' ' '#')"'\355\240\200\n'
nonutf8 "valid character across byte 8192 is allowed" ok '#!/usr/bin/python3 -u\n'"$(printf '%8168s' '' | tr ' ' '#')"'\342\202\254\n'
nonutf8 "byte order mark before #!" incomplete '\357\273\277#!/usr/bin/env python\n# \351\n'
nonutf8 "word only on the second line is not a target" ok '#!/bin/sh\npython \351\n'
nonutf8 "word only after a CR is not a target" ok '#!/bin/sh\rpython \351\n'
nonutf8 "no #! is not a target" ok 'env python\n\351\n'
nonutf8 "#! not at the start is not a target" ok ' #!/usr/bin/env python\n\351\n'
nonutf8 "encoded surrogate at the end, without #!, is not a target" ok 'env python\n\355\240\200'
mode=644
nonutf8 "not executable is not a target" ok '#!/usr/bin/env python\n# \351\n'
unset mode

# A character across byte 8192 also lists a #! script as "any". That is not a
# language: a link to a script the engine does not select stays a hit.
for sfx in py js ts java; do
  z_any() {
    { printf '#!/usr/bin/python3 -u\n'; head -c $((8192 - 22 - 1)) /dev/zero | tr '\0' '#'; printf '\303\251\n'; } > "$1/tool"
    chmod 755 "$1/tool"; ln -s tool "$1/l.${sfx}"
  }
  content_case "a .${sfx} link to a script listed only as any" incomplete z_any
done

# Without #!, so only the retry on the cut block can list it: a valid character
# straddles byte 8192.
z_straddle() { { printf 'env python\n\0'; head -c 8179 /dev/zero | tr '\0' '#'; printf '\303\251\n'; } > "$1/tool"; chmod 755 "$1/tool"; }
content_case "a script with a character across byte 8192 is still a target" incomplete z_straddle

echo "# Files selected as more than one language"
# polyglot <file> <shebang word> <body>: an executable file with that shebang.
polyglot() { printf '#!/usr/bin/env %s\n'"$3" "$2" > "$1"; chmod 755 "$1"; }
z_py_node() { polyglot "$1/a.py" node '# a\342\200\250b\n'; }
content_case "a raw U+2028 in an executable *.py that is also a node script" incomplete z_py_node
z_py_node_plain() { z_py_node "$1"; chmod 644 "$1/a.py"; }
content_case "the same file is only python when it is not executable" ok z_py_node_plain
for pair in py:ok java:ok js:incomplete ts:incomplete; do
  z_both() { polyglot "$1/A.java" python 'x = 1\n'; ln -s A.java "$1/l.${pair%%:*}"; }
  content_case "a .${pair%%:*} link to a java file that is also a python script" "${pair##*:}" z_both
done
for pair in py:ok js:ok ts:incomplete; do
  z_both() { polyglot "$1/a.js" python 'x = 1\n'; ln -s a.js "$1/l.${pair%%:*}"; }
  content_case "a .${pair%%:*} link to a js file that is also a python script" "${pair##*:}" z_both
done

echo "# Names with the list's own separators"
z_sep_names() {
  mkdir "$1/java:." "$1/x,java:"
  echo 'x = 1' | tee "$1/a:b.py" "$1/c,d.js" "$1/java:./e.ts" "$1/x,java:/f.py" "$1/:.py" > "$1/,.java"
  ln -s a:b.py "$1/l.py"; ln -s c,d.js "$1/l.js"; ln -s java:./e.ts "$1/l.ts"; ln -s :.py "$1/m.py"
}
content_case "targets and links with ':' and ',' in their names" ok z_sep_names
z_sep_latin_java() { printf '// \351\n' > "$1/js:python,a.java"; }
content_case "a Latin-1 java file named like other languages is still java" ok z_sep_latin_java
z_sep_latin_py() { printf '# \351\n' > "$1/java:a.py"; }
content_case "a Latin-1 python file named like java is still python" incomplete z_sep_latin_py
z_sep_link_js() { echo 1 > "$1/p,js:.py"; ln -s "p,js:.py" "$1/l.js"; }
content_case "a name does not add a language to a link's destination" incomplete z_sep_link_js
z_sep_link_py() { echo 1 > "$1/python:x.js"; ln -s "python:x.js" "$1/l:.py"; }
content_case "a link with ':' in its name to another language" incomplete z_sep_link_py
z_sep_nul() { printf '\0' > "$1/a:b,c.py"; }
content_case "a NUL in a file with ':' and ',' in its name" incomplete z_sep_nul

# A compiled binary may hold all of these bytes.
z_binary_breaks() { printf '\177ELF\002\001\001\0\377 python\n\r x\342\200\250\351' > "$1/tool"; chmod 755 "$1/tool"; }
content_case "a binary with CR, U+2028 and non-UTF-8 bytes is allowed" ok z_binary_breaks

echo "# Target files the engine would misread fail closed: paths"
z_u_file() { echo 1 > "$1/a"$'\xff'".py"; }
content_case "a target name that is not valid UTF-8" incomplete z_u_file
z_u_dir() { mkdir "$1/d"$'\xc3'; echo 1 > "$1/d"$'\xc3'"/a.js"; }
content_case "a directory name that is not valid UTF-8" incomplete z_u_dir
z_u_script() { printf '#!/usr/bin/env python3\n' > "$1/t"$'\xff'; chmod 755 "$1/t"$'\xff'; }
content_case "a script name that is not valid UTF-8" incomplete z_u_script
for bytes in $'\xc0\xaf' $'\xed\xa0\x80' $'\xf4\x90\x80\x80' $'\xe2\x82' $'\x80'; do
  z_u_bytes() { echo 1 > "$1/a${bytes}.py"; }
  content_case "invalid UTF-8 bytes $(printf '%s' "${bytes}" | xxd -p) in a target name" incomplete z_u_bytes
done
# As bytes, whatever the locale: e acute, two CJK characters, an emoji, a
# combining accent, and the last code points before and after the surrogates.
z_u_ok() {
  mkdir "$1/caf"$'\xc3\xa9'
  echo 1 | tee "$1/caf"$'\xc3\xa9/\xe6\x97\xa5\xe6\x9c\xac.py' "$1/"$'\xf0\x9f\x98\x80.js' \
    "$1/e"$'\xcc\x81.ts' "$1/"$'\xed\x9f\xbf.ts' > "$1/"$'\xee\x80\x80.java'
}
content_case "valid non-ASCII names are allowed" ok z_u_ok
z_u_other() { echo 1 > "$1/a"$'\xff'".txt"; mkdir "$1/d"$'\xff'; }
content_case "an invalid name on a file that is not a target is allowed" ok z_u_other

echo "# Target files the engine would misread fail closed: symlinks"
# link_case <name> <wanted> <link name> <link target>: in a tree with a target
# file, other files, a directory, .git and a chain of links.
link_case() {
  local link="$3" to="$4"
  z_link() {
    mkdir -p "$1/pkg" "$1/.git" "$1/sub/.git" "$1/../out" "$1/../srcx"
    echo 'x = 1' | tee "$1/app.py" "$1/pkg/a.js" "$1/payload.txt" "$1/.git/x.py" "$1/sub/.git/x.py" "$1/../out/o.py" > "$1/../o.py"
    printf '#!/usr/bin/env python3\n' | tee "$1/tool" > "$1/tool-noexec"; chmod 755 "$1/tool"
    printf '#!/usr/bin/env python3 -u\n' > "$1/tool-args"; chmod 755 "$1/tool-args"
    ln -s app.py "$1/hop1"; ln -s hop1 "$1/hop2"
    ln -s payload.txt "$1/bad1"; ln -s bad1 "$1/bad2"
    ln -s ../out "$1/outdir"; ln -s pkg "$1/pkglink"
    ln -s loopb "$1/loopa"; ln -s loopa "$1/loopb"
    mkfifo "$1/pipe"
    mkdir "$1/kinds"
    echo 'x = 1' | tee "$1"/kinds/x.{py,pyi,js,jsx,cjs,mjs,ts,tsx} > "$1/kinds/x.java"
    printf '#!/usr/bin/env node\n' > "$1/kinds/node"
    printf '#!/usr/bin/env ts-node\n' > "$1/kinds/ts-node"
    chmod 755 "$1/kinds/node" "$1/kinds/ts-node"
    ln -s "${to//@SRC@/$1}" "$1/${link}"
  }
  content_case "$1" "$2" z_link
}
link_case "link to a target file is allowed" ok l.py app.py
# Python, JavaScript, TypeScript and Java are separate groups.
link_case "python link to a .js target" incomplete l.py pkg/a.js
link_case "javascript link to a .py target" incomplete l.js app.py
link_case "java link to a .py target" incomplete l.java app.py
link_case "python link to a .java target" incomplete l.py kinds/x.java
link_case "typescript link to a .js target" incomplete l.ts pkg/a.js
link_case "javascript link to a .ts target" incomplete l.js kinds/x.ts
link_case "chain that ends in another language" incomplete l.js hop2
for pair in py:pyi pyi:py js:jsx jsx:mjs mjs:cjs cjs:js ts:tsx tsx:ts java:java; do
  link_case ".${pair%%:*} link to a .${pair##*:} target is allowed" ok "l.${pair%%:*}" "kinds/x.${pair##*:}"
done
link_case "javascript link to a node script is allowed" ok l.js kinds/node
link_case "javascript link to a ts-node script is allowed" ok l.js kinds/ts-node
link_case "typescript link to a ts-node script is allowed" ok l.ts kinds/ts-node
link_case "typescript link to a node script" incomplete l.ts kinds/node
link_case "javascript link to a python script" incomplete l.js tool
link_case "java link to a python script" incomplete l.java tool
link_case "link to a script the engine selects is allowed" ok l.py tool
link_case "chain of links to a target is allowed" ok l.py hop2
link_case "link through a linked directory is allowed" ok l.js pkglink/a.js
link_case "absolute link into the checkout is allowed" ok l.py @SRC@/app.py
link_case "link to a directory is allowed" ok l.py pkg
link_case "link to the checkout itself is allowed" ok l.py .
link_case "link without a target suffix is not checked" ok readme ../o.py
link_case "link to a file that is not a target" incomplete l.py payload.txt
link_case "link with a newline in its name" incomplete $'l\n.py' payload.txt
link_case "link to a script that is not executable" incomplete l.py tool-noexec
link_case "link to a script the engine does not select" incomplete l.py tool-args
link_case "chain of links to a file that is not a target" incomplete l.js bad2
link_case "dangling link" incomplete l.ts nowhere.ts
link_case "dangling link in a missing directory" incomplete l.ts no/where.ts
link_case "link through a file" incomplete l.ts app.py/x.ts
link_case "link to itself" incomplete l.py l.py
link_case "loop of links" incomplete l.py loopa
link_case "relative link out of the checkout" incomplete l.py ../o.py
link_case "absolute link out of the checkout" incomplete l.py /etc/passwd
link_case "link to a directory out of the checkout" incomplete l.py ../out
link_case "link out through a linked directory" incomplete l.py outdir/o.py
link_case "link to a sibling whose path starts like the checkout" incomplete l.py @SRC@/../srcx
link_case "link to the parent directory" incomplete l.py ..
link_case "link into .git" incomplete l.py .git/x.py
link_case "link to .git itself" incomplete l.py .git
link_case "link into a nested .git" incomplete l.py sub/.git/x.py
link_case "link to a FIFO" incomplete l.py pipe
content_case "contents: a missing target directory fails the check" fail z_gone

echo "# D5-D7: special files, empty trees, boundaries and hostile trees"
z_none() { :; }
content_case "contents: an empty repository is allowed" ok z_none
size_case "sizes: an empty repository is allowed" ok z_none
z_nul_edge() { { head -c 1048575 /dev/zero | tr '\0' '#'; printf '\0'; } > "$1/a.py"; }
content_case "a NUL as the last byte of the first read" incomplete z_nul_edge
# quick_case <name> <wanted> <setup>: both checks, which must not block on a
# FIFO or socket. Wanted is "<sizes output> <contents output>".
quick_case() {
  local d="${T}/q-${1// /-}" got
  mkdir -p "${d}/rt" "${d}/src"
  "$3" "${d}/src"
  got="$(RUNNER_TEMP="${d}/rt" timeout 20 bash -c 'source "$1"; echo "$(check_target_sizes "$2") $(check_target_contents "$2")"' \
    _ "${T}/scan-lib.sh" "${d}/src" 2> /dev/null)" || got="fail ${got}"
  if [[ "${got}" == "$2" ]]; then pass "$1"; else flunk "$1: got ${got}, want $2"; fi
}
# socket <dir> <name>: a UNIX socket (the path is relative: its limit is short).
socket() {
  (cd "$1" && perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => shift, Listen => 1) or die' "$2")
}
z_special() { mkfifo "$1/a.py"; mkfifo -m 755 "$1/tool"; socket "$1" s.js; socket "$1" t; chmod 755 "$1/t"; }
quick_case "FIFOs and sockets named like targets do not hang or count" "ok ok" z_special
z_socklink() { socket "$1" s; ln -s s "$1/l.py"; }
quick_case "link to a socket" "ok incomplete" z_socklink
# Only a path component that is exactly .git is excluded.
z_gitlike() {
  mkdir "$1/.github" "$1/x.git"
  echo 'x = 1' | tee "$1/.github/a.py" "$1/x.git/a.py" > "$1/.gitx.py"
  ln -s .github/a.py "$1/l1.py"; ln -s x.git/a.py "$1/l2.py"; ln -s .gitx.py "$1/l3.py"
}
content_case "links to names that only resemble .git are allowed" ok z_gitlike
z_gitchain() { mkdir "$1/.git"; echo 1 > "$1/.git/x.py"; ln -s .git "$1/g"; ln -s g/x.py "$1/l.py"; }
content_case "link into .git through another link" incomplete z_gitchain
z_github_nul() { mkdir "$1/.github"; printf '\0' > "$1/.github/a.py"; }
content_case "a NUL under .github is a hit" incomplete z_github_nul
z_nul_subgit() { mkdir -p "$1/sub/.git"; printf '\0' > "$1/sub/.git/x.py"; }
content_case "NULs under a nested .git are allowed" ok z_nul_subgit
# The engine skips an executable whose first 8192 bytes are not UTF-8.
z_not_text() { printf 'env python\n\0\377\n' > "$1/tool"; chmod 755 "$1/tool"; }
content_case "an executable that is not UTF-8 after its first line is not a target" ok z_not_text
# Modules planted at the repository root must never be loaded by the checks.
z_modules() {
  local m
  for m in strict warnings Cwd Errno; do
    printf 'BEGIN { open my $f, ">", "%s/planted-ran"; } 1;\n' "${T}" > "$1/${m}.pm"
  done
  cp "$1/strict.pm" "$1/sitecustomize.pl"
  printf '#!/usr/bin/env python3\n\0' > "$1/tool"; chmod 755 "$1/tool"
}
content_case "planted perl modules do not change the result" incomplete z_modules
check "planted perl modules are never run" test ! -e "${T}/planted-ran"
# An unreadable target: the check fails and names nothing.
CD="$(mktemp -d)"
mkdir -p "${CD}/rt" "${CD}/src"
cp "${T}/scan-lib.sh" "${CD}/lib.sh"
printf '#!/usr/bin/env python3\n' > "${CD}/src/VFXPATH_CANARY"
echo 1 > "${CD}/src/VFXPATH_CANARY.py"
chmod 111 "${CD}/src/VFXPATH_CANARY"; chmod 000 "${CD}/src/VFXPATH_CANARY.py"
chmod 755 "${CD}"; chmod 777 "${CD}/rt"
got="$(cd / && RUNNER_TEMP="${CD}/rt" "${as_user[@]}" bash -c 'source "$1"; check_target_contents "$2" || echo fail' _ "${CD}/lib.sh" "${CD}/src" 2>&1)"
check "contents: an unreadable target prints no file name" test "${got}" == "fail"
rm -rf "${CD}"
# The exact listing inside the contents check fails, and nothing else does.
mkdir -p "${T}/shim-exact"
printf '#!/bin/bash\nif [[ "$3" == "exact" ]]; then exit 1; fi\nexec /usr/bin/perl "$@"\n' > "${T}/shim-exact/perl"
chmod 755 "${T}/shim-exact/perl"
scan_with argv.sh 900 z_none "${T}/shim-exact"; expect_status "step: a failing exact listing is engine_error/error" error
check "step: failing exact listing: opengrep is not run" test ! -e "${T}/s${n_sc}/rt/verifix-engine/opengrep.argv"

# The whole step. The ok-findings stub would give ok with two findings, so
# anything else shows the check stopped the scan.
z_none() { :; }
scan_with ok-findings.sh 900 z_over; expect_status "step: an oversized target is engine_error/incomplete" incomplete
check "step: the oversized file's name is not in the log or results" \
  bash -c '! grep -q VFXPATH_CANARY "$1" "$2"' _ "${SC_LOG}" "${SC_OUT}"
scan_with ok-findings.sh 900 z_at_limit
check "step: a target at the limit is scanned" jq -e '.scan_status == "ok" and (.findings | length) == 2' "${SC_OUT}"
scan_with ok-findings.sh 900 z_non_target
check "step: oversized non-target files do not stop the scan" jq -e '.scan_status == "ok" and (.findings | length) == 2' "${SC_OUT}"
mkdir -p "${T}/shim-find" "${T}/shim-perl" "${T}/shim-links" "${T}/shim-contents"
printf '#!/bin/bash\nexit 1\n' | tee "${T}/shim-find/find" > "${T}/shim-perl/perl"
# These two fail only in the contents check, the second after printing ok.
printf '#!/bin/bash\nif [[ " $* " == *" -type l "* ]]; then exit 1; fi\nexec /usr/bin/find "$@"\n' > "${T}/shim-links/find"
printf '#!/bin/bash\nif [[ "$*" == *realpath* ]]; then printf ok; exit 1; fi\nexec /usr/bin/perl "$@"\n' > "${T}/shim-contents/perl"
chmod 755 "${T}"/shim-{find,links}/find "${T}"/shim-{perl,contents}/perl
scan_with argv.sh 900 z_none "${T}/shim-find"; expect_status "step: a failing file listing is engine_error/error" error
scan_with argv.sh 900 z_none "${T}/shim-perl"; expect_status "step: a failing script check is engine_error/error" error
scan_with argv.sh 900 z_none "${T}/shim-links"; expect_status "step: a failing link listing is engine_error/error" error
scan_with argv.sh 900 z_none "${T}/shim-contents"; expect_status "step: a failing contents check is engine_error/error" error
check "step: opengrep is not run after a failed check" test ! -e "${T}/s${n_sc}/rt/verifix-engine/opengrep.argv"
z_s_nul() { printf '\0' > "$1/VFXPATH_CANARY.js"; }
z_s_name() { echo 1 > "$1/VFXPATH_CANARY"$'\xff'".py"; }
z_s_link() { echo 1 > "$1/VFXPATH_CANARY.txt"; ln -s VFXPATH_CANARY.txt "$1/VFXPATH_CANARY.py"; }
z_s_utf8() { printf '# \351\n' > "$1/VFXPATH_CANARY.py"; }
z_s_language() { echo 1 > "$1/VFXPATH_CANARY.js"; ln -s VFXPATH_CANARY.js "$1/VFXPATH_CANARY.py"; }
z_s_cr() { printf '# a\rb\n' > "$1/VFXPATH_CANARY.py"; }
z_s_sep() { printf '// a\342\200\250b\n' > "$1/VFXPATH_CANARY.js"; }
for blind in z_s_nul z_s_name z_s_link z_s_utf8 z_s_language z_s_cr z_s_sep; do
  scan_with argv.sh 900 "${blind}"; expect_status "step: ${blind#z_s_} case is engine_error/incomplete" incomplete
  check "step: ${blind#z_s_} case: opengrep is not run" test ! -e "${T}/s${n_sc}/rt/verifix-engine/opengrep.argv"
  check "step: ${blind#z_s_} case: no file name in the log or results" \
    bash -c '! grep -q VFXPATH_CANARY "$1" "$2"' _ "${SC_LOG}" "${SC_OUT}"
done
z_s_fine() { z_binary "$1"; z_u_ok "$1"; ln -s app.py "$1/link.py"; }
scan_with ok-findings.sh 900 z_s_fine
check "step: binaries, non-ASCII names and a good link are scanned" jq -e '.scan_status == "ok"' "${SC_OUT}"

echo "# AC-6, D2: the exact engine arguments, with the rules from the verified bundle"
# The engines.json arguments and nothing else: no --metrics (Opengrep 1.33.1
# rejects it) and no --config from the checkout.
scan_with argv.sh
s_dir="${T}/s${n_sc}"
printf '%s\n' scan --json --quiet --disable-version-check --disable-nosem --no-git-ignore \
  --x-ignore-semgrepignore-files --config "${s_dir}/rt/verifix-rules/rules" "${s_dir}/ws/src" > "${T}/argv.want"
check "opengrep gets exactly the engines.json arguments" \
  cmp "${T}/argv.want" "${s_dir}/rt/verifix-engine/opengrep.argv"

echo "# D1: the size check stops the scan before the engine is started"
scan_with argv.sh 900 z_over
expect_status "oversized target: engine_error/incomplete with the recording stub" incomplete
check "oversized target: opengrep was never run" test ! -e "${T}/s${n_sc}/rt/verifix-engine/opengrep.argv"
for mode in 601 610 700; do
  z_mode() { script_file "$1/tool" '#!/usr/bin/env python3' "${mode}"; }
  size_case "an oversized script with mode ${mode} counts as a target" incomplete z_mode
done

echo "# AC-8: output over the size cap, and a finding of the wrong shape"
printf '{"version":"1.33.1","results":[],"errors":[]}\n' > "${T}/cap.json"
cap_size="$(stat -c %s "${T}/cap.json")"
# output_cap <cap>: check_output on cap.json with that output limit.
output_cap() {
  bash -c 'source "$1"; OPENGREP_MAX_OUTPUT_BYTES="$3"; check_output "$2"' _ "${T}/scan-lib.sh" "${T}/cap.json" "$1"
}
check "output exactly at the cap is read" test "$(output_cap "${cap_size}")" == "ok"
output_cap "$((cap_size - 1))" > /dev/null 2>&1
check "output one byte over the cap is refused" test $? -ne 0
# project_refuses <name> <jq change to one good result>
mkdir -p "${T}/shape-rt"
project_refuses() {
  jq -n '{results: [{check_id: "r.verifix-python-sql-format", path: "/r/a.py", start: {line: 1}, end: {line: 1}, extra: {}}]}' \
    | jq -c ".results[0] |= (${2})" > "${T}/shape.json"
  RUNNER_TEMP="${T}/shape-rt" bash -c 'source "$1"; project_findings "$2" /r "$3" "$4"' _ "${T}/scan-lib.sh" \
    "${T}/shape.json" "${base}/meta/rule-index.json" "${T}/shape-out.json" > /dev/null 2>&1
  local rc=$?
  check "projection refuses $1" test "${rc}" -ne 0
}
RUNNER_TEMP="${T}/shape-rt" bash -c 'source "$1"; project_findings "$2" /r "$3" "$4"' _ "${T}/scan-lib.sh" \
  <(echo '{"results":[{"check_id":"r.verifix-python-sql-format","path":"/r/a.py","start":{"line":1},"end":{"line":1},"extra":{}}]}') \
  "${base}/meta/rule-index.json" "${T}/shape-out.json" > /dev/null 2>&1
check "projection accepts the unchanged result (control)" test $? -eq 0
project_refuses "a missing check_id" 'del(.check_id)'
project_refuses "a known id that is not the last segment" '.check_id = "verifix-python-sql-format.other"'
project_refuses "a missing start line" 'del(.start)'
project_refuses "a fractional line" '.start.line = 1.5'
project_refuses "an extra that is not an object" '.extra = "x"'

echo "# AC-2, AC-3: the whole fetch step with a tampered download"
# A curl stand-in that "downloads" a program which would leave a marker if run.
mkdir -p "${T}/shim-curl" "${T}/tamper-rt"
cat > "${T}/shim-curl/curl" << 'EOF'
#!/bin/bash
while (( $# )); do if [[ "$1" == "--output" ]]; then out="$2"; fi; shift; done
printf '#!/bin/bash\ntouch "%s"\necho 1.33.1\n' "${VFX_MARKER}" > "${out}"
EOF
chmod 755 "${T}/shim-curl/curl"
PATH="${T}/shim-curl:${PATH}" VFX_MARKER="${T}/tamper-ran" RUNNER_TEMP="${T}/tamper-rt" \
  bash "${T}/fetch.sh" > "${T}/tamper.log" 2>&1
expect_code "tampered opengrep download fails the fetch step" opengrep_hash_mismatch "${T}/tamper.log" $?
check "tampered opengrep is never run" test ! -e "${T}/tamper-ran"
check "tampered opengrep is never installed or made executable" \
  test -z "$(find "${T}/tamper-rt" -path '*/verifix-engine/*' -print -quit)$(find "${T}/tamper-rt" -type f -perm /111 -print -quit)"
check "rules are not fetched after a failed engine check" test ! -e "${T}/tamper-rt/verifix-rules.tar"

echo "# AC-2: the installed engine must report the pinned version"
# version_case <name> <stub body>: install_opengrep on a stub binary.
version_case() {
  local d
  d="$(mktemp -d "${T}/ver.XXXXXX")"
  printf '#!/bin/bash\n%s\n' "$2" > "${d}/opengrep"
  RUNNER_TEMP="${d}" bash -c 'source "$1"; install_opengrep "$2"' _ "${T}/fetch-lib.sh" "${d}/opengrep" > "${d}/log" 2>&1
  VER_RC=$?
  VER_LOG="${d}/log"
}
version_case good 'echo 1.33.1'
check "version 1.33.1 accepted (control)" test "${VER_RC}" -eq 0
version_case other 'echo 1.33.2'
expect_code "version 1.33.2 refused" opengrep_version_mismatch "${VER_LOG}" "${VER_RC}"
version_case suffix 'echo 1.33.1-dev'
expect_code "version with a suffix refused" opengrep_version_mismatch "${VER_LOG}" "${VER_RC}"
version_case failing 'echo 1.33.1; exit 1'
expect_code "failing --version refused" opengrep_version_failed "${VER_LOG}" "${VER_RC}"
mkdir -p "${T}/exists" && : > "${T}/exists/out.tar"
run_fetch "${T}/f8" rules "${rules_url}" "${rules_sha}" "${T}/exists/out.tar" 2097152
expect_code "an existing destination is refused" rules_dest_exists "${T}/f8.log" $?

echo "# AC-5: the exact entry and size limits"
# pad_to_entries <count>: a consistent bundle with exactly that many entries.
entries="$(tar -tf "${T}/rebuilt.tar" | wc -l)"
pad_to_entries() {
  local v i
  v="$(variant "n$1")"
  mkdir -p "${v}/fixtures/pad"
  for ((i = entries; i < $1; i++)); do : > "${v}/fixtures/pad/f${i}"; done
  make_bundle "${v}" "${T}/n$1.tar"
  run_extract "${T}/n$1.tar"
}
pad_to_entries 500
check "exactly 500 entries accepted" test "${EX_RC}" -eq 0
pad_to_entries 501
expect_code "501 entries refused" rules_archive_too_many_entries "${EX_LOG}" "${EX_RC}"
# One padding file, sized so that all entries add up to the wanted total.
v="$(variant total)"
: > "${v}/fixtures/pad.bin"
make_bundle "${v}" "${T}/total0.tar"
total0="$(tar -tvf "${T}/total0.tar" | awk '{ s += $3 } END { print s }')"
for want_total in 4194304 4194305; do
  truncate -s "$((want_total - total0))" "${v}/fixtures/pad.bin"
  make_bundle "${v}" "${T}/total.tar"
  run_extract "${T}/total.tar"
  if [[ "${want_total}" == 4194304 ]]; then
    check "exactly 4194304 bytes accepted" test "${EX_RC}" -eq 0
  else
    expect_code "4194305 bytes refused" rules_archive_too_large "${EX_LOG}" "${EX_RC}"
  fi
done
v="$(variant idxdup)"; jq '.rules += [.rules[0]]' "${base}/meta/rule-index.json" > "${v}/meta/rule-index.json"
make_bundle "${v}" "${T}/idxdup.tar"
run_extract "${T}/idxdup.tar"; expect_code "duplicate rule id in the index refused" rules_index_invalid "${EX_LOG}" "${EX_RC}"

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

echo "# Only items identical in every field are merged (owner decision 4)"
# Each variant differs from the base in one item field. engine is the sixth
# field and is the constant "opengrep". The matched text decides
# match_sha256; no text gives null.
jq -n '
  {check_id: "r.verifix-python-sql-format", path: "/r/a.py", start: {line: 5}, end: {line: 7}, extra: {lines: "x = 1"}} as $b
  | {version: "1.33.1", errors: [], results: [
      $b, $b,
      ($b | .check_id = "r.verifix-python-subprocess-shell"),
      ($b | .path = "/r/A.py"),
      ($b | .start.line = 6),
      ($b | .end.line = 8),
      ($b | .extra.lines = "x = 2"),
      ($b | del(.extra.lines)), ($b | .extra.lines = ""),
      $b]}' > "${T}/near.json"
mkdir -p "${T}/near-rt"
RUNNER_TEMP="${T}/near-rt" bash -c 'source "$1"; project_findings "$2" /r "$3" "$4"' _ "${T}/scan-lib.sh" \
  "${T}/near.json" "${base}/meta/rule-index.json" "${T}/near-out.json" > /dev/null 2>&1
h1="$(printf 'x = 1' | sha256sum | cut -d ' ' -f 1)"
h2="$(printf 'x = 2' | sha256sum | cut -d ' ' -f 1)"
check "near-duplicates are all kept, exact duplicates merged to one" jq -e --arg h1 "${h1}" --arg h2 "${h2}" '
  {engine: "opengrep", rule_id: "verifix-python-sql-format", path: "a.py", start_line: 5, end_line: 7, match_sha256: $h1} as $b
  | length == 7 and (sort == ([$b,
      ($b | .rule_id = "verifix-python-subprocess-shell"),
      ($b | .path = "A.py"),
      ($b | .start_line = 6),
      ($b | .end_line = 8),
      ($b | .match_sha256 = $h2),
      ($b | .match_sha256 = null)] | sort))' "${T}/near-out.json"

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
  RUNNER_TEMP="${d}" GITHUB_EVENT_PATH="${BD_EVENT:-${T}/ev/event.json}" ARTIFACT_NAME="verifix-results-1.json" \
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
# The nonce: refused unless the whole string has its exact form, and then the
# log is one fixed line and there is no body.
while IFS='|' read -r name change; do
  BD_EVENT="${T}/ev/changed.json"
  jq --arg n "${v_nonce}" ".client_payload.nonce = \$n | .client_payload |= (${change})" "${T}/ev/event.json" > "${BD_EVENT}"
  body_with "${good}"
  if [[ "${name}" == "in its exact form (control)" ]]; then
    check "nonce ${name}" test "${BD_RC}" -eq 0 -a "$(jq -r .nonce "${BD_OUT}")" == "${v_nonce}"
  elif [[ "${BD_RC}" -ne 0 && "$(cat "${BD_LOG}"; echo .)" == $'::error::verifix: nonce_invalid\n.' && ! -e "${BD_OUT}" ]]; then
    pass "nonce refused, and nothing of it printed: ${name}"
  else
    flunk "nonce refused: ${name} (exit ${BD_RC})"
  fi
done << 'CHANGES'
in its exact form (control)|.
one character short|.nonce |= .[1:]
one character more|.nonce |= "A" + .
another last character|.nonce |= .[:42] + "B"
a forbidden character|.nonce |= .[:10] + "+" + .[11:]
missing|del(.nonce)
null|.nonce = null
a number|.nonce = 7
empty|.nonce = ""
a list|.nonce |= [.]
a line end after it|.nonce += "\n"
a line end before it|.nonce |= "\n" + .
a NUL after it|.nonce += "\u0000"
a NUL inside it|.nonce |= .[:10] + "\u0000" + .[10:]
a command after a line end|.nonce += "\n::notice::VFXCANARY"
a command before it|.nonce |= "::notice::VFXCANARY\n" + .
CHANGES
BD_EVENT="${T}/ev/two.json"
cat "${T}/ev/event.json" "${T}/ev/event.json" > "${BD_EVENT}"
body_with "${good}"
expect_code "nonce refused: two JSON documents" nonce_invalid "${BD_LOG}" "${BD_RC}"
BD_EVENT=""
jq -c --slurpfile near "${T}/near-out.json" '.findings = $near[0]' "${good}" > "${T}/near-results.json"
body_with "${T}/near-results.json"
check "near-duplicates all reach the body" jq -e '.findings | length == 7' "${BD_OUT}"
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
bad "an extra field in the engine entry" '.engines[0].message = "x"'
bad "an unknown engine status" '.scan_status = "engine_error" | .findings = [] | .engines[0].status = "skipped"'
bad "a fractional line" '.findings[0].end_line = 9.5'
bad "a line end after a rule id" '.findings[0].rule_id += "\n"'
bad "a line end before a rule id" '.findings[0].rule_id |= "\n" + .'
bad "a line end after a match hash" '.findings[0].match_sha256 = "a" * 64 + "\n"'
bad "a line end before a match hash" '.findings[0].match_sha256 = "\n" + "a" * 64'

finish
