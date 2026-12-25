#!/usr/bin/env bash
# Tests of verify/verify.sh, the stages of a verify job, with stand-ins for
# bundle.py (which does not exist yet), for the Bandit install and for both
# engines. The rest is real: opengrep.sh, "bandit.sh run" and results.py. Needs
# bash, jq, perl, coreutils, setsid and /usr/bin/python3; no network.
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
# stage <name>: appends to the log. RC is the exit code.
stage() {
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" VFX_PROBE_SECRET=x timeout 120 bash "${V}/verify.sh" "$1" >> "${D}/log" 2> "${D}/stderr.$1"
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
body "no bundle.py, as today" '.failure_code == "bundle_rejected"'
engines_not_run "no bundle.py, as today"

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
# A PATH with every command but one.
mkdir "${T}/bin"
find /usr/local/bin /usr/bin /bin/ -maxdepth 1 ! -type d -printf '%p\0' | xargs -0 ln -sf -t "${T}/bin"
for tool in setsid pkill; do
  fresh
  rm "${T}/bin/${tool}"
  PATH="${T}/bin" all
  ln -s "/usr/bin/${tool}" "${T}/bin/${tool}"
  body "no ${tool}" "$(statuses error error) and ${no_rescan} and $(no_bandit_result bandit_no_result)"
  engines_not_run "no ${tool}"
  check "no ${tool}: the log has the code" grep -qxF "::warning::verifix: verify_tools_missing" "${D}/log"
done
fresh
PATH="${T}/bin" all
body "every tool (control)" "$(statuses ok ok) and ${opengrep_clean} and ${bandit_clean}"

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
check "Python gets 30 seconds for check and for results" test "$(value CHECK_TIMEOUT_S) $(value RESULTS_TIMEOUT_S)" == "30 30"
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
# kill_in <stage> <file that shows that the stage is busy>: SIGKILL for the
# driver and all processes of its group.
kill_in() {
  local pid i
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" setsid bash "${V}/verify.sh" "$1" >> "${D}/log" 2> /dev/null &
  pid=$!
  for i in $(seq 1 100); do [[ ! -e "$2" ]] || break; sleep 0.1; done
  [[ -e "$2" ]] || flunk "killed in $1: the stage never got there (${i})"
  sleep 0.3
  kill -KILL -- "-${pid}" 2> /dev/null || kill -KILL "${pid}"
  wait "${pid}" 2> /dev/null
}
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
# cancel <signal> <name> <file that shows that the engine is busy>
cancel() {
  local pid
  stage check
  stage apply
  # env: a background command of a script ignores SIGINT, and what it starts does too.
  RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${WS}" env --default-signal=INT bash "${V}/verify.sh" engines >> "${D}/log" 2> /dev/null &
  pid=$!
  for _ in $(seq 1 200); do [[ ! -e "$3" ]] || break; sleep 0.1; done
  check "$2: the engine is running (control)" test -e "$3" -a -n "$(processes)"
  start=${SECONDS}
  kill "-$1" "${pid}"
  wait "${pid}"
  check "$2: the driver ends within 8 seconds, with 143" test "$?:$((SECONDS - start < 8))" == "143:1"
  all_ended "$2"
  stage results
  CODES="000${RC}"
}
for signal in TERM INT HUP; do
  fresh
  echo hang > "${RT}/verifix-engine/mode"
  cancel "${signal}" "SIG${signal} during Opengrep" "${RT}/verifix-engine/argv"
  body "SIG${signal} during Opengrep" "$(statuses error error) and ${no_rescan}"
  check "SIG${signal} during Opengrep: opengrep.sh removed its files" test -z "$(find "${RT}" -maxdepth 1 -name 'verifix-opengrep.*')"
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
printf '#!/bin/bash\ntrap "" TERM\n: > "${RUNNER_TEMP}/busy"\nsleep 600\n' > "${V}/opengrep/opengrep.sh"
cancel TERM "SIGTERM, and the script ignores it" "${RT}/busy"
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

echo "# Faults of the driver: exit 1, and no results file"
# fault <name> <code>: the last stage failed with exactly this line.
fault() {
  check "$1: $2, and no results file" test "${RC}:$(tail -n 1 "${D}/log"):$(ls "${RT}/verifix-out" 2> /dev/null | wc -l)" \
    == "1:::error::verifix: $2:0"
}
for args in "" "scan" "check x" "main" "--help"; do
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
for name in apply engines results; do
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
