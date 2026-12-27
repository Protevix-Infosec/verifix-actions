#!/usr/bin/env bash
# Tests for the verify.yml step scripts. Runs the exact run: text from
# .github/workflows/verify.yml (see lib.sh). Needs bash, jq, yq v4, coreutils,
# curl, openssl and python3. No network: most fetch tests use a stub in place
# of curl, and the last group runs the real curl against a TLS server on
# 127.0.0.1.
#
# The step scripts run with a PATH that holds only the tools listed below, so a
# tool that this file does not know about fails the test. Each of them records
# its arguments and environment, except sleep: for the step scripts that is a
# stub which does not wait and records only its argument. The recorded text
# shows whether the nonce or the capability was on a command line or in an
# environment. Each step runs in its own empty directory, with HOME inside it,
# and must leave both empty.
# That sees only tools found through PATH, and only files that are still there
# at the end. So the first group reads the scripts themselves: every line that
# touches the two secrets or the event file is listed here, and nothing in the
# scripts gets around PATH.
#
# Usage: bash tests/verify-workflow.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
wf="${repo}/.github/workflows/verify.yml"
T="$(mktemp -d)" || exit 1
server_pid=""
trap '[[ -z "${server_pid}" ]] || kill "${server_pid}" 2> /dev/null; rm -rf "${T}"' EXIT
unset GITHUB_ENV GITHUB_OUTPUT GITHUB_EVENT_PATH ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
unset http_proxy https_proxy HTTPS_PROXY all_proxy ALL_PROXY
export LC_ALL=C

for id in platform validate fetch stop; do
  extract_step "${wf}" verify "${id}" "${T}/${id}.sh" || exit 1
done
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
chmod 0755 "${T}"/bin/* "${T}"/bin-real/*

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
  ) > "${D}/log" 2>&1
  RC=$?
  if [[ "$(cd "${D}/cwd" && find . -mindepth 1)" != "./home" ]]; then echo "${script##*/} in ${D##*/}" >> "${T}/dirty"; fi
}
# secrets_kept: apart from the event file, what curl read on stdin and the
# add-mask lines, no file of the case holds the nonce or the capability.
secrets_kept() {
  ! { grep -raF --exclude=event.json --exclude='stdin.*' --exclude='req.*' -e "${nonce}" -e "${capability}" "${D}" \
    | grep -avxF -e "${D}/log:::add-mask::${nonce}" -e "${D}/log:::add-mask::${capability}" | grep -q .; }
}
show() { sed 's/^/#   /' "${D}/log" | head -n 12; }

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
# No tool by an absolute path, no device but /dev/null, no tracing, and none of
# the ways to export, rename or run a variable that the lists above would miss.
around='(^|[^A-Za-z0-9_}])/[A-Za-z]|\b(eval|exec|export|declare|typeset|readonly|source|command|builtin|enable|hash|coproc|env|set|mapfile|read)\b|PATH=|\$\{!'
for id in platform validate fetch; do
  check "${id} starts with set -euo pipefail" test "$(code "${T}/${id}.sh" | head -n 1)" == "set -euo pipefail"
  code "${T}/${id}.sh" | tail -n +2 | sed 's|/dev/null||g' | grep -E "${around}" > "${T}/around"
  check "${id} uses nothing that gets around the records" test ! -s "${T}/around"
done
for line in '/bin/true "${x}"' 'X=y /bin/true' '{ echo x > /dev/tcp/127.0.0.1/9; }' 'echo x > /tmp/y' 'set -x' 'export x' 'echo "${!x}"'; do
  check "that check sees: ${line}" grep -qE "${around}" <<< "${line}"
done

echo "# Platform"
new_case
for combo in "Linux:ARM64" "macOS:ARM64" "Windows:X64" ":" "linux:x64"; do
  step "${T}/platform.sh" "RUNNER_OS=${combo%%:*}" "RUNNER_ARCH=${combo##*:}"
  expect_code "platform ${combo} refused" unsupported_runner_arch "${D}/log" "${RC}"
done
step "${T}/platform.sh" RUNNER_OS=Linux RUNNER_ARCH=X64
check "platform Linux:X64 accepted, with one fixed line" \
  test "${RC}" -eq 0 -a "$(cat "${D}/log")" == "verifix: runner is Linux X64"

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
  bash -c '! grep -qaF -e "$1" -e "$2" "$3/env.1" "$3/record"' _ "${nonce}" "${capability}" "${D}"
new_case; event "${D}/event.json" .; echo "${good}" > "${D}/plan"
step "${T}/fetch.sh" capability=preset "SSLKEYLOGFILE=${D}/keys"
fetched "names that are already exported stay out of every environment" ok 1 ""
check "SSLKEYLOGFILE does not reach curl" bash -c '! grep -qaF SSLKEYLOGFILE "$1"' _ "${D}/env.1"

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

echo "# Stop"
new_case
step "${T}/stop.sh"
check "the last step always fails, with one fixed line" \
  test "${RC}" -ne 0 -a "$(cat "${D}/log")" == "::error::verifix: verify_not_available"
check "it is the last step" test "$(yq '.jobs.verify.steps[-1].id' "${wf}")" == "stop"
check "no step left a file in its working directory or in HOME" test ! -e "${T}/dirty"
finish
