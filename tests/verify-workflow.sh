#!/usr/bin/env bash
# Tests for the verify.yml step scripts. Runs the exact run: text from
# .github/workflows/verify.yml (see lib.sh). Needs bash, jq, yq v4, coreutils,
# curl, git, openssl and python3. No network: most tests use a stub in place of
# curl, and one group runs the real curl against a TLS server on 127.0.0.1.
#
# The tests of single steps come first. "The whole job" then runs both jobs
# step by step (see job.sh), to show what follows from each failure: which one
# is reported, and which one fails the job. tests/verify-e2e.sh does the same
# with the real engines. In this file the scripts that set up the sandbox and run
# the tests of the repository are stand-ins, so no case changes the machine. That
# is checked too.
#
# In the tests of single steps the scripts run with a PATH that holds only the
# tools listed below, so a tool that this file does not know about fails the
# test. Each of them records
# its arguments and environment, except sleep: for the step scripts that is a
# stub which does not wait and records only its argument. The recorded text
# shows whether the nonce or the capability was on a command line or in an
# environment. Each step runs in its own empty directory, with HOME inside it,
# and must leave both empty.
# That sees only tools found through PATH, and only files that are still there
# at the end. So the first group reads the scripts themselves: every line that
# touches the two secrets or the event file is listed here. Nothing in a script
# gets around PATH, or the whole text of the script is pinned.
#
# Usage: bash tests/verify-workflow.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
# shellcheck source=tests/job.sh
source "${here}/job.sh"
wf="${repo}/.github/workflows/verify.yml"
T="$(mktemp -d)" || exit 1
server_pid=""
trap '[[ -z "${server_pid}" ]] || kill "${server_pid}" 2> /dev/null; chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
unset GITHUB_ENV GITHUB_OUTPUT GITHUB_EVENT_PATH ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
unset http_proxy https_proxy HTTPS_PROXY all_proxy ALL_PROXY
export LC_ALL=C

for id in platform validate fetch runner check commit apply engines regression results; do
  extract_step "${wf}" verify "${id}" "${T}/${id}.sh" || exit 1
done
for id in validate body send; do
  extract_step "${wf}" report "${id}" "${T}/report-${id}.sh" || exit 1
done
split_step "${T}/runner.sh" "${T}/runner-lib.sh" "${T}/runner-main.sh" || exit 1
split_step "${T}/fetch.sh" "${T}/fetch-lib.sh" "${T}/fetch-main.sh" || exit 1
url="$(yq '.jobs.verify.env.VERIFIX_BUNDLE_URL' "${wf}")"
max=1048576

# Two well-formed secrets: 43 characters, the last one from the allowed set.
nonce="Nq3-xV_9kLm2PzR7sTuWyB4cDeFgHiJ5aKbMnOpQrStA"
nonce="${nonce:0:42}A"
capability="-Cz8wXyV6uT_sRqP5oNmLkJ4iHgFeDcB3aZ2yX1wVu0"
capability="${capability:0:42}8"
job_id="ab111111-2222-4333-8444-5555555555ef"
commit="0123456789abcdef0123456789abcdef01234567"
printf '{"schema":1,"note":"VFXBODY_CANARY"}' > "${T}/body"
body_sha="$(sha256sum "${T}/body" | cut -d ' ' -f 1)"

# The tools the scripts may use. recorder: notes the call, then the real tool.
mkdir "${T}/bin"
cat > "${T}/recorder" << 'STUB'
#!/bin/bash
{ printf 'CALL %s\n' "${0##*/}"; printf '%s\0' "$@"; /usr/bin/env -0; } >> "${VFX_DIR}/record"
exec "/usr/bin/${0##*/}" "$@"
STUB
for tool in jq rm mv mkdir mktemp stat sha256sum cut; do cp "${T}/recorder" "${T}/bin/${tool}"; done
cat > "${T}/bin/sleep" << 'STUB'
#!/bin/bash
echo "$*" >> "${VFX_DIR}/sleeps"
STUB
cp -r "${T}/bin" "${T}/bin-real"
# Two more sets: for the runner bundle, and for the report job.
cp -r "${T}/bin" "${T}/bin-runner"
for tool in find tar chmod rmdir; do cp "${T}/recorder" "${T}/bin-runner/${tool}"; done
cp -r "${T}/bin" "${T}/bin-report"
for tool in find cmp grep tail tr head; do cp "${T}/recorder" "${T}/bin-report/${tool}"; done
# The curl stub. Call N does what line N of the plan says:
#   <status or none> <exit code> <body>
# A body is "-" for no file, a file name, "raw:" and a file name to ignore the
# size limit, or "link:" and a file name for a symlink. Like curl it applies
# --max-filesize (exit 63, partial file, status kept) and --fail (exit 22, no
# file). It prints a canary on stderr, as curl prints its errors.
cat > "${T}/bin/curl" << 'STUB'
#!/bin/bash
echo x >> "${VFX_DIR}/calls"
n="$(/usr/bin/wc -l < "${VFX_DIR}/calls")"
printf '%s\0' "$@" > "${VFX_DIR}/argv.${n}"
/usr/bin/env -0 > "${VFX_DIR}/env.${n}"
/usr/bin/cat > "${VFX_DIR}/stdin.${n}"
echo "VFXSTDERR_CANARY" >&2
out=""; max=0; fail=false
while (( $# )); do
  case "$1" in
    --output) out="$2" ;;
    --max-filesize) max="$2" ;;
    --fail) fail=true ;;
  esac
  shift
done
if [[ -e "${out}" || -L "${out}" ]]; then echo x >> "${VFX_DIR}/leftover"; fi
read -r status rc body < <(/usr/bin/sed -n "${n}p" "${VFX_DIR}/plan") || exit 99
case "${body}" in
  -) ;;
  raw:*) /usr/bin/cp "${body#raw:}" "${out}" ;;
  link:*) /usr/bin/ln -s "${body#link:}" "${out}" ;;
  *)
    if [[ "${fail}" == true && "${status}" =~ ^[45] ]]; then rc=22
    elif (( $(/usr/bin/stat -c %s "${body}") > max )); then /usr/bin/head -c "${max}" "${body}" > "${out}"; rc=63
    else /usr/bin/cp "${body}" "${out}"; fi ;;
esac
if [[ "${status}" != "none" ]]; then printf '%s' "${status}"; fi
exit "${rc}"
STUB
cp "${T}/bin/curl" "${T}/bin-runner/curl"
cp "${here}/fixtures/verify/curl-stub.sh" "${T}/bin-report/curl"
chmod 0755 "${T}"/bin*/*

# event <out> <jq program>: a repository_dispatch event, changed by <program>.
event() {
  jq -n --arg n "${nonce}" --arg c "${capability}" --arg j "${job_id}" --arg s "${commit}" --arg b "${body_sha}" '
    {action: "verifix-scan", branch: "main", client_payload: {schema_version: 2, kind: "verify", scan_job_id: $j,
     commit_sha: $s, language_profile: "python-3.12", nonce: $n, bundle_sha256: $b, bundle_capability: $c}}
    | '"$2" > "$1"
}

n=0
# new_case: a fresh directory D with the files the runner gives a step.
new_case() {
  n=$((n + 1))
  D="${T}/c${n}"
  mkdir -p "${D}/rt"
  : > "${D}/output"
  : > "${D}/env"
  : > "${D}/record"
  : > "${D}/sleeps"
  : > "${D}/calls"
}
# step <script> [NAME=value...]: runs it as a step. Sets RC. The log is D/log.
step() {
  local script="$1"
  shift
  rm -rf "${D}/cwd"
  mkdir -p "${D}/cwd/home"
  (
    cd "${D}/cwd" || exit 125
    export PATH="${T}/bin" HOME="${D}/cwd/home" VFX_DIR="${D}" RUNNER_TEMP="${D}/rt" GITHUB_OUTPUT="${D}/output" GITHUB_ENV="${D}/env" \
      GITHUB_EVENT_PATH="${D}/event.json" GITHUB_EVENT_NAME=repository_dispatch EVENT_ACTION=verifix-scan \
      RUNNER_ENV=github-hosted SCHEMA_VERSION=2 SCAN_JOB_ID="${job_id}" COMMIT_SHA="${commit}" \
      LANGUAGE_PROFILE=python-3.12 VERIFIX_BUNDLE_URL="${url}"
    # shellcheck disable=SC2163 # the arguments are NAME=value pairs.
    if (( $# )); then export "$@"; fi
    exec /bin/bash --noprofile --norc -eo pipefail "${script}"
  ) < /dev/null > "${D}/log" 2>&1
  RC=$?
  if [[ "$(cd "${D}/cwd" && find . -mindepth 1)" != "./home" ]]; then echo "${script##*/} in ${D##*/}" >> "${T}/dirty"; fi
}
# secrets_kept: apart from the event file, what curl read on stdin and the
# add-mask lines, no file of the case holds the nonce or the capability.
secrets_kept() {
  only_known 5 -xF -e "${D}/log:::add-mask::${nonce}" -e "${D}/log:::add-mask::${capability}" \
    -raF --exclude=event.json --exclude='stdin.*' --exclude='req.*' -e "${nonce}" -e "${capability}" "${D}"
}
show() { sed 's/^/#   /' "${D}/log" | head -n 12; }

echo "# The checks for leaked secrets see a leak (control)"
# sees_leaks <check> <directory> <known file> <secret>: the check reads the
# directory. It must fail for any other line with the secret, for very many of
# them, and when a file cannot be read. (Root can read that file, and then
# finds the secret in it.)
sees_leaks() {
  mkdir -p "$(dirname "$2/$3")"
  check "$1: passes without a secret" "$1"
  echo "::add-mask::$4" > "$2/$3"
  check "$1: passes with the mask command" "$1"
  echo "x $4 y" > "$2/leak"
  check "$1: one leaked line" refuses "$1"
  yes "x $4 y" | head -n 20000 > "$2/leak"
  check "$1: 20000 leaked lines" refuses "$1"
  echo "x $4 y" > "$2/leak"
  chmod 000 "$2/leak"
  check "$1: a file that cannot be read" refuses "$1"
  rm -rf "$2"
  check "$1: nothing to read" refuses "$1"
}
refuses() { ! "$@" 2> /dev/null; }
new_case; sees_leaks secrets_kept "${D}" log "${nonce}"
new_case; sees_leaks secrets_kept "${D}" log "${capability}"
JOB="${T}/leak"; sees_leaks job_secrets_kept "${JOB}" verify/log/validate "${JOB_NONCE}"
JOB="${T}/leak"; sees_leaks job_secrets_kept "${JOB}" verify/log/validate "${JOB_CAPABILITY}"
echo x > "${T}/one-line"
check "only_known: an error of the second grep" refuses only_known 2 -E '[' -F x "${T}/one-line"
check "absent: nothing found" absent -F y "${T}/one-line"
check "absent: a line found" refuses absent -F x "${T}/one-line"
check "absent: a missing file" refuses absent -F y "${T}/no-file"

echo "# What the scripts do with the nonce, the capability and the event file"
# code <script>: its lines without indentation, comments and empty lines.
code() { sed 's/^[[:space:]]*//' "$1" | grep -vE '^(#|$)'; }
# secret_lines <script>: the lines that name a secret or the event file.
secret_lines() { code "$1" | grep -iE 'nonce|capability|\$\{?event\b|EVENT_PATH'; }
# same_lines <name> <script>: compares them with the list on standard input. A
# new line there is a new use of a secret: review it, then add it to the list.
same_lines() {
  if diff <(secret_lines "$2") - > "${T}/diff"; then pass "$1"; else flunk "$1"; sed 's/^/#   /' "${T}/diff"; fi
}
same_lines "validate uses the secrets and the event only in the expected lines" "${T}/validate.sh" << 'LINES'
event="${GITHUB_EVENT_PATH:-}"
' "${event}" 2> /dev/null || true
unset nonce capability
nonce="$(payload_field nonce "${token_re}")"
capability="$(payload_field bundle_capability "${token_re}")"
if [[ -n "${nonce}" ]]; then echo "::add-mask::${nonce}"; fi
if [[ -n "${capability}" ]]; then echo "::add-mask::${capability}"; fi
"${event}" > /dev/null 2>&1 || fail "event_payload_invalid"
[[ -n "${nonce}" ]] || fail "nonce_invalid"
[[ -n "${capability}" ]] || fail "bundle_capability_invalid"
[[ "${nonce}" != "${capability}" ]] || fail "bundle_capability_equals_nonce"
unset nonce capability
jq -e -s '.[0].client_payload | keys == ["bundle_capability", "bundle_sha256", "commit_sha",
"kind", "language_profile", "nonce", "scan_job_id", "schema_version"]' \
"${event}" > /dev/null 2>&1 || fail "payload_fields_invalid"
"${event}" > /dev/null 2>&1 || fail "schema_version_invalid"
LINES
same_lines "fetch uses the capability and the event only in the expected lines" "${T}/fetch.sh" << 'LINES'
' "${GITHUB_EVENT_PATH:-}" 2> /dev/null || true
status="$(printf 'header = "Authorization: Bearer %s"\n' "${capability}" \
unset capability SSLKEYLOGFILE
capability="$(payload_field bundle_capability '[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]')"
[[ -n "${capability}" ]] || fail "bundle_capability_invalid"
unset capability
LINES
for id in platform runner check commit apply engines regression results; do
  same_lines "${id} names no secret and does not read the event" "${T}/${id}.sh" < /dev/null
done
same_lines "report's validate uses the event only in the expected lines" "${T}/report-validate.sh" << 'LINES'
' "${GITHUB_EVENT_PATH:-}" 2> /dev/null || true
"${GITHUB_EVENT_PATH:-}" > /dev/null 2>&1 || fail "schema_version_invalid"
LINES
same_lines "report's body uses the nonce and the event only in the expected lines" "${T}/report-body.sh" << 'LINES'
unset nonce
nonce="$(jq -r -s 'if length == 1 then .[0].client_payload.nonce else empty end
| strings | select(test("\\A[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]\\z"))' "${GITHUB_EVENT_PATH}" 2> /dev/null || true)"
[[ -n "${nonce}" ]] || fail "nonce_invalid"
echo "::add-mask::${nonce}"
unset nonce
EXPECTED_DIGEST="${expected_digest}" jq -c --slurpfile event "${GITHUB_EVENT_PATH}" '{
nonce: $event[0].client_payload.nonce,
LINES
# No tool by an absolute path, no device but /dev/null, no tracing, and none of
# the ways to export, rename or run a variable that the lists above would miss.
around='(^|[^A-Za-z0-9_}])/[A-Za-z]|\b(eval|exec|export|declare|typeset|readonly|source|command|builtin|enable|hash|coproc|env|set|mapfile|read)\b|PATH=|\$\{!'
for id in platform validate fetch runner report-validate; do
  check "${id} starts with set -euo pipefail" test "$(code "${T}/${id}.sh" | head -n 1)" == "set -euo pipefail"
  code "${T}/${id}.sh" | tail -n +2 | sed 's|/dev/null||g; s|"https://github[^"]*"||; s| /proc/uptime > | |' \
    | grep -vxF "local url_re='^https://github\.com/[A-Za-z0-9_.+/-]+\$'" | grep -E "${around}" > "${T}/around"
  check "${id} uses nothing that gets around the records" test ! -s "${T}/around"
done
for line in '/bin/true "${x}"' 'X=y /bin/true' '{ echo x > /dev/tcp/127.0.0.1/9; }' 'echo x > /tmp/y' 'set -x' 'export x' 'echo "${!x}"'; do
  check "that check sees: ${line}" grep -qE "${around}" <<< "${line}"
done
# The other steps start programs by a path or need words of that list, so their
# whole text is pinned, comments included. Review a change to one of these
# scripts line by line, then put its new hash here. tools and send are not in
# either list: release-check compares them with scan.yml.
while read -r id want; do
  check "${id} is the reviewed script" test "$(sha256sum <<< "$(< "${T}/${id}.sh")")" == "${want}  -"
done << 'HASHES'
check d8772bed7bd07f2bdfd543e6faa19d448c024d7227029cb800474564edd17314
commit 3f2333c5bf7a36994a2e2024cf71038e03bd72ef00f4b7165e7f93b5f84c90de
apply fcf7f2b7cdfd2f1a490b43d275a1e565626c101c135b8594b5890f2aa6e3e255
engines 8507b7aa5a184966bb1aae10252349c00d8ae58bfc0ed19d8c9b030d69ccfa1f
regression 80410c448fe8a3018414950a1e6a31fd4a4476062bdbedf9c42ec78910eb7d76
results 7f6c1fda4c0c169de553890c10d5291c7af0b8c755dbf0dd84291673d4048643
report-body cbf6d505b4419b961159baafdb97e2649d8af4ef908f02c6828d1479e29d2cb0
HASHES

echo "# Platform"
new_case
for combo in "Linux:ARM64" "macOS:ARM64" "Windows:X64" ":" "linux:x64"; do
  step "${T}/platform.sh" "RUNNER_OS=${combo%%:*}" "RUNNER_ARCH=${combo##*:}"
  expect_code "platform ${combo} refused" unsupported_runner_arch "${D}/log" "${RC}"
done
step "${T}/platform.sh" RUNNER_OS=Linux RUNNER_ARCH=X64
check "platform Linux:X64 accepted, with one fixed line" \
  test "${RC}" -eq 0 -a "$(cat "${D}/log")" == "verifix: runner is Linux X64"
now="$(cut -d . -f 1 /proc/uptime)"
start="$(cat "${D}/rt/verifix-job-start")"
check "the start of the job is the whole seconds of /proc/uptime" \
  bash -c '[[ "$1" =~ ^(0|[1-9][0-9]*)$ ]] && (( $1 <= $2 && $2 - $1 < 30 ))' _ "${start}" "${now}"
check "it is the only file" test "$(ls -A "${D}/rt")" == "verifix-job-start"
new_case
step "${T}/platform.sh" RUNNER_OS=macOS RUNNER_ARCH=X64
check "another platform leaves no start time" test -z "$(ls -A "${D}/rt")"
step "${T}/platform.sh" RUNNER_OS=Linux RUNNER_ARCH=X64 "RUNNER_TEMP=${D}/none"
check "a start time that cannot be written fails the step" test "${RC}" -ne 0

echo "# Validate: accepted"
# accepted <name> <jq program> [NAME=value...]: the log is exactly the two
# masks and one fixed line, and nothing is written anywhere.
accepted() {
  local name="$1" prog="$2"
  shift 2
  new_case
  event "${D}/event.json" "${prog}" || { flunk "${name}: no event"; return; }
  accepted_event "${name}" "$@"
}
# accepted_event: the same for an event file that is already there.
accepted_event() {
  local name="$1"
  shift
  step "${T}/validate.sh" "$@"
  printf '::add-mask::%s\n' "${nonce}" "${capability}" > "${D}/want"
  echo "verifix: payload and inputs valid" >> "${D}/want"
  if [[ "${RC}" -eq 0 && ! -s "${D}/output" && ! -s "${D}/env" && ! -s "${D}/sleeps" && -z "$(ls -A "${D}/rt")" ]] \
    && cmp -s "${D}/log" "${D}/want" && rm "${D}/want" && secrets_kept; then
    pass "${name}"
  else
    flunk "${name} (exit ${RC})"
    show
  fi
}
accepted "the payload Verifix sends" .
accepted "schema_version as text" '.client_payload.schema_version = "2"'
new_case; event "${D}/one" .; sed 's/"schema_version": 2,/"schema_version": 2.0,/' "${D}/one" > "${D}/event.json"; rm "${D}/one"
check "the next event has the number 2.0 (control)" grep -qF '"schema_version": 2.0,' "${D}/event.json"
accepted_event "schema_version 2.0, a number equal to 2"
accepted "names that are already exported stay out of every environment" . nonce=preset capability=preset
accepted "python-3.11" '.client_payload.language_profile = "python-3.11"' LANGUAGE_PROFILE=python-3.11
accepted "other event fields do not matter" '.sender = {login: "x"} | .nonce = "y"'
check "the recorder saw jq (control)" grep -qaxF "CALL jq" "${D}/record"
for last in A E I M Q U Y c g k o s w 0 4 8; do
  saved="${nonce}"
  nonce="${nonce:0:42}${last}"
  accepted "a nonce that ends with ${last}" .
  nonce="${saved}"
done

echo "# Validate: refused"
# refused <name> <code> <masks> <jq program> [NAME=value...]: the log is
# exactly the masks (n, c, both or none) and the error, so no payload value is
# printed, and the masks come first.
refused() {
  local name="$1" code="$2" masks="$3" prog="$4"
  shift 4
  new_case
  event "${D}/event.json" "${prog}" || { flunk "${name}: no event"; return; }
  refused_event "${name}" "${code}" "${masks}" "$@"
}
# refused_event: the same for an event file that is already there, or missing.
refused_event() {
  local name="$1" code="$2" masks="$3" want=""
  shift 3
  step "${T}/validate.sh" "$@"
  if [[ "${masks}" == *n* ]]; then want+="::add-mask::${nonce}"$'\n'; fi
  if [[ "${masks}" == *c* ]]; then want+="::add-mask::${capability}"$'\n'; fi
  want+="::error::verifix: ${code}"$'\n'
  if [[ "${RC}" -ne 0 && ! -s "${D}/output" && ! -s "${D}/env" && ! -s "${D}/sleeps" && -z "$(ls -A "${D}/rt")" ]] \
    && printf '%s' "${want}" | cmp -s - "${D}/log" && secrets_kept; then
    pass "${name}"
  else
    flunk "${name} (exit ${RC}, wanted ${code})"
    show
  fi
}
# A malformed event file, and a payload that is not an object.
new_case; refused_event "no event file" event_payload_invalid ""
new_case; : > "${D}/event.json"; refused_event "an empty event file" event_payload_invalid ""
new_case; echo '{"client_payload": VFX' > "${D}/event.json"; refused_event "an event that is not JSON" event_payload_invalid ""
new_case; event "${D}/one" .; cat "${D}/one" "${D}/one" > "${D}/event.json"; rm "${D}/one"
refused_event "two JSON documents" event_payload_invalid ""
new_case; mkdir "${D}/event.json"; refused_event "an event path that is a directory" event_payload_invalid ""
new_case; refused_event "no event path" event_payload_invalid "" GITHUB_EVENT_PATH=
refused "the event is an array" event_payload_invalid "" '[.]'
refused "no client_payload" event_payload_invalid "" 'del(.client_payload)'
for value in null '"x"' 7 '[1]' '[.client_payload]' '(.client_payload | tojson)'; do
  refused "client_payload is ${value}" event_payload_invalid "" ".client_payload = ${value}"
done

# Every field: missing, wrong type, and text around the right value.
# field|code|masks left
while IFS='|' read -r field code masks; do
  missing="payload_fields_invalid"
  if [[ "${masks}" != "nc" ]]; then missing="${code}"; fi
  refused "${field} missing" "${missing}" "${masks}" "del(.client_payload.${field})"
  refused "${field} in capitals as a key" "${missing}" "${masks}" \
    ".client_payload |= with_entries(if .key == \"${field}\" then .key |= ascii_upcase else . end)"
  for change in 'null' '7' 'true' '[.]' '{a: .}' '""' '. + "\n"' '"\n" + .' '. + "\r"' '. + " "' '" " + .' \
    '. + "\u0000"' '. + "\n::notice::VFXCANARY"' '"::notice::VFXCANARY\n" + .' '. + "%0A"' '. + .' '"VFXCANARY"'; do
    if [[ "${field}" == "schema_version" ]]; then
      refused "${field} is ${change} of text" "${code}" "${masks}" ".client_payload.${field} |= (tostring | ${change})"
    else
      refused "${field} is ${change}" "${code}" "${masks}" ".client_payload.${field} |= (${change})"
    fi
  done
done << 'FIELDS'
nonce|nonce_invalid|c
bundle_capability|bundle_capability_invalid|n
schema_version|schema_version_invalid|nc
kind|kind_invalid|nc
scan_job_id|scan_job_id_invalid|nc
commit_sha|commit_sha_invalid|nc
bundle_sha256|bundle_sha256_invalid|nc
language_profile|language_profile_invalid|nc
FIELDS
for value in 1 3 0 -2 2.5 20 true null '"1"' '"02"' '"2.0"' '" 2"' '"2 "' '[2]' '{"2": 2}'; do
  refused "schema_version ${value}" schema_version_invalid nc ".client_payload.schema_version = ${value}"
done
for value in scan VERIFY Verify verify2 verify- -verify; do
  refused "kind ${value}" kind_invalid nc ".client_payload.kind = \"${value}\""
done
# A letter after f, and a character or more too many. The input is the same.
while IFS='|' read -r field change; do
  new_case
  event "${D}/event.json" ".client_payload.${field} |= (${change})"
  value="$(jq -r ".client_payload.${field}" "${D}/event.json")"
  if [[ "${field}" == "bundle_sha256" ]]; then input=(); else input=("${field^^}=${value}"); fi
  refused_event "${field} changed: ${change}" "${field}_invalid" nc "${input[@]}"
done << 'CHANGES'
scan_job_id|"g" + .[1:]
scan_job_id|.[:9] + "z" + .[10:]
scan_job_id|.[:14] + "g" + .[15:]
scan_job_id|.[:19] + "g" + .[20:]
scan_job_id|.[:35] + "g"
scan_job_id|. + "0"
scan_job_id|"0" + .
scan_job_id|gsub("-"; "")
commit_sha|"g" + .[1:]
commit_sha|.[:39] + "z"
commit_sha|. + "0"
commit_sha|. + .[:24]
bundle_sha256|"g" + .[1:]
bundle_sha256|.[:63] + "z"
bundle_sha256|. + "0"
bundle_sha256|.[:40]
CHANGES
for value in python-3.10 python-3.13 python-3.14 python-3.1 python-3.112 python-3x12 Python-3.12 python-3 javascript-20 java-17; do
  refused "language_profile ${value}, as an input too" language_profile_invalid nc \
    ".client_payload.language_profile = \"${value}\"" "LANGUAGE_PROFILE=${value}"
done
for field in scan_job_id commit_sha bundle_sha256; do
  refused "${field} in capitals" "${field}_invalid" nc ".client_payload.${field} |= ascii_upcase"
  refused "${field} one character short" "${field}_invalid" nc ".client_payload.${field} |= .[1:]"
done
# The two secrets: length, alphabet and the last character.
for change in '.[1:]' '. + "A"' '.[:42] + "B"' '.[:42] + "="' '"+" + .[1:]' '"/" + .[1:]' '"\u00e9" + .[1:]'; do
  refused "nonce changed: ${change}" nonce_invalid c ".client_payload.nonce |= (${change})"
  refused "capability changed: ${change}" bundle_capability_invalid n ".client_payload.bundle_capability |= (${change})"
done
refused "both secrets malformed" nonce_invalid "" '.client_payload |= (.nonce = "VFXCANARY" | .bundle_capability = "VFXCANARY")'
refused "a malformed nonce in another event" nonce_invalid c '.client_payload.nonce = "x"' GITHUB_EVENT_NAME=push
refused "an extra field" payload_fields_invalid nc '.client_payload.extra = 1'
refused "an extra null field" payload_fields_invalid nc '.client_payload.extra = null'
refused "a field replaced by another" payload_fields_invalid nc '.client_payload |= (del(.kind) | .kinds = "verify")'
new_case
event "${D}/event.json" '.client_payload.bundle_capability = .client_payload.nonce'
step "${T}/validate.sh"
expect_code "a capability equal to the nonce" bundle_capability_equals_nonce "${D}/log" "${RC}"
# The event and the runner.
refused "another event" event_not_repository_dispatch nc . GITHUB_EVENT_NAME=workflow_dispatch
refused "no event name" event_not_repository_dispatch nc . GITHUB_EVENT_NAME=
refused "another event type" event_type_invalid nc . EVENT_ACTION=verifix-verify
refused "the event type in capitals" event_type_invalid nc . EVENT_ACTION=VERIFIX-SCAN
refused "a self-hosted runner" runner_not_github_hosted nc . RUNNER_ENV=self-hosted
refused "an OIDC request URL" verify_job_has_id_token_access nc . ACTIONS_ID_TOKEN_REQUEST_URL=https://x.invalid
refused "an OIDC request token" verify_job_has_id_token_access nc . ACTIONS_ID_TOKEN_REQUEST_TOKEN=x
# The four inputs against the event.
while IFS='|' read -r name other; do
  code="${name,,}_not_dispatched"
  refused "input ${name}: another valid value" "${code}" nc . "${name}=${other}"
  refused "input ${name}: empty" "${code}" nc . "${name}="
  for value in "${job_id}" "${commit}" python-3.12 2; do
    case "${name}:${value}" in
      SCAN_JOB_ID:ab*  | COMMIT_SHA:0123* | LANGUAGE_PROFILE:python* | SCHEMA_VERSION:2) ;;
      *) continue ;;
    esac
    refused "input ${name}: a final newline" "${code}" nc . "${name}=${value}"$'\n'
    refused "input ${name}: a leading space" "${code}" nc . "${name}= ${value}"
    if [[ "${value^^}" != "${value}" ]]; then
      refused "input ${name}: capitals" "${code}" nc . "${name}=${value^^}"
    fi
  done
done << INPUTS
SCHEMA_VERSION|1
SCAN_JOB_ID|cd111111-2222-4333-8444-5555555555ef
COMMIT_SHA|1123456789abcdef0123456789abcdef01234567
LANGUAGE_PROFILE|python-3.11
INPUTS
refused "input SCAN_JOB_ID: a pattern that matches the value" scan_job_id_not_dispatched nc . 'SCAN_JOB_ID=*'

echo "# Fetch: with a stub in place of curl"
# fetch <jq program for the event> <plan line>...: runs the whole step.
fetch() {
  local prog="$1"
  shift
  new_case
  event "${D}/event.json" "${prog}" || return 1
  printf '%s\n' "$@" > "${D}/plan"
  step "${T}/fetch.sh"
}
# Every line the step may print.
log_re='^(verifix: bundle fetch attempt [1-4]: HTTP ([0-9]{3}|unknown), curl exit [0-9]{1,3}'
log_re+='|verifix: fix bundle fetched, size and SHA-256 checked'
log_re+='|verifix: the bundle response has no body'
log_re+='|verifix: the bundle is empty or too large'
log_re+='|verifix: the bundle does not have the dispatched SHA-256'
log_re+='|::warning::verifix: bundle_fetch_failed)$'
# fetched <name> <status> <requests> <waits> [body file]: how the step ended.
# It exits 0 in both cases, its only output is the status, the log has only the
# lines above, and RUNNER_TEMP holds the checked file or nothing at all.
fetched() {
  local name="$1" status="$2" calls="$3" waits="$4" body="${5:-${T}/body}" problem=""
  [[ "${RC}" -eq 0 ]] || problem+=" exit ${RC};"
  [[ "$(cat "${D}/output")" == "status=${status}" ]] || problem+=" output;"
  [[ "$(wc -l < "${D}/calls")" -eq "${calls}" ]] || problem+=" $(wc -l < "${D}/calls") requests;"
  [[ "$(paste -sd ' ' "${D}/sleeps")" == "${waits}" ]] || problem+=" waits $(paste -sd ' ' "${D}/sleeps");"
  [[ ! -e "${D}/leftover" ]] || problem+=" a file from an earlier attempt;"
  [[ ! -s "${D}/env" ]] || problem+=" GITHUB_ENV;"
  if grep -qavE "${log_re}" "${D}/log"; then problem+=" log;"; fi
  secrets_kept || problem+=" a secret in a file;"
  if [[ "${status}" == "ok" ]]; then
    [[ "$(cd "${D}/rt" && find . -mindepth 1 -printf '%y %m %p\n' | sort)" \
      == $'d 700 ./verifix-bundle\nf 600 ./verifix-bundle/bundle.json' ]] || problem+=" files;"
    cmp -s "${body}" "${D}/rt/verifix-bundle/bundle.json" || problem+=" bytes;"
  else
    [[ -z "$(ls -A "${D}/rt")" ]] || problem+=" files left;"
  fi
  if [[ -z "${problem}" ]]; then
    pass "${name}"
  else
    flunk "${name}:${problem}"
    show
  fi
}
good="200 0 ${T}/body"
fetch . "${good}"
fetched "a bundle on the first attempt" ok 1 ""
printf 'header = "Authorization: Bearer %s"\n' "${capability}" > "${T}/config"
check "the capability is one config line on standard input" cmp "${T}/config" "${D}/stdin.1"
mapfile -d '' -t argv < "${D}/argv.1"
out_file=""
for i in "${!argv[@]}"; do
  if [[ "${argv[i]}" == "--output" ]]; then out_file="${argv[i + 1]}"; fi
done
want_argv=(--disable --config - --silent --fail --proto '=https' --tlsv1.2 --noproxy '*' --max-filesize "${max}" --connect-timeout 10
  --max-time 45 --data '' --header 'Content-Type:' --output "${out_file}" --write-out '%{http_code}'
  https://verifix-cb.protevixinfosec.com/v1/actions/bundle)
# No --location, --retry or --insecure is part of this: the list is exact.
check "curl gets exactly the expected arguments" \
  test "$(printf '%q ' "${argv[@]}")" == "$(printf '%q ' "${want_argv[@]}")"
check "the download goes to a work directory in RUNNER_TEMP" \
  bash -c '[[ "$1" == "$2"/rt/verifix-fetch.*/download ]]' _ "${out_file}" "${D}"
check "the capability and the nonce are in no process environment" \
  absent -aF -e "${nonce}" -e "${capability}" "${D}/env.1" "${D}/record"
new_case; event "${D}/event.json" .; echo "${good}" > "${D}/plan"
step "${T}/fetch.sh" capability=preset "SSLKEYLOGFILE=${D}/keys"
fetched "names that are already exported stay out of every environment" ok 1 ""
check "SSLKEYLOGFILE does not reach curl" absent -aF SSLKEYLOGFILE "${D}/env.1"

for first in "000 7 -" "404 0 ${T}/body" "500 0 ${T}/body" "502 0 ${T}/body" "503 0 ${T}/body" "599 0 ${T}/body"; do
  s="${first%% *}"
  fetch . "${first}" "${first}" "${first}" "${first}" "${good}"
  fetched "HTTP ${s} four times: no fifth attempt" bundle_fetch_failed 4 "2 5 8"
  fetch . "${first}" "${good}"
  fetched "HTTP ${s}, then a bundle" ok 2 "2"
done
fetch . "000 6 -" "404 0 ${T}/body" "${good}"
fetched "a bundle on the third attempt" ok 3 "2 5"
fetch . "404 0 ${T}/body" "000 28 -" "502 0 ${T}/body" "${good}"
fetched "a bundle on the fourth attempt" ok 4 "2 5 8"
check "the log has one line for each attempt" test "$(head -n 4 "${D}/log")" == \
  "$(printf 'verifix: bundle fetch attempt %s: HTTP %s, curl exit %s\n' 1 404 22 2 000 28 3 502 22 4 200 0)"
fetch . "000 56 raw:${T}/body" "${good}"
fetched "a partial file is removed before the next attempt" ok 2 "2"

for rc in 18 23 28 56 63 92; do
  fetch . "200 ${rc} raw:${T}/body" "${good}"
  fetched "HTTP 200 with curl exit ${rc}: not tried again" bundle_fetch_failed 1 ""
done
for s in 100 103 199 201 202 204 206 301 302 303 307 308 400 401 402 403 405 408 409 410 411 413 421 425 429 600 999; do
  fetch . "${s} 0 ${T}/body" "${good}"
  fetched "HTTP ${s}: not tried again" bundle_fetch_failed 1 ""
done
for s in none 0 2000 VFXCANARY; do
  fetch . "${s} 0 raw:${T}/body" "${good}"
  fetched "curl prints ${s} as the status: not tried again" bundle_fetch_failed 1 ""
done
fetch . "404 0 ${T}/body" "403 0 ${T}/body" "${good}"
fetched "a 403 after a 404 stops" bundle_fetch_failed 2 "2"
fetch . "502 0 ${T}/body" "200 18 raw:${T}/body" "${good}"
fetched "a cut 200 after a 502 stops" bundle_fetch_failed 2 "2"

echo "# Fetch: size and SHA-256"
head -c "${max}" /dev/zero > "${T}/exact"
head -c "$((max + 1))" /dev/zero > "${T}/over"
: > "${T}/empty"
# with_sha <file>: the jq program that dispatches this file's SHA-256.
with_sha() { echo ".client_payload.bundle_sha256 = \"$(sha256sum "$1" | cut -d ' ' -f 1)\""; }
fetch "$(with_sha "${T}/exact")" "200 0 ${T}/exact"
fetched "a bundle of exactly 1048576 bytes" ok 1 "" "${T}/exact"
fetch "$(with_sha "${T}/over")" "200 0 ${T}/over" "${good}"
fetched "1048577 bytes, stopped by curl" bundle_fetch_failed 1 ""
fetch "$(with_sha "${T}/over")" "200 0 raw:${T}/over" "${good}"
fetched "1048577 bytes that curl let through" bundle_fetch_failed 1 ""
check "the log says so" grep -qxF "verifix: the bundle is empty or too large" "${D}/log"
fetch "$(with_sha "${T}/empty")" "200 0 ${T}/empty" "${good}"
fetched "an empty body" bundle_fetch_failed 1 ""
fetch . "200 0 -" "${good}"
fetched "no file" bundle_fetch_failed 1 ""
fetch . "200 0 link:${T}/body" "${good}"
fetched "a link in place of the file" bundle_fetch_failed 1 ""
fetch "$(with_sha "${T}/empty")" "${good}"
fetched "another SHA-256" bundle_fetch_failed 1 ""
other() { if [[ "$1" == "0" ]]; then echo 1; else echo 0; fi; }
fetch ".client_payload.bundle_sha256 = \"${body_sha:0:63}$(other "${body_sha:63}")\"" "${good}"
fetched "a SHA-256 that differs only in its last character" bundle_fetch_failed 1 ""
fetch ".client_payload.bundle_sha256 = \"$(other "${body_sha:0:1}")${body_sha:1}\"" "${good}"
fetched "a SHA-256 that differs only in its first character" bundle_fetch_failed 1 ""
printf '%s\n' "$(cat "${T}/body")" > "${T}/newline"
fetch . "200 0 ${T}/newline" "${good}"
fetched "one more newline than dispatched" bundle_fetch_failed 1 ""
printf 'VFX not JSON \377\0' > "${T}/binary"
fetch "$(with_sha "${T}/binary")" "200 0 ${T}/binary"
fetched "the content is not parsed" ok 1 "" "${T}/binary"

echo "# Fetch: problems of the job itself fail the step, before any request"
# broken <name> <code>: the step failed with only this line.
broken() {
  if [[ "${RC}" -ne 0 && "$(cat "${D}/log")" == "::error::verifix: $2" && ! -s "${D}/calls" && ! -s "${D}/output" ]] \
    && secrets_kept; then
    pass "$1"
  else
    flunk "$1 (exit ${RC}, wanted $2)"
    show
  fi
}
for change in 'del(.bundle_capability)' '.bundle_capability += "\n"' '.bundle_capability = "VFXCANARY\" # "' '.bundle_capability = 1' \
  '.bundle_capability |= .[1:]' '.bundle_capability |= .[34:]' '.bundle_capability += "A"' '.bundle_capability |= "x" + .' \
  '.bundle_capability |= "\n" + .' '.bundle_capability |= "\" # " + .' '.bundle_capability |= .[:42] + "B"' \
  '.bundle_capability |= .[:42] + "9"' '.bundle_capability |= .[:42] + "_"' '.bundle_capability |= "+" + .[1:]'; do
  fetch ".client_payload |= (${change})" "${good}"
  broken "${change}" bundle_capability_invalid
done
for change in 'del(.bundle_sha256)' '.bundle_sha256 += "\n"' '.bundle_sha256 |= ascii_upcase' '.bundle_sha256 = 1' \
  '.bundle_sha256 |= .[1:]' '.bundle_sha256 += "0"' '.bundle_sha256 |= "0" + .' '.bundle_sha256 |= "g" + .[1:]' \
  '.bundle_sha256 |= .[:63] + "z"'; do
  fetch ".client_payload |= (${change})" "${good}"
  broken "${change}" bundle_sha256_invalid
done
new_case; event "${D}/one" .; cat "${D}/one" "${D}/one" > "${D}/event.json"; rm "${D}/one"
echo "${good}" > "${D}/plan"; step "${T}/fetch.sh"; broken "two JSON documents" bundle_capability_invalid
new_case; step "${T}/fetch.sh"; broken "no event file" bundle_capability_invalid
new_case; event "${D}/event.json" .; mkdir "${D}/rt/verifix-bundle"; step "${T}/fetch.sh"
broken "the destination exists" bundle_dest_exists
new_case; event "${D}/event.json" .; ln -s nowhere "${D}/rt/verifix-bundle"; step "${T}/fetch.sh"
broken "the destination is a dangling link" bundle_dest_exists
new_case; event "${D}/event.json" .; step "${T}/fetch.sh" "RUNNER_TEMP=${D}/none"
check "no RUNNER_TEMP directory fails with a fixed code" \
  bash -c '[[ "$1" -ne 0 && ! -s "$2/calls" ]] && grep -qxF "::error::verifix: bundle_workdir_failed" "$2/log"' _ "${RC}" "${D}"

echo "# Fetch: the real curl against a TLS server on 127.0.0.1"
# The server answers connection N with the bytes in resp.N, unchanged, and
# keeps the request as it arrived in req.N. No resp.N: it closes at once.
cat > "${T}/server.py" << 'SERVER'
import os, socket, ssl, sys
cert, key, port_file, current = sys.argv[1:]
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(cert, key)
listener = socket.create_server(("127.0.0.1", 0))
with open(port_file + ".new", "w") as f:
    f.write(str(listener.getsockname()[1]))
os.rename(port_file + ".new", port_file)
while True:
    raw, _ = listener.accept()
    raw.settimeout(10)
    with open(current) as f:
        case = f.read().strip()
    with open(case + "/connections", "a") as f:
        f.write("x\n")
    with open(case + "/connections") as f:
        n = len(f.readlines())
    try:
        conn = tls.wrap_socket(raw, server_side=True)
        data = b""
        while b"\r\n\r\n" not in data:
            part = conn.recv(65536)
            if not part:
                break
            data += part
        # Anything that comes after the header would be a body.
        conn.settimeout(0.3)
        try:
            data += conn.recv(65536)
        except (TimeoutError, ssl.SSLError):
            pass
        conn.settimeout(10)
        with open(f"{case}/req.{n}", "wb") as f:
            f.write(data)
        if os.path.exists(f"{case}/resp.{n}"):
            with open(f"{case}/resp.{n}", "rb") as f:
                conn.sendall(f.read())
        conn.unwrap()
    except (OSError, ValueError):
        pass
    raw.close()
SERVER
host="${url#https://}"
host="${host%%/*}"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=${host}" -addext "subjectAltName=DNS:${host}" \
  -keyout "${T}/key.pem" -out "${T}/cert.pem" 2> /dev/null || { echo "no test certificate"; exit 1; }
python3 -I "${T}/server.py" "${T}/cert.pem" "${T}/key.pem" "${T}/port" "${T}/current" 2> "${T}/server.log" &
server_pid=$!
for _ in $(seq 1 100); do [[ -s "${T}/port" ]] && break; sleep 0.1; done
[[ -s "${T}/port" ]] || { echo "the test server did not start"; cat "${T}/server.log"; exit 1; }
port="$(cat "${T}/port")"
# The wrapper only tells curl where the host is and which certificate to trust.
cat > "${T}/bin-real/curl" << 'STUB'
#!/bin/bash
echo x >> "${VFX_DIR}/calls"
{ printf 'CALL curl\n'; printf '%s\0' "$@"; /usr/bin/env -0; } >> "${VFX_DIR}/record"
if [[ -n "${VFX_CA}" ]]; then set -- "$@" --cacert "${VFX_CA}"; fi
exec /usr/bin/curl "$@" --connect-to "::127.0.0.1:${VFX_PORT}"
STUB
chmod 0755 "${T}/bin-real/curl"
# response <n> <header lines with \r\n> <body file>
response() { { printf '%b\r\n' "$2"; cat "$3"; } > "${D}/resp.$1"; }
length() { printf 'HTTP/1.1 200 OK\\r\\nContent-Length: %s\\r\\n' "$1"; }
real() {
  echo "${D}" > "${T}/current"
  step "${T}/fetch.sh" "PATH=${T}/bin-real" "VFX_CA=${T}/cert.pem" "VFX_PORT=${port}" "$@"
}
new_case; event "${D}/event.json" .; response 1 "$(length "$(stat -c %s "${T}/body")")" "${T}/body"; real
fetched "real curl: a bundle" ok 1 ""
tr -d '\r' < "${D}/req.1" > "${D}/req.text"
check "real curl: the request line" test "$(head -n 1 "${D}/req.text")" == "POST /v1/actions/bundle HTTP/1.1"
check "real curl: the Authorization header, once" \
  test "$(grep -i '^authorization:' "${D}/req.text")" == "Authorization: Bearer ${capability}"
check "real curl: Content-Length is 0" test "$(grep -i '^content-length:' "${D}/req.text")" == "Content-Length: 0"
check "real curl: no other header than Host, User-Agent and Accept" \
  test "$(sed -n '2,/^$/s/:.*//p' "${D}/req.text" | sort | paste -sd ' ')" == "Accept Authorization Content-Length Host User-Agent"
check "real curl: nothing after the header" test "$(tail -c 4 "${D}/req.1" | od -An -tx1 | tr -d ' ')" == "0d0a0d0a"

not_found='HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n'
new_case; event "${D}/event.json" .; response 1 "${not_found}" /dev/null
response 3 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n' /dev/null
response 4 "$(length "$(stat -c %s "${T}/body")")" "${T}/body"; real
fetched "real curl: a 404, a closed connection, a 502, then a bundle" ok 4 "2 5 8"
check "real curl: a closed connection counts as no status" grep -qE 'attempt 2: HTTP 000, curl exit [1-9]' "${D}/log"
new_case; event "${D}/event.json" .
response 1 "HTTP/1.1 307 Temporary Redirect\r\nLocation: ${url}/other\r\nContent-Length: 0\r\n" /dev/null
response 2 "$(length "$(stat -c %s "${T}/body")")" "${T}/body"; real
fetched "real curl: a redirect is not followed" bundle_fetch_failed 1 ""
check "real curl: one connection for a redirect" test "$(wc -l < "${D}/connections")" -eq 1
new_case; event "${D}/event.json" .; response 1 'HTTP/1.1 103 Early Hints\r\n' /dev/null
response 2 "$(length "$(stat -c %s "${T}/body")")" "${T}/body"; real
fetched "real curl: an interim 103 and nothing after it is not tried again" bundle_fetch_failed 1 ""
new_case; event "${D}/event.json" .; response 1 "$(length "$(stat -c %s "${T}/body")")" "${T}/body"
real "SSLKEYLOGFILE=${D}/keys" https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
fetched "real curl: proxy variables are not used" ok 1 ""
check "real curl: no TLS key log" test ! -e "${D}/keys"
new_case; event "${D}/event.json" .; response 1 "$(length 5000)" "${T}/body"; real
fetched "real curl: a cut transfer is not tried again" bundle_fetch_failed 1 ""
new_case; event "${D}/event.json" "$(with_sha "${T}/exact")"; response 1 "$(length "${max}")" "${T}/exact"; real
fetched "real curl: exactly 1048576 bytes" ok 1 "" "${T}/exact"
new_case; event "${D}/event.json" "$(with_sha "${T}/over")"; response 1 "$(length "$((max + 1))")" "${T}/over"; real
fetched "real curl: 1048577 bytes, announced" bundle_fetch_failed 1 ""
new_case; event "${D}/event.json" "$(with_sha "${T}/over")"
response 1 'HTTP/1.1 200 OK\r\nConnection: close\r\n' "${T}/over"; real
fetched "real curl: 1048577 bytes, not announced" bundle_fetch_failed 1 ""
new_case; event "${D}/event.json" .; real VFX_CA=
fetched "real curl: a certificate that is not trusted" bundle_fetch_failed 4 "2 5 8"
check "real curl: no request was sent to it" bash -c '! ls "$1"/req.* 2> /dev/null' _ "${D}"
new_case; event "${D}/event.json" .; real "VERIFIX_BUNDLE_URL=http://${host}/v1/actions/bundle"
fetched "real curl: plain http is refused" bundle_fetch_failed 4 "2 5 8"
check "real curl: no connection was made" test ! -e "${D}/connections"

echo "# The runner bundle"
bash "${repo}/runner-bundle/build.sh" "${T}/runner.tar" > "${T}/build.log" 2>&1 || { cat "${T}/build.log"; exit 1; }
pin="$(grep -oE '^  "[0-9a-f]{64}"' "${T}/runner-main.sh" | tr -d ' "')"
check "the pin is the hash of the bundle that this repository builds" \
  test "$(sha256sum "${T}/runner.tar" | cut -d ' ' -f 1)" == "${pin}"
# runner <plan line>: the whole step.
runner() {
  new_case
  printf '%s\n' "$@" > "${D}/plan"
  step "${T}/runner.sh" "PATH=${T}/bin-runner"
}
# no_runner <name> <code>: the step failed with this code and unpacked nothing.
no_runner() {
  if [[ -e "${D}/rt/verifix-runner" ]] || grep -qaF "CALL tar" "${D}/record"; then
    flunk "$1: something was unpacked"
  else
    expect_code "$1" "$2" "${D}/log" "${RC}"
  fi
}
runner "none 0 ${T}/runner.tar"
check "the published bundle is accepted" test "${RC}" -eq 0 -a "$(cat "${D}/log")" == $'VFXSTDERR_CANARY\nverifix: runner bundle verified'
if [[ "${RC}" -ne 0 ]]; then show; fi
bash -c 'cd "$1" && find . -type f | sort' _ "${D}/rt/verifix-runner" > "${T}/unpacked"
check "it has exactly the files of build.sh" test "$(cat "${T}/unpacked")" == \
  "$(sed -n '/^FILES=(/,/^)/p' "${repo}/runner-bundle/build.sh" | sed '1d;$d;s|^ *|./|' | sort)"
same=yes
while IFS= read -r f; do cmp -s "${D}/rt/verifix-runner/${f}" "${repo}/${f}" || same=no; done < "${T}/unpacked"
check "each file is the one of this repository" test "${same}" == yes
check "the recorder saw tar (control)" grep -qaF "CALL tar" "${D}/record"
check "nothing in it can be written" test -z "$(find "${D}/rt/verifix-runner" -perm /222 -print -quit)"
mapfile -d '' -t argv < "${D}/argv.1"
check "the URL is the release asset" test "${argv[-1]}" == \
  "https://github.com/Protevix-Infosec/verifix-actions/releases/download/runner-0.2.0/verifix-runner-0.2.0.tar"
check "the download has a size limit, and TLS on every redirect" bash -c \
  '[[ " $1 " == *" --max-filesize 1048576 "* && " $1 " == *" --proto =https --proto-redir =https --tlsv1.2 "* ]]' _ "${argv[*]}"
cp "${T}/runner.tar" "${T}/changed.tar"
printf 'x' | dd of="${T}/changed.tar" bs=1 seek=600 conv=notrunc 2> /dev/null
runner "none 0 ${T}/changed.tar"; no_runner "one byte changed" runner_hash_mismatch
head -c 1000 "${T}/runner.tar" > "${T}/cut.tar"
runner "none 0 ${T}/cut.tar"; no_runner "a cut file" runner_hash_mismatch
runner "none 0 ${T}/empty"; no_runner "an empty file" runner_hash_mismatch
runner "none 22 -"; no_runner "a failed download" runner_download_failed
runner "none 0 -"; no_runner "no file" runner_download_failed
runner "none 0 link:${T}/runner.tar"; no_runner "a link in place of the file" runner_download_failed
runner "none 0 raw:${T}/exact"; no_runner "exactly 1048576 bytes of something else" runner_hash_mismatch
runner "none 0 ${T}/over"; no_runner "1048577 bytes, stopped by curl" runner_download_failed
runner "none 0 raw:${T}/over"; no_runner "1048577 bytes that curl let through" runner_too_large
new_case; echo "none 0 ${T}/runner.tar" > "${D}/plan"; : > "${D}/rt/verifix-runner.tar"
step "${T}/runner.sh" "PATH=${T}/bin-runner"; no_runner "the file is already there" runner_dest_exists
new_case; echo "none 0 ${T}/runner.tar" > "${D}/plan"; mkdir "${D}/rt/verifix-runner"
step "${T}/runner.sh" "PATH=${T}/bin-runner"
expect_code "the directory is already there" runner_dest_exists "${D}/log" "${RC}"
# unpack <tar>: the function alone, for archives that the pin would refuse.
unpack() {
  new_case
  printf 'source "%s"\nextract_runner "%s" "%s"\n' "${T}/runner-lib.sh" "$1" "${D}/rt/verifix-runner" > "${D}/unpack.sh"
  step "${D}/unpack.sh" "PATH=${T}/bin-runner"
}
mkdir -p "${T}/tree/verify"
ln -s /etc/passwd "${T}/tree/verify/link"
echo x > "${T}/tree/verify/verify.sh"
tar -C "${T}/tree" -cf "${T}/link.tar" verify
unpack "${T}/link.tar"; expect_code "an archive with a link" runner_archive_entry_type "${D}/log" "${RC}"
rm "${T}/tree/verify/link" "${T}/tree/verify/verify.sh"
tar -C "${T}/tree" -cf "${T}/none.tar" verify
unpack "${T}/none.tar"; expect_code "an archive without verify.sh" runner_archive_layout "${D}/log" "${RC}"
unpack "${T}/body"; expect_code "a file that is no archive" runner_archive_extract "${D}/log" "${RC}"

echo "# The stages of verify.sh: what a step makes of them"
# stage <step> <text of a verify.sh>: the step with that script in the bundle.
stage() {
  new_case
  mkdir -p "${D}/rt/verifix-runner/verify" "${D}/rt/verifix-verify" "${D}/rt/verifix-out"
  printf 'state="${RUNNER_TEMP}/verifix-verify"\nout="${RUNNER_TEMP}/verifix-out"\necho "stage $*"\n%s\n' "$2" \
    > "${D}/rt/verifix-runner/verify/verify.sh"
  step "${T}/$1.sh" "PATH=${T}/bin:/usr/bin:/bin" GITHUB_RUN_ATTEMPT=3 "BUNDLE_SHA256=${body_sha}"
}
for pair in check:checked apply:applied; do
  id="${pair%:*}"
  marker="${pair#*:}"
  stage "${id}" "echo ok > \"\${state}/${marker}\""
  check "${id}: ${marker} means ok" test "${RC}:$(cat "${D}/output"):$(cat "${D}/log")" == "0:status=ok:stage ${id}"
  for script in 'true' 'echo x > "${state}/failure"' "echo ok > \"\${state}/${marker}\"; echo x > \"\${state}/failure\"" \
    "mkdir \"\${state}/${marker}\""; do
    stage "${id}" "${script}"
    check "${id}: failed after: ${script}" test "${RC}:$(cat "${D}/output")" == "0:status=failed"
  done
  stage "${id}" "echo ok > \"\${state}/${marker}\"; exit 1"
  check "${id}: a fault of the script fails the step, without a status" test "${RC}:$(cat "${D}/output")" == "1:"
done
stage engines true
check "engines: it runs the stages engines and sandbox, and has no output" \
  test "${RC}:$(cat "${D}/output"):$(sort "${D}/log")" == $'0::stage engines\nstage sandbox'
# sandbox ends only when engines has started, and says so half a second later.
stage engines 'if [[ "$1" == engines ]]; then : > "${state}/started"; exit; fi
for _ in $(seq 100); do if [[ -e "${state}/started" ]]; then /usr/bin/sleep 0.5; : > "${state}/both"; exit; fi; /usr/bin/sleep 0.1; done'
check "engines: the two run at the same time, and the step waits for sandbox" test "${RC}" -eq 0 -a -e "${D}/rt/verifix-verify/both"
for name in engines sandbox; do
  stage engines "if [[ \"\$1\" == ${name} ]]; then exit 1; fi"
  check "engines: a fault of the stage ${name} fails the step" test "${RC}:$(cat "${D}/output")" == "1:"
done
stage regression true
check "regression: no output" test "${RC}:$(cat "${D}/output"):$(cat "${D}/log")" == "0::stage regression"
stage regression 'exit 1'
check "regression: a fault of the script fails the step" test "${RC}" -eq 1
name=verifix-results-3.json
stage results "echo x > \"\${out}/${name}\""
check "results: it asks for the result of the regression run" test "${RC}:$(cat "${D}/log")" == "0:stage results regression"
# results_of <size>: a results file of this size.
results_of() { stage results "truncate -s $1 \"\${out}/${name}\""; }
for size in 1 2097152; do
  results_of "${size}"
  check "results: ${size} bytes are accepted" test "${RC}:$(cat "${D}/output")" == "0:artifact_name=${name}"
done
for size in 0 2097153; do
  results_of "${size}"
  expect_code "results: ${size} bytes are refused" results_size_invalid "${D}/log" "${RC}"
  check "results: no artifact name then" test ! -s "${D}/output"
done
stage results true; expect_code "results: no file" results_missing "${D}/log" "${RC}"
stage results "echo x > \"\${out}/x\"; ln -s x \"\${out}/${name}\""
expect_code "results: a link in place of the file" results_missing "${D}/log" "${RC}"
stage results "echo x > \"\${out}/verifix-results-1.json\""
expect_code "results: the file of another attempt" results_missing "${D}/log" "${RC}"
stage results "echo x > \"\${out}/${name}\"; exit 1"
check "results: a fault of the script fails the step" test "${RC}:$(cat "${D}/output")" == "1:"

echo "# The commit and the size caps"
mkdir "${T}/seed"
echo x > "${T}/seed/a.txt"
git -c init.defaultBranch=main init -q "${T}/seed"
git -C "${T}/seed" add -A
git -C "${T}/seed" -c user.name=x -c user.email=x@example.invalid commit -q -m x
seed="$(git -C "${T}/seed" rev-parse HEAD)"
# tree: a new case with that repository as the checkout, in W.
tree() { new_case; W="${D}/ws"; mkdir "${W}"; cp -r "${T}/seed" "${W}/original"; }
# commit_step [NAME=value...]: this step reads the checkout from its directory.
commit_step() {
  (cd "${W}" && env PATH=/usr/bin:/bin "COMMIT_SHA=${seed}" "$@" bash --noprofile --norc -eo pipefail "${T}/commit.sh") > "${D}/log" 2>&1
  RC=$?
}
bytes() { du -s -b --exclude=.git "${W}/original" | cut -f 1; }
tree; commit_step
check "the dispatched commit is accepted" \
  test "${RC}" -eq 0 -a "$(cat "${D}/log")" == "verifix: commit verified, 1 files, $(bytes) bytes"
commit_step "COMMIT_SHA=${commit}"; expect_code "another commit" checkout_head_mismatch "${D}/log" "${RC}"
rm -rf "${W}/original"; commit_step
check "no checkout fails the step" test "${RC}" -ne 0
tree; (cd "${W}/original" && mkdir d && seq 9998 | sed 's|^|d/|' | xargs touch && ln -s nowhere d/link)
commit_step; check "10000 files are accepted, links and empty files count" test "${RC}" -eq 0
touch "${W}/original/one-more"; commit_step
expect_code "10001 files" unsupported_too_many_files "${D}/log" "${RC}"
tree; : > "${W}/original/big"; truncate -s "$((200000000 - $(bytes)))" "${W}/original/big"
check "the next tree has 200000000 bytes (control)" test "$(bytes)" -eq 200000000
commit_step; check "200000000 bytes are accepted" test "${RC}" -eq 0
truncate -s +1 "${W}/original/big"; commit_step
expect_code "200000001 bytes" unsupported_too_large "${D}/log" "${RC}"
scan_caps="$(yq '.jobs.scan.steps[].run' "${repo}/.github/workflows/scan.yml" | grep -E '^max_(files|bytes)=')"
check "the caps are those of scan.yml" test "$(grep -E '^max_(files|bytes)=' "${T}/commit.sh")" == "${scan_caps}"
check "the caps are those of the fix bundle's tree" test "${scan_caps}" == \
  "$(jq -r '"max_files=\(.tree_files)\nmax_bytes=\(.tree_bytes)"' "${repo}/verify/bundle/limits.json")"
check "scan.yml counts them in the same way" test "$(grep -E '^(files|bytes)=' "${T}/commit.sh")" == \
  "$(yq '.jobs.scan.steps[].run' "${repo}/.github/workflows/scan.yml" | grep -E '^(files|bytes)="\$\((find|du) ' | sed 's/\bsrc\b/original/g')"

echo "# The whole job: what is reported, and what fails the job"
JOB_ORIGIN="${T}/origin"
mkdir -p "${JOB_ORIGIN}/pkg"
printf 'import db\n\n\ndef run(x):\n    db.run(x)\n' > "${JOB_ORIGIN}/a.py"
echo 'y = 1' > "${JOB_ORIGIN}/pkg/b.py"
echo 'z = 1' > "${JOB_ORIGIN}/VFXCANARY.py"
git -c init.defaultBranch=main init -q "${JOB_ORIGIN}"
git -C "${JOB_ORIGIN}" config uploadpack.allowAnySHA1InWant true
git -C "${JOB_ORIGIN}" add -A
git -C "${JOB_ORIGIN}" -c user.name=x -c user.email=x@example.invalid commit -q -m x
head_sha="$(git -C "${JOB_ORIGIN}" rev-parse HEAD)"
sed 's/run(x)$/run("?", x)/' "${JOB_ORIGIN}/a.py" > "${T}/fixed.py"
fix_bundle "${JOB_ORIGIN}" a.py "${T}/fixed.py" none "${T}/fix.none"
fix_bundle "${JOB_ORIGIN}" a.py "${T}/fixed.py" bandit "${T}/fix.bandit"
# In place of the step tools: an engine that is a stub, and the ids of the rules.
cat > "${T}/tools.sh" << 'STUB'
mkdir -p "${RUNNER_TEMP}/verifix-engine" "${RUNNER_TEMP}/verifix-rules/rules" "${RUNNER_TEMP}/verifix-rules/meta"
cp "VFXHERE/fixtures/verify/opengrep-stub.sh" "${RUNNER_TEMP}/verifix-engine/opengrep"
chmod 0755 "${RUNNER_TEMP}/verifix-engine/opengrep"
cp "${VFX_NET}/mode" "${RUNNER_TEMP}/verifix-engine/mode"
echo '{"rules":[{"id":"verifix-python-sql-format"},{"id":"python_exec_rule-subprocess-popen-shell-true"}]}' \
  > "${RUNNER_TEMP}/verifix-rules/meta/rule-index.json"
STUB
sed -i "s|VFXHERE|${here}|" "${T}/tools.sh"
# machine: what the setup of the real sandbox would leave.
machine() {
  ls -d /srv/vfx 2> /dev/null
  getent passwd vfxtest
  cat /proc/sys/kernel/core_pattern
}
machine > "${T}/machine.before"
n_job=0
# job <engine mode> <bundle> [jq program for the event]: a new job.
job() {
  n_job=$((n_job + 1))
  new_job "${T}/job${n_job}" || exit 1
  cp "${T}/runner.tar" "${JOB}/net/files/verifix-runner-0.2.0.tar"
  echo "$1" > "${JOB}/net/mode"
  REPLACE[tools]="${T}/tools.sh"
  job_event "${head_sha}" "$2" "${3:-.}"
}
early="platform validate fetch runner"
checked="${early} check tools checkout commit apply"
whole="${checked} engines regression results upload"
# reports <name> <steps that run> <jq condition on the body>: the verify job
# succeeds after exactly these steps, and report sends a body like this.
reports() {
  local ran
  run_job verify
  ran="${RAN}"
  if [[ -n "${FAILED}" ]]; then flunk "$1: verify failed in ${FAILED}"; show_job; return; fi
  run_job report
  if [[ "${ran}" == "$2" && -z "${FAILED}" && "$(wc -l < "${JOB}/net/callback.calls")" -eq 1 ]] \
    && body_agrees "${JOB}/net/callback.body.1" && jq -e "$3" "${JOB}/net/callback.body.1" > /dev/null \
    && job_secrets_kept && absent -r VFXCANARY "${JOB}/net/callback.body.1" "${JOB}"/*/log; then
    pass "$1"
  else
    flunk "$1 (ran ${ran}; report failed ${FAILED})"
    show_job
    jq -c . "${JOB}/net/callback.body.1" 2> /dev/null | sed 's/^/#   /'
  fi
}
not_run='.verify_status == "failed" and [.engines[].status] == ["not_run", "not_run"]'
job clean "${T}/fix.none"
reports "a fix that applies, and an engine that finds nothing" "${whole}" \
  '.verify_status == "ok" and [.engines[].status] == ["ok", "not_run"]
   and .rescan.files == [{path: "a.py", status: "scanned", results: []}]
   and .regression == {status: "passed", passed: 3, failed: 0, skipped: 1}'
check "the engine read the patched tree" cmp "${JOB}/verify/ws/patched/a.py" "${T}/fixed.py"
check "the sandbox is set up and probed once" test "$(paste -sd ' ' "${JOB}/net/sandbox.calls")" == "setup probe"
# regression_arguments <profile>: the first four of regression.sh are the right ones.
regression_arguments() {
  [[ "$(head -n 4 "${JOB}/net/regression.argv" | paste -sd ' ')" == \
    "${JOB}/verify/ws/original ${JOB}/verify/ws/patched ${JOB}/verify/rt/verifix-verify/covered.json $1" ]]
}
check "the regression run gets both trees, the covered files and the language profile" regression_arguments python-3.12
check "the log line of the tag gate" test "$(cat "${JOB}/verify/log/results")" == "verifix: verify ok, opengrep ok, bandit not_run, regression passed"
job clean "${T}/fix.none" '.client_payload.language_profile = "python-3.11"'
reports "the language profile python-3.11" "${whole}" '.regression.status == "passed"'
check "the regression run gets the dispatched language profile" regression_arguments python-3.11
job findings "${T}/fix.none"
reports "a fix that leaves findings" "${whole}" '.engines[0].status == "ok" and (.rescan.files[0].results | length) == 2'
echo 'y = 2' > "${T}/fixed-b.py"
fix_bundle "${JOB_ORIGIN}" pkg/b.py "${T}/fixed-b.py" none "${T}/fix.b"
job not-scanned "${T}/fix.b"
reports "a covered file that the engine does not list is reported as not scanned" "${whole}" \
  '.rescan.files == [{path: "pkg/b.py", status: "not_scanned", results: []}]'
for case in "crash error" "other-version error" "warning incomplete"; do
  job "${case% *}" "${T}/fix.none"
  reports "an engine with the mode ${case% *} is reported, never as clean" "${whole}" \
    ".engines[0].status == \"${case#* }\" and all(.rescan.files[]; .status == \"not_scanned\")"
done
job clean "${T}/fix.none"; rm "${JOB}/net/bundle"
reports "a bundle that does not arrive" "${early} results upload" "${not_run} and .failure_code == \"bundle_fetch_failed\""
job clean "${T}/fix.none" '.client_payload.bundle_sha256 = "0" * 64'
reports "a bundle that is not the dispatched one" "${early} results upload" "${not_run} and .failure_code == \"bundle_fetch_failed\""
job clean "${T}/body"
reports "a bundle that breaks the format" "${early} check results upload" "${not_run} and .failure_code == \"bundle_rejected\""
jq -c '.commit_sha = "f" * 40' "${T}/fix.none" > "${T}/fix.commit"
job clean "${T}/fix.commit"
reports "a bundle for another commit" "${early} check results upload" "${not_run} and .failure_code == \"bundle_rejected\""
jq -c '.source_files[0].blob_sha = "f" * 40' "${T}/fix.none" > "${T}/fix.blob"
job clean "${T}/fix.blob"
reports "a bundle for another version of a file" "${checked} results upload" "${not_run} and .failure_code == \"apply_failed\""
jq -c '.source_files[0].path = "gone.py" | .covered_files = ["gone.py"]' "${T}/fix.none" > "${T}/fix.gone"
job clean "${T}/fix.gone"
reports "a bundle for a file that is not there" "${checked} results upload" "${not_run} and .failure_code == \"apply_failed\""
check "after a failed apply neither the sandbox nor the regression run starts" test ! -e "${JOB}/net/sandbox.calls" -a ! -e "${JOB}/net/regression.argv"
# Each end of the regression run is reported next to the findings of an engine.
found='.engines[0].status == "ok" and (.rescan.files[0].results | length) == 2'
while IFS= read -r result; do
  job findings "${T}/fix.none"
  echo "${result}" > "${JOB}/net/regression.result"
  reports "findings, and the regression run: ${result}" "${whole}" "${found} and .regression == ${result}"
done << 'RESULTS'
{"status":"passed","passed":1,"failed":0,"skipped":0}
{"status":"failed","passed":1,"failed":1,"skipped":0}
{"status":"baseline_failed","passed":2,"failed":1,"skipped":0}
{"status":"flaky","passed":2,"failed":1,"skipped":0}
{"status":"no_tests","passed":0,"failed":0,"skipped":2}
{"status":"timeout","passed":null,"failed":null,"skipped":null}
{"status":"output_capped","passed":null,"failed":null,"skipped":null}
{"status":"isolation_failed","passed":null,"failed":null,"skipped":null}
{"status":"setup_error","passed":null,"failed":null,"skipped":null}
RESULTS
no_counts='passed: null, failed: null, skipped: null'
job findings "${T}/fix.none"
echo '{"status":"passed","passed":0,"failed":1,"skipped":0}' > "${JOB}/net/regression.result"
reports "a result of the regression run that contradicts itself is no pass" "${whole}" \
  "${found} and .regression == {status: \"setup_error\", ${no_counts}}"
# not_started <name> <status>: the engines are reported, and regression.sh never ran.
not_started() {
  reports "$1" "${whole}" "${found} and .regression == {status: \"$2\", ${no_counts}}"
  check "$1: the regression run does not start" test ! -e "${JOB}/net/regression.argv"
}
job findings "${T}/fix.none"
printf 'echo "verifix: sandbox check failed: unix_socket"\necho "::error::verifix: isolation_failed"\nexit 1\n' > "${JOB}/net/sandbox.probe"
not_started "a failed check of the sandbox" isolation_failed
job findings "${T}/fix.none"
echo 'exit 7' > "${JOB}/net/sandbox.setup"
not_started "a setup of the sandbox that ends without a word" setup_error
# As if the engines had ended too late. A limit of the bundle is raised, because a
# new machine has not run long enough for a start time that is long ago.
job findings "${T}/fix.none"
before_regression() {
  local limits="${JOB}/verify/rt/verifix-runner/verify/sandbox/limits.json"
  # The folder is read-only, so the file is written in place.
  jq '.install_seconds = 1300' "${limits}" > "${T}/limits.json" && chmod u+w "${limits}" && cp "${T}/limits.json" "${limits}"
}
not_started "engines that end too late for an install" timeout
check "engines that end too late for an install: the sandbox was ready (control)" grep -qxF "verifix: sandbox ready" "${JOB}/verify/log/engines"
unset -f before_regression
# No time left: both engines are a timeout, and Bandit is not even installed.
job clean "${T}/fix.bandit"
before_engines() { echo 0 > "${JOB}/verify/rt/verifix-job-start"; }
if (( $(cut -d . -f 1 /proc/uptime) > 1300 )); then
  late="with a start time long ago"
else
  before_engines() { rm "${JOB}/verify/rt/verifix-job-start"; }
  late="without a start time"
fi
reports "no time left, ${late}" "${whole}" '[.engines[].status] == ["timeout", "timeout"]
  and .cross_engine.error_code == "bandit_timeout" and all(.rescan.files[], .cross_engine.files[]; .status != "scanned")
  and .regression.status == "timeout"'
check "no time left: neither the sandbox nor the regression run starts" test ! -e "${JOB}/net/sandbox.calls" -a ! -e "${JOB}/net/regression.argv"
unset -f before_engines

# fails <name> <step> <code>: the verify job fails there, and nothing after it
# runs, so there is no artifact and no job output.
fails() { run_job verify; job_failed_with "$@"; }
job clean "${T}/fix.none"; rm "${JOB}/net/files/verifix-runner-0.2.0.tar"
fails "no runner bundle fails the job" runner runner_download_failed
job clean "${T}/fix.none"; cp "${T}/changed.tar" "${JOB}/net/files/verifix-runner-0.2.0.tar"
fails "another runner bundle fails the job" runner runner_hash_mismatch
job clean "${T}/fix.none"; rm "${JOB}/net/bundle" "${JOB}/net/files/verifix-runner-0.2.0.tar"
fails "no runner bundle fails the job, also when the fix bundle is missing" runner runner_download_failed
job clean "${T}/fix.none"; unset 'REPLACE[tools]'
fails "an Opengrep that cannot be fetched fails the job" tools opengrep_download_failed
job clean "${T}/fix.none"; unset 'REPLACE[tools]'; cp "${T}/body" "${JOB}/net/files/opengrep_manylinux_x86"
fails "another Opengrep fails the job" tools opengrep_hash_mismatch
check "it was not made executable" test -z "$(find "${JOB}/verify/rt" -name 'download' -perm /111 -print -quit)"
job clean "${T}/fix.none" '.client_payload.commit_sha = "f" * 40'
jq -c '.commit_sha = "f" * 40' "${T}/fix.none" > "${JOB}/net/bundle"
jq --arg b "$(sha256sum "${JOB}/net/bundle" | cut -d ' ' -f 1)" '.client_payload.bundle_sha256 = $b' "${JOB}/event.json" > "${T}/e"
mv "${T}/e" "${JOB}/event.json"; run_job verify
check "a commit that cannot be checked out fails the job" test "${FAILED}" == checkout -a ! -e "${JOB}/outputs"
job clean "${T}/fix.none"
before_commit() { git -C "${JOB}/verify/ws/original" -c user.name=x -c user.email=x@example.invalid commit -q --allow-empty -m y; }
fails "another commit in the checkout fails the job" commit checkout_head_mismatch
before_commit() { truncate -s 200000000 "${JOB}/verify/ws/original/big"; }
job clean "${T}/fix.none"; fails "a commit over the size caps fails the job" commit unsupported_too_large
unset -f before_commit
job clean "${T}/fix.none"
before_check() { mkdir "${JOB}/verify/rt/verifix-verify"; }
fails "a state directory that is already there fails the job" check verify_state_invalid
unset -f before_check
job clean "${T}/fix.none"
before_engines() { mkdir "${JOB}/verify/rt/verifix-verify/engines"; }
fails "engine results that are already there fail the job" engines verify_state_invalid
# processes [pattern]: those that the verify job of this case started.
processes() { pgrep -f -- "${JOB}/verify/.*${1:-}"; }
# gone: none is left, within 15 seconds.
gone() {
  local _
  for _ in $(seq 150); do processes > /dev/null || return 0; sleep 0.1; done
  return 1
}
# waits <file>: a program for a stand-in that works until it gets SIGTERM.
waits() { printf 'trap %q TERM\n: > "${VFX_NET}/busy"\nsleep 60 &\nwait\n' ': > "${VFX_NET}/ended"; exit 1' > "$1"; }
# On GitHub the runner ends what a failed job has left running. Here that is TERM.
job clean "${T}/fix.none"
waits "${JOB}/net/sandbox.probe"
before_engines() { mkdir "${JOB}/verify/rt/verifix-verify/engines"; }
fails "a fault of engines while the sandbox stage still runs fails the job at once" engines verify_state_invalid
check "the sandbox stage still ran then (control)" processes 'verify\.sh sandbox$'
# shellcheck disable=SC2046 # one process id in each word.
kill -TERM $(processes 'verify\.sh sandbox$')
check "TERM ends the sandbox stage and everything it started" gone
job clean "${T}/fix.none"
before_engines() { echo ok > "${JOB}/verify/rt/verifix-verify/sandbox"; }
fails "a fault of the sandbox stage fails the job" engines verify_state_invalid
check "the engines had ended then, not been stopped" test "$(cat "${JOB}/verify/rt/verifix-verify/engines/opengrep.exit")" == 0
unset -f before_engines
job clean "${T}/fix.none"
before_regression() { mkdir "${JOB}/verify/rt/verifix-verify/regression"; }
fails "a regression result that is already there fails the job" regression verify_state_invalid
unset -f before_regression
# TERM while both stages work: for the shell of the step and both stages, and for
# the shell alone. Then the runner ends the rest. If one of the two has not started
# after 30 seconds, all of it is ended here: the engine would take 900 seconds more.
before_engines() {
  (
    for _ in $(seq 300); do
      if [[ -e "${JOB}/net/busy" && -e "${JOB}/verify/rt/verifix-engine/argv" ]]; then
        # shellcheck disable=SC2046 # one process id in each word.
        kill -TERM $(processes "${TERM_FOR}")
        exit
      fi
      sleep 0.1
    done
    {
      if [[ ! -e "${JOB}/net/busy" ]]; then echo "the script of the sandbox"; fi
      if [[ ! -e "${JOB}/verify/rt/verifix-engine/argv" ]]; then echo "the engine"; fi
    } > "${JOB}/net/not-started"
    # shellcheck disable=SC2046 # one process id in each word.
    kill -TERM $(processes '(engines\.sh|verify\.sh (engines|sandbox))$')
    # shellcheck disable=SC2046 # one process id in each word.
    gone || kill -KILL $(processes)
  ) &
}
for TERM_FOR in '(engines\.sh|verify\.sh (engines|sandbox))$' 'engines\.sh$'; do
  job hang "${T}/fix.none"
  waits "${JOB}/net/sandbox.probe"
  run_job verify
  if [[ -e "${JOB}/net/not-started" ]]; then
    flunk "TERM for ${TERM_FOR}: not sent, because this did not start within 30 seconds: $(paste -sd ',' "${JOB}/net/not-started")"
    show_job
    continue
  fi
  check "TERM for ${TERM_FOR}: the job fails in this step, and reports nothing" \
    test "${FAILED}" == engines -a ! -e "${JOB}/artifact" -a ! -e "${JOB}/outputs" -a -e "${JOB}/net/busy"
  if [[ "${TERM_FOR}" == engines* ]]; then
    check "TERM for the shell alone: both stages still run (control)" test "$(processes 'verify\.sh (engines|sandbox)$' | wc -l)" -ge 2
    # shellcheck disable=SC2046 # one process id in each word.
    kill -TERM $(processes 'verify\.sh (engines|sandbox)$')
  fi
  check "TERM for ${TERM_FOR}: nothing is left running" gone
  check "TERM for ${TERM_FOR}: the script of the sandbox got the signal" test -e "${JOB}/net/ended"
done
unset -f before_engines
job clean "${T}/fix.none"
before_results() { echo x > "${JOB}/verify/rt/verifix-verify/covered.json"; }
run_job verify
check "a state that results cannot read fails the job" test "${FAILED}" == results -a ! -e "${JOB}/artifact" -a ! -e "${JOB}/outputs"
unset -f before_results
job clean "${T}/fix.none" '.client_payload.nonce = "x"'
fails "an invalid payload fails the job" validate nonce_invalid
job clean "${T}/fix.none"
before_upload() { mkdir -p "${JOB}/artifact/77"; echo x > "${JOB}/artifact/77/verifix-results-1.json"; }
run_job verify
check "an artifact is never overwritten" test "${FAILED}" == upload -a "$(cat "${JOB}/artifact/77/verifix-results-1.json")" == x
unset -f before_upload

echo "# No case above changed the machine"
# probe.py runs in the sandbox, and checks that sudo does not work there.
# shellcheck disable=SC2046 # one path in each word.
check "only the scripts of the sandbox and of the regression run use sudo" test \
  "$(cd "${repo}" && grep -rlwI sudo $(sed -n '/^FILES=(/,/^)/p' runner-bundle/build.sh | sed '1d;$d') | sort | paste -sd ' ')" == \
  "verify/regression/regression.sh verify/sandbox/probe.py verify/sandbox/sandbox.sh"
check "the stand-ins do not" absent -wE 'sudo|systemd-run|systemctl' "${here}"/fixtures/verify/{sandbox,regression}-standin.sh
stood_in=0
real=""
for dir in "${T}"/job*/verify/rt/verifix-runner/verify; do
  for name in sandbox regression; do
    if cmp -s "${dir}/${name}/${name}.sh" "${here}/fixtures/verify/${name}-standin.sh"; then
      stood_in=$((stood_in + 1))
    else
      real+="${dir} "
    fi
  done
done
check "every job with a runner bundle had both stand-ins (${stood_in})" test -z "${real}" -a "${stood_in}" -ge 60
check "no sandbox, no user for it, and the same kernel.core_pattern as before" test "$(machine)" == "$(cat "${T}/machine.before")"
check "no step wrote to GITHUB_ENV or GITHUB_PATH" test -z "$(find "${T}"/job*/{verify,report}/files -type f -size +0 -print -quit)"
check "each step had these files (control)" test "$(find "${T}"/job*/verify/files -name regression.env | wc -l)" -ge 20

echo "# Report: the inputs and the outputs of verify"
artifact_ok=(ARTIFACT_NAME=verifix-results-1.json ARTIFACT_ID=77 "ARTIFACT_DIGEST=${body_sha}" GITHUB_RUN_ATTEMPT=1)
# report_input <name> <code or ok> <jq program> [NAME=value...]
report_input() {
  local name="$1" want="$2" prog="$3"
  shift 3
  new_case
  event "${D}/event.json" "${prog}"
  step "${T}/report-validate.sh" "PATH=${T}/bin-report" "${artifact_ok[@]}" "$@"
  if [[ "${want}" == "ok" ]]; then want="verifix: inputs valid"; else want="::error::verifix: ${want}"; fi
  if [[ "$(cat "${D}/log")" == "${want}" && "${RC}" -eq "$([[ "${want}" == ::* ]] && echo 1 || echo 0)" && ! -s "${D}/output" ]] \
    && secrets_kept; then
    pass "report: ${name}"
  else
    flunk "report: ${name} (exit ${RC}, wanted ${want})"
    show
  fi
}
report_input "the values of a verify job" ok .
report_input "a digest with its prefix" ok . "ARTIFACT_DIGEST=sha256:${body_sha}"
report_input "schema_version as text" ok '.client_payload.schema_version = "2"'
report_input "attempt 12" ok . GITHUB_RUN_ATTEMPT=12 ARTIFACT_NAME=verifix-results-12.json
report_input "another event" event_not_repository_dispatch . GITHUB_EVENT_NAME=push
report_input "another event type" event_type_invalid . EVENT_ACTION=x
report_input "a self-hosted runner" runner_not_github_hosted . RUNNER_ENV=self-hosted
report_input "schema_version 1" schema_version_invalid '.client_payload.schema_version = 1'
report_input "a scan job's payload" kind_invalid '.client_payload.kind = "scan"'
for pair in "scan_job_id|x" "commit_sha|x" "bundle_sha256|x" "language_profile|java-17"; do
  field="${pair%|*}"
  report_input "${field} missing" "${field}_invalid" "del(.client_payload.${field})"
  report_input "${field} malformed" "${field}_invalid" ".client_payload.${field} = \"${pair#*|}\""
  report_input "${field} with a line end" "${field}_invalid" ".client_payload.${field} += \"\\n\""
done
report_input "no event file" schema_version_invalid . GITHUB_EVENT_PATH=/nowhere
report_input "input SCHEMA_VERSION" schema_version_not_dispatched . SCHEMA_VERSION=1
report_input "input SCAN_JOB_ID" scan_job_id_not_dispatched . "SCAN_JOB_ID=${JOB_ID}"
report_input "input COMMIT_SHA" commit_sha_not_dispatched . "COMMIT_SHA=${head_sha}"
report_input "input LANGUAGE_PROFILE" language_profile_not_dispatched . LANGUAGE_PROFILE=python-3.11
for value in "" 0 077 -1 7x "7 8" 12345678901234567890 $'77\n'; do
  report_input "artifact id '${value}'" artifact_id_invalid . "ARTIFACT_ID=${value}"
done
for value in "" "${body_sha:1}" "${body_sha}0" "sha512:${body_sha}" "${body_sha^^}" "${body_sha}"$'\n'; do
  report_input "artifact digest '${value}'" artifact_digest_invalid . "ARTIFACT_DIGEST=${value}"
done
for value in "" verifix-results-2.json ../verifix-results-1.json verifix-results-1.json.zip 'verifix-results-*.json'; do
  report_input "artifact name '${value}'" artifact_name_invalid . "ARTIFACT_NAME=${value}"
done
report_input "no run attempt" run_attempt_invalid . GITHUB_RUN_ATTEMPT= ARTIFACT_NAME=verifix-results-.json

echo "# Report: the artifact and the callback body"
fx="${here}/fixtures/verify/results"
fx_sha=f84fe222d9cfcb48d6d925806313ce6e499cc8d8ab515c50ecf8fed36398dd40
# body_step <digest> [NAME=value...]: the step, on what is in D/rt/verifix-in.
body_step() {
  local digest="$1"
  shift
  [[ -e "${D}/event.json" ]] || event "${D}/event.json" .
  step "${T}/report-body.sh" "PATH=${T}/bin-report" "SCAN_JOB_ID=${JOB_ID}" "COMMIT_SHA=${commit}" "BUNDLE_SHA256=${fx_sha}" \
    ARTIFACT_NAME=verifix-results-1.json "ARTIFACT_DIGEST=${digest}" "$@"
  BODY="${D}/rt/verifix-callback-body.json"
}
# body_of <results file> [NAME=value...]
body_of() {
  local file="$1"
  shift
  new_case
  mkdir "${D}/rt/verifix-in"
  cp "${file}" "${D}/rt/verifix-in/verifix-results-1.json"
  body_step "sha256:$(sha256sum "${file}" | cut -d ' ' -f 1)" "$@"
}
# body_refused <name> <code>: no body, and nothing of the artifact in the log.
body_refused() {
  if [[ -e "${BODY}" ]]; then flunk "report refuses $1: there is a body"; return; fi
  if grep -qF VFXCANARY "${D}/log"; then flunk "report refuses $1: the log has text of the artifact"; return; fi
  expect_code "report refuses $1" "$2" "${D}/log" "${RC}"
}
# Without its last argument results.py writes null for the regression run. That is
# refused, unless the job had a failure to report. The other tests start from the
# same files with a result.
mkdir "${T}/fx"
for file in "${fx}"/*.json; do
  if jq -e '.verify_status == "ok" and .regression == null' "${file}" > /dev/null; then
    body_of "${file}"
    body_refused "${file##*/} without a regression result" artifact_schema_invalid
  fi
  sed '/"verify_status":"ok"/s/"regression":null}$/"regression":{"status":"passed","passed":3,"failed":0,"skipped":1}}/' \
    "${file}" > "${T}/fx/${file##*/}"
done
fx="${T}/fx"
for file in "${fx}"/*.json; do
  body_of "${file}"
  want="$(jq -c --arg nonce "${nonce}" --arg digest "$(sha256sum "${file}" | cut -d ' ' -f 1)" '
    {version, kind, scan_job_id, nonce: $nonce, commit_sha, artifact_digest: $digest, bundle_sha256, verify_status, failure_code,
     engines, rescan, cross_engine, differential, regression}' "${file}")"
  check "report accepts ${file##*/}, and the body is its fields, the nonce and the digest" \
    test "${RC}" -eq 0 -a "$(cat "${BODY}" 2> /dev/null)" == "${want}"
done
body_of "${fx}/ok-results.json"
check "the log has the nonce only as a mask" test "$(cat "${D}/log")" == \
  "$(printf '::add-mask::%s\nverifix: callback body ready, %s bytes' "${nonce}" "$(stat -c %s "${BODY}")")"
check "the nonce is in no command line or environment" absent -aF -e "${nonce}" "${D}/record"
check "the recorder saw jq (control)" grep -qaF "CALL jq" "${D}/record"
check "no other user can read the body" test "$(stat -c %a "${BODY}")" == 600
check "the capability is not in it" absent -F -e "${capability}" "${BODY}"
body_of "${fx}/ok-results.json" nonce=preset
check "an exported nonce does not fail the step" test "${RC}" -eq 0
check "a nonce that is already exported stays out of every environment" absent -aF -e "${nonce}" "${D}/record"
for change in 'del(.nonce)' '.nonce = 1' '.nonce += "\n"' '.nonce |= .[1:]' '.nonce |= .[:42] + "B"' '.nonce = "x\n::notice::VFXCANARY"'; do
  new_case; mkdir "${D}/rt/verifix-in"; cp "${fx}/ok-clean.json" "${D}/rt/verifix-in/verifix-results-1.json"
  event "${D}/event.json" ".client_payload |= (${change})"
  body_step "$(sha256sum "${fx}/ok-clean.json" | cut -d ' ' -f 1)"
  body_refused "a nonce changed: ${change}" nonce_invalid
done

# The file itself.
good_sha="$(sha256sum "${fx}/ok-clean.json" | cut -d ' ' -f 1)"
# layout <name> <code> <digest> <program>: <program> fills the directory.
layout() {
  new_case
  mkdir "${D}/rt/verifix-in"
  (cd "${D}/rt/verifix-in" && FX="${fx}/ok-clean.json" OVER="${T}/over" bash -c "$4") || { flunk "$1: not prepared"; return; }
  body_step "$3"
  body_refused "$1" "$2"
}
f=verifix-results-1.json
layout "no file" artifact_layout_invalid "${good_sha}" true
layout "two files" artifact_layout_invalid "${good_sha}" "cp \"\${FX}\" ${f}; cp \"\${FX}\" x"
layout "a hidden second file" artifact_layout_invalid "${good_sha}" "cp \"\${FX}\" ${f}; cp \"\${FX}\" .x"
layout "another name" artifact_layout_invalid "${good_sha}" 'cp "${FX}" verifix-results-2.json'
layout "a name with a line end" artifact_layout_invalid "${good_sha}" "cp \"\${FX}\" \$'${f}\\n'"
layout "a link" artifact_layout_invalid "${good_sha}" "ln -s \"\${FX}\" ${f}"
layout "a directory" artifact_layout_invalid "${good_sha}" "mkdir ${f}"
layout "the file in a directory" artifact_layout_invalid "${good_sha}" "mkdir x; cp \"\${FX}\" x/${f}"
layout "a FIFO" artifact_layout_invalid "${good_sha}" "mkfifo ${f}"
layout "another digest" artifact_digest_mismatch "${body_sha}" "cp \"\${FX}\" ${f}"
layout "a digest that differs only at its end" artifact_digest_mismatch "${good_sha:0:63}$(other "${good_sha:63}")" "cp \"\${FX}\" ${f}"
layout "an added byte" artifact_digest_mismatch "${good_sha}" "cp \"\${FX}\" ${f}; echo >> ${f}"
layout "2097153 bytes" artifact_too_large "$(head -c 2097153 /dev/zero | sha256sum | cut -d ' ' -f 1)" "truncate -s 2097153 ${f}"
layout "2097152 bytes that are no results" artifact_schema_invalid \
  "$(head -c 2097152 /dev/zero | sha256sum | cut -d ' ' -f 1)" "truncate -s 2097152 ${f}"

# The bytes: only the one way to write the document.
# raw <name> <sed program or @file>
raw() {
  if [[ "$2" == @* ]]; then cp "${2#@}" "${T}/raw"; else sed "$2" "${fx}/ok-results.json" > "${T}/raw"; fi
  if cmp -s "${T}/raw" "${fx}/ok-results.json"; then flunk "$1: nothing changed"; return; fi
  body_of "${T}/raw"
  body_refused "$1" artifact_schema_invalid
}
: > "${T}/none"
raw "an empty file" "@${T}/none"
cat "${fx}/ok-results.json" "${fx}/ok-results.json" > "${T}/twice"
raw "two documents" "@${T}/twice"
raw "text after the document" 's/$/ x/'
raw "a key twice" 's/"kind":"verify"/"kind":"verify","kind":"verify"/'
raw "a key twice, the first one different" 's/"kind":"verify"/"kind":"VFXCANARY","kind":"verify"/'
raw "a key twice in a result" 's/"line":/"line":1,"line":/'
raw "spaces" 's/,/, /'
raw "an escaped letter" 's/"kind":"verify"/"kind":"v\\u0065rify"/'
raw "invalid UTF-8" 's/"path":"/&\xff/'
raw "a byte order mark" 's/^/\xef\xbb\xbf/'
head -c -1 "${fx}/ok-results.json" > "${T}/no-end"
raw "no line end" "@${T}/no-end"
for number in 2.0 2e0 0.2e1 20e-1; do raw "version ${number}" "s/\"version\":2,/\"version\":${number},/"; done
for number in 4.0 4e0 -0 0 -4 4.5 2147483648 1e400 99999999999999999999 NaN true '"4"' null '[4]'; do
  raw "a line ${number}" "s/\"line\":[0-9]*/\"line\":${number}/"
done
for number in 1.0 1e0 10e-1 -0 -1 0.5 1000001 1e400 NaN true false '"1"' '[1]'; do
  raw "a number of skipped tests ${number}" "s/\"skipped\":1}/\"skipped\":${number}}/"
done
raw "a key twice in the regression result" 's/"skipped":1}/"skipped":1,"skipped":1}/'

# The schema: closed, with the relations between the fields.
# bad <name> <jq program> [fixture]
bad() {
  jq -c "$2" "${fx}/${3:-ok-results.json}" > "${T}/bad.json" || { flunk "$1: no document"; return; }
  if cmp -s "${T}/bad.json" "${fx}/${3:-ok-results.json}"; then flunk "$1: nothing changed"; return; fi
  body_of "${T}/bad.json"
  body_refused "$1" artifact_schema_invalid
}
# fine <name> <jq program> [fixture]: the same document at a limit is accepted.
fine() {
  jq -c "$2" "${fx}/${3:-ok-results.json}" > "${T}/fine.json" || { flunk "$1: no document"; return; }
  body_of "${T}/fine.json"
  check "report accepts $1" test "${RC}" -eq 0 -a -e "${BODY}"
}
check "the next tests start from results in both sections (control)" jq -e \
  '([.rescan.files[].results[]] | length) >= 1 and ([.cross_engine.files[].results[]] | length) >= 1' "${fx}/ok-results.json"
for key in $(jq -r 'keys[]' "${fx}/ok-results.json"); do
  bad "no ${key}" "del(.${key})"
  bad "${key} is a list" ".${key} = [\"VFXCANARY\"]"
done
bad "the document in a list" '[.]'
bad "an extra field" '.message = "VFXCANARY"'
bad "a nonce field" '.nonce = "x"'
bad "version 1" '.version = 1'
bad "kind scan" '.kind = "scan"'
bad "another job id" '.scan_job_id = "11111111-2222-4333-8444-000000000000"'
bad "another commit" '.commit_sha = "f" * 40'
bad "another bundle hash" '.bundle_sha256 = "f" * 64'
bad "another bundle hash after a refusal" '.bundle_sha256 = "f" * 64' bundle-rejected.json
bad "no bundle hash" '.bundle_sha256 = null'
bad "no bundle hash after a refusal" '.bundle_sha256 = null' bundle-rejected.json
bad "a bundle hash after a failed fetch" ".bundle_sha256 = \"${fx_sha}\"" bundle-fetch-failed.json
bad "differential results" '.differential = {}'
# The regression run. The files above have each status once.
bad "an empty regression result" '.regression = {}'
bad "no regression result" '.regression = null'
bad "a regression result as text" '.regression |= tostring'
for file in bundle-fetch-failed bundle-rejected apply-failed; do
  bad "a regression result after ${file}" '.regression = {status: "setup_error", passed: null, failed: null, skipped: null}' "${file}.json"
done
for change in 'del(.status)' 'del(.passed)' 'del(.failed)' 'del(.skipped)' '.message = "VFXCANARY"' '.status = "VFXCANARY"' '.status = "ok"' \
  '.status = "Passed"' '.status += "\n"' '.status = null' '.status = ["passed"]' '.passed = 0' '.passed = null' '.passed = 1000001' \
  '.failed = 1' '.failed = null'; do
  bad "a passed run with ${change}" ".regression |= (${change})"
done
fine "a passed run with 1000000 tests, and an unknown number of skipped ones" '.regression |= (.passed = 1000000 | .skipped = null)'
for change in '.failed = 0' '.failed = null' '.failed = 1000001' '.failed = 0.5' '.failed = "1"' '.passed = -1' \
  '.passed = 1000001' '.skipped = 1000001'; do
  bad "a failed run with ${change}" ".regression |= (${change})" regression-failed.json
done
fine "a failed run with 1000000 failed tests, and nothing else known" \
  '.regression = {status: "failed", passed: null, failed: 1000000, skipped: null}'
for name in passed failed skipped; do
  bad "isolation_failed with a number of ${name} tests" ".regression.${name} = 0" regression-isolation-failed.json
done
for status in baseline_failed flaky setup_error timeout output_capped no_tests; do
  fine "${status} without numbers" ".regression = {status: \"${status}\", passed: null, failed: null, skipped: null}"
  for name in passed failed skipped; do
    bad "${status} with 1000001 ${name} tests" ".regression = {status: \"${status}\", passed: 0, failed: 0, skipped: 0, ${name}: 1000001}"
  done
done
# list <pattern> <file>: the words in quotes from the line with the pattern up to
# the first closing bracket.
list() { tr '\n' ' ' < "$2" | grep -oP "$1\\K[^]}]*" | grep -oE '"[a-z_]+"' | sort; }
check "the statuses are those of results.py" test "$(list 'def regression_result:.*?status \| one_of\(\[' "${T}/report-body.sh")" == \
  "$(list 'REGRESSION_STATUS = \{' "${repo}/verify/body/results.py")"
check "there are nine of them" test "$(list 'REGRESSION_STATUS = \{' "${repo}/verify/body/results.py" | wc -l)" -eq 9
# Engines.
bad "one engine" '.engines |= .[:1]'
bad "three engines" '.engines += [.engines[0]]'
bad "the engines in another order" '.engines |= reverse'
bad "another version of Opengrep" '.engines[0].version = "1.33.2"'
bad "another version of Bandit" '.engines[1].version = "1.9.5"'
bad "another engine" '.engines[1].engine = "VFXCANARY"'
bad "an unknown engine status" '.engines[0].status = "skipped"'
bad "an extra field of an engine" '.engines[0].message = "VFXCANARY"'
# The status and the failure code.
bad "an unknown verify_status" '.verify_status = "clean"'
bad "ok with a failure code" '.failure_code = "apply_failed"'
bad "failed without a failure code" '.failure_code = null' apply-failed.json
bad "an unknown failure code" '.failure_code = "VFXCANARY"' apply-failed.json
bad "ok after a failed apply" '.verify_status = "ok"' apply-failed.json
bad "ok without a failure code, but no engine ran" '.verify_status = "ok" | .failure_code = null' apply-failed.json
bad "failed with results" '.verify_status = "failed" | .failure_code = "apply_failed"'
bad "failed, but Opengrep ran" '.engines[0].status = "ok"' apply-failed.json
bad "failed, but Bandit ran" '.engines[1].status = "ok"' apply-failed.json
bad "failed, with a re-scan" '.rescan = {files: [{path: "a.py", status: "not_scanned", results: []}]}' apply-failed.json
bad "failed, with a cross-engine section" \
  '.cross_engine = {error_code: "bandit_timeout", skipped_count: null, files: [{path: "a.py", status: "error", results: []}]}' apply-failed.json
bad "Opengrep did not run" '.engines[0].status = "not_run"'
bad "Opengrep did not run, and no file is scanned" '.engines[0].status = "not_run"' opengrep-error.json
bad "an unknown engine status, and no file is scanned" '.engines[0].status = "skipped"' opengrep-error.json
bad "no re-scan" '.rescan = null'
for status in error timeout incomplete; do
  bad "Opengrep ${status} with scanned files" ".engines[0].status = \"${status}\"" ok-clean.json
  bad "Bandit ${status} with an ok section" ".engines[1].status = \"${status}\"" ok-clean.json
done
bad "Bandit did not run, with a section" '.engines[1].status = "not_run"' ok-clean.json
bad "Bandit ran, without a section" '.cross_engine = null' ok-clean.json
bad "Bandit ok, with an error section" '.engines[1].status = "ok"' bandit-crashed.json
bad "one failed file as scanned" '.rescan.files[0].status = "scanned"' opengrep-error.json
# The files of both sections.
for section in rescan cross_engine; do
  bad "${section}: no files" ".${section}.files = []"
  bad "${section}: an extra field" ".${section}.message = \"VFXCANARY\""
  bad "${section}: an extra field of a file" ".${section}.files[0].message = \"VFXCANARY\""
  bad "${section}: a file less than in the other one" ".${section}.files |= .[1:]"
  bad "${section}: another path than in the other one" ".${section}.files[0].path = \"0.py\""
  bad "${section}: an unknown file status" ".${section}.files[0].status = \"clean\""
  bad "${section}: an extra field of a result" "(.${section}.files[] | select(.results != []) | .results[0]).message = \"VFXCANARY\""
  bad "${section}: results as an object" ".${section}.files[0].results = {}"
done
bad "the files in another order in one section" '.cross_engine.files |= reverse'
both='(.rescan.files, .cross_engine.files)'
bad "a path twice" "${both} |= [.[0], .[0]]"
files() { echo "${both} |= (.[0] as \$file | [range($1) as \$i | \$file | .path = \"\\(\$i).py\"])"; }
fine "four files" "$(files 4)" ok-clean.json
bad "five files" "$(files 5)" ok-clean.json
path() { echo "${both} |= (.[0].path = ($1) | .[:1])"; }
fine "a path of 1024 bytes" "$(path '"a" * 1024')" ok-clean.json
fine "a path with other letters" "$(path '"app/\u00e9 x.py"')" ok-clean.json
for p in '"a" * 1025' '"\u00e9" * 513' '""' '"/etc/passwd"' '"a/../b.py"' '"./a.py"' '"a//b.py"' '"a/"' '"a\\b.py"' '"file:a.py"' \
  '"a\nb.py"' '"a\u0007.py"' '"a\u0085.py"' '"a\u200b.py"' '"a\u2028.py"' '"a\ufdd0.py"' '"a\uffff.py"' '"a\ufffd.py"' 'null' '7'; do
  bad "the path ${p}" "$(path "${p}")" ok-clean.json
done
# Results.
some='(.rescan.files[] | select(.results != []) | .results[0])'
fine "a rule id of 256 characters, and the last line number" "${some} |= (.rule_id = \"a\" * 256 | .end_line = 2147483647)"
for change in '.rule_id = "a" * 257' '.rule_id = ""' '.rule_id = "../x"' '.rule_id += "\n"' '.rule_id = 1' '.start_line = 0' \
  '.end_line = 2147483648' '.end_line = .start_line - 1' 'del(.end_line)' '.start_line = "1"'; do
  bad "a re-scan result with ${change}" "${some} |= (${change})"
done
some='(.cross_engine.files[] | select(.results != []) | .results[0])'
fine "a Bandit result without a CWE" "${some}.cwe = null"
fine "the CWE 99999, and the last line number" "${some} |= (.cwe = 99999 | .line = 2147483647)"
for change in '.check_id = "B60"' '.check_id = "B6080"' '.check_id = "b608"' '.check_id += "\n"' '.cwe = 0' '.cwe = 100000' \
  '.cwe = "89"' 'del(.cwe)' '.line = 0' '.line = 2147483648'; do
  bad "a Bandit result with ${change}" "${some} |= (${change})"
done
# many <section> <n> <m>: n results in one file and m in another one.
many() {
  local item='{rule_id: "r", start_line: $i, end_line: $i}'
  if [[ "$1" == cross_engine ]]; then item='{check_id: "B608", line: $i, cwe: 89}'; fi
  echo "$(files 2) | .$1.files[0].results = [range(1; $2 + 1) as \$i | ${item}] | .$1.files[1].results = [range(1; $3 + 1) as \$i | ${item}]"
}
for section in rescan cross_engine; do
  fine "${section}: 2000 results in one file" "$(many "${section}" 2000 0)" ok-clean.json
  fine "${section}: 2000 results in two files" "$(many "${section}" 1000 1000)" ok-clean.json
  bad "${section}: 2001 results in one file" "$(many "${section}" 2001 0)" ok-clean.json
  bad "${section}: 2001 results in two files" "$(many "${section}" 1000 1001)" ok-clean.json
done
bad "a file that was not scanned, with results" \
  '(.rescan.files[] | select(.results != [])).status = "not_scanned"'
fine "a file that was not scanned, without results" '.rescan.files[0].status = "not_scanned"' ok-clean.json
bad "a Bandit file with the status not_scanned" '.cross_engine.files[0].status = "not_scanned"' ok-clean.json
# The error codes of Bandit.
skipped="$(jq .skipped_files "${repo}/verify/limits.json")"
fine "skipped_count at the limit of verify/limits.json" ".cross_engine.skipped_count = ${skipped}" ok-clean.json
for count in "${skipped} + 1" -1 null '"0"' 0.5; do
  bad "skipped_count ${count}" ".cross_engine.skipped_count = (${count})" ok-clean.json
done
bad "a skipped_count with an error" '.cross_engine.skipped_count = 0' bandit-crashed.json
bad "an unknown error code" '.cross_engine.error_code = "VFXCANARY"' bandit-crashed.json
bad "an error code with ok" '.cross_engine.error_code = "bandit_crashed"' ok-clean.json
bad "a timeout code with the status error" '.cross_engine.error_code = "bandit_timeout"' bandit-crashed.json
bad "a skipped file with the status error" '.cross_engine.error_code = "bandit_file_skipped"' bandit-crashed.json
bad "a crash with the status timeout" '.cross_engine.error_code = "bandit_crashed"' bandit-timeout.json
bad "an error, but a scanned file" '.cross_engine.files[0].status = "scanned"' bandit-crashed.json
bad "an error with results" '.cross_engine.files[0].results = [{check_id: "B608", line: 1, cwe: 89}]' bandit-crashed.json
codes="$(grep -oE '"bandit_[a-z_]+"' "${T}/report-body.sh" | sort -u)"
check "the codes are those of results.py" test "${codes}" == \
  "$(grep -oE '"bandit_[a-z_]+"' "${repo}/verify/body/results.py" | sort -u)"

echo "# Report: sending the callback"
# send <name=value...>: the step with a body, on the plans in D/net.
send() {
  mkdir -p "${D}/net"
  printf '{"nonce":"%s"}' "${nonce}" > "${D}/rt/verifix-callback-body.json"
  step "${T}/report-send.sh" "PATH=${T}/bin-report" "VFX_NET=${D}/net" "TMPDIR=${D}/rt" \
    VERIFIX_CALLBACK_URL=https://verifix-cb.protevixinfosec.com/v1/actions/callback \
    VERIFIX_OIDC_AUDIENCE=verifix:local:actions-callback:v1 \
    'ACTIONS_ID_TOKEN_REQUEST_URL=https://token.invalid/x?a=b' ACTIONS_ID_TOKEN_REQUEST_TOKEN=request.token-1 "$@"
}
# plan <callback lines...>: a new case with these answers.
plan() { new_case; mkdir "${D}/net"; printf '%s\n' "$@" > "${D}/net/callback.plan"; }
calls() { cat "${D}/net/$1.calls" 2> /dev/null | wc -l; }
# ended <name> <exit> <callbacks> <waits> <last line of the log>
ended() {
  if [[ "${RC}" -eq "$2" && "$(calls callback)" -eq "$3" && "$(paste -sd ' ' "${D}/sleeps")" == "$4" \
    && "$(tail -n 1 "${D}/log")" == "$5" && -z "$(ls -A "${D}/rt")" ]]; then
    pass "send: $1"
  else
    flunk "send: $1 (exit ${RC}, $(calls callback) callbacks, waits $(paste -sd ' ' "${D}/sleeps"))"
    show
  fi
}
ok='202 - {"status":"accepted"}'
plan "${ok}"; send
ended "accepted at once" 0 1 "" "verifix: callback accepted (attempt 1)"
check "send: the body arrives unchanged" test "$(cat "${D}/net/callback.body.1")" == "{\"nonce\":\"${nonce}\"}"
check "send: the token comes from the request token" test "$(cat "${D}/net/token.stdin.1")" == \
  'header = "Authorization: bearer request.token-1"'
check "send: the callback has the OIDC token" test "$(cat "${D}/net/callback.stdin.1")" == \
  'header = "Authorization: Bearer header.payload.signature-1"'
check "send: the audience is in the token request" grep -qaF 'x?a=b&audience=verifix%3Alocal%3Aactions-callback%3Av1' "${D}/net/argv"
check "send: no token or nonce is in a command line" \
  absent -aF -e header.payload -e request.token -e "${nonce}" "${D}/net/argv"
check "send: the OIDC token is in no environment" absent -aF header.payload "${D}/net/env" "${D}/record"
check "send: the token is printed only as a mask" test "$(grep -F header.payload "${D}/log")" == "::add-mask::header.payload.signature-1"
plan "500 - x" "503 - x" "${ok}"; send
ended "two server errors, then accepted" 0 3 "5 10" "verifix: callback accepted (attempt 3)"
check "send: each attempt has a new token" test "$(calls token)" -eq 3 -a \
  "$(cat "${D}/net/callback.stdin.3")" == 'header = "Authorization: Bearer header.payload.signature-3"'
plan "500 - x" "500 - x" "500 - x" "500 - x" "${ok}"; send
ended "four server errors: no fifth attempt" 1 4 "5 10 20" "::error::verifix: callback_failed_after_4_attempts"
plan "000 - -" "${ok}"; send
ended "no answer, then accepted" 0 2 "5" "verifix: callback accepted (attempt 2)"
plan "503 7 x" "503 008 x" "503 999 x" "${ok}"; send
ended "Retry-After is used, up to 30 seconds" 0 4 "7 8 30" "verifix: callback accepted (attempt 4)"
plan "503 soon x" "${ok}"; send
ended "a Retry-After that is no number is ignored" 0 2 "5" "verifix: callback accepted (attempt 2)"
plan '409 - {"error":"nonce_used"}' "${ok}"; send
ended "a refusal is not tried again, and its code is shown" 1 1 "" \
  '::error::verifix: callback_refused HTTP 409 {"error":"nonce_used"}'
plan '422 - {"error":"VFXCANARY"} ::notice::x' "${ok}"; send
ended "another text of a refusal is not shown" 1 1 "" "::error::verifix: callback_refused HTTP 422"
for status in 200 204 302 400 401 403 429; do
  plan "${status} - x" "${ok}"; send
  ended "HTTP ${status} is not accepted and not tried again" 1 1 "" "::error::verifix: callback_refused HTTP ${status}"
done
plan "${ok}"; echo fail > "${D}/net/token.plan"; send
ended "a failed token request is tried again" 0 1 "5" "verifix: callback accepted (attempt 2)"
plan "${ok}"; printf 'fail\n%.0s' 1 2 3 4 > "${D}/net/token.plan"; send
ended "four failed token requests" 1 0 "5 10 20" "::error::verifix: callback_failed_after_4_attempts"
plan "${ok}"; printf 'text:{"value":1}\ntext:{}\n' > "${D}/net/token.plan"; send
ended "answers without a token are tried again" 0 1 "5 10" "verifix: callback accepted (attempt 3)"
for token in 'VFXCANARY' 'a.b' 'a.b.c.d' 'a.b.c d' 'a.b.::x'; do
  plan "${ok}"; echo "${token}" > "${D}/net/token.plan"; send
  ended "a malformed token is refused and not shown: ${token}" 1 0 "" "::error::verifix: oidc_token_malformed"
  check "send: the log has one line then" test "$(wc -l < "${D}/log")" -eq 1
done
for name in ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN; do
  plan "${ok}"; send "${name}="
  ended "no ${name}" 1 0 "" "::error::verifix: id_token_unavailable"
done
plan "${ok}"; send 'ACTIONS_ID_TOKEN_REQUEST_TOKEN=a" b'
ended "a malformed request token" 1 0 "" "::error::verifix: id_token_request_token_malformed"

check "no step left a file in its working directory or in HOME" test ! -e "${T}/dirty"
finish
