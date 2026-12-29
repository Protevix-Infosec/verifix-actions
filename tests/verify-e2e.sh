#!/usr/bin/env bash
# End-to-end: both jobs of verify.yml, step by step and unmodified (see job.sh),
# with the published runner bundle, the pinned Opengrep and rules, and Bandit
# from PyPI, on a small git repository with seeded vulnerabilities. Only the
# checkout, the artifact store, the fix bundle's fetch, the OIDC token and the
# callback are stand-ins.
#
# Usage: bash tests/verify-e2e.sh   (from the repository root; needs github.com
# and pypi.org)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
# shellcheck source=tests/job.sh
source "${here}/job.sh"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
export VFX_REAL=yes

# The repository: the vulnerable samples, configuration that tries to switch
# both engines off, and files that leave a mark if anything runs or loads them.
JOB_ORIGIN="${T}/origin"
mkdir "${JOB_ORIGIN}"
cp -r "${here}/fixtures/bandit/vulnerable/." "${JOB_ORIGIN}"
cp "${here}"/fixtures/bandit/hostile/{bandit.yaml,pip.conf,pyproject.toml,setup.cfg} "${JOB_ORIGIN}"
cp -r "${here}"/fixtures/repo/.[a-z]* "${JOB_ORIGIN}"
printf 'sql.py\npkg/\n' > "${JOB_ORIGIN}/.semgrepignore"
for name in setup.py conftest.py sitecustomize.py json.py bandit.py; do
  echo 'open(__file__ + ".VFXRAN", "w").close()' > "${JOB_ORIGIN}/${name}"
done
git -c init.defaultBranch=main init -q "${JOB_ORIGIN}"
git -C "${JOB_ORIGIN}" config uploadpack.allowAnySHA1InWant true
git -C "${JOB_ORIGIN}" add -A
git -C "${JOB_ORIGIN}" -c user.name=x -c user.email=x@example.invalid commit -q -m x
commit="$(git -C "${JOB_ORIGIN}" rev-parse HEAD)"
# The first function is fixed, the second one is not.
{ sed '/^def find_user_fstring/,$d' "${here}/fixtures/bandit/patched/sql.py"
  sed -n '/^def find_user_fstring/,$p' "${here}/fixtures/bandit/vulnerable/sql.py"; } > "${T}/half.py"
left="$(grep -n 'cur.execute(f' "${T}/half.py" | cut -d : -f 1)"

whole="platform validate fetch runner check tools checkout commit apply engines results upload"
# sent <name>: both jobs end well, one callback was sent, and its body agrees.
sent() {
  run_job report
  body="${JOB}/net/callback.body.1"
  check "$1: the report job sends one callback" test -z "${FAILED}" -a "$(wc -l < "${JOB}/net/callback.calls")" -eq 1
  if [[ -n "${FAILED}" ]]; then show_job; fi
  check "$1: the body's fields agree with each other" body_agrees "${body}"
  check "$1: the nonce and the capability are only where they belong" job_secrets_kept
  check "$1: nothing of the repository was run" test -z "$(find "${JOB}" -name '*VFXRAN*' -print -quit)"
  check "$1: no source text in the body or a log" absent -rE "VFXCANARY|SELECT id" "${body}" "${JOB}"/*/log
}
# is_body <name> <jq object>: these fields of the body, exactly.
is_body() {
  if jq -e --argjson want "$2" '{verify_status, failure_code, engines: [.engines[].status], rescan, cross_engine} == $want' \
    "${body}" > /dev/null; then
    pass "$1"
  else
    flunk "$1"
    jq -c . "${body}" 2> /dev/null | sed 's/^/#   /'
  fi
}

echo "# A fix that leaves nothing"
new_job "${T}/good"
fix_bundle "${JOB_ORIGIN}" sql.py "${here}/fixtures/bandit/patched/sql.py" bandit "${T}/bundle"
job_event "${commit}" "${T}/bundle"
run_job verify
check "good: every step ran and none failed" test "${RAN}" == "${whole}" -a -z "${FAILED}"
if [[ -n "${FAILED}" ]]; then show_job; fi
sent good
is_body "good: both engines are ok and find nothing" '{"verify_status":"ok","failure_code":null,"engines":["ok","ok"],
  "rescan":{"files":[{"path":"sql.py","status":"scanned","results":[]}]},
  "cross_engine":{"error_code":null,"skipped_count":0,"files":[{"path":"sql.py","status":"scanned","results":[]}]}}'
check "good: the patched tree has the fix" cmp "${JOB}/verify/ws/patched/sql.py" "${here}/fixtures/bandit/patched/sql.py"
check "good: the checkout is unchanged" test -z "$(git -C "${JOB}/verify/ws/original" status --porcelain)"
check "good: the runner bundle is the one built from this repository" \
  cmp "${JOB}/verify/rt/verifix-runner/verify/verify.sh" "${repo}/verify/verify.sh"

echo "# A fix that leaves a finding"
new_job "${T}/half"
fix_bundle "${JOB_ORIGIN}" sql.py "${T}/half.py" bandit "${T}/bundle"
job_event "${commit}" "${T}/bundle"
run_job verify
check "half: every step ran and none failed" test "${RAN}" == "${whole}" -a -z "${FAILED}"
if [[ -n "${FAILED}" ]]; then show_job; fi
sent half
is_body "half: both engines are ok and report line ${left}" "$(jq -n --argjson line "${left}" '
  {verify_status: "ok", failure_code: null, engines: ["ok", "ok"],
   rescan: {files: [{path: "sql.py", status: "scanned", results: [
     {rule_id: "python_sql_rule-hardcoded-sql-expression", start_line: $line, end_line: $line},
     {rule_id: "verifix-python-sql-format", start_line: $line, end_line: $line}]}]},
   cross_engine: {error_code: null, skipped_count: 0, files: [{path: "sql.py", status: "scanned", results: [
     {check_id: "B608", line: $line, cwe: 89}]}]}}')"

echo "# A bundle that is not the dispatched one"
new_job "${T}/other"
job_event "${commit}" "${T}/bundle" '.client_payload.bundle_sha256 = "0" * 64'
run_job verify
check "other: only the steps for the failure's result ran" \
  test "${RAN}" == "platform validate fetch runner results upload" -a -z "${FAILED}"
sent other
is_body "other: the bundle's fetch failed, and no engine ran" \
  '{"verify_status":"failed","failure_code":"bundle_fetch_failed","engines":["not_run","not_run"],"rescan":null,"cross_engine":null}'
finish
