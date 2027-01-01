#!/usr/bin/env bash
# Tests of verify/verify.sh, the stages of a verify job, with stand-ins for the
# Bandit install, for both engines and, where a case does not call "real", for
# bundle.py. sandbox.sh and regression.sh are always stand-ins. The rest is real:
# opengrep.sh, "bandit.sh run" and results.py. Needs
# bash, git, jq, perl, coreutils, setsid, pkill and ps (procps) and
# /usr/bin/python3; no network.
# tests/verify-unit.sh runs this file.
#
# Usage: bash tests/verify-driver.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
fx="${here}/fixtures/verify"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
export SCAN_JOB_ID="11111111-2222-4333-8444-555555555555"
export COMMIT_SHA="0123456789abcdef0123456789abcdef01234567"
export GITHUB_RUN_ATTEMPT=1

n=0
# fresh [jq program]: a new job: the driver with stand-ins, a repository, and a
# bundle plan changed by the program. Everything is ok, with the full time left.
fresh() {
  n=$((n + 1))
  D="${T}/$n"
  RT="${D}/rt"
  WS="${D}/ws"
  V="${D}/tool/verify"
  S="${RT}/verifix-verify"
  OUT="${RT}/verifix-out/verifix-results-1.json"
  mkdir -p "${D}/tool" "${RT}/verifix-bundle" "${RT}/verifix-engine" "${RT}/verifix-rules/rules" "${RT}/verifix-rules/meta" \
    "${WS}/original/pkg" "${WS}/original/.github"
  cp -R "${repo}/verify" "${D}/tool/"
  mkdir -p "${V}/bundle"
  cp "${fx}/bundle-standin.py" "${V}/bundle/bundle.py"
  mv "${V}/bandit/bandit.sh" "${V}/bandit/real.sh"
  cp "${fx}/bandit-standin.sh" "${V}/bandit/bandit.sh"
  cp "${here}/fixtures/bandit/stub-python.sh" "${V}/bandit/"
  echo ok > "${V}/bandit/install.mode"
  echo real > "${V}/bandit/run.mode"
  echo clean > "${V}/bandit/engine.mode"
  cp "${fx}/opengrep-stub.sh" "${RT}/verifix-engine/opengrep"
  chmod 755 "${RT}/verifix-engine/opengrep"
  echo clean > "${RT}/verifix-engine/mode"
  echo '{"rules":[{"id":"verifix-python-sql-format"},{"id":"python_exec_rule-subprocess-popen-shell-true"}]}' \
    > "${RT}/verifix-rules/meta/rule-index.json"
  echo 'VFXCANARY = 1' | tee "${WS}/original/a.py" "${WS}/original/pkg/b.py" "${WS}/original/.github/one.py" \
    > "${WS}/original/VFXCANARY.py"
  jq -n '{check: 0, apply: 0, covered: ["pkg/b.py", "a.py"], cross_engine: "bandit"}' | jq -c "${1:-.}" > "${RT}/verifix-bundle/bundle.json"
  BUNDLE_SHA256="$(sha256sum < "${RT}/verifix-bundle/bundle.json")"
  export BUNDLE_SHA256="${BUNDLE_SHA256%% *}"
  time_left 1200
  : > "${D}/log"
}
# time_left <seconds>: the job starts now, with this deadline in the copy of the
# driver. A runner may be up for only a minute, so the start of the job cannot be
# moved back instead.
time_left() {
  local now
  read -r now _ < /proc/uptime
  echo "${now%%.*}" > "${RT}/verifix-job-start"
  sed -i "s/^JOB_SECONDS=.*/JOB_SECONDS=$1/" "${V}/verify.sh"
}
# stage <arguments>: appends to the log. RC is the exit code.
stage() {
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" VFX_PROBE_SECRET=x timeout 120 bash "${V}/verify.sh" "$@" >> "${D}/log" 2> "${D}/stderr.$1"
  RC=$?
}
# all: every stage, as a workflow would call them. CODES has the exit codes.
all() {
  local name
  CODES=""
  for name in check apply engines results; do
    stage "${name}"
    CODES+="${RC}"
  done
}
# body <name> <jq condition>: all stages ended with 0, and the results file is
# complete and fulfils the condition. No canary, path or standard error got out.
body() {
  check "$1: every stage exits 0" test "${CODES}" == "0000"
  if jq -e 'keys == ["bundle_sha256", "commit_sha", "cross_engine", "differential", "engines", "failure_code", "kind",
      "regression", "rescan", "scan_job_id", "verify_status", "version"] and .version == 2 and .kind == "verify"
      and .scan_job_id == env.SCAN_JOB_ID and .commit_sha == env.COMMIT_SHA' "${OUT}" > /dev/null 2>&1; then
    check "$1: the body" jq -e "$2" "${OUT}"
  else
    flunk "$1: the body is not complete"
  fi
  quiet "$1"
}
quiet() {
  check "$1: nothing else in the log, and nothing on standard error" bash -c \
    '! grep -qF -e VFXCANARY -e "$2" "$1/log" && ! grep -q . "$1"/stderr.* && ! grep -qvE "^(verifix: |::(warning|error)::verifix: )" "$1/log"' \
    _ "${D}" "${T}"
}
# log_is <name> <line...>: the log is exactly these lines.
log_is() {
  local name="$1"
  shift
  check "${name}: the exact log" test "$(cat "${D}/log")" == "$(printf '%s\n' "$@")"
}
# engines_not_run <name>: neither engine was started, nor the Bandit install.
engines_not_run() {
  check "$1: no engine ran" test ! -e "${RT}/verifix-engine/argv" -a ! -e "${V}/bandit/calls"
}
# kill_in <stage> <file that shows that the stage is busy> [wait]: SIGKILL for the
# driver, and then for everything it started: timeout has its own process group.
# That is one pkill, because the copy of a tree could be done before a slower way
# has found its process.
kill_in() {
  local pid i
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" setsid bash "${V}/verify.sh" "$1" >> "${D}/log" 2> /dev/null &
  pid=$!
  for i in $(seq 1 1000); do [[ ! -e "$2" ]] || break; sleep 0.01; done
  [[ -e "$2" ]] || flunk "killed in $1: the stage never got there (${i})"
  sleep "${3:-0.3}"
  kill -KILL -- "-${pid}" 2> /dev/null || kill -KILL "${pid}"
  wait "${pid}" 2> /dev/null
  pkill -KILL -f -- "${D}/"
}
opengrep_clean='[.rescan.files[] | [.path, .status, .results]] == [["a.py", "scanned", []], ["pkg/b.py", "scanned", []]]'
bandit_clean='[.cross_engine.files[] | [.path, .status, .results]] == [["a.py", "scanned", []], ["pkg/b.py", "scanned", []]]'
statuses() { printf '.verify_status == "ok" and [.engines[].status] == ["%s", "%s"]' "$1" "$2"; }
# no_bandit_result <code>: the section says so for every covered file.
no_bandit_result() {
  printf '.cross_engine.error_code == "%s" and .cross_engine.skipped_count == null and [.cross_engine.files[] | [.path, .status, .results]] == [["a.py", "error", []], ["pkg/b.py", "error", []]]' "$1"
}
no_rescan='[.rescan.files[] | [.path, .status, .results]] == [["a.py", "not_scanned", []], ["pkg/b.py", "not_scanned", []]]'

echo "# Everything is ok"
fresh
all
body "clean" "$(statuses ok ok) and ${opengrep_clean} and ${bandit_clean} and .cross_engine.skipped_count == 1 and .bundle_sha256 == env.BUNDLE_SHA256"
log_is "clean" "verifix: bundle accepted" "verifix: bundle applied" "verifix: opengrep ok, 2 covered files, 0 not scanned, 0 results" \
  "verifix: bandit installed" "verifix: bandit skipped: .github/one.py" "verifix: bandit 1.9.4: 2 covered files, 0 results, 1 skipped files" \
  "verifix: verify ok, opengrep ok, bandit ok"
check "both engines scan the patched tree, not the original one" test \
  "$(tail -n 1 "${RT}/verifix-engine/argv") $(sed -n 2p "${V}/bandit/calls" | cut -d ' ' -f 2)" == "${WS}/patched ${WS}/patched"
check "bundle.py gets these arguments" test "$(jq -c .argv "${V}/bundle/calls")" == "$(
  jq -n -c --arg b "${RT}/verifix-bundle/bundle.json" --arg s "${S}" --arg w "${WS}" \
    '["check", $b, env.COMMIT_SHA, $s], ["apply", $b, env.COMMIT_SHA, "\($w)/original", "\($w)/patched"]')"
check "Python gets an empty directory, two variables, -I and -B" jq -s -e \
  'all(.[]; .cwd == [] and (.env - ["LC_CTYPE"]) == ["LANG", "PATH"] and .flags == [1, 1])' "${V}/bundle/calls"
check "the state directory is private" test "$(stat -c %a "${S}")" == "700"
check "no private file is left" test "$(ls "${RT}" | paste -sd ' ')" == \
  "verifix-bandit verifix-bundle verifix-engine verifix-job-start verifix-out verifix-rules verifix-verify"
fresh
echo findings | tee "${RT}/verifix-engine/mode" > "${V}/bandit/engine.mode"
all
body "both engines have results" "$(statuses ok ok) and ([.rescan.files[].results[].start_line] | sort) == [3, 3, 9]
  and [.cross_engine.files[].results[].check_id] == [\"B101\", \"B608\", \"B602\"]"
fresh '.cross_engine = "none"'
all
body "no cross engine" "$(statuses ok not_run) and ${opengrep_clean} and .cross_engine == null"
check "no cross engine: Bandit is not even installed" test ! -e "${V}/bandit/calls"

echo "# A bundle that did not arrive, or is not the dispatched one"
fresh
rm -r "${RT}/verifix-bundle"
all
body "no bundle" '.failure_code == "bundle_fetch_failed" and .bundle_sha256 == null and .rescan == null and .cross_engine == null
  and [.engines[].status] == ["not_run", "not_run"]'
engines_not_run "no bundle"
log_is "no bundle" "::warning::verifix: bundle_fetch_failed" "verifix: apply skipped" "verifix: engines skipped" \
  "verifix: verify failed, bundle_fetch_failed"
fresh
echo >> "${RT}/verifix-bundle/bundle.json"
all
body "another bundle" '.failure_code == "bundle_fetch_failed" and .bundle_sha256 == null'
engines_not_run "another bundle"
check "another bundle: it is never parsed" test ! -e "${V}/bundle/calls"
fresh
stage results
CODES="000${RC}"
rm -r "${RT}/verifix-bundle" "${RT}/verifix-out"
stage results
CODES="000${RC}"
body "no bundle, and only the last stage is called" '.failure_code == "bundle_fetch_failed"'

echo "# A refused bundle and a failed apply"
# fails <name> <plan> <code> [bundle.py calls]
fails() {
  fresh "$2"
  # Shorter limits, so that a script that hangs is stopped soon.
  sed -i -E 's/^(CHECK|APPLY)_TIMEOUT_S=.*/\1_TIMEOUT_S=2/' "${V}/verify.sh"
  all
  body "$1" ".verify_status == \"failed\" and .failure_code == \"$3\" and .bundle_sha256 == env.BUNDLE_SHA256
    and .rescan == null and .cross_engine == null and [.engines[].status] == [\"not_run\", \"not_run\"]"
  engines_not_run "$1"
}
for action in 1 2 10 11 '"kill"' '"hang"' '"nothing"'; do
  fails "check: ${action}" ".check = ${action}" bundle_rejected
  check "check: ${action}: apply does nothing" test "$(wc -l < "${V}/bundle/calls")" -eq 1 -a ! -e "${WS}/patched"
done
fails "check: an unknown cross engine" '.cross_engine = "semgrep"' bundle_rejected
fails "check: no covered.json" '.check = "no-covered"' bundle_rejected
# What the body cannot hold must be refused here. At the end it would be too late.
for covered in '[]' '["a.py", "b.py", "c.py", "d.py", "e.py"]' '["a\u202e.py"]' '["a.py", "a.py"]' '"a.py"'; do
  fails "check: covered ${covered}" ".covered = ${covered}" bundle_rejected
  check "check: covered ${covered}: apply does nothing" test "$(wc -l < "${V}/bundle/calls")" -eq 1 -a ! -e "${WS}/patched"
done
for kind in mkdir touch "ln -s original"; do
  fresh
  (cd "${WS}" && ${kind} patched)
  all
  body "patched is there already (${kind})" '.failure_code == "apply_failed"'
  engines_not_run "patched is there already (${kind})"
  check "patched is there already (${kind}): bundle.py does not run for apply" test "$(wc -l < "${V}/bundle/calls")" -eq 1
done
for action in 1 2 11 '"kill"' '"hang"' '"nothing"'; do fails "apply: ${action}" ".apply = ${action}" apply_failed; done
fails "apply: 10, a patched file over the limit" '.apply = 10' bundle_rejected
fresh
rm -r "${V}/bundle"
all
body "no bundle.py" '.failure_code == "bundle_rejected"'
engines_not_run "no bundle.py"

echo "# The real bundle.py"
# real [jq program]: a new job with the real script, and a bundle that changes
# pkg/b.py, changed by the program.
real() {
  fresh
  cp "${repo}/verify/bundle/bundle.py" "${V}/bundle/bundle.py"
  jq -n -c --arg blob "$(git hash-object --no-filters "${WS}/original/pkg/b.py")" '{schema: 1, commit_sha: env.COMMIT_SHA,
    source_files: [{path: "pkg/b.py", blob_sha: $blob, edits: [{start_line: 1, end_line: 1, new_lines: ["y = 2", "z = 3"]}]}],
    test_files: [], covered_files: ["a.py", "pkg/b.py"], cross_engine: "bandit"}' | jq -c "${1:-.}" > "${RT}/verifix-bundle/bundle.json"
  BUNDLE_SHA256="$(sha256sum < "${RT}/verifix-bundle/bundle.json")"
  BUNDLE_SHA256="${BUNDLE_SHA256%% *}"
}
no_trees() { check "$1: no patched tree is left, not even a part" test "$(ls "${WS}")" == "original"; }
real
all
body "a real bundle" "$(statuses ok ok) and ${opengrep_clean} and ${bandit_clean}"
check "a real bundle: the edit is in the patched tree only" test \
  "$(cat "${WS}/patched/pkg/b.py")|$(cat "${WS}/original/pkg/b.py")" == $'y = 2\nz = 3|VFXCANARY = 1'
log_is "a real bundle" "verifix: bundle check ok, 1 edits in 1 source files, 2 covered files" "verifix: bundle accepted" \
  "verifix: bundle apply ok, 1 files patched" "verifix: bundle applied" "verifix: opengrep ok, 2 covered files, 0 not scanned, 0 results" \
  "verifix: bandit installed" "verifix: bandit skipped: .github/one.py" "verifix: bandit 1.9.4: 2 covered files, 0 results, 1 skipped files" \
  "verifix: verify ok, opengrep ok, bandit ok"
real '.cross_engine = "none"'
all
body "a real bundle without a cross engine" "$(statuses ok not_run) and .cross_engine == null"
# real_fails <name> <jq program> <code> <log line of bundle.py>
real_fails() {
  real "$2"
  all
  body "$1" ".verify_status == \"failed\" and .failure_code == \"$3\" and .bundle_sha256 == env.BUNDLE_SHA256"
  engines_not_run "$1"
  no_trees "$1"
  check "$1: the reason is in the log" grep -qxF "$4" "${D}/log"
}
real_fails "a bundle for another commit" '.commit_sha = "f" * 40' bundle_rejected "verifix: bundle rejected, reason commit"
real_fails "a patched file over the limit" '.source_files[0].edits[0].new_lines = ["x" * 1000000]' bundle_rejected \
  "verifix: bundle rejected, reason size"
real_fails "another version of the file" '.source_files[0].blob_sha = "f" * 40' apply_failed "verifix: apply failed, reason blob"
# Copying this many files takes longer than the limit set here. SIGSTOP would not
# show that the time limit works, so the tree is really large.
echo "# A tree that takes too long to copy"
large() {
  real
  mkdir -p "${WS}/original/large"
  (cd "${WS}/original/large" && seq 1 9900 | xargs touch)
  head -c 150000000 /dev/zero > "${WS}/original/large/data"
}
large
sed -i 's/^APPLY_TIMEOUT_S=.*/APPLY_TIMEOUT_S=0.15/' "${V}/verify.sh"
all
body "a slow copy" '.verify_status == "failed" and .failure_code == "apply_failed"'
engines_not_run "a slow copy"
# Whether the copy had begun by then depends on the machine, so this says nothing
# about the clean-up. The next case does.
check "a slow copy: there is no patched tree" test ! -e "${WS}/patched"
large
stage check
RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" apply >> "${D}/log" 2> "${D}/stderr.apply" &
pid=$!
for _ in $(seq 1 1000); do [[ ! -d "${WS}/patched.partial/large" ]] || break; sleep 0.01; done
check "bundle.py killed: a part of the tree is there (control)" test -d "${WS}/patched.partial/large"
pkill -KILL -f -- "python3 -I -B ${V}/bundle/bundle.py apply "
wait "${pid}"
CODES="0$?"
for name in engines results; do stage "${name}"; CODES+="${RC}"; done
body "bundle.py killed" '.failure_code == "apply_failed"'
no_trees "bundle.py killed"
large
stage check
kill_in apply "${WS}/patched.partial/large" 0
check "killed in a real copy: only a part of the tree is there (control)" test -d "${WS}/patched.partial" -a ! -e "${WS}/patched"
CODES=0
for name in apply engines results; do stage "${name}"; CODES+="${RC}"; done
body "killed in a real copy" '.verify_status == "failed" and .failure_code == "apply_failed"'
engines_not_run "killed in a real copy"
check "killed in a real copy: another apply does not use or finish it" test ! -e "${WS}/patched"

echo "# An engine that fails"
fresh
echo crash > "${RT}/verifix-engine/mode"
all
body "Opengrep crashes: Bandit still runs" "$(statuses error ok) and ${no_rescan} and ${bandit_clean}"
fresh
printf 'x = 1\0\n' > "${WS}/original/other.js"
all
body "a file that Opengrep would misread" "$(statuses incomplete ok) and ${no_rescan} and ${bandit_clean}"
engines_ran="$(ls "${RT}/verifix-engine")"
check "a file that Opengrep would misread: the engine did not run" test "${engines_ran}" == $'mode\nopengrep'
fresh
echo 'def f(:' > "${WS}/original/pkg/b.py"
all
body "a covered .py file that does not parse" "$(statuses incomplete ok) and ${no_rescan} and ${bandit_clean}"
check "a covered .py file that does not parse: the engine did not run" test "$(ls "${RT}/verifix-engine")" == $'mode\nopengrep'
# script_does <name> <script text> <seconds>: opengrep.sh itself misbehaves.
script_does() {
  fresh
  time_left "$3"
  sed -i 's/^OPENGREP_GRACE_S=.*/OPENGREP_GRACE_S=1/' "${V}/verify.sh"
  printf '#!/bin/bash\necho VFXCANARY >&2\n%s\n' "$2" > "${V}/opengrep/opengrep.sh"
  all
}
script_does "exits 1" 'exit 1' 1200
body "opengrep.sh fails without a document" "$(statuses error ok) and ${no_rescan} and ${bandit_clean}"
script_does "killed" 'kill -KILL $$' 1200
body "opengrep.sh is killed" "$(statuses error ok) and ${no_rescan}"
real_document='{"engine":"opengrep","engine_version":"1.33.1","run_status":"ok","files":[{"path":"a.py","status":"scanned","results":[]},{"path":"pkg/b.py","status":"scanned","results":[]}]}'
script_does "document, exit 0" "echo '${real_document}' > \"\$3\"" 1200
body "opengrep.sh writes a document (control)" "$(statuses ok ok) and ${opengrep_clean}"
script_does "document, killed" "echo '${real_document}' > \"\$3\"; kill -KILL \$\$" 1200
body "opengrep.sh writes a document and is killed" "$(statuses error ok) and ${no_rescan}"
start=${SECONDS}
script_does "hangs" 'sleep 600' 2
body "opengrep.sh hangs" "$(statuses error timeout) and ${no_rescan} and $(no_bandit_result bandit_timeout)"
check "opengrep.sh hangs: it was stopped" test $((SECONDS - start)) -lt 30

for case in "exit-2:bandit_crashed" "skipped:bandit_file_skipped" "internal-error:bandit_internal_error"; do
  fresh
  echo "${case%%:*}" > "${V}/bandit/engine.mode"
  all
  status=error
  [[ "${case}" != *file_skipped ]] || status=incomplete
  body "Bandit ${case%%:*}" "$(statuses ok "${status}") and ${opengrep_clean} and $(no_bandit_result "${case#*:}")"
done
for mode in killed killed-after-document only-part no-document partial; do
  fresh
  echo "${mode}" > "${V}/bandit/run.mode"
  all
  body "bandit.sh run: ${mode}" "$(statuses ok error) and ${opengrep_clean} and $(no_bandit_result bandit_no_result)"
done
check "a partial document was there (control)" test -s "${S}/engines/bandit.json"
fresh
echo error-exit-0 > "${V}/bandit/run.mode"
echo exit-2 > "${V}/bandit/engine.mode"
all
body "bandit.sh run: an error document with exit code 0" "$(statuses ok error) and $(no_bandit_result bandit_no_result)"
fresh
echo '{}' > "${V}/limits.json"
all
body "bandit.sh run refuses without a document" "$(statuses ok error) and $(no_bandit_result bandit_no_result)"

echo "# An install that fails"
for mode in bandit_temp_invalid bandit_python_version bandit_venv_exists bandit_venv_failed bandit_install_failed bandit_lock_incomplete \
  bandit_version killed:bandit_install_failed silent:bandit_install_failed unknown:bandit_install_failed noisy:bandit_lock_incomplete \
  bandit_timeout:bandit_install_failed; do
  code="${mode#*:}"
  fresh
  echo "${mode%%:*}" > "${V}/bandit/install.mode"
  all
  body "install: ${mode%%:*}" "$(statuses ok error) and ${opengrep_clean} and $(no_bandit_result "${code}")"
  check "install: ${mode%%:*}: Bandit does not run, and the log has ${code}" test \
    "$(wc -l < "${V}/bandit/calls"):$(grep -cxF "::warning::verifix: bandit did not run, ${code}" "${D}/log")" == "1:1"
done

# processes: the ids of the processes that have this job's directory in their
# command line.
processes() {
  local dir
  for dir in /proc/[1-9]*; do
    if tr '\0' ' ' 2> /dev/null < "${dir}/cmdline" | grep -qF -- "${D}/"; then echo "${dir##*/}"; fi
  done
}
# all_ended <name>: nothing of this job is still running.
all_ended() {
  local i
  # Not longer: an engine that ignores SIGTERM is killed by timeout after 10 seconds.
  for i in $(seq 1 20); do [[ -n "$(processes)" ]] || break; sleep 0.1; done
  check "$1: no process is left" test -z "$(processes)"
}
for mode in venv-hangs venv-ignores-term; do
  fresh
  echo "${mode}" > "${V}/bandit/install.mode"
  sed -i 's/^INSTALL_MAX_S=.*/INSTALL_MAX_S=2/' "${V}/verify.sh"
  start=${SECONDS}
  all
  body "install: ${mode}" "$(statuses ok error) and ${opengrep_clean} and $(no_bandit_result bandit_install_failed)"
  check "install: ${mode}: it had started, and was stopped" test -e "${V}/bandit/venv-started" -a $((SECONDS - start)) -lt 30
  all_ended "install: ${mode}"
  # It gets SIGTERM before SIGKILL, so it can remove its files if it does end.
  [[ "${mode}" != "venv-hangs" ]] || check "install: ${mode}: bandit.sh removed its files" test -z "$(find "${RT}" -maxdepth 1 -name 'verifix-bandit*')"
done
fresh
echo leaves-child > "${RT}/verifix-engine/mode"
all
body "Opengrep leaves a process behind" "$(statuses ok ok) and ${opengrep_clean} and ${bandit_clean}"
all_ended "Opengrep leaves a process behind"
# Ten processes that keep starting a copy of themselves and end, so a list of
# processes misses some. Each start adds a byte to a file. They stop after a minute.
# shellcheck disable=SC2016 # the variables of the script.
hopping='hop() { printf . >> "${RUNNER_TEMP}/hops"; sleep 0.002; if (( SECONDS < 60 )); then hop & fi; }
for _ in 1 2 3 4 5 6 7 8 9 10; do hop & done
sleep 0.5
: > "${RUNNER_TEMP}/busy"'
# hops_ended <name>: they had started, and there are no more of them.
hops_ended() {
  local size
  size="$(stat -c %s "${RT}/hops")"
  sleep 0.5
  check "$1: no process is left, also none that was started late" test "${size}" -gt 10 -a "$(stat -c %s "${RT}/hops")" -eq "${size}"
}
fresh
printf '#!/bin/bash\n%s\n' "${hopping}" > "${V}/opengrep/opengrep.sh"
all
hops_ended "opengrep.sh ends, and processes keep starting others"
# The driver sets no signal to "ignore" for what it starts.
fresh
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\ngrep SigIgn /proc/self/status > "${RUNNER_TEMP}/ignored"\n' > "${V}/opengrep/opengrep.sh"
stage check
stage apply
RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" env --default-signal=PIPE bash "${V}/verify.sh" engines > /dev/null 2>&1
ignored="$(cut -f 2 "${RT}/ignored")"
check "an engine script does not start with SIGPIPE ignored" test $((16#${ignored:-ffff} & 16#1000)) -eq 0
# A PATH with every command but one.
mkdir "${T}/bin"
find /usr/local/bin /usr/bin /bin/ -maxdepth 1 ! -type d -printf '%p\0' | xargs -0 ln -sf -t "${T}/bin"
for tool in setsid pkill ps; do
  fresh
  rm "${T}/bin/${tool}"
  PATH="${T}/bin" all
  ln -s "/usr/bin/${tool}" "${T}/bin/${tool}"
  body "no ${tool}" "$(statuses error error) and ${no_rescan} and $(no_bandit_result bandit_no_result)"
  engines_not_run "no ${tool}"
  check "no ${tool}: the log has the code" grep -qxF "::warning::verifix: verify_tools_missing" "${D}/log"
done
# replace <tool> <command>: the tool is there, but it only runs this command.
# restore <tool>: the real one again.
replace() {
  rm "${T}/bin/$1"
  printf '#!/bin/bash\n%s\n' "$2" > "${T}/bin/$1"
  chmod 755 "${T}/bin/$1"
}
restore() { ln -sf "/usr/bin/$1" "${T}/bin/$1"; }
# tool_does <tool> <name> <command>: with that, no engine starts.
tool_does() {
  fresh
  replace "$1" "$3"
  start=${SECONDS}
  PATH="${T}/bin" all
  TOOK=$((SECONDS - start))
  restore "$1"
  body "$1 $2" "$(statuses error error) and ${no_rescan} and $(no_bandit_result bandit_no_result)"
  engines_not_run "$1 $2"
  check "$1 $2: the log has the code" grep -qxF "::warning::verifix: verify_tools_missing" "${D}/log"
  check "$1 $2: this is known soon" test "${TOOK}" -lt 15
}
ps_does() { tool_does ps "$@"; }
ps_does "fails" 'exit 1'
ps_does "prints nothing" 'exit 0'
ps_does "hangs" 'exec sleep 30'
tool_does pkill "fails" 'exit 1'
tool_does pkill "hangs" 'exec sleep 30'
# No process can have this id: it is above the highest limit of Linux.
ps_does "also lists a group of another session" '/usr/bin/ps "$@"; echo 4194305'
fresh
PATH="${T}/bin" all
body "every tool (control)" "$(statuses ok ok) and ${opengrep_clean} and ${bandit_clean}"
# hangs_later <tool>: it works when it is tried, and hangs from then on.
hangs_later() {
  # shellcheck disable=SC2016 # the variables of the script.
  replace "$1" 'if [[ -e "${RUNNER_TEMP}/tried" ]]; then exec sleep 60; fi
: > "${RUNNER_TEMP}/tried"
exec "/usr/bin/${0##*/}" "$@"'
}
fresh '.cross_engine = "none"'
hangs_later ps
start=${SECONDS}
PATH="${T}/bin" all
TOOK=$((SECONDS - start))
restore ps
body "ps hangs later" "$(statuses ok not_run)"
check "ps hangs later: the driver does not wait for it" test "${TOOK}" -lt 20
# There is always a group to end, as when nobody waits for a process that has ended.
fresh '.cross_engine = "none"'
# shellcheck disable=SC2016 # the variables of the script.
replace ps 'if [[ -e "${RUNNER_TEMP}/tried" ]]; then echo 4194305; exit; fi
: > "${RUNNER_TEMP}/tried"
exec /usr/bin/ps "$@"'
start=${SECONDS}
PATH="${T}/bin" all
TOOK=$((SECONDS - start))
restore ps
body "ps always lists a group" "$(statuses ok not_run)"
check "ps always lists a group: the driver stops trying" test "${TOOK}" -lt 20

echo "# One deadline"
# with_time <name> <seconds left> <Opengrep mode> <Bandit mode>
with_time() {
  fresh
  echo "$2" > "${RT}/verifix-engine/mode"
  echo "$3" > "${V}/bandit/engine.mode"
  time_left "$1"
  start=${SECONDS}
  all
  TOOK=$((SECONDS - start))
}
timed_out="$(statuses timeout timeout) and ${no_rescan} and $(no_bandit_result bandit_timeout)"
with_time 0 clean clean
body "no time left" "${timed_out}"
engines_not_run "no time left"
fresh
time_left 1
echo 0 > "${RT}/verifix-job-start"
all
body "past the deadline" "${timed_out}"
engines_not_run "past the deadline"
with_time 4 hang clean
body "the time runs out in Opengrep" "${timed_out}"
check "the time runs out in Opengrep: it ran and was stopped, and Bandit is not installed" test \
  -e "${RT}/verifix-engine/argv" -a "${TOOK}" -lt 30 -a ! -e "${V}/bandit/calls"
with_time 80 clean clean
body "too little time for the install" "$(statuses ok timeout) and ${opengrep_clean} and $(no_bandit_result bandit_timeout)"
check "too little time for the install: it does not start" test ! -e "${V}/bandit/calls"
# 93 seconds are enough for the install to start, but not after Opengrep took 4.
script_does "slow" "sleep 4; echo '${real_document}' > \"\$3\"" 93
body "Opengrep takes the time that the install needs" "$(statuses ok timeout) and ${opengrep_clean} and $(no_bandit_result bandit_timeout)"
check "Opengrep takes the time that the install needs: the install does not start" test ! -e "${V}/bandit/calls"
with_time 180 clean clean
body "time for the install, but not for the run" "$(statuses ok timeout) and ${opengrep_clean} and $(no_bandit_result bandit_timeout)"
check "time for the install, but not for the run: only the install starts" test "$(cut -d ' ' -f 1 "${V}/bandit/calls")" == "install"
with_time 196 clean hang
body "the time runs out in Bandit" "$(statuses ok timeout) and ${opengrep_clean} and $(no_bandit_result bandit_timeout)"
check "the time runs out in Bandit: it ran and was stopped" test -e "${RT}/verifix-bandit/bin/argv" -a "${TOOK}" -lt 40
# The seconds that each step gets are what is left, less its reserve.
with_time 700 clean clean
read -r install run < <(awk '{ print $NF }' "${V}/bandit/calls" | paste -sd ' ')
check "with 700 seconds left, the install gets about 610 and the run about 510" test \
  "${install}" -le 610 -a "${install}" -gt 595 -a "${run}" -le 510 -a "${run}" -gt 490
check "the deadline is 1,200 seconds after the start" grep -qxF JOB_SECONDS=1200 "${repo}/verify/verify.sh"
# value <name> [file]: a constant of a script.
value() { sed -n "s/^$1=//p" "${repo}/verify/${2:-verify.sh}"; }
check "Python gets 30 seconds for check and for results, and 60 for apply" test \
  "$(value CHECK_TIMEOUT_S) $(value RESULTS_TIMEOUT_S) $(value APPLY_TIMEOUT_S) $(value CLEANUP_TIMEOUT_S)" == "30 30 60 30"
kill_after="$(sed -n 's/^ *timeout --kill-after=\([0-9]*\) "${OPENGREP_TIMEOUT_S}".*/\1/p' "${repo}/verify/opengrep/opengrep.sh")"
check "opengrep.sh gets more time than its engine may need to stop" test "$(value OPENGREP_GRACE_S)" -ge $((kill_after + 5))
check "the limit of the whole install is that of pip and the reserve" test "$(value INSTALL_MAX_S)" -eq \
  $(($(value BANDIT_INSTALL_TIMEOUT_S bandit/bandit.sh) + $(value INSTALL_RESERVE_S)))
# The last engine ends at the deadline. Even if Opengrep then needs its grace, the
# results come within the 22 minutes of the job.
check "there is time for the results after the deadline" test \
  $(($(value JOB_SECONDS) + $(value OPENGREP_GRACE_S) + $(value STOP_GRACE_S) + $(value RESULTS_TIMEOUT_S))) -le 1290
# The reserve for the run covers the limits inside bandit.sh that it cannot lower.
walk="$(sed -n 's/^BANDIT_WALK_TIMEOUT_S=//p' "${repo}/verify/bandit/bandit.sh")"
reserve="$(sed -n 's/^RUN_RESERVE_S=//p' "${repo}/verify/verify.sh")"
check "the reserve for the run is more than the fixed limits in bandit.sh" test \
  "${reserve}" -gt "$((60 + 2 * (walk + 5) + $(jq .skipped_seconds "${repo}/verify/limits.json") + 5 + 10))"
# Without the check for a start in the future, this one would give extra time.
read -r up _ < /proc/uptime
for start_time in "" x -5 "1 2" 1.5 007 $'1\n2' "$((${up%%.*} + 1000))" 99999999999 none link; do
  fresh
  file="${RT}/verifix-job-start"
  case "${start_time}" in
    none) rm "${file}" ;;
    link) mv "${file}" "${file}.x"; ln -s "${file}.x" "${file}" ;;
    *) printf '%s\n' "${start_time}" > "${file}" ;;
  esac
  all
  body "start time '${start_time//$'\n'/\\n}' means no time left" "${timed_out}"
done

echo "# The driver itself is killed"
fresh '.check = "hang"'
kill_in check "${V}/bundle/calls"
CODES=0
for name in apply engines results; do stage "${name}"; CODES+="${RC}"; done
body "killed in check" '.failure_code == "bundle_rejected"'
fresh '.apply = "hang"'
stage check
rm "${V}/bundle/calls"
kill_in apply "${V}/bundle/calls"
CODES=00
for name in engines results; do stage "${name}"; CODES+="${RC}"; done
body "killed in apply" '.failure_code == "apply_failed"'
fresh
echo hang > "${RT}/verifix-engine/mode"
time_left 5
stage check
stage apply
kill_in engines "${RT}/verifix-engine/argv"
stage results
CODES="000${RC}"
body "killed in engines, during Opengrep" "$(statuses error error) and ${no_rescan} and $(no_bandit_result bandit_no_result)"
fresh
echo hang > "${V}/bandit/engine.mode"
time_left 210
stage check
stage apply
kill_in engines "${RT}/verifix-bandit/bin/argv"
stage results
CODES="000${RC}"
body "killed in engines, during Bandit" "$(statuses ok error) and ${opengrep_clean} and $(no_bandit_result bandit_no_result)"
# SIGTERM, as for a cancelled job: only the driver gets it, but the engine ends too.
# cancel <signal> <name> <file that shows that the engine is busy> [second signal]
# The driver itself needs at most about 9 seconds. The rest is for a slow runner.
# LIMIT is another limit than 15 seconds.
cancel() {
  local pid limit="${LIMIT:-15}"
  stage check
  stage apply
  # env: a background command of a script ignores SIGINT, and what it starts does too.
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" env --default-signal=INT bash "${V}/verify.sh" engines >> "${D}/log" 2> /dev/null &
  pid=$!
  for _ in $(seq 1 200); do [[ ! -e "$3" ]] || break; sleep 0.1; done
  check "$2: the engine is running (control)" test -e "$3" -a -n "$(processes)"
  start=${SECONDS}
  kill "-$1" "${pid}"
  if [[ -n "${4:-}" ]]; then sleep 0.5; kill "-$4" "${pid}"; fi
  wait "${pid}"
  check "$2: the driver ends within ${limit} seconds, with 143" test "$?:$((SECONDS - start < limit))" == "143:1"
  all_ended "$2"
  stage results
  CODES="000${RC}"
}
for signal in TERM INT HUP; do
  fresh
  echo hang > "${RT}/verifix-engine/mode"
  cancel "${signal}" "SIG${signal} during Opengrep" "${RT}/verifix-engine/argv"
  body "SIG${signal} during Opengrep" "$(statuses error error) and ${no_rescan}"
  check "SIG${signal} during Opengrep: no private files are left" test -z "$(find "${RT}" -maxdepth 1 -name 'verifix-opengrep.*')"
done
fresh
echo hang-ignoring-term > "${RT}/verifix-engine/mode"
cancel TERM "SIGTERM, and the engine ignores it" "${RT}/verifix-engine/argv"
fresh
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\ntrap "sleep 1 && echo done > ${RUNNER_TEMP}/cleaned" EXIT\n: > "${RUNNER_TEMP}/busy"\nsleep 600\n' > "${V}/opengrep/opengrep.sh"
cancel TERM "SIGTERM, and the cleanup takes a second" "${RT}/busy"
check "SIGTERM, and the cleanup takes a second: it could finish" test -s "${RT}/cleaned"
fresh
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\ntrap "" TERM\n: > "${RUNNER_TEMP}/busy"\nsleep 20\n' > "${V}/opengrep/opengrep.sh"
cancel TERM "SIGTERM, and the script ignores it" "${RT}/busy"
fresh
printf '#!/bin/bash\ntrap "" TERM\n%s\nsleep 20\n' "${hopping}" > "${V}/opengrep/opengrep.sh"
cancel TERM "SIGTERM, and processes keep starting others" "${RT}/busy"
hops_ended "SIGTERM, and processes keep starting others"
# A tool that hangs in the clean-up. The script ignores SIGTERM, so all of it runs.
# If ps hangs, about 4 seconds are normal: the grace and one call of ps. The limit
# is lower there, because 15 seconds would hide that ps is called again and again.
for tool in ps pkill; do
  limit=15
  if [[ "${tool}" == ps ]]; then limit=9; fi
  fresh
  # shellcheck disable=SC2016 # the variables of the script.
  printf '#!/bin/bash\ntrap "" TERM\n: > "${RUNNER_TEMP}/busy"\nsleep 40\n' > "${V}/opengrep/opengrep.sh"
  hangs_later "${tool}"
  LIMIT="${limit}" PATH="${T}/bin" cancel INT "SIGINT, and ${tool} hangs" "${RT}/busy"
  restore "${tool}"
  body "SIGINT, and ${tool} hangs" "$(statuses error error)"
done
# Only the two calls of rm by the driver hang, not that of opengrep.sh.
fresh
echo hang > "${RT}/verifix-engine/mode"
# shellcheck disable=SC2016 # the variables of the script.
replace rm 'case "$*" in *verifix-empty.* | *verifix-bandit-work.*) exec sleep 60 ;; esac
exec /usr/bin/rm "$@"'
PATH="${T}/bin" cancel INT "SIGINT, and rm hangs" "${RT}/verifix-engine/argv"
restore rm
body "SIGINT, and rm hangs" "$(statuses error error)"
# The second signal comes in the grace. The script gets SIGTERM once, and still has
# the time to finish.
fresh
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\ntrap "echo x >> ${RUNNER_TEMP}/terms" TERM\n: > "${RUNNER_TEMP}/busy"\nuntil [[ -e "${RUNNER_TEMP}/terms" ]]; do sleep 0.05; done\nfor i in 1 2 3 4 5; do sleep 0.3; done\n: > "${RUNNER_TEMP}/cleaned"\n' > "${V}/opengrep/opengrep.sh"
cancel INT "SIGINT and then SIGTERM" "${RT}/busy" TERM
check "SIGINT and then SIGTERM: the script got one signal and could finish" test "$(cat "${RT}/terms"):$(ls "${RT}/cleaned")" == "x:${RT}/cleaned"
# The time of the script is over, and the signal comes while it is being ended: the
# script itself sends it to the driver, its parent, when it gets SIGTERM. A signal
# from here could come too late on a slow runner, after the grace of 3 seconds.
fresh
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\ntrap "echo x >> ${RUNNER_TEMP}/busy; kill -TERM $PPID && echo x >> ${RUNNER_TEMP}/sent" TERM\nwhile :; do sleep 0.05; done\n' > "${V}/opengrep/opengrep.sh"
sed -i 's/^OPENGREP_GRACE_S=.*/OPENGREP_GRACE_S=3/' "${V}/verify.sh"
time_left 0
stage check
stage apply
start=${SECONDS}
stage engines
TOOK=$((SECONDS - start))
check "SIGTERM while a late script is ended: it was sent (control)" test -s "${RT}/sent"
check "SIGTERM while a late script is ended: the driver ends within 20 seconds, with 143" test "${RC}:$((TOOK < 20))" == "143:1"
all_ended "SIGTERM while a late script is ended"
check "SIGTERM while a late script is ended: the script got one signal" test "$(cat "${RT}/busy")" == x
check "SIGTERM while a late script is ended: nothing is started after it" test ! -e "${S}/engines/opengrep.exit" -a ! -e "${V}/bandit/calls"
# The script is killed, but not by the driver, so it removes nothing itself.
fresh '.cross_engine = "none"'
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\nmkdir "${RUNNER_TEMP}/verifix-opengrep.x" "${RUNNER_TEMP}/verifix-bandit-work.x"\n: > "${RUNNER_TEMP}/made"\nkill -KILL $$\n' > "${V}/opengrep/opengrep.sh"
all
body "the script is killed from outside" "$(statuses error not_run)"
check "the script is killed from outside: no private files are left" test -e "${RT}/made" -a ! -e "${RT}/verifix-opengrep.x" -a ! -e "${RT}/verifix-bandit-work.x"
# The script removes its directory at SIGTERM, but a child of it makes it again.
fresh
# shellcheck disable=SC2016 # the variables of the script.
printf '#!/bin/bash\nwork="$(mktemp -d "${RUNNER_TEMP}/verifix-opengrep.XXXXXXXX")"\ntrap %s EXIT\n%s\n: > "${RUNNER_TEMP}/busy"\nsleep 20\n' \
  "'rm -rf -- \"\${work}\"; sleep 1'" '(trap "" TERM; while :; do mkdir -p "${work}/run"; : > "${RUNNER_TEMP}/written"; sleep 0.01; done) &' > "${V}/opengrep/opengrep.sh"
cancel TERM "SIGTERM, and a child still writes" "${RT}/busy"
check "SIGTERM, and a child still writes: it did (control)" test -e "${RT}/written"
check "SIGTERM, and a child still writes: no private files are left" test -z "$(find "${RT}" -maxdepth 1 -name 'verifix-opengrep.*')"
# The signal comes after the start of the script and before the driver has its id.
fresh
echo hang > "${RT}/verifix-engine/mode"
# shellcheck disable=SC2016 # the variables of the script.
sed -i 's/^  setsid "$@" < .*&$/&\n  kill -TERM $$/' "${V}/verify.sh"
check "SIGTERM while the script starts: the copy sends it (control)" grep -qxF '  kill -TERM $$' "${V}/verify.sh"
stage check
stage apply
stage engines
check "SIGTERM while the script starts: the driver ends with 143" test "${RC}" -eq 143
all_ended "SIGTERM while the script starts"
check "SIGTERM while the script starts: no private files are left" test -z "$(find "${RT}" -maxdepth 1 -name 'verifix-opengrep.*')"
# The signal comes while the tools are tried: ps is slow, or a tool hangs.
# A slow ps needs less than its limit, so without the signal the engine would start.
for try in "TERM ps 0.5" "INT ps 0.5" "HUP ps 0.5" "INT ps 60" "INT pkill 60"; do
  read -r signal tool seconds <<< "${try}"
  name="SIG${signal} while the tools are tried, and ${tool} takes ${seconds} s"
  fresh
  stage check
  stage apply
  # shellcheck disable=SC2016 # the variables of the script.
  replace "${tool}" ': > "${RUNNER_TEMP}/trying"
sleep '"${seconds}"'
exec "/usr/bin/${0##*/}" "$@"'
  PATH="${T}/bin" RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" env --default-signal=INT bash "${V}/verify.sh" engines >> "${D}/log" 2> /dev/null &
  pid=$!
  for _ in $(seq 1 200); do [[ ! -e "${RT}/trying" ]] || break; sleep 0.05; done
  check "${name}: they are tried (control)" test -e "${RT}/trying"
  start=${SECONDS}
  kill "-${signal}" "${pid}"
  wait "${pid}"
  check "${name}: the driver ends within 15 seconds, with 143" test "$?:$((SECONDS - start < 15))" == "143:1"
  restore "${tool}"
  engines_not_run "${name}"
done
# setsid is slow, so the first process has no session yet when the signal comes.
# The process is there under its id only. The call that tries the tools is normal.
fresh
# shellcheck disable=SC2016 # the variables of the script.
replace setsid '[[ "$1" != --wait ]] || exec /usr/bin/setsid "$@"
: > "${RUNNER_TEMP}/busy"
exec sleep 20'
PATH="${T}/bin" cancel TERM "SIGTERM before there is a session" "${RT}/busy"
restore setsid
fresh
echo hang > "${V}/bandit/engine.mode"
cancel TERM "SIGTERM during Bandit" "${RT}/verifix-bandit/bin/argv"
body "SIGTERM during Bandit" "$(statuses ok error) and ${opengrep_clean} and $(no_bandit_result bandit_no_result)"

# A stage that was killed before its first marker leaves the state as it was.
fresh
mkdir -m 0700 "${S}"
CODES=0
for name in apply engines results; do stage "${name}"; CODES+="${RC}"; done
body "check killed before its first marker" '.failure_code == "bundle_rejected"'
engines_not_run "check killed before its first marker"
fresh
mkdir -m 0700 "${S}"
stage results
CODES="000${RC}"
body "check killed before its first marker, and only results follows" '.failure_code == "bundle_rejected"'
fresh
stage check
CODES=00
for name in engines results; do stage "${name}"; CODES+="${RC}"; done
body "apply killed before its first marker" '.failure_code == "apply_failed"'
engines_not_run "apply killed before its first marker"
fresh
stage check
stage results
CODES="000${RC}"
body "apply killed before its first marker, and only results follows" '.failure_code == "apply_failed"'

echo "# The sandbox and the regression run"
export LANGUAGE_PROFILE=python-3.12
null_result='{"status":"%s","passed":null,"failed":null,"skipped":null}'
# with_sandbox [jq program]: a new job with stand-ins for sandbox.sh and
# regression.sh. Each runs the commands of ${D}/<its first argument>.do, if there.
with_sandbox() {
  fresh "$@"
  export D
  # shellcheck disable=SC2016 # the variables of the stand-ins.
  printf '#!/bin/bash\necho "$1" >> "${D}/sandbox.calls"\nif [[ -e "${D}/$1.do" ]]; then source "${D}/$1.do"; fi\necho "verifix: sandbox $1 passed"\n' \
    > "${V}/sandbox/sandbox.sh"
  # shellcheck disable=SC2016 # the variables of the stand-ins.
  printf '#!/bin/bash\nprintf "%%s\\n" "$@" > "${D}/regression.argv"\nif [[ -e "${D}/run.do" ]]; then source "${D}/run.do"; fi\necho %q > "$5"\n' \
    '{"status":"passed","passed":3,"failed":0,"skipped":1}' > "${V}/regression/regression.sh"
}
# limit_left <seconds>: the whole time of the job, and it starts now.
limit_left() {
  time_left 1200
  sed -i "s/^JOB_LIMIT_S=.*/JOB_LIMIT_S=$1/" "${V}/verify.sh"
}
# whole: every stage, with the two new ones.
whole() {
  local name
  CODES=""
  for name in check apply sandbox engines regression "results regression"; do
    # shellcheck disable=SC2086 # two words.
    stage ${name}
    CODES+="${RC}"
  done
  CODES="${CODES/#00/}"
}
status_is() { printf '%s and .regression == %s' "$(statuses ok ok)" "$(printf "${null_result}" "$1")"; }
with_sandbox
whole
body "regression" "$(statuses ok ok) and .regression == {status: \"passed\", passed: 3, failed: 0, skipped: 1}"
check "regression: sandbox.sh is called for setup and probe" test "$(paste -sd ' ' "${D}/sandbox.calls")" == "setup probe"
read -r start_time < "${RT}/verifix-job-start"
check "regression: the arguments of regression.sh" test "$(head -n 5 "${D}/regression.argv" | paste -sd ' ')" == \
  "${WS}/original ${WS}/patched ${S}/covered.json python-3.12 ${S}/regression/result.json"
check "regression: the end is 1,320 seconds after the start" test "$(($(tail -n 1 "${D}/regression.argv") - start_time))" -eq 1320
check "regression: the log" test "$(grep -E 'sandbox|regression' "${D}/log")" == \
  $'verifix: sandbox ready\nverifix: verify ok, opengrep ok, bandit ok, regression passed'
stage results
CODES="000${RC}"
body "plain results writes null, whatever the regression run gave" "$(statuses ok ok) and .regression == null"
stage regression
fault_line="$(tail -n 1 "${D}/log")"
check "regression twice: refused" test "${RC}:${fault_line}" == "1:::error::verifix: verify_state_invalid"
stage sandbox
check "sandbox twice: refused, and nothing is called again" test "${RC}:$(tail -n 1 "${D}/log"):$(wc -l < "${D}/sandbox.calls")" == \
  "1:::error::verifix: verify_state_invalid:2"

# sandbox_ends <name> <status> <step> <commands>: that step ends like this, and
# regression.sh does not start.
sandbox_ends() {
  with_sandbox
  if [[ -n "${LEFT:-}" ]]; then limit_left "${LEFT}"; fi
  echo "$4" > "${D}/$3.do"
  whole
  body "sandbox: $1" "$(status_is "$2")"
  check "sandbox: $1: regression.sh does not start" test ! -e "${D}/regression.argv"
}
says_isolation='echo "::error::verifix: isolation_failed"; exit 1'
for step in setup probe; do
  sandbox_ends "${step} fails a check" isolation_failed "${step}" "echo 'verifix: sandbox check failed: address_lists'; ${says_isolation}"
  check "sandbox: ${step} fails a check: the log has its name" grep -qxF "verifix: sandbox check failed: address_lists" "${D}/log"
  sandbox_ends "${step} says only the result" isolation_failed "${step}" "${says_isolation}"
  sandbox_ends "${step} says setup_error" setup_error "${step}" 'echo "::error::verifix: setup_error"; exit 1'
  sandbox_ends "${step} ends without a word" setup_error "${step}" 'echo VFXCANARY; exit 1'
  sandbox_ends "${step} says it, but was killed" setup_error "${step}" 'echo "::error::verifix: isolation_failed"; kill -KILL $$'
  sandbox_ends "${step} says more after it" setup_error "${step}" 'echo "::error::verifix: isolation_failed"; echo x; exit 1'
done
# When it is stopped, the real one says isolation_failed too.
stopped='trap "echo ::error::verifix: isolation_failed; exit 1" TERM; sleep 30 & wait'
LEFT=396 sandbox_ends "the probe takes too long" timeout probe "${stopped}"
LEFT=396 sandbox_ends "the probe takes too long, after a failed check" isolation_failed probe \
  "echo 'verifix: sandbox check failed: item_visible'; ${stopped}"
LEFT=396 sandbox_ends "the probe takes too long, and then ends with 0" timeout probe 'trap "exit 0" TERM; sleep 30 & wait'
check "sandbox: the probe takes too long, and then ends with 0: it is not ready" grep -qxF \
  "::warning::verifix: sandbox not ready, timeout" "${D}/log"
LEFT=390 sandbox_ends "no time for an install" timeout probe ":"
check "sandbox: no time for an install: sandbox.sh is not called" test ! -e "${D}/sandbox.calls"
with_sandbox
rm "${V}/sandbox/limits.json"
whole
body "sandbox: no limits.json" "$(status_is timeout)"
with_sandbox
stage check
stage apply
stage regression
stage results regression
CODES="000${RC}"
body "regression without the stage sandbox" "$(statuses error error) and .regression.status == \"setup_error\""
with_sandbox
echo ': > "${D}/busy"; sleep 60' > "${D}/probe.do"
stage check
stage apply
kill_in sandbox "${D}/busy"
CODES=""
for name in engines regression; do stage "${name}"; CODES+="${RC}"; done
stage results regression
CODES="0${CODES}${RC}"
body "sandbox killed" "$(status_is setup_error)"

# run_ends <name> <status> <commands of regression.sh>
run_ends() {
  with_sandbox
  echo "$3" > "${D}/run.do"
  whole
  body "regression.sh: $1" "$(status_is "$2")"
}
run_ends "fails" setup_error 'echo x > "$5"; exit 1'
run_ends "writes a good result and fails" setup_error 'echo "{\"status\":\"passed\",\"passed\":3,\"failed\":0,\"skipped\":1}" > "$5"; exit 1'
run_ends "is killed" setup_error 'kill -KILL $$'
run_ends "writes something else" setup_error 'echo x > "$5"; exit 0'
run_ends "writes nothing" setup_error 'exit 0'
with_sandbox
echo 'sleep 60' > "${D}/run.do"
CODES=""
for name in check apply sandbox engines; do stage "${name}"; done
sed -i 's/^REGRESSION_END_S=.*/REGRESSION_END_S=1315/' "${V}/verify.sh"
time_left 1200
stage regression
CODES="00${RC}"
stage results regression
CODES+="${RC}"
body "regression.sh takes longer than the job has" "$(status_is setup_error)"
# The time is over when the engines have ended.
with_sandbox
CODES=""
for name in check apply sandbox engines; do stage "${name}"; done
limit_left 389
stage regression
stage results regression
CODES="000${RC}"
body "too little time for an install after the engines" "$(status_is timeout)"
check "too little time for an install after the engines: regression.sh does not start" test ! -e "${D}/regression.argv"
# Exactly the time for it, with a clock that stands still.
with_sandbox
for name in check apply sandbox engines; do stage "${name}"; done
sed -i 's/^time_before_install() {/seconds_left() { echo 390; }\n&/' "${V}/verify.sh"
stage regression
stage results regression
CODES="000${RC}"
body "exactly enough time for an install after the engines" "$(statuses ok ok) and .regression.status == \"passed\""
# The stage sandbox can run at the same time as engines: neither ends the other or
# removes its files.
with_sandbox
echo 'sleep 3' > "${D}/probe.do"
stage check
stage apply
touch "${RT}/verifix-opengrep.other" "${RT}/verifix-regression.other"
RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" sandbox >> "${D}/log" 2> "${D}/stderr.sandbox" &
pid=$!
wait "${pid}"
check "sandbox: it does not remove private files of the engines" test "$?" -eq 0 -a -e "${RT}/verifix-opengrep.other"
stage engines
check "engines: they do not remove private files of the regression run" test -e "${RT}/verifix-regression.other"
stage regression
check "regression: it removes what regression.sh could not" test ! -e "${RT}/verifix-regression.other"
with_sandbox
echo 'sleep 3' > "${D}/probe.do"
stage check
stage apply
RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" sandbox >> "${D}/log" 2> "${D}/stderr.sandbox" &
pid=$!
stage engines
CODES="0${RC}"
wait "${pid}"
CODES+="$?"
stage regression
stage results regression
CODES+="${RC}"
body "sandbox beside engines" "$(statuses ok ok) and .regression.status == \"passed\""
# A bundle that is refused: nothing starts.
with_sandbox '.check = 10'
whole
body "a refused bundle" '.failure_code == "bundle_rejected" and .regression == null'
check "a refused bundle: neither script starts" test ! -e "${D}/sandbox.calls" -a ! -e "${D}/regression.argv"
# SIGTERM for the driver alone.
for name in sandbox regression; do
  with_sandbox
  # shellcheck disable=SC2016 # the variables of the stand-ins.
  echo 'trap ": > \"${D}/ended\"; exit 1" TERM; : > "${D}/busy"; sleep 60 & wait' > "${D}/run.do"
  if [[ "${name}" == sandbox ]]; then mv "${D}/run.do" "${D}/probe.do"; fi
  stage check
  stage apply
  if [[ "${name}" == regression ]]; then stage sandbox; fi
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" "${name}" >> "${D}/log" 2> /dev/null &
  pid=$!
  for _ in $(seq 1 100); do [[ ! -e "${D}/busy" ]] || break; sleep 0.1; done
  kill -TERM "${pid}"
  wait "${pid}"
  check "SIGTERM during ${name}: 143, and the script got the signal" test "$?" -eq 143 -a -e "${D}/ended"
  all_ended "SIGTERM during ${name}"
  stage results regression
  check "SIGTERM during ${name}: setup_error" jq -e '.regression.status == "setup_error"' "${OUT}"
done
for profile in "" python-3.13 "python-3.12 "; do
  with_sandbox
  LANGUAGE_PROFILE="${profile}" stage regression
  check "language profile '${profile}': refused" test "${RC}:$(tail -n 1 "${D}/log")" == "1:::error::verifix: verify_usage"
done
check "the job has 22 minutes, and the regression run ends 60 seconds before" test \
  "$(value JOB_LIMIT_S) $(value REGRESSION_END_S)" == "1320 60"
export -n D

echo "# Faults of the driver: exit 1, and no results file"
# fault <name> <code>: the last stage failed with exactly this line.
fault() {
  check "$1: $2, and no results file" test "${RC}:$(tail -n 1 "${D}/log"):$(ls "${RT}/verifix-out" 2> /dev/null | wc -l)" \
    == "1:::error::verifix: $2:0"
}
for args in "" "scan" "check x" "main" "--help" "results x" "results regression x" "sandbox x" "regression x"; do
  fresh
  # shellcheck disable=SC2086
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" ${args} >> "${D}/log" 2>&1
  RC=$?
  fault "arguments '${args}'" verify_usage
done
for bad in SCAN_JOB_ID= SCAN_JOB_ID=1 COMMIT_SHA= "COMMIT_SHA=${COMMIT_SHA}0" "COMMIT_SHA=${COMMIT_SHA^^}" BUNDLE_SHA256= \
  BUNDLE_SHA256=x RUNNER_TEMP= RUNNER_TEMP=/none GITHUB_WORKSPACE= GITHUB_WORKSPACE=/none; do
  fresh
  env RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" "${bad}" bash "${V}/verify.sh" check >> "${D}/log" 2>&1
  RC=$?
  fault "${bad%%=*}='${bad#*=}'" verify_usage
done
fresh
RUNNER_TEMP="${WS}/original" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" check >> "${D}/log" 2>&1
RC=$?
fault "RUNNER_TEMP inside the workspace" verify_usage
for name in apply sandbox engines regression results; do
  fresh
  stage "${name}"
  fault "${name} before check" verify_state_invalid
done
fresh
stage check
stage check
fault "check twice" verify_state_invalid
fresh
stage check
stage apply
stage apply
fault "apply twice" verify_state_invalid
check "apply twice: bundle.py ran only once for it" test "$(wc -l < "${V}/bundle/calls")" -eq 2
fresh
all
stage engines
check "engines twice: refused, and nothing ran again" test "${RC}:$(wc -l < "${V}/bandit/calls")" == "1:2"
before="$(sha256sum < "${OUT}")"
stage results
check "results twice: the same file again" test "${RC}:$(sha256sum < "${OUT}")" == "0:${before}"
RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" bash "${V}/verify.sh" results > /dev/full 2> /dev/null
check "a log that is full: results fails, and leaves no results file" test "$?:$(ls "${RT}/verifix-out")" == "1:"
stage results
check "a log that is full: a later results writes the file" test "${RC}:$(sha256sum < "${OUT}")" == "0:${before}"
# The reader of the pipe has ended before results writes to it.
{ sleep 0.5; RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" env --default-signal=PIPE bash "${V}/verify.sh" results 2> /dev/null; } | true
check "a log that is a closed pipe: results fails, and leaves no results file" test "${PIPESTATUS[0]}:$(ls "${RT}/verifix-out")" == "1:"
stage results
touch "${OUT}.part"
echo x > "${S}/applied"
stage results
fault "a later results that fails leaves no file of the first" verify_state_invalid
for attempt in "" 0 x "1 " ../1; do
  fresh
  stage check
  GITHUB_RUN_ATTEMPT="${attempt}" stage results
  fault "run attempt '${attempt}'" verify_usage
done
fresh
rm -r "${V}/body"
for name in check apply engines results; do stage "${name}"; done
fault "no results.py" verify_results_failed
fresh
stage check
printf 'import time\ntime.sleep(600)\n' > "${V}/body/results.py"
sed -i 's/^RESULTS_TIMEOUT_S=.*/RESULTS_TIMEOUT_S=2/' "${V}/verify.sh"
stage results
fault "results.py hangs" verify_results_failed
fresh
stage check
printf 'import sys\nprint("VFXCANARY")\nprint("VFXCANARY", file=sys.stderr)\nsys.exit(1)\n' > "${V}/body/results.py"
stage results
fault "results.py fails in another way" verify_results_failed
quiet "results.py fails in another way"
fresh
stage check
stage apply
touch "${RT}/verifix-out"
stage results
check "the output directory cannot be made" test "${RC}:$(tail -n 1 "${D}/log")" == "1:::error::verifix: verify_results_failed"
finish
