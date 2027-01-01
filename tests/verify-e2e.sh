#!/usr/bin/env bash
# End-to-end: both jobs of verify.yml, step by step and unmodified (see job.sh),
# with the published runner bundle, the pinned Opengrep and rules, and Bandit
# from PyPI, on a small git repository with seeded vulnerabilities. Only the
# checkout, the artifact store, the fix bundle's fetch, the OIDC token and the
# callback are stand-ins.
#
# In one case the sandbox and the regression run are real too: it installs pytest
# and runs the tests of a second repository. That changes the machine, so it is
# done only in a job or as root in a container with systemd (tests/machine.sh),
# and the machine is cleaned after it. Elsewhere, and in the other cases, the two
# scripts are stand-ins.
#
# Usage: bash tests/verify-e2e.sh   (from the repository root; needs github.com
# and pypi.org)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
# shellcheck source=tests/machine.sh
source "${here}/machine.sh"
real=""
if [[ -n "${in_job}" || "${1:-}" == "in-container" || ( "$(id -u)" -eq 0 && -e /.dockerenv && -d /run/systemd/system ) ]]; then
  on_machine verify-e2e.sh "$@"
  real=yes
fi
# shellcheck source=tests/job.sh
source "${here}/job.sh"
cache=""
tools=/opt/hostedtoolcache/Python/3.12.3
if [[ -n "${real}" && -z "${in_job}" && ( -e "${tools}" || -L "${tools}" ) ]]; then no_setup "already there: ${tools}"; fi
if [[ -n "${real}" ]]; then take_machine; fi
T="$(mktemp -d)" || exit 1
clean_up() {
  local rc=0
  if [[ -n "${real}" ]]; then leave_machine || rc=1; fi
  chmod -R u+w "${T}" 2> /dev/null
  rm -rf "${T}"
  if [[ -n "${cache}" ]]; then sudo rm -rf "${cache}"; fi
  if [[ "${rc}" -ne 0 ]]; then exit 1; fi
}
trap clean_up EXIT
if [[ -n "${real}" && -z "${in_job}" ]]; then
  # The tool cache of the machine, with one version, for a container.
  cache="${tools}"
  sudo mkdir -p "${cache}/x64/bin"
  sudo ln -s /usr/bin/python3.12 "${cache}/x64/bin/python3.12"
  sudo touch "${cache}/x64.complete"
fi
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
# The second repository, for the real regression run: the same, but with tests, and
# without the files that would replace a module of Python in the tests. Its
# conftest.py leaves the mark wherever it runs, and lets the tests pass only in run 1
# of the sandbox.
tested="${T}/tested"
cp -r "${JOB_ORIGIN}" "${tested}"
rm "${tested}"/{setup.py,sitecustomize.py,json.py}
cp "${here}/fixtures/verify/regression/pytest.lock.txt" "${tested}/requirements.txt"
cat >> "${tested}/conftest.py" << 'PYTHON'

with open("/proc/self/cgroup") as file:
    assert "vfx-run1.service" in file.read()
PYTHON
cat > "${tested}/test_sql.py" << 'PYTHON'
import sqlite3

import sql


def users():
    connection = sqlite3.connect(":memory:")
    connection.execute("CREATE TABLE users (id INTEGER, name TEXT)")
    connection.execute("INSERT INTO users VALUES (7, 'x')")
    return connection


def test_find_user():
    assert sql.find_user(users(), "x") == [(7,)]


def test_the_fix():
    assert sql.find_user(users(), "' OR 1=1 --") == []
PYTHON
git -C "${tested}" add -A
git -C "${tested}" -c user.name=x -c user.email=x@example.invalid commit -q -m y
# The first function is fixed, the second one is not.
{ sed '/^def find_user_fstring/,$d' "${here}/fixtures/bandit/patched/sql.py"
  sed -n '/^def find_user_fstring/,$p' "${here}/fixtures/bandit/vulnerable/sql.py"; } > "${T}/half.py"
left="$(grep -n 'cur.execute(f' "${T}/half.py" | cut -d : -f 1)"

whole="platform validate fetch runner check tools checkout commit apply engines regression results upload"
stood_in='{"status":"passed","passed":3,"failed":0,"skipped":1}'
# sent <name>: both jobs end well, one callback was sent, and its body agrees.
sent() {
  run_job report
  body="${JOB}/net/callback.body.1"
  check "$1: the report job sends one callback" test -z "${FAILED}" -a "$(wc -l < "${JOB}/net/callback.calls")" -eq 1
  if [[ -n "${FAILED}" ]]; then show_job; fi
  check "$1: the body's fields agree with each other" body_agrees "${body}"
  check "$1: the nonce and the capability are only where they belong" job_secrets_kept
  check "$1: nothing of the repository was run outside the sandbox" test -z "$(find "${JOB}" -name '*VFXRAN*' -print -quit)"
  check "$1: no source text in the body or a log" absent -rE "VFXCANARY|SELECT id" "${body}" "${JOB}"/*/log
}
# is_body <name> <jq object>: these fields of the body, exactly.
is_body() {
  if jq -e --argjson want "$2" '{verify_status, failure_code, engines: [.engines[].status], rescan, cross_engine, regression} == $want' \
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
  "cross_engine":{"error_code":null,"skipped_count":0,"files":[{"path":"sql.py","status":"scanned","results":[]}]},
  "regression":'"${stood_in}}"
check "good: the patched tree has the fix" cmp "${JOB}/verify/ws/patched/sql.py" "${here}/fixtures/bandit/patched/sql.py"
check "good: the checkout is unchanged" test -z "$(git -C "${JOB}/verify/ws/original" status --porcelain)"
check "good: the runner bundle is the one built from this repository" \
  cmp "${JOB}/verify/rt/verifix-runner/verify/verify.sh" "${repo}/verify/verify.sh"

echo "# A fix that leaves a finding, with the tests of the repository"
JOB_ORIGIN="${tested}"
regression="${stood_in}"
if [[ -n "${real}" ]]; then
  JOB_SANDBOX=real
  regression='{"status":"passed","passed":2,"failed":0,"skipped":0}'
fi
new_job "${T}/half"
fix_bundle "${JOB_ORIGIN}" sql.py "${T}/half.py" bandit "${T}/bundle"
job_event "$(git -C "${JOB_ORIGIN}" rev-parse HEAD)" "${T}/bundle"
run_job verify
JOB_SANDBOX=stand-in
check "half: every step ran and none failed" test "${RAN}" == "${whole}" -a -z "${FAILED}"
if [[ -n "${FAILED}" ]]; then show_job; fi
sent half
check "half: the log line of the tag gate" \
  test "$(cat "${JOB}/verify/log/results")" == "verifix: verify ok, opengrep ok, bandit ok, regression passed"
if [[ -n "${real}" ]]; then
  check "half: the sandbox and the regression run were those of the published bundle" test ! -e "${JOB}/net/sandbox.calls" -a ! -e "${JOB}/net/regression.argv"
  check "half: the sandbox passed its checks" grep -qxF "verifix: sandbox ready" "${JOB}/verify/log/engines"
  check "half: no process of the sandbox's user is left" test -z "$(ps -u vfxtest -o pid= 2> /dev/null)"
else
  not_shown "the real regression run"
fi
is_body "half: both engines are ok and report line ${left}, and the tests pass" "$(jq -n --argjson line "${left}" --argjson regression "${regression}" '
  {verify_status: "ok", failure_code: null, engines: ["ok", "ok"], regression: $regression,
   rescan: {files: [{path: "sql.py", status: "scanned", results: [
     {rule_id: "python_sql_rule-hardcoded-sql-expression", start_line: $line, end_line: $line},
     {rule_id: "verifix-python-sql-format", start_line: $line, end_line: $line}]}]},
   cross_engine: {error_code: null, skipped_count: 0, files: [{path: "sql.py", status: "scanned", results: [
     {check_id: "B608", line: $line, cwe: 89}]}]}}')"

echo "# A bundle that is not the dispatched one"
JOB_ORIGIN="${T}/origin"
new_job "${T}/other"
job_event "${commit}" "${T}/bundle" '.client_payload.bundle_sha256 = "0" * 64'
run_job verify
check "other: only the steps for the failure's result ran" \
  test "${RAN}" == "platform validate fetch runner results upload" -a -z "${FAILED}"
sent other
is_body "other: the bundle's fetch failed, and no engine ran" \
  '{"verify_status":"failed","failure_code":"bundle_fetch_failed","engines":["not_run","not_run"],"rescan":null,"cross_engine":null,"regression":null}'
finish
