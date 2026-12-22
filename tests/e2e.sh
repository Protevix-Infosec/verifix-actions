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
split_step "${T}/scan.sh" "${T}/scan-lib.sh" "${T}/scan-main.sh" || exit 1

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

echo "# Target selection: the size check's lists against the real engine"
# Small files in every shape the engine may select by, plus two around the
# size limit. If an engine or rules bump changes what is selected, one of
# these fails: update the constants in scan.yml (docs/RELEASING.md).
check "the bundle's rule languages are the ones the size check covers" test \
  "$(find "${RT}/verifix-rules/rules" -name '*.yml' -exec yq -N '.rules[].languages[]' {} + | sort -u | paste -sd,)" \
  == "java,javascript,python,typescript"
zoo="${T}/zoo"
mkdir -p "${zoo}/.hidden" "${zoo}/node_modules" "${zoo}/dir.py" "${zoo}/.git"
# Every extension in Opengrep 1.33.1's lang.json, then other likely ones.
for ext in C Dockerfile R bash c c++ cairo cc circom cjs cl clj cljc cljs cls cpp cr cs cxx d.ts dart dockerfile \
  edn el ex exs go h hack hck hcl hh hpp htm html hxx inl ipp ipynb java jl js json jsonnet jsx kt ktm kts \
  libsonnet lisp lua min.js mjs ml mli move pcc php phtml plist promql proto py pyi ql qll r rb rs scala scm sh \
  sol ss swift tf tfvars tpl tpp trigger ts tsx vb vue xml yaml yml \
  PY Py JS TS Java pyw pyx pyz mts cts d.mts es6 es jsm jse json5 js.map jsp astro svelte png txt; do
  echo 'x = 1' > "${zoo}/f.${ext}"
done
for f in .py .hidden/a.py node_modules/n.js dir.py/in.js "a b.py" $'new\nline.py' -dash.py .git/h.py; do
  echo 'x = 1' > "${zoo}/${f}"
done
ln -s f.py "${zoo}/link.py"
ln -s f.txt "${zoo}/link-txt.py"
ln -s .hidden "${zoo}/linkdir"
for w in python python2 python3 python3.12 pypy node nodejs js ts-node tsx deno bun bash sh ruby php java; do
  printf '#!/usr/bin/env %s\nx = 1\n' "${w}" > "${zoo}/sb-${w}"
done
printf '#!/usr/bin/python -u\nx = 1\n' > "${zoo}/sb-args"
printf '#!/usr/bin/env python\nx = 1\n' > "${zoo}/sb-named.txt"
printf 'see index.js\nx = 1\n' > "${zoo}/sb-no-hashbang"
chmod 755 "${zoo}"/sb-*
printf '#!/usr/bin/env python\nx = 1\n' > "${zoo}/noexec"
head -c 1000000 /dev/zero | tr '\0' '#' > "${zoo}/limit-at.py"
head -c 1000001 /dev/zero | tr '\0' '#' > "${zoo}/limit-over.py"
zoo_status="$(RUNNER_TEMP="${RT}" bash -c 'source "$1"; run_opengrep "$2/verifix-engine/opengrep" "$2/verifix-rules/rules" "$3" "$4"' \
  _ "${T}/scan-lib.sh" "${RT}" "${zoo}" "${T}/zoo-raw.json")"
check "the engine runs on the selection tree" test "${zoo_status}" == "ok"
# The check's own selection, with the limit at 0 so that size plays no part.
RUNNER_TEMP="${RT}" bash -c 'source "$1"; OPENGREP_MAX_TARGET_BYTES=0; list_oversized_targets "$2" "$3"' \
  _ "${T}/scan-lib.sh" "${zoo}" "${T}/zoo-list"
check "the check lists the selection tree" test $? -eq 0
jq -Rs 'split("\u0000") | map(select(. != "") | ltrimstr("./")) | sort' "${T}/zoo-list" > "${T}/zoo-ours.json"
jq --arg root "${zoo}/" '[.paths.scanned[] | ltrimstr($root)] | sort' "${T}/zoo-raw.json" > "${T}/zoo-engine.json"
check "the engine scans a target at the limit and drops one over it" jq -e \
  'index("limit-at.py") != null and index("limit-over.py") == null and length > 20' "${T}/zoo-engine.json"
check "every file the engine selects is on the check's list" jq -n -e \
  --slurpfile e "${T}/zoo-engine.json" --slurpfile o "${T}/zoo-ours.json" '$e[0] - $o[0] == []'
# Beyond the engine's own selection: the file it dropped for its size, and
# scripts whose first line has a shebang word but does not end with it.
check "the check's list adds only the known doubtful scripts" jq -n -e \
  --slurpfile e "${T}/zoo-engine.json" --slurpfile o "${T}/zoo-ours.json" \
  '$o[0] - $e[0] == ["limit-over.py", "sb-args", "sb-python3.12"]'

echo "# A target just over the limit fails the scan; other large files do not"
cp -a "${here}/fixtures/repo" "${T}/large"
truncate -s 1000001 "${T}/large/package-lock.json" "${T}/large/logo.png"
scan_repo "${T}/large" large-other
check "oversized lockfile and image: still ok with 7 findings" jq -e \
  '.scan_status == "ok" and (.findings | length) == 7' "${RESULTS}"
head -c 1000001 /dev/zero | tr '\0' '#' > "${T}/large/big.py"
scan_repo "${T}/large" large-target
check "1000001-byte big.py: engine_error, incomplete, no findings" jq -e \
  '.scan_status == "engine_error" and .engines[0].status == "incomplete" and .findings == []' "${RESULTS}"

echo "# D3: a file the real engine can only partly parse"
cp -a "${here}/fixtures/repo" "${T}/syntax"
printf 'def broken(:\n  )))\nx = 1\n' > "${T}/syntax/broken.py"
printf 'import subprocess\n\ndef f(h):\n    subprocess.run("ping " + h, shell=True)\n' >> "${T}/syntax/broken.py"
scan_repo "${T}/syntax" partial
check "partly parsed file: engine_error, incomplete, no findings" jq -e \
  '.scan_status == "engine_error" and .engines[0].status == "incomplete" and .findings == []' "${RESULTS}"

echo "# AC-3: the real engine with a tampered rules download"
mkdir -p "${T}/shim"
cat > "${T}/shim/curl" << 'EOF'
#!/bin/bash
for url in "$@"; do :; done
if [[ "${url}" != *.tar ]]; then exec /usr/bin/curl "$@"; fi
while (( $# )); do if [[ "$1" == "--output" ]]; then echo tampered > "$2"; fi; shift; done
EOF
chmod 755 "${T}/shim/curl"
mkdir -p "${T}/badrules"
PATH="${T}/shim:${PATH}" RUNNER_TEMP="${T}/badrules" bash "${T}/fetch.sh" > "${T}/badrules.log" 2>&1
expect_code "tampered rules fail the fetch step" rules_hash_mismatch "${T}/badrules.log" $?
check "tampered rules are neither kept nor extracted" \
  test ! -e "${T}/badrules/verifix-rules.tar" -a ! -e "${T}/badrules/verifix-rules"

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
