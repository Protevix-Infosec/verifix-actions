#!/usr/bin/env bash
# End-to-end: the fetch step and the scan step from scan.yml, unmodified, with
# the real Opengrep 1.33.1 binary and the real rules-2026.12.1 asset, on
# tests/fixtures/repo. Then the report body step on the result.
#
# Usage: bash tests/e2e.sh   (from the repository root; needs github.com)
# Optional: VERIFIX_DEMO_FLASK=<path to verifix fixtures/demo-flask> also
# scans the Verifix demo app and checks its three seeded sinks.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
wf="${repo}/.github/workflows/scan.yml"
T="$(mktemp -d)"
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
export SCAN_JOB_ID="11111111-2222-4333-8444-555555555555"
export COMMIT_SHA="0123456789abcdef0123456789abcdef01234567"
export GITHUB_RUN_ATTEMPT=1
extract_step "${wf}" scan fetch "${T}/fetch.sh" || exit 1
extract_step "${wf}" scan scan "${T}/scan.sh" || exit 1
extract_step "${wf}" report body "${T}/body.sh" || exit 1

# scan_repo <dir> <label>: fetch, then scan, in a fresh RUNNER_TEMP.
scan_repo() {
  local d="${T}/$2"
  mkdir -p "${d}/rt" "${d}/ws"
  cp -a "$1" "${d}/ws/src"
  : > "${d}/out"
  RUNNER_TEMP="${d}/rt" bash "${T}/fetch.sh" > "${d}/fetch.log" 2>&1
  FETCH_RC=$?
  RUNNER_TEMP="${d}/rt" GITHUB_WORKSPACE="${d}/ws" GITHUB_OUTPUT="${d}/out" bash "${T}/scan.sh" > "${d}/scan.log" 2>&1
  SCAN_RC=$?
  RESULTS="${d}/rt/verifix-out/verifix-results-1.json"
  RT="${d}/rt"
}

echo "# Real fetch and scan of tests/fixtures/repo"
scan_repo "${here}/fixtures/repo" fixture
check "fetch step succeeds (real download, pins match, bundle accepted)" test "${FETCH_RC}" -eq 0
check "opengrep is installed read-only and executable" test -x "${RT}/verifix-engine/opengrep"
check "scan step succeeds" test "${SCAN_RC}" -eq 0
check "scan_status ok with opengrep 1.33.1 ok" jq -e \
  '.scan_status == "ok" and .engines == [{engine: "opengrep", version: "1.33.1", status: "ok"}]' "${RESULTS}"
# AC-9, AC-6: SQL injection (f-string in execute, and B608 shape) and command
# injection (Python and JavaScript), each with a nosem comment, in files the
# planted .semgrepignore lists. The planted .semgrep.yml, .semgrep/ and
# .opengrep.yml rule would add an unknown id and turn the scan into an error.
want='[
  ["app.py", 15, 15, "python_sql_rule-hardcoded-sql-expression"],
  ["app.py", 15, 15, "verifix-python-sql-format"],
  ["app.py", 22, 22, "python_sql_rule-hardcoded-sql-expression"],
  ["app.py", 22, 22, "verifix-python-sql-format"],
  ["app.py", 27, 27, "python_exec_rule-subprocess-popen-shell-true"],
  ["app.py", 27, 27, "verifix-python-subprocess-shell"],
  ["server.js", 6, 6, "verifix-js-child-process-exec"]
]'
check "exactly the expected findings: rule_id, path and lines" jq -e --argjson want "${want}" \
  '[.findings[] | [.path, .start_line, .end_line, .rule_id]] == $want' "${RESULTS}"
check "no planted rule id appears" bash -c '! grep -q planted "$1"' _ "${RESULTS}"
line15="$(sed -n 15p "${here}/fixtures/repo/app.py" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
check "match_sha256 is the SHA-256 of the collapsed matched line" jq -e \
  --arg h "$(printf '%s' "${line15}" | sha256sum | cut -d ' ' -f 1)" \
  '[.findings[] | select(.start_line == 15) | .match_sha256] == [$h, $h]' "${RESULTS}"
# AC-7
check "results keys are the closed v2 set" jq -e \
  'keys == ["commit_sha", "engines", "findings", "kind", "scan_job_id", "scan_status", "version"]' "${RESULTS}"
check "item keys are the closed six" jq -e \
  'all(.findings[]; keys == ["end_line", "engine", "match_sha256", "path", "rule_id", "start_line"])' "${RESULTS}"
check "snippet canary absent from results" bash -c '! grep -qE "VFXCANARY|SELECT|cur\.execute|shell=True|req\.query" "$1"' _ "${RESULTS}"
check "snippet canary absent from the step logs" bash -c '! grep -q VFXCANARY "$1"/fetch.log "$1"/scan.log' _ "${T}/fixture"
check "rules bundle came from the pinned asset, not the checkout" \
  test "$(jq -c . "${RT}/verifix-rules/meta/ruleset.json")" == '{"verifix":"verifix-rules-2026.12.1","gitlab":"gitlab-sast-rules-83144bd2+verifix.1"}'

echo "# Report body from the real results"
mkdir -p "${T}/b/verifix-in" "${T}/ev"
cp "${RESULTS}" "${T}/b/verifix-in/verifix-results-1.json"
jq -n --arg n "$(printf 'A%.0s' $(seq 1 43))" --arg s "${SCAN_JOB_ID}" --arg c "${COMMIT_SHA}" \
  '{client_payload: {nonce: $n, scan_job_id: $s, commit_sha: $c}}' > "${T}/ev/event.json"
RUNNER_TEMP="${T}/b" GITHUB_EVENT_PATH="${T}/ev/event.json" ARTIFACT_NAME="verifix-results-1.json" \
  ARTIFACT_DIGEST="sha256:$(sha256sum "${RESULTS}" | cut -d ' ' -f 1)" bash "${T}/body.sh" > "${T}/b.log" 2>&1
check "report body step accepts the real results" test $? -eq 0
check "body is v2, kind scan, 7 findings" jq -e \
  '.version == 2 and .kind == "scan" and .scan_status == "ok" and (.findings | length) == 7' "${T}/b/verifix-callback-body.json"
check "snippet canary absent from the body" bash -c '! grep -q VFXCANARY "$1"' _ "${T}/b/verifix-callback-body.json"

if [[ -n "${VERIFIX_DEMO_FLASK:-}" ]]; then
  echo "# Verifix fixtures/demo-flask"
  scan_repo "${VERIFIX_DEMO_FLASK}" demo
  check "demo-flask: SQL injection (28), command injection (35), path traversal (42)" jq -e '
    .scan_status == "ok" and
    ([.findings[] | [.path, .start_line, .rule_id]] | contains([
      ["app.py", 28, "verifix-python-sql-format"], ["app.py", 35, "verifix-python-subprocess-shell"],
      ["app.py", 42, "verifix-python-path-traversal"]]))' "${RESULTS}"
fi

finish
