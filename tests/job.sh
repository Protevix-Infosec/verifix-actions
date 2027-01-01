# shellcheck shell=bash
# Runs the jobs of verify.yml step by step, for tests/verify-workflow.sh and
# tests/verify-e2e.sh. Sourced after lib.sh, not run.
#
# It takes everything from the workflow: the order of the steps, their exact
# scripts, conditions, env and action settings, and the outputs of the job. Only
# what GitHub and Verifix do is replaced: the three actions (action_* below),
# and curl for the bundle, the OIDC token and the callback (see
# fixtures/verify/curl-stub.sh). Text that this file does not know, such as
# another expression or condition, stops the job, so a change cannot pass
# unnoticed.
#
# sandbox.sh and regression.sh of the runner bundle change the machine. So after
# the step runner they are replaced by stand-ins too, unless a test sets
# JOB_SANDBOX to "real".
#
# new_job <dir> sets JOB, a directory with
#   event.json   the dispatch event, written by job_event
#   net/         what the curl stub and the two stand-ins answer and record
#   verify/, report/   for each job: rt (RUNNER_TEMP), ws (GITHUB_WORKSPACE),
#                      out/<step> (GITHUB_OUTPUT), files/<step>.env and .path
#                      (GITHUB_ENV and GITHUB_PATH) and log/<step>
#   artifact/<id>/<name>, outputs   what the verify job leaves for report
# run_job <verify|report> sets RAN, the steps that ran, and FAILED, the step
# that failed or nothing.
job_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JOB_WORKFLOW="${JOB_WORKFLOW:-$(dirname "${job_here}")/.github/workflows/verify.yml}"
JOB_NONCE="Nq3-xV_9kLm2PzR7sTuWyB4cDeFgHiJ5aKbMnOpQrSA"
JOB_CAPABILITY="-Cz8wXyV6uT_sRqP5oNmLkJ4iHgFeDcB3aZ2yX1wVu8"
JOB_ID="11111111-2222-4333-8444-555555555555"
# A script to run in place of a step's own one, by step id.
declare -A REPLACE=()
JOB_SANDBOX=stand-in

new_job() {
  JOB="$1"
  mkdir -p "${JOB}/net/files" "${JOB}/bin-verify" "${JOB}/bin-report"
  yq -o=json . "${JOB_WORKFLOW}" > "${JOB}/workflow.json" || return 1
  cp "${job_here}/fixtures/verify/curl-stub.sh" "${JOB}/bin-verify/curl"
  cp "${job_here}/fixtures/verify/curl-stub.sh" "${JOB}/bin-report/curl"
  # Only the waits between callbacks: verify.sh really needs its own.
  # shellcheck disable=SC2016 # the stub expands it.
  printf '#!/bin/bash\necho "$1" >> "${VFX_NET}/sleeps"\n' > "${JOB}/bin-report/sleep"
  chmod 0755 "${JOB}"/bin-*/*
  REPLACE=()
}

# fix_bundle <checkout> <path> <new file> <bandit|none> <out>: a bundle that
# replaces all lines of one file, for the commit that is checked out.
fix_bundle() {
  jq -n -c -j -S --arg commit "$(git -C "$1" rev-parse HEAD)" --arg blob "$(git -C "$1" hash-object --no-filters "$2")" \
    --arg path "$2" --arg engine "$4" --rawfile old "$1/$2" --rawfile new "$3" '
    def lines: rtrimstr("\n") | split("\n");
    {schema: 1, commit_sha: $commit, cross_engine: $engine, covered_files: [$path], test_files: [],
     source_files: [{path: $path, blob_sha: $blob,
       edits: [{start_line: 1, end_line: ($old | lines | length), new_lines: ($new | lines)}]}]}' > "$5"
}

# job_event <commit> <bundle file> [jq program]: the dispatch, and the bundle
# that the API then returns.
job_event() {
  cp "$2" "${JOB}/net/bundle"
  jq -n --arg n "${JOB_NONCE}" --arg c "${JOB_CAPABILITY}" --arg j "${JOB_ID}" --arg s "$1" \
    --arg b "$(sha256sum "$2" | cut -d ' ' -f 1)" '
    {action: "verifix-scan", branch: "main", client_payload: {schema_version: 2, kind: "verify", scan_job_id: $j,
     commit_sha: $s, language_profile: "python-3.12", nonce: $n, bundle_sha256: $b, bundle_capability: $c}}
    | '"${3:-.}" > "${JOB}/event.json"
}

payload() { jq -r --arg name "$1" '.client_payload[$name]' "${JOB}/event.json"; }
# value_of <file> <name>: from lines name=value; empty without one, as on GitHub.
value_of() { sed -n "s/^$2=//p" "$1" 2> /dev/null | tail -n 1; }

# resolve <text>: prints it with its expressions filled in.
resolve() {
  local text="$1" done_text="" name value
  while [[ "${text}" == *'${{'* ]]; do
    done_text+="${text%%'${{'*}"
    text="${text#*'${{ '}"
    name="${text%%' }}'*}"
    text="${text#*' }}'}"
    case "${name}" in
      inputs.schema_version) value="$(payload schema_version)" ;;
      inputs.scan_job_id | inputs.commit_sha | inputs.language_profile) value="$(payload "${name#inputs.}")" ;;
      github.event.action) value="$(jq -r .action "${JOB}/event.json")" ;;
      github.event.client_payload.bundle_sha256) value="$(payload bundle_sha256)" ;;
      runner.environment) value=github-hosted ;;
      runner.temp) value="${job_dir}/rt" ;;
      steps.*.outputs.*) value="${name#steps.}"; value="$(value_of "${job_dir}/out/${value%%.*}" "${value##*.}")" ;;
      needs.verify.outputs.*) value="$(value_of "${JOB}/outputs" "${name##*.}")" ;;
      *) echo "job: unknown expression ${name}" >&2; return 1 ;;
    esac
    done_text+="${value}"
  done
  printf '%s' "${done_text}${text}"
}

# The three actions. with <name>: the value of a setting.
with() { resolve "$(jq -r --arg name "$1" '.with[$name] | if . == null then "" else tostring end' <<< "${step_json}")"; }
action_checkout() {
  local to
  to="${job_dir}/ws/$(with path)"
  git -c init.defaultBranch=main init -q "${to}" \
    && git -C "${to}" fetch -q --depth "$(with fetch-depth)" "file://${JOB_ORIGIN}" "$(with ref)" \
    && git -C "${to}" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
}
action_upload-artifact() {
  local file name
  file="$(with path)"
  name="${file##*/}"
  [[ "$(with archive)" == "false" && "$(with overwrite)" == "false" && -f "${file}" && ! -e "${JOB}/artifact/77/${name}" ]] || return 1
  mkdir -p "${JOB}/artifact/77"
  cp "${file}" "${JOB}/artifact/77/${name}"
  printf 'artifact-id=77\nartifact-digest=%s\n' "$(sha256sum "${file}" | cut -d ' ' -f 1)" >> "${job_dir}/out/$1"
}
action_download-artifact() {
  local from to
  from="${JOB}/artifact/$(with artifact-ids)"
  to="$(with path)"
  [[ "$(with digest-mismatch)" == "error" && -d "${from}" ]] && mkdir -p "${to}" && cp "${from}"/* "${to}"
}

# may_run <condition>: without one, a step runs unless an earlier one failed,
# and this file stops at a failure anyway.
may_run() {
  local re="^steps\.([a-z]+)\.outputs\.([a-z]+) == '([a-z]+)'\$"
  if [[ -z "$1" ]]; then return 0; fi
  if [[ ! "$1" =~ $re ]]; then FAILED="unknown condition: $1"; return 1; fi
  [[ "$(value_of "${job_dir}/out/${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")" == "${BASH_REMATCH[3]}" ]]
}

# place_stand_ins: in the unpacked runner bundle, which is read-only.
place_stand_ins() {
  local name to="${job_dir}/rt/verifix-runner/verify"
  for name in sandbox regression; do
    chmod u+w "${to}/${name}/${name}.sh" && cp "${job_here}/fixtures/verify/${name}-standin.sh" "${to}/${name}/${name}.sh" || return 1
  done
}

run_job() {
  local job="$1" job_dir="${JOB}/$1" count i id step_json uses script name text
  local -a variables
  RAN=""
  FAILED=""
  mkdir -p "${job_dir}/rt" "${job_dir}/ws" "${job_dir}/out" "${job_dir}/files" "${job_dir}/log" "${job_dir}/home"
  count="$(jq --arg job "${job}" '.jobs[$job].steps | length' "${JOB}/workflow.json")"
  for ((i = 0; i < count; i++)); do
    step_json="$(jq -c --arg job "${job}" --argjson i "${i}" '.jobs[$job].steps[$i]' "${JOB}/workflow.json")"
    id="$(jq -r .id <<< "${step_json}")"
    if ! may_run "$(jq -r '.if // ""' <<< "${step_json}")"; then
      if [[ -n "${FAILED}" ]]; then return; fi
      continue
    fi
    RAN+="${RAN:+ }${id}"
    : >> "${job_dir}/out/${id}"
    # A test can change something just before a step.
    if declare -F "before_${id}" > /dev/null; then "before_${id}"; fi
    uses="$(jq -r '.uses // ""' <<< "${step_json}")"
    if [[ -n "${uses}" ]]; then
      name="${uses#actions/}"
      "action_${name%@*}" "${id}" > "${job_dir}/log/${id}" 2>&1 || { FAILED="${id}"; return; }
      continue
    fi
    variables=()
    while IFS='=' read -r name text; do
      text="$(resolve "${text}")" || { FAILED="${id}"; return; }
      variables+=("${name}=${text}")
    done < <(jq -r --argjson step "${step_json}" --arg job "${job}" \
      '((.jobs[$job].env // {}) + ($step.env // {})) | to_entries[] | "\(.key)=\(.value)"' "${JOB}/workflow.json")
    if [[ "${job}" == "report" ]]; then
      variables+=(ACTIONS_ID_TOKEN_REQUEST_URL=https://token.invalid/x?a=b ACTIONS_ID_TOKEN_REQUEST_TOKEN=request.token-1)
    fi
    script="${REPLACE[${id}]:-}"
    if [[ -z "${script}" ]]; then
      script="${job_dir}/${id}.sh"
      jq -j .run <<< "${step_json}" > "${script}"
    fi
    : > "${job_dir}/files/${id}.env"
    : > "${job_dir}/files/${id}.path"
    (
      cd "${job_dir}/ws" || exit 125
      exec env -i PATH="${JOB}/bin-${job}:/usr/bin:/bin" HOME="${job_dir}/home" LANG=C.UTF-8 RUNNER_OS=Linux RUNNER_ARCH=X64 \
        RUNNER_TEMP="${job_dir}/rt" GITHUB_WORKSPACE="${job_dir}/ws" GITHUB_OUTPUT="${job_dir}/out/${id}" \
        GITHUB_EVENT_PATH="${JOB}/event.json" GITHUB_EVENT_NAME=repository_dispatch GITHUB_RUN_ATTEMPT=1 \
        GITHUB_ENV="${job_dir}/files/${id}.env" GITHUB_PATH="${job_dir}/files/${id}.path" \
        VFX_NET="${JOB}/net" VFX_REAL="${VFX_REAL:-}" "${variables[@]}" \
        bash --noprofile --norc -eo pipefail "${script}"
    ) < /dev/null > "${job_dir}/log/${id}" 2>&1 || { FAILED="${id}"; return; }
    if [[ "${id}" == "runner" && "${JOB_SANDBOX}" != "real" ]]; then
      place_stand_ins || { FAILED="stand-ins"; return; }
    fi
  done
  : > "${JOB}/outputs.${job}"
  while IFS='=' read -r name text; do
    echo "${name}=$(resolve "${text}")" >> "${JOB}/outputs.${job}"
  done < <(jq -r --arg job "${job}" '.jobs[$job].outputs // {} | to_entries[] | "\(.key)=\(.value)"' "${JOB}/workflow.json")
  if [[ "${job}" == "verify" ]]; then cp "${JOB}/outputs.verify" "${JOB}/outputs"; fi
}

# job_failed_with <name> <step> <code>: the job failed in this step, with this
# code, and left neither outputs nor an artifact.
job_failed_with() {
  if [[ "${FAILED}" == "$2" && ! -e "${JOB}/outputs" && ! -e "${JOB}/artifact" ]] \
    && grep -qxF "::error::verifix: $3" "${JOB}/verify/log/$2"; then
    pass "$1"
  else
    flunk "$1 (ran ${RAN}; failed ${FAILED})"
    show_job
  fi
}
show_job() {
  local file
  for file in "${JOB}"/verify/log/* "${JOB}"/report/log/*; do
    if [[ -s "${file}" ]]; then echo "# ${file##*/}"; tail -n 4 "${file}" | sed 's/^/#   /'; fi
  done
}

# absent <grep arguments>: grep read everything and found nothing. An error of
# grep, such as a missing file, is not "nothing found".
absent() {
  local rc=0
  grep -q "$@" || rc=$?
  [[ "${rc}" -eq 1 ]]
}

# only_known <n> <n grep arguments> <grep arguments>: each line that the second
# list finds matches the first list, the known lines. No pipe, because a grep
# that stops early or fails in one must not look like "nothing found".
only_known() {
  local -a known=("${@:2:$1}")
  local found rc=0
  shift "$(($1 + 1))"
  found="$(mktemp)" || return 1
  grep "$@" > "${found}" || rc=$?
  if (( rc <= 1 )); then
    rc=0
    grep -av "${known[@]}" "${found}" > /dev/null || rc=$?
    # 1: no other line. 0: another line. More: an error.
    if (( rc == 1 )); then rm -f "${found}"; return 0; fi
  fi
  rm -f "${found}"
  return 1
}

# job_secrets_kept: the nonce and the capability are only in the event file, in
# the mask commands of the log, in curl's standard input and in the callback
# body, and in no argument or environment of curl.
job_secrets_kept() {
  only_known 2 -E '/log/(validate|body):::add-mask::[A-Za-z0-9_-]{43}$' \
    -raF -e "${JOB_NONCE}" -e "${JOB_CAPABILITY}" --exclude=event.json --exclude=bundle.stdin --exclude='callback.body.*' "${JOB}"
}

# body_agrees <body>: the fields of a callback body and how they depend on each
# other (ADR-0035 section 4), written apart from the workflow's own check.
body_agrees() {
  jq -e --arg commit "$(payload commit_sha)" --arg hash "$(payload bundle_sha256)" --arg nonce "${JOB_NONCE}" --arg id "${JOB_ID}" \
    --arg digest "$(value_of "${JOB}/outputs" artifact_digest)" '
    (keys_unsorted == ["version", "kind", "scan_job_id", "nonce", "commit_sha", "artifact_digest", "bundle_sha256",
      "verify_status", "failure_code", "engines", "rescan", "cross_engine", "differential", "regression"])
    and .version == 2 and .kind == "verify" and .scan_job_id == $id and .nonce == $nonce and .commit_sha == $commit
    and .artifact_digest == $digest and .differential == null
    and (.verify_status == "failed") == (.regression == null)
    and (.regression == null or (.regression
      | keys == ["failed", "passed", "skipped", "status"]
        and ([.passed, .failed, .skipped] | all(. == null or (type == "number" and . >= 0 and . == floor)))
        and (.status != "passed" or (.passed > 0 and .failed == 0))
        and (.status != "failed" or .failed > 0)
        and (.status != "isolation_failed" or [.passed, .failed, .skipped] == [null, null, null])
        and (.status | IN("passed", "failed", "baseline_failed", "flaky", "no_tests", "timeout", "output_capped",
          "isolation_failed", "setup_error"))))
    and [.engines[] | .engine, .version] == ["opengrep", "1.33.1", "bandit", "1.9.4"]
    and (.verify_status == "failed") == (.failure_code != null)
    and (.verify_status == "failed") == (.rescan == null)
    and (.bundle_sha256 == if .failure_code == "bundle_fetch_failed" then null else $hash end)
    and (.engines[0].status == "not_run") == (.rescan == null)
    and (.engines[1].status == "not_run") == (.cross_engine == null)
    and (.rescan == null or .engines[0].status == "ok" or all(.rescan.files[]; .status == "not_scanned" and .results == []))
    and (.cross_engine == null
      or (.engines[1].status == "ok") == (.cross_engine.error_code == null)
        and [.cross_engine.files[].path] == [.rescan.files[].path])' "$1" > /dev/null
}
