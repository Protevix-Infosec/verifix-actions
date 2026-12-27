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
# engine_on <dir> <raw out>: the engine alone, with the fetched binary and
# rules and none of the step's checks. Prints its status.
engine_on() {
  RUNNER_TEMP="${RT}" bash -c 'source "$1"; run_opengrep "$2/verifix-engine/opengrep" "$2/verifix-rules/rules" "$3" "$4"' \
    _ "${T}/scan-lib.sh" "${RT}" "$1" "$2"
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

echo "# verify/opengrep/opengrep.sh with the real engine: the same results in the covered files"
# rescan <target> <covered> <name>: with the engine and rules fetched above.
rescan() {
  echo "$2" > "${T}/$3.covered"
  RUNNER_TEMP="${RT}" bash "${repo}/verify/opengrep/opengrep.sh" "$1" "${T}/$3.covered" "${T}/$3.json" 900 > "${T}/$3.log" 2>&1
}
cp -a "${here}/fixtures/repo" "${T}/patched"
echo 'nothing to scan' > "${T}/patched/notes.txt"
rescan "${T}/patched" '["server.js","notes.txt","app.py"]' rescan
check "the re-scan gives a document" test $? -eq 0
check "it is ok, with exactly the results of the scan" jq -e --argjson want "${want}" '
  .engine_version == "1.33.1" and .run_status == "ok"
  and [.files[] | .path as $path | .results[] | [$path, .start_line, .end_line, .rule_id]] == $want' "${T}/rescan.json"
check "files with a scanner are scanned, and a text file is not" jq -e \
  '[.files[] | [.path, .status]] == [["app.py", "scanned"], ["notes.txt", "not_scanned"], ["server.js", "scanned"]]' "${T}/rescan.json"
check "its log is one line" test "$(cat "${T}/rescan.log")" == "verifix: opengrep ok, 3 covered files, 1 not scanned, 7 results"
printf 'x = 1\n' > "${T}/patched/server.js"
printf 'x = 1\n' > "${T}/patched/app.py"
rescan "${T}/patched" '["app.py"]' rescan-clean
check "a covered file without a finding is scanned and has no results" jq -e \
  '.run_status == "ok" and .files == [{path: "app.py", status: "scanned", results: []}]' "${T}/rescan-clean.json"
# The file has a sink.
printf 'def broken(:\n  )))\nimport subprocess\n\ndef f(h):\n    subprocess.run("ping " + h, shell=True)\n' > "${T}/patched/broken.py"
rescan "${T}/patched" '["app.py"]' rescan-partial
check "a file that is only partly parsed: incomplete, and no covered file counts as scanned" jq -e \
  '.run_status == "incomplete" and .files == [{path: "app.py", status: "not_scanned", results: []}]' "${T}/rescan-partial.json"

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

echo "# Target selection: the checks' lists against the real engine"
# Small files in every shape the engine may select by, plus two around the
# size limit. If an engine or rules bump changes what is selected, one of
# these fails: update the constants in scan.yml (docs/RELEASING.md).
check "the bundle's rule languages are the ones the size check covers" test \
  "$(find "${RT}/verifix-rules/rules" -name '*.yml' -exec yq -N '.rules[].languages[]' {} + | sort -u | paste -sd,)" \
  == "java,javascript,python,typescript"
zoo="${T}/zoo"
mkdir -p "${zoo}/.hidden" "${zoo}/node_modules" "${zoo}/dir.py" "${zoo}/.git" "${zoo}/sub/.git"
# Every extension in Opengrep 1.33.1's lang.json, then other likely ones.
for ext in C Dockerfile R bash c c++ cairo cc circom cjs cl clj cljc cljs cls cpp cr cs cxx d.ts dart dockerfile \
  edn el ex exs go h hack hck hcl hh hpp htm html hxx inl ipp ipynb java jl js json jsonnet jsx kt ktm kts \
  libsonnet lisp lua min.js mjs ml mli move pcc php phtml plist promql proto py pyi ql qll r rb rs scala scm sh \
  sol ss swift tf tfvars tpl tpp trigger ts tsx vb vue xml yaml yml \
  PY Py JS TS Java pyw pyx pyz mts cts d.mts es6 es jsm jse json5 js.map jsp astro svelte png txt; do
  echo 'x = 1' > "${zoo}/f.${ext}"
done
for f in .py .hidden/a.py node_modules/n.js dir.py/in.js "a b.py" $'new\nline.py' -dash.py .git/h.py sub/.git/h.py $'caf\xc3\xa9.py'; do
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
printf '#!/usr/bin/env python\rfoo\n' > "${zoo}/sb-cr"
printf '#!/usr/bin/env python \t\302\240\r\nfoo\n' > "${zoo}/sb-spaces"
printf '#!/usr/bin/env\0 python\n' > "${zoo}/sb-nul"
cut="$(printf '\303\251%.0s' $(seq 1 249))"
printf '%spythonX\n' "${cut}" > "${zoo}/sb-char255"
printf '%sxpythonX\n' "${cut}" > "${zoo}/sb-char256"
# Not valid UTF-8: in the first 8192 bytes, just after them, and a character
# that straddles that boundary.
pad="$(head -c 8175 /dev/zero | tr '\0' '#')"
printf '\177ELF\002\001\377 python\n' > "${zoo}/sb-binary"
printf 'env python\n%s12345\377' "${pad}" > "${zoo}/sb-byte8192"
printf 'env python\n%s123456\377' "${pad}" > "${zoo}/sb-byte8193"
printf 'env python\n%s12345\303\251' "${pad}" > "${zoo}/sb-straddle"
cp /bin/true "${zoo}/sb-true"
# The engine does not select a script that is not UTF-8. The check lists it.
printf '#!/usr/bin/env node\n// \351\n' > "${zoo}/sb-latin1"
chmod 755 "${zoo}"/sb-*
printf '#!/usr/bin/env python\nx = 1\n' | tee "${zoo}/sb-mode500" "${zoo}/sb-mode654" > "${zoo}/sb-mode700"
chmod 500 "${zoo}/sb-mode500"
chmod 654 "${zoo}/sb-mode654"
chmod 700 "${zoo}/sb-mode700"
printf '#!/usr/bin/env python\nx = 1\n' > "${zoo}/noexec"
head -c 1000000 /dev/zero | tr '\0' '#' > "${zoo}/limit-at.py"
head -c 1000001 /dev/zero | tr '\0' '#' > "${zoo}/limit-over.py"
check "the engine runs on the selection tree" test "$(engine_on "${zoo}" "${T}/zoo-raw.json")" == "ok"
# The size check's own selection, with the limit at 0 so that size plays no
# part, and the exact selection of the contents check.
RUNNER_TEMP="${RT}" bash -c 'source "$1"; OPENGREP_MAX_TARGET_BYTES=0; list_oversized_targets "$2" "$3" && list_targets "$2" "$4" exact' \
  _ "${T}/scan-lib.sh" "${zoo}" "${T}/zoo-list" "${T}/zoo-list-exact"
check "the checks list the selection tree" test $? -eq 0
# Entries are <languages>:./<path>.
names='split("\u0000") | map(select(. != "") | .[index("./") + 2:]) | sort'
jq -Rs "${names}" "${T}/zoo-list" > "${T}/zoo-ours.json"
jq -Rs "${names}" "${T}/zoo-list-exact" > "${T}/zoo-exact.json"
jq --arg root "${zoo}/" '[.paths.scanned[] | ltrimstr($root)] | sort' "${T}/zoo-raw.json" > "${T}/zoo-engine.json"
check "the engine scans a target at the limit and drops one over it" jq -e \
  'index("limit-at.py") != null and index("limit-over.py") == null and length > 20' "${T}/zoo-engine.json"
check "every file the engine selects is on the check's list" jq -n -e \
  --slurpfile e "${T}/zoo-engine.json" --slurpfile o "${T}/zoo-ours.json" '$e[0] - $o[0] == []'
# Beyond the engine's own selection: the file it dropped for its size, and
# executables with a shebang word in the first line that it does not select.
check "the size check's list adds only the known doubtful files" jq -n -e \
  --slurpfile e "${T}/zoo-engine.json" --slurpfile o "${T}/zoo-ours.json" \
  '$o[0] - $e[0] == ["limit-over.py", "sb-args", "sb-binary", "sb-byte8192", "sb-char256", "sb-latin1", "sb-mode654", "sb-python3.12"]'
check "the exact list is the engine's selection, the file over the limit and the non-UTF-8 script" jq -n -e \
  --slurpfile e "${T}/zoo-engine.json" --slurpfile o "${T}/zoo-exact.json" \
  '$o[0] == ($e[0] + ["limit-over.py", "sb-latin1"] | sort)'

echo "# The exact selection against the engine: awkward first lines and modes"
# Each file is an executable without a suffix, unless a mode says otherwise.
zoo2="${T}/zoo2"
mkdir -p "${zoo2}"
n=0
# first <printf format> [mode]: one file with exactly those bytes.
first() {
  n=$((n + 1))
  # shellcheck disable=SC2059
  printf "$1" > "${zoo2}/c${n}"
  chmod "${2:-755}" "${zoo2}/c${n}"
}
# Trailing characters: whitespace to Python (dropped) and not (kept).
for tail in '\f' '\v' '\x1c' '\x1f' '\x1b' '\x7f' '\xc2\x85' '\xe2\x80\x80' '\xe2\x80\x8a' '\xe2\x80\x8b' \
  '\xe2\x80\xa8' '\xe2\x80\xa9' '\xe2\x80\xaf' '\xe2\x81\x9f' '\xe3\x80\x80' '\xe1\x9a\x80' '\xe1\xa0\x8e' \
  '\xef\xbb\xbf' '\\0' '.' 'x'; do
  first "#!/usr/bin/env python${tail}\nx = 1\n"
done
for line in 'python' 'python\n' 'python\r\n' 'python\r' '\npython\n' '\rpython\n' '\xef\xbb\xbfenv python\n' \
  '  env python\n' 'PYTHON\n' 'env Node\n' 'env nodejs\n' 'env ts-node\n' 'xjs\n' 'python2.7\n' '' '\n'; do
  first "${line}"
done
# Character 255, counted in characters of one to four bytes.
for unit in 'a' '\xc3\xa9' '\xe6\x97\xa5' '\xf0\x9f\x98\x80'; do
  run="$(for ((i = 0; i < 249; i++)); do printf '%s' "${unit}"; done)"
  first "${run}python\n"
  first "${run}pythonzz\n"
  first "${run}xpython\n"
  first "${run}python\r\n"
done
# Undecodable or cut-off bytes after the first line, in a short file.
for rest in '\xff' '\xc3' '\xe2\x82' '\xf0\x9f\x98' '\xc0\xaf' '\x80' '\xc3\xa9' '\xf0\x9f\x98\x80' '\\0'; do
  first "env python\n${rest}"
done
for mode in 500 501 700 400 100 455 644; do
  first 'env python\n' "${mode}"
done
# A complete but invalid sequence at the very end (here an encoded surrogate)
# is not a cut-off character: the engine skips the file.
printf 'env python\n\xed\xa0\x80' > "${zoo2}/surrogate-end"
chmod 755 "${zoo2}/surrogate-end"
check "the engine runs on the first-line tree" test "$(engine_on "${zoo2}" "${T}/zoo2-raw.json")" == "ok"
RUNNER_TEMP="${RT}" bash -c 'source "$1"; list_targets "$2" "$3" exact' _ "${T}/scan-lib.sh" "${zoo2}" "${T}/zoo2-list"
check "the exact list of the first-line tree is built" test $? -eq 0
jq -Rs "${names}" "${T}/zoo2-list" > "${T}/zoo2-exact.json"
jq --arg root "${zoo2}/" '[.paths.scanned[] | ltrimstr($root)] | sort' "${T}/zoo2-raw.json" > "${T}/zoo2-engine.json"
check "the first-line tree has targets and non-targets" jq -e --argjson all "${n}" \
  'length > 20 and length < $all - 10' "${T}/zoo2-engine.json"
jq -n -r --slurpfile e "${T}/zoo2-engine.json" --slurpfile o "${T}/zoo2-exact.json" \
  '"# engine only: \($e[0] - $o[0] | join(" "))", "# check only: \($o[0] - $e[0] | join(" "))"'
check "no file the engine selects is missing from the exact list" jq -n -e \
  --slurpfile e "${T}/zoo2-engine.json" --slurpfile o "${T}/zoo2-exact.json" '$e[0] - $o[0] == []'
check "the exact list adds no file" jq -n -e \
  --slurpfile e "${T}/zoo2-engine.json" --slurpfile o "${T}/zoo2-exact.json" '$o[0] - $e[0] == []'

echo "# Scripts whose start is not UTF-8: the engine skips them, the check does not"
# Each one alone would hide a sink, so each must be on the exact list.
zoo3="${T}/zoo3"
mkdir -p "${zoo3}"
n=0
long="$(printf '\\xc3\\xa9%.0s' $(seq 1 300))"
sink_line='import subprocess; h = input(); subprocess.run("ping " + h, shell=True)'
# hidden <printf format of the first line, with its line break>
hidden() {
  n=$((n + 1))
  # shellcheck disable=SC2059
  { printf "$1"; printf '%s\n# \351\n' "${sink_line}"; } > "${zoo3}/h${n}"
  chmod 755 "${zoo3}/h${n}"
}
hidden '#!/usr/bin/env python\n'
hidden '#!/usr/bin/env python\r\n'
hidden '#!/usr/bin/env python\xe3\x80\x80\n'
hidden '#!/usr/bin/env python \xc2\xa0\xe2\x80\xa8\t\n'
hidden '#!/usr/bin/env python\xff\n'
hidden '#!/opt/\xff/python\n'
hidden '#!/opt/\xff/python3 -u \xff\n'
hidden "#!/opt/${long}/python\n"
hidden "#!/opt/python/${long}\n"
hidden "#!/opt/${long}\xff/python3.12 -u\n"
hidden '\xef\xbb\xbf#!/usr/bin/env python\n'
hidden '\xef\xbb\xbf#!/opt/\xe9/python\n'
# The block ends in the middle of an invalid sequence that starts like a character.
{ printf '#!/usr/bin/python3 -u\n%s\n' "${sink_line}"; printf "%$((8192 - 22 - ${#sink_line} - 1 - 2))s" '' | tr ' ' '#'; printf '\355\240\200\n'; } > "${zoo3}/h-cut"
chmod 755 "${zoo3}/h-cut"
n=$((n + 1))
# Not hidden: the invalid byte is after the block, so the engine selects these.
{ printf '#!/usr/bin/env python\n%s\n' "${sink_line}"; head -c 8192 /dev/zero | tr '\0' '#'; printf '\351\n'; } > "${zoo3}/late"
printf '#!/usr/bin/env python\n%s\n' "${sink_line}" > "${zoo3}/valid"
chmod 755 "${zoo3}/late" "${zoo3}/valid"
engine_on "${zoo3}" "${T}/zoo3-raw.json" > /dev/null
check "the engine scans only the scripts whose start is UTF-8, and reports no error" jq -e --arg root "${zoo3}/" \
  '([.paths.scanned[] | ltrimstr($root)] | sort) == ["late", "valid"] and .errors == []' "${T}/zoo3-raw.json"
RUNNER_TEMP="${RT}" bash -c 'source "$1"; list_targets "$2" "$3" exact' _ "${T}/scan-lib.sh" "${zoo3}" "${T}/zoo3-list"
check "the check lists every script" jq -Rs -e --argjson n "${n}" "${names}"' | length == $n + 2' "${T}/zoo3-list"
alone=0
for f in "${zoo3}"/h* "${zoo3}/late"; do
  rm -rf "${T}/alone"
  mkdir "${T}/alone"
  cp -p "${f}" "${T}/alone/tool"
  st="$(RUNNER_TEMP="${RT}" bash -c 'source "$1"; check_target_contents "$2"' _ "${T}/scan-lib.sh" "${T}/alone")"
  if [[ "${st}" == "incomplete" ]]; then alone=$((alone + 1)); else echo "# $(basename "${f}"): ${st}"; fi
done
check "each of them alone is incomplete" test "${alone}" -eq "$((n + 1))"

echo "# An empty repository"
mkdir -p "${T}/nothing"
scan_repo "${T}/nothing" empty
check "empty repository: ok with no findings" jq -e \
  '.scan_status == "ok" and .engines[0].status == "ok" and .findings == []' "${RESULTS}"
scan_repo "${here}/fixtures/repo" after-empty

echo "# Files the engine misreads without an error"
# step_on <label> <dir>: the whole scan step on a copy of the tree, with the
# engine and rules already fetched. Sets STEP_RESULTS.
step_on() {
  local d="${T}/step-$1"
  mkdir -p "${d}/rt" "${d}/ws"
  cp -a "$2" "${d}/ws/src"
  cp -a "${RT}/verifix-engine" "${RT}/verifix-rules" "${d}/rt/"
  RUNNER_TEMP="${d}/rt" GITHUB_WORKSPACE="${d}/ws" GITHUB_OUTPUT="${d}/out" bash "${T}/scan.sh" > "${d}/scan.log" 2>&1
  STEP_RESULTS="${d}/rt/verifix-out/verifix-results-1.json"
}
# blind_spot <label> <dir> [results left]: the engine alone reports only that
# many results (0 by default) and no error, and the step gives engine_error.
# If the first check fails after an engine bump, the engine may have been
# fixed: see docs/RELEASING.md.
blind_spot() {
  local raw="${T}/blind-$1.json" left="${3:-0}" st
  st="$(engine_on "$2" "${raw}")"
  check "$1: the engine alone gives ${left} results and no error" jq -e --arg st "${st}" --argjson left "${left}" \
    '$st == "ok" and (.results | length) == $left and .errors == [] and ((.paths.skipped // []) == [])' "${raw}"
  step_on "$1" "$2"
  check "$1: the step gives engine_error, incomplete, no findings" jq -e \
    '.scan_status == "engine_error" and .engines[0].status == "incomplete" and .findings == []' "${STEP_RESULTS}"
}
sink_js="${here}/fixtures/repo/server.js"
sink_py="${here}/fixtures/repo/app.py"
mkdir -p "${T}/blind-ctl" "${T}/blind-nul-js" "${T}/blind-nul-ts" "${T}/blind-nul-java" "${T}/blind-nul-py" "${T}/blind-link" "${T}/blind-name"
printf 'import java.sql.*;\nclass A { void f(Statement s, String q) throws Exception { s.executeQuery("SELECT " + q); } }\n' > "${T}/blind-ctl/A.java"
cp "${sink_js}" "${T}/blind-ctl/server.js"
cp "${sink_js}" "${T}/blind-ctl/server.ts"
cp "${sink_py}" "${T}/blind-ctl/app.py"
check "control: the engine finds each sink in the unchanged files" test "$(engine_on "${T}/blind-ctl" "${T}/blind-ctl.json")" == "ok"
check "control: a result in all four files" jq -e \
  '[.results[].path | split("/") | last] | unique == ["A.java", "app.py", "server.js", "server.ts"]' "${T}/blind-ctl.json"
{ printf '// \0\n'; cat "${T}/blind-ctl/server.js"; } > "${T}/blind-nul-js/server.js"
{ printf '// \0\n'; cat "${T}/blind-ctl/server.ts"; } > "${T}/blind-nul-ts/server.ts"
{ printf '// \0\n'; cat "${T}/blind-ctl/A.java"; } > "${T}/blind-nul-java/A.java"
{ printf '\0'; cat "${T}/blind-ctl/app.py"; } > "${T}/blind-nul-py/app.py"
cp "${sink_py}" "${T}/blind-link/payload.txt"
ln -s payload.txt "${T}/blind-link/app.py"
cp "${sink_py}" "${T}/blind-name/a"$'\xff'".py"
for blind in nul-js nul-ts nul-java nul-py link name; do blind_spot "${blind}" "${T}/blind-${blind}"; done

# Contents that are not UTF-8: one Latin-1 byte in a comment after the code.
for ext in js jsx cjs mjs ts tsx; do
  mkdir -p "${T}/blind-latin1-${ext}"
  { cat "${sink_js}"; printf '// \351\n'; } > "${T}/blind-latin1-${ext}/server.${ext}"
  blind_spot "latin1-${ext}" "${T}/blind-latin1-${ext}"
done
mkdir -p "${T}/blind-latin1-script" "${T}/blind-latin1-py" "${T}/blind-latin1-cookie"
{ printf '#!/usr/bin/env node\n// \351\n'; cat "${sink_js}"; } > "${T}/blind-latin1-script/server"
chmod 755 "${T}/blind-latin1-script/server"
blind_spot latin1-script "${T}/blind-latin1-script"
# Python loses the findings of some rules and keeps the others: 3 of 6 here,
# also with a coding cookie that declares the encoding.
{ cat "${sink_py}"; printf '# \351\n'; } > "${T}/blind-latin1-py/app.py"
{ printf '# -*- coding: latin-1 -*-\n'; cat "${T}/blind-latin1-py/app.py"; } > "${T}/blind-latin1-cookie/app.py"
check "control: app.py alone has 6 results" jq -e \
  '[.results[] | select(.path | endswith("/app.py"))] | length == 6' "${T}/blind-ctl.json"
blind_spot latin1-py "${T}/blind-latin1-py" 3
blind_spot latin1-cookie "${T}/blind-latin1-cookie" 3
# Valid non-ASCII text loses nothing.
mkdir -p "${T}/utf8"
{ printf '\357\273\277// \303\251 \346\227\245 \360\237\230\200 \357\277\277\n'; cat "${sink_js}"; } > "${T}/utf8/server.js"
{ printf '# \303\251 \346\227\245 \360\237\230\200\n'; cat "${sink_py}"; } > "${T}/utf8/app.py"
step_on utf8 "${T}/utf8"
check "valid non-ASCII JavaScript and Python: ok with all 7 findings" jq -e \
  '.scan_status == "ok" and (.findings | length) == 7' "${STEP_RESULTS}"
# Line breaks the engine does not see: the whole file becomes one comment.
# one_comment <line break> <first line> <file> <out>
one_comment() { { printf '%s\n' "$2"; cat "$3"; } | SEP="$1" perl -pe 's/\n/$ENV{SEP}/' > "$4"; }
breaks=(cr:js cr:ts cr:py cr:java u2028:js u2028:ts u2029:js u2029:ts)
declare -A sep=([cr]=$'\r' [u2028]=$'\xe2\x80\xa8' [u2029]=$'\xe2\x80\xa9') lead=([js]='//' [ts]='//' [java]='//' [py]='#')
declare -A sink=([js]="${sink_js}" [ts]="${sink_js}" [py]="${sink_py}" [java]="${T}/blind-ctl/A.java")
for entry in "${breaks[@]}"; do
  brk="${entry%%:*}" ext="${entry#*:}"
  mkdir -p "${T}/blind-${brk}-${ext}"
  one_comment "${sep[${brk}]}" "${lead[${ext}]} c" "${sink[${ext}]}" "${T}/blind-${brk}-${ext}/A.${ext}"
  blind_spot "${brk}-${ext}" "${T}/blind-${brk}-${ext}"
done
# CRLF, the escaped characters in JavaScript, and the raw characters in Python
# and Java (where they do not end a line) lose nothing.
mkdir -p "${T}/breaks-ok"
one_comment $'\r\n' '// "\u2028\u2029"' "${sink_js}" "${T}/breaks-ok/server.js"
one_comment $'\r\n' $'# \xe2\x80\xa8 \xe2\x80\xa9 x' "${sink_py}" "${T}/breaks-ok/app.py"
one_comment $'\r\n' $'// \xe2\x80\xa8 \xe2\x80\xa9 x' "${T}/blind-ctl/A.java" "${T}/breaks-ok/A.java"
step_on breaks-ok "${T}/breaks-ok"
check "CRLF, and separators that end no line: ok with every finding" jq -e --slurpfile c "${T}/blind-ctl.json" \
  '.scan_status == "ok" and ([.findings[] | [.path, .rule_id, .start_line - 1]] | unique)
   == ([$c[0].results[] | [(.path | split("/") | last), (.check_id | split(".") | last), .start.line] | select(.[0] != "server.ts")] | unique)' "${STEP_RESULTS}"
# Java is allowed because the bundle's Java rules lose nothing. This runs every
# Java fixture in the bundle, so a new rule that does lose findings fails here:
# then drop the Java exception in check_target_contents.
mkdir -p "${T}/java-ctl" "${T}/java-latin1"
while IFS= read -r -d '' f; do
  cat "${f}" > "${T}/java-ctl/$(basename "${f}")"
  { printf '// \351 \377\n'; cat "${f}"; printf '\n// \300\200 \355\240\200\n'; } > "${T}/java-latin1/$(basename "${f}")"
done < <(find "${RT}/verifix-rules/fixtures" -name '*.java' -print0)
engine_on "${T}/java-ctl" "${T}/java-ctl.json" > /dev/null
java_rules='[.results[] | [(.path | split("/") | last), (.check_id | split(".") | last)]] | sort'
jq "${java_rules}" "${T}/java-ctl.json" > "${T}/java-want.json"
check "control: every Java rule in the bundle has a result" jq -n -e --slurpfile w "${T}/java-want.json" \
  --slurpfile i "${RT}/verifix-rules/meta/rule-index.json" \
  '([$w[0][][1]] | unique) == ([$i[0].rules[] | select(.id | test("java-")) | .id] | sort)'
engine_on "${T}/java-latin1" "${T}/java-latin1.json" > /dev/null
check "Java that is not UTF-8 loses no result" test "$(jq "${java_rules}" "${T}/java-latin1.json")" == "$(cat "${T}/java-want.json")"
step_on java-latin1 "${T}/java-latin1"
check "Java that is not UTF-8: ok with findings" jq -e '.scan_status == "ok" and (.findings | length) > 0' "${STEP_RESULTS}"

# The control above picks Java rules by id. This one picks them by language.
check "control: every rule the index marks as Java has a result" jq -n -e \
  --slurpfile w "${T}/java-want.json" --slurpfile i "${RT}/verifix-rules/meta/rule-index.json" \
  '([$i[0].rules[] | select(.languages | index("java")) | .id] | sort) as $java
   | ($java | length) > 0 and ($java - [$w[0][][1]]) == []'
# A bad byte at the end of every line and at the start of every string, compared
# with a valid character in the same places.
for kind in valid:$'\303\251' latin:$'\351'; do
  mkdir -p "${T}/java-lines-${kind%%:*}"
  for f in "${T}/java-ctl"/*.java; do
    CH="${kind#*:}" perl -pe 's/"(?=[^"]*")/"$ENV{CH}/; s|$| // $ENV{CH}|' "${f}" \
      > "${T}/java-lines-${kind%%:*}/$(basename "${f}")"
  done
  engine_on "${T}/java-lines-${kind%%:*}" "${T}/java-lines-${kind%%:*}.json" > /dev/null
  jq "${java_rules}" "${T}/java-lines-${kind%%:*}.json" > "${T}/java-lines-${kind%%:*}-results.json"
done
check "Java with a bad byte on every line matches the same with a valid character" jq -n -e \
  --slurpfile a "${T}/java-lines-valid-results.json" --slurpfile b "${T}/java-lines-latin-results.json" \
  '($a[0] | length) > 0 and $a[0] == $b[0]'

# A symlink to a target of another language: only that language's rules run.
mkdir -p "${T}/blind-link-py-js" "${T}/blind-link-ts-js" "${T}/ts-ctl"
cp "${sink_py}" "${T}/blind-link-py-js/p.js"
ln -s p.js "${T}/blind-link-py-js/app.py"
printf 'function f(db, x) { db.query("SELECT * FROM t WHERE a = " + x); }\n' > "${T}/ts-ctl/a.ts"
cp "${T}/ts-ctl/a.ts" "${T}/blind-link-ts-js/b.js"
ln -s b.js "${T}/blind-link-ts-js/a.ts"
engine_on "${T}/ts-ctl" "${T}/ts-ctl.json" > /dev/null
check "control: the TypeScript sink has a result as a.ts" jq -e '.results | length > 0' "${T}/ts-ctl.json"
blind_spot link-ts-js "${T}/blind-link-ts-js"
engine_on "${T}/blind-link-py-js" "${T}/link-py-js.json" > /dev/null
check "link-py-js: the engine alone gives no result" jq -e '.results == []' "${T}/link-py-js.json"
step_on link-py-js "${T}/blind-link-py-js"
check "link-py-js: the step gives engine_error, incomplete, no findings" jq -e \
  '.scan_status == "engine_error" and .engines[0].status == "incomplete" and .findings == []' "${STEP_RESULTS}"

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
