#!/usr/bin/env bash
# Runs the stages of a verify job that need the bundle or an engine (Verifix
# ADR-0030 section 6 and ADR-0035 sections 3 and 4), in this order:
#
#   verify.sh check     checks the fix bundle's hash and content
#   verify.sh apply     makes the patched tree from the original one
#   verify.sh engines   Opengrep and then Bandit, both on the patched tree
#   verify.sh results   writes the results file
#
# Not in use yet: no workflow calls it. Only bundle/bundle.py knows the format of
# a bundle (Verifix ADR-0036 section 6).
#
# Input: SCAN_JOB_ID, COMMIT_SHA, BUNDLE_SHA256 (all three from the dispatch) and
# GITHUB_RUN_ATTEMPT from the environment, and
#   $RUNNER_TEMP/verifix-bundle/bundle.json   the fetched fix bundle
#   $RUNNER_TEMP/verifix-job-start            the whole seconds of /proc/uptime
#                                             when the job started
#   $RUNNER_TEMP/verifix-engine, verifix-rules   see opengrep/opengrep.sh
#   $GITHUB_WORKSPACE/original                the checkout of COMMIT_SHA
# Output: $GITHUB_WORKSPACE/patched and
#   $RUNNER_TEMP/verifix-out/verifix-results-<run attempt>.json, see body/results.py
#
# No stage runs code of the repository.
#
# A refused bundle, a failed apply and a failed engine are results, not failures
# of this script: the stage exits 0, the later stages do nothing, and results
# writes a body that says so. A failed job could not report it. Exit 1 is only
# for a fault of the driver itself: verify_usage, verify_state_invalid or
# verify_results_failed. Only results writes the results file. It first removes
# one from an earlier call, so if it then fails there is none. After verify_usage
# nothing was changed.
#
# State, in $RUNNER_TEMP/verifix-verify (0700). Each marker is one line:
#   failure                 the failure code. check and apply write it before
#                           they do anything else and remove it when they are
#                           done. If one is killed even before that, the next
#                           stage sees that it did not finish and writes it (see
#                           settle). If check never got to make this directory,
#                           results can still report a bundle that is missing or
#                           not the dispatched one. Otherwise it fails.
#   checked, applied        "ok" after that stage
#   covered.json            the covered files, from bundle.py
#   cross_engine            "bandit" or "none", from bundle.py
#   engines/opengrep.json, engines/bandit.json   the interim documents
#   engines/opengrep.exit, engines/bandit.exit   the exit codes of the scripts
#   engines/install.log     what "bandit.sh install" printed
#   engines/bandit.code     why "bandit.sh run" was not called, if it was not
#
# There is one deadline for all engines, counted from the start of the job. Each
# gets the smaller of its own limit and the time that is left. A missing or
# invalid start time means that none is left. An engine that is stopped or does
# not start because no time is left is reported as a timeout, never left out. An
# install of Bandit that takes too long is an error, bandit_install_failed. A
# script that reaches its outer limit has no result, which is an error.
#
# Each engine script runs in a session of its own. When it ends, takes too long,
# or this script gets SIGTERM, SIGINT or SIGHUP, everything still running in that
# session is ended. Ending the session is best effort and is not a sandbox. It
# needs setsid, pkill and ps. Without a working one of each no engine starts: the
# log has verify_tools_missing, and results reports an error for each engine.
#
# Logs carry fixed codes and counts, and the names of skipped files that
# bandit.sh prints (see there). Everything the tools write to standard error is
# discarded: it could hold names or source text.
#
# Functions are above the "verifix: main" line, so that tests can source them.
set -euo pipefail
fail() { echo "::error::verifix: $1"; exit 1; }
# The job may take 22 minutes. This leaves 2 of them for the results.
JOB_SECONDS=1200
# What bandit.sh may need besides the limit it is given: the version check (60 s)
# and stopping pip for install; that check, three walks of the target (35 s
# each) and stopping the engine for run. The rest is for its own work.
INSTALL_RESERVE_S=90
RUN_RESERVE_S=190
# The whole install, however much time is left: the 300 seconds that bandit.sh
# gives pip, and the reserve. Some of its other steps have no limit of their own.
INSTALL_MAX_S=390
# opengrep.sh stops the engine at the time it is given, or 10 seconds later. This
# is a second limit, for its own work after that.
OPENGREP_GRACE_S=20
# GitHub gives a cancelled step about 10 seconds. After a signal this script needs
# at most about 9, also if a tool hangs: pkill (1), the grace (3), pkill again (1),
# the passes that end what is left (1, and 1 more if the last ps hangs), and rm
# twice (1 each), for the private files and at the exit.
# While the tools are tried there is nothing to end, and it is at most about 5.
# From SIGTERM to SIGKILL for a session:
STOP_GRACE_S=3
# One call of ps, pkill or rm:
CALL_TIMEOUT_S=1
# All passes of clear_session. The last one may start just before this is over.
CLEAR_TIMEOUT_S=1
# The whole check of the tools:
TOOLS_TIMEOUT_S=5
# The limits of the Python scripts. They do not depend on the time left: without
# them there would be no result at all.
CHECK_TIMEOUT_S=30
APPLY_TIMEOUT_S=60
CLEANUP_TIMEOUT_S=30
RESULTS_TIMEOUT_S=30
INSTALL_CODES="bandit_temp_invalid|bandit_python_version|bandit_venv_exists|bandit_venv_failed|bandit_install_failed|bandit_lock_incomplete|bandit_version"

# mark <name> <text>: writes a marker file in one step.
mark() {
  { printf '%s\n' "$2" > "${state}/$1.part" && mv -T -- "${state}/$1.part" "${state}/$1"; } 2> /dev/null \
    || fail "verify_state_invalid"
}

# has <name>: there is something with this name in the state directory.
has() { [[ -e "${state}/$1" || -L "${state}/$1" ]]; }

# is_marked <name> <text>: the marker is a regular file with exactly this line.
is_marked() {
  [[ -f "${state}/$1" && ! -L "${state}/$1" ]] && printf '%s\n' "$2" | cmp -s - "${state}/$1"
}

# seconds_left: until the deadline, 0 or more.
seconds_left() {
  local file="${temp}/verifix-job-start" start="" now left=0
  if [[ -f "${file}" && ! -L "${file}" ]]; then start="$(head -c 20 -- "${file}" 2> /dev/null | tr '\0' x)" || start=""; fi
  read -r now _ < /proc/uptime
  now="${now%%.*}"
  if [[ "${start}" =~ ^(0|[1-9][0-9]{0,9})$ ]] && (( start <= now )); then left=$((start + JOB_SECONDS - now)); fi
  echo "$((left > 0 ? left : 0))"
}

# run_python <seconds> <script> <arguments...>: nothing from the environment and
# an empty working directory, so no planted module can be loaded.
run_python() {
  local seconds="$1" script="$2"
  shift 2
  (cd "${empty}" && env -i PATH=/usr/bin:/bin LANG=C.UTF-8 timeout --kill-after=5 "${seconds}" \
    /usr/bin/python3 -I -B "${script}" "$@") < /dev/null
}

# settle <stage>: check or apply can be killed before its first marker. A later
# stage then sees that it did not finish, and that is its failure.
settle() {
  if [[ ! -d "${state}" || -L "${state}" ]] || has failure; then return; fi
  if ! has checked; then
    mark failure bundle_rejected
  elif [[ "$1" != "apply" ]] && ! has applied; then
    mark failure apply_failed
  fi
}

# The first process of the session that runs now, or nothing. Its id is also the
# id of the session. session_rc is its exit code, once it has ended.
session=""
session_rc=0
# busy is set while a session is being started or ended, and stopped if a signal
# came in that time. See on_signal.
busy=""
stopped=""

# signal_session <signal>: to every process of the session. timeout makes process
# groups of its own, so one group would not be enough. The first process may not
# have made the session yet, and only then it is signalled by its id. Each process
# gets the signal once: a second SIGTERM could hit the command with which a script
# removes its private files.
signal_session() {
  timeout -s KILL "${CALL_TIMEOUT_S}" pkill "-$1" -s "${session}" 2> /dev/null || kill "-$1" "${session}" 2> /dev/null || true
}

# wait_session <seconds>: until the first process has ended. Fails if it has not
# by then. In the background, because a trap runs only during "wait".
wait_session() {
  timeout "$1" tail --pid="${session}" --sleep-interval=0.1 -f /dev/null > /dev/null 2>&1 &
  wait "$!"
}

# clear_session: takes the exit code of the first process, which has ended or got
# SIGKILL, and ends whatever else is left, by its process groups. A list of
# processes can be out of date before it is used, because a process can start
# another one and end. That one is in the same group, and the kernel ends a group
# in one step. The main group has the id of the session, so it is ended without a
# list. ps gives the others. One pass that finds nothing is not enough. The time
# is limited: ps can hang, and a process that has ended but that nobody waits for
# keeps its group. Last, the private files that a script could not remove go: it
# was killed, or a child of it still wrote there after its clean-up.
clear_session() {
  local now stop_at groups group found none=0
  session_rc=0
  wait "${session}" || session_rc=$?
  # Hundredths of a second.
  read -r now _ < /proc/uptime
  stop_at=$((10#${now/./} + CLEAR_TIMEOUT_S * 100))
  while (( none < 3 && 10#${now/./} < stop_at )); do
    groups="$(timeout -s KILL "${CALL_TIMEOUT_S}" ps -o pgid= -s "${session}" 2> /dev/null | sort -u)" || groups=""
    found="${groups}"
    for group in "${session}" ${groups}; do
      if kill -KILL -- "-${group}" 2> /dev/null; then found=yes; fi
    done
    if [[ -n "${found}" ]]; then none=0; else none=$((none + 1)); fi
    sleep 0.02
    read -r now _ < /proc/uptime
  done
  timeout -s KILL "${CALL_TIMEOUT_S}" rm -rf -- "${temp}"/verifix-opengrep.* "${temp}"/verifix-bandit-work.* 2> /dev/null || true
}

# end_session: SIGTERM first, so that the scripts remove their private files. The
# grace is not a "wait": a second signal would cut that short.
end_session() {
  if [[ -z "${session}" ]]; then return 0; fi
  signal_session TERM
  timeout "${STOP_GRACE_S}" tail --pid="${session}" --sleep-interval=0.1 -f /dev/null > /dev/null 2>&1 || true
  signal_session KILL
  clear_session
}

# on_signal: ends the session and this script. While a session is being started,
# its id is not known yet, and while one is being ended, that must not start
# again. Then the signal is only noted, and run_session calls this afterwards.
on_signal() {
  if [[ -n "${busy}" ]]; then stopped=yes; return 0; fi
  busy=yes
  end_session
  exit 143
}

# run_session <seconds> <command...>: its exit code. Whatever it left running is
# ended too. The seconds must not be 0.
run_session() {
  local seconds="$1" end=clear_session
  shift
  busy=yes
  setsid "$@" < /dev/null &
  session=$!
  busy=""
  if [[ -n "${stopped}" ]]; then on_signal; fi
  wait_session "${seconds}" || end=end_session
  busy=yes
  "${end}"
  session=""
  busy=""
  if [[ -n "${stopped}" ]]; then on_signal; fi
  return "${session_rc}"
}

stage_check() {
  local rc=0 got
  mkdir -m 0700 -- "${state}" 2> /dev/null || fail "verify_state_invalid"
  mark failure bundle_rejected
  # Nothing reads the content before the hash is right. results checks it again.
  got=""
  if [[ -f "${bundle}" && ! -L "${bundle}" ]]; then got="$(sha256sum < "${bundle}" 2> /dev/null)" || got=""; fi
  if [[ "${got%% *}" != "${BUNDLE_SHA256}" ]]; then
    mark failure bundle_fetch_failed
    echo "::warning::verifix: bundle_fetch_failed"
    return
  fi
  { run_python "${CHECK_TIMEOUT_S}" "${here}/bundle/bundle.py" check "${bundle}" "${COMMIT_SHA}" "${state}"; } \
    2> /dev/null || rc=$?
  # results.py has the only definition of a covered list that it can report. One
  # that it would refuse at the end must be refused here.
  if [[ "${rc}" -ne 0 ]] || ! { is_marked cross_engine bandit || is_marked cross_engine none; } \
    || ! { run_python "${CHECK_TIMEOUT_S}" "${here}/body/results.py" covered "${state}"; } > /dev/null 2>&1; then
    echo "::warning::verifix: bundle_rejected"
    return
  fi
  mark checked ok
  rm -- "${state}/failure" 2> /dev/null || fail "verify_state_invalid"
  echo "verifix: bundle accepted"
}

stage_apply() {
  local rc=0 code=apply_failed
  if has failure; then echo "verifix: apply skipped"; return; fi
  if ! is_marked checked ok || has applied; then fail "verify_state_invalid"; fi
  mark failure apply_failed
  # Something else made it, so it is not the tree that this bundle describes.
  if [[ -e "${patched}" || -L "${patched}" ]]; then
    echo "::warning::verifix: apply_failed"
    return
  fi
  { run_python "${APPLY_TIMEOUT_S}" "${here}/bundle/bundle.py" apply "${bundle}" "${COMMIT_SHA}" \
    "${GITHUB_WORKSPACE}/original" "${patched}"; } 2> /dev/null || rc=$?
  if [[ "${rc}" -ne 0 || ! -d "${patched}" || -L "${patched}" ]]; then
    # 10 is bundle.py's exit code for a bundle that only now turns out to be
    # against the rules, such as a patched file over the size limit.
    if [[ "${rc}" -eq 10 ]]; then code=bundle_rejected; fi
    mark failure "${code}"
    # bundle.py removes its unfinished tree itself, unless it was killed or the tree
    # has very many levels. No stage reads that directory, so a failure here changes
    # nothing.
    timeout --kill-after=5 "${CLEANUP_TIMEOUT_S}" rm -rf -- "${patched}.partial" 2> /dev/null || true
    echo "::warning::verifix: ${code}"
    return
  fi
  mark applied ok
  rm -- "${state}/failure" 2> /dev/null || fail "verify_state_invalid"
  echo "verifix: bundle applied"
}

run_opengrep_script() {
  local rc=0 seconds
  seconds="$(seconds_left)"
  { run_session "$((seconds + OPENGREP_GRACE_S))" bash "${here}/opengrep/opengrep.sh" \
    "${patched}" "${state}/covered.json" "${state}/engines/opengrep.json" "${seconds}"; } 2> /dev/null || rc=$?
  mark engines/opengrep.exit "${rc}"
  if [[ "${rc}" -ne 0 ]]; then echo "::warning::verifix: opengrep has no result"; fi
}

# no_bandit <code>: bandit.sh is not run, for this reason.
no_bandit() {
  mark engines/bandit.code "$1"
  echo "::warning::verifix: bandit did not run, $1"
}

# bandit.sh limits pip, the engine and the walks itself, but not every step. The
# limit around it here covers the rest: making the virtual environment, for
# example. An install or a run that reaches it has no result.
run_bandit_script() {
  local rc=0 seconds limit log="${state}/engines/install.log" code
  seconds=$(($(seconds_left) - INSTALL_RESERVE_S))
  if (( seconds < 1 )); then no_bandit bandit_timeout; return; fi
  limit=$((seconds + INSTALL_RESERVE_S))
  if (( limit > INSTALL_MAX_S )); then limit="${INSTALL_MAX_S}"; fi
  { run_session "${limit}" bash "${here}/bandit/bandit.sh" install "${seconds}" > "${log}"; } 2> /dev/null || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    # Only a code from the list is used, whatever else was printed.
    code="$(grep -a -m 1 -x -E "::error::verifix: (${INSTALL_CODES})" "${log}")" || code=bandit_install_failed
    no_bandit "${code##* }"
    return
  fi
  echo "verifix: bandit installed"
  seconds=$(($(seconds_left) - RUN_RESERVE_S))
  if (( seconds < 1 )); then no_bandit bandit_timeout; return; fi
  # Standard output goes to the log as it is: it names the skipped files. The
  # results stage accepts an ok document only together with exit code 0.
  { run_session "$((seconds + RUN_RESERVE_S))" bash "${here}/bandit/bandit.sh" run "${patched}" \
    "${state}/covered.json" "${state}/engines/bandit.json" "${seconds}"; } 2> /dev/null || rc=$?
  mark engines/bandit.exit "${rc}"
}

# session_tools_work: whether a session can be made, signalled and listed. The
# presence of ps is not enough: if it cannot select a session, or cannot read
# /proc, a session with processes looks empty. So it is tried on a new session,
# whose only process group has the id of the session. --foreground: timeout must
# not make another group there. A tool that hangs does not work either.
session_tools_work() {
  command -v setsid > /dev/null && command -v pkill > /dev/null && command -v ps > /dev/null || return 1
  # shellcheck disable=SC2016 # $$ is the id of the new session.
  timeout "${TOOLS_TIMEOUT_S}" setsid --wait bash -c 'pkill -0 -s "$$" \
    && [[ "$(timeout --foreground -s KILL "$1" ps -o pgid= -s "$$" | tr -d " " | sort -u)" == "$$" ]]' \
    _ "${CALL_TIMEOUT_S}" < /dev/null > /dev/null 2>&1
}

stage_engines() {
  if has failure; then echo "verifix: engines skipped"; return; fi
  is_marked applied ok || fail "verify_state_invalid"
  # A new directory, so a file of an earlier run can never be read as this one's.
  mkdir -- "${state}/engines" 2> /dev/null || fail "verify_state_invalid"
  # Without these an engine could not be stopped. Not an exit 1: that would fail
  # the job, and then nothing would be reported.
  if ! session_tools_work; then
    echo "::warning::verifix: verify_tools_missing"
    return
  fi
  run_opengrep_script
  if is_marked cross_engine bandit; then
    run_bandit_script
  elif is_marked cross_engine none; then
    echo "verifix: no cross-engine check for this bundle"
  else
    fail "verify_state_invalid"
  fi
}

stage_results() {
  local out="${temp}/verifix-out/verifix-results-${GITHUB_RUN_ATTEMPT}.json" log
  mkdir -p -- "${temp}/verifix-out" 2> /dev/null || fail "verify_results_failed"
  rm -f -- "${out}" "${out}.part" 2> /dev/null || fail "verify_results_failed"
  if { log="$(run_python "${RESULTS_TIMEOUT_S}" "${here}/body/results.py" "${SCAN_JOB_ID}" "${COMMIT_SHA}" \
    "${BUNDLE_SHA256}" "${state}" "${bundle}" "${out}")"; } 2> /dev/null; then
    # A log that cannot be written fails the step, so no file may be left. If the
    # log is a closed pipe, SIGPIPE would end this script before the rm. It is not
    # ignored any earlier, because every command started later inherits that.
    trap '' PIPE
    if ! { echo "${log}"; } 2> /dev/null; then
      rm -f -- "${out}" 2> /dev/null || true
      fail "verify_results_failed"
    fi
  elif [[ "${log}" == "::error::verifix: verify_state_invalid" ]]; then
    fail "verify_state_invalid"
  else
    fail "verify_results_failed"
  fi
}

# ---- verifix: main ----
unset CDPATH
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
case "${1:-} $#" in
  "check 1" | "apply 1" | "results 1") ;;
  # From the start: without a trap, bash can lose a SIGINT while a command runs.
  "engines 1") trap on_signal TERM INT HUP ;;
  *) fail "verify_usage" ;;
esac
[[ "${SCAN_JOB_ID:-}" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ && "${COMMIT_SHA:-}" =~ ^[0-9a-f]{40}$ \
  && "${BUNDLE_SHA256:-}" =~ ^[0-9a-f]{64}$ && "${GITHUB_RUN_ATTEMPT:-}" =~ ^[1-9][0-9]{0,8}$ ]] || fail "verify_usage"
# The workspace holds files of the repository, so the state must not be in it.
temp="$(realpath -e -- "${RUNNER_TEMP:-}" 2> /dev/null)" || fail "verify_usage"
GITHUB_WORKSPACE="$(realpath -e -- "${GITHUB_WORKSPACE:-}" 2> /dev/null)" || fail "verify_usage"
[[ -d "${temp}" && -d "${GITHUB_WORKSPACE}" && "${temp}/" != "${GITHUB_WORKSPACE%/}/"* ]] || fail "verify_usage"
state="${temp}/verifix-verify"
bundle="${temp}/verifix-bundle/bundle.json"
patched="${GITHUB_WORKSPACE}/patched"
empty="$(mktemp -d "${temp}/verifix-empty.XXXXXXXX" 2> /dev/null)" || fail "verify_usage"
# The braces: bash itself would report on standard error that timeout was killed.
trap '{ timeout -s KILL "${CALL_TIMEOUT_S}" rm -rf -- "${empty}" || true; } 2> /dev/null' EXIT
if [[ "$1" != "check" ]]; then settle "$1"; fi
"stage_$1"
