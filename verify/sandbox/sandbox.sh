#!/usr/bin/env bash
# The sandbox for customer code in a verify job, and the checks that must pass
# before anything else starts in it (Verifix ADR-0036 section 5 and ADR-0044).
# verify/verify.sh and verify/regression/regression.sh call it. No workflow calls
# those stages yet.
#
#   sandbox.sh setup     once: the user, the disk image and the empty file system.
#                        Stops the services that listen on abstract sockets, and
#                        sets kernel.core_pattern to "core"
#   sandbox.sh probe     all five checks. Can run beside the engines
#   sandbox.sh recheck   all checks but the search, directly before the install
#   sandbox.sh run <name> <seconds> <command...>
#                        runs a command in the sandbox. Refused until root has
#                        recorded a finished setup, a pass of probe and, after
#                        it, of recheck. The command gets its arguments unchanged
#   sandbox.sh result <name>
#                        how that command ended: the result that systemd gives
#                        (success, exit-code, timeout, oom-kill, ...) and the exit
#                        status. The reason for a stop comes only from here. A
#                        command has passed only if run ended with 0 and this
#                        says exactly "success 0"
#
# It runs as the user of the runner, who may use sudo without a password. Input:
# RUNNER_TEMP, GITHUB_WORKSPACE, GITHUB_EVENT_PATH, GITHUB_ENV, GITHUB_PATH and
# GITHUB_OUTPUT from the environment. The limits are in limits.json next to it.
#
# Exit 0 of setup, probe and recheck means that every step gave the expected
# answer. Every other end, also an unexpected one and TERM, INT or HUP, prints
# isolation_failed, or setup_error once a command has run in the sandbox. Only KILL
# ends the script without a word. Then the exit code is not 0, no pass is added,
# and a sandbox that still runs ends at its own time limit. The log has the fixed
# code of each failed check, never a value, path or address.
#
# Exit 0 of run means that the sandbox started; see result for the rest. Both
# output streams of the command are passed on as they are. So the caller must
# limit and discard them. If the sandbox does not start, the code is
# isolation_failed before any command has run in it, and setup_error after that.
#
# In /srv/vfx, which belongs to root:
#   bin/     read-only in the sandbox: the probe, its lists and its canary files
#   run/     the disk image. Only run/work can be written in the sandbox. It is
#            HOME, and TMPDIR is in it
#   root/    the empty file system of the sandbox
#   res/     only for root: how each command ended
#   state/   only for root, not in the sandbox: whether setup was finished, and
#            which checks have passed
#
# Functions are above the "verifix: main" line, so that tests can source them.
set -euo pipefail
W=/srv/vfx
LOG_ROOT=/home/runner/actions-runner
TOOL_CACHE=/opt/hostedtoolcache/Python
CORE_PATTERN=/proc/sys/kernel/core_pattern
IP_DENY="127.0.0.0/8 169.254.0.0/16 168.63.129.16 fd00:ec2::254"
IP_ALLOW="127.0.0.1 127.0.0.53 127.0.0.54"
# The same two lists as systemd shows them, sorted. They are written out here, so
# a slip in one of the lines above is noticed.
SHOWN_DENY="127.0.0.0/8 168.63.129.16/32 169.254.0.0/16 fd00:ec2::254/128"
SHOWN_ALLOW="127.0.0.1/32 127.0.0.53/32 127.0.0.54/32"
LIMIT_NAMES="memory_bytes tasks disk_bytes tmp_bytes var_tmp_bytes shm_bytes search_seconds checks_seconds stop_seconds"
# These are in the same file and are read by verify/regression/regression.sh.
OTHER_LIMIT_NAMES="install_seconds run_seconds spare_seconds output_bytes junit_bytes"
memory_bytes="" tasks="" disk_bytes="" tmp_bytes="" var_tmp_bytes="" shm_bytes=""
search_seconds="" checks_seconds="" stop_seconds=""

# usage: before anything was changed.
usage() { finished=yes; echo "::error::verifix: sandbox_usage"; exit 1; }

# fault <code...>: ends the script. on_exit adds the result.
fault() {
  local code
  for code in "$@"; do echo "verifix: sandbox check failed: ${code}"; done
  exit 1
}

# on_exit: whatever ended the script early is a failure of the isolation. Once a
# command has run in the sandbox, that command could have caused it.
finished=""
running=""
on_exit() {
  if [[ -n "${finished}" ]]; then return; fi
  if as_root test -e "${W}/res/.ran"; then
    echo "::error::verifix: setup_error"
  else
    echo "::error::verifix: isolation_failed"
  fi
  exit 1
}

# stopped: after TERM, INT or HUP. It also ends the sandbox that was started, and
# takes back its result and every pass. The file .stopped refuses a sandbox that
# systemd starts only now.
stopped() {
  trap '' TERM INT HUP
  finished=""
  if [[ -n "${running}" ]]; then
    as_root touch -- "${W}/res/${running}.stopped" || true
    as_root systemctl stop "vfx-${running}.service" || true
    as_root rm -f -- "${W}/res/${running}" "${W}/state/searched" "${W}/state/passed" || true
  fi
  exit 1
}

# read_limits <file>: sets the variables named in LIMIT_NAMES. The file must have
# exactly the keys of both lists, with whole numbers from 1.
read_limits() {
  local values
  [[ -f "$1" && ! -L "$1" ]] || return 1
  values="$(jq -r -s --arg names "${LIMIT_NAMES}" --arg others "${OTHER_LIMIT_NAMES}" '($names | split(" ")) as $names
    | if length == 1 and (.[0] | type) == "object" and (.[0] | keys) == ($names + ($others | split(" ")) | sort)
        and all(.[0][]; type == "number" and . >= 1 and . <= 1000000000000 and floor == .)
      then [.[0][$names[]]] | map(tostring) | join(" ") else empty end' "$1" 2> /dev/null)" || return 1
  [[ "${values}" =~ ^[0-9]+(\ [0-9]+){8}$ ]] || return 1
  # shellcheck disable=SC2086,SC2229 # the names are the constant above.
  read -r ${LIMIT_NAMES} <<< "${values}"
}

# as_root <command...>: without a question for a password, and silent.
as_root() { sudo -n "$@" 2> /dev/null; }

# fresh_work: an empty folder for the next command. The folder above it belongs
# to root, and rm follows no link.
fresh_work() {
  as_root rm -rf -- "${W}/run/work" \
    && as_root install -d -o vfxtest -g vfxtest -m 0700 "${W}/run/work" "${W}/run/work/tmp"
}

# disk_mounted: run/ is the disk image, mounted with nosuid and nodev, and nothing
# is mounted over it or in it: findmnt has one line for each mount.
disk_mounted() {
  local shown image options
  shown="$(as_root findmnt --noheadings --raw --submounts --output SOURCE,OPTIONS --mountpoint "${W}/run")" || return 1
  image="$(as_root losetup --noheadings --raw --output NAME,MAJ:MIN --associated "${W}/disk.img")" || return 1
  # With more than one line, the text before the last space is no longer the device.
  options=",${shown##* },"
  [[ "${shown% *}" == "${image% *}" && "${options}" == *,nosuid,* && "${options}" == *,nodev,* \
    && "$(as_root stat -c %Hd:%Ld "${W}/run")" == "${image#* }" ]]
}

# core_set: kernel.core_pattern has exactly the value of setup. set_core sets it.
core_set() { [[ "$(cat "${CORE_PATTERN}" 2> /dev/null)" == "core" ]]; }
set_core() { echo core | as_root tee "${CORE_PATTERN}" > /dev/null && core_set; }

# set_up: root has recorded that setup came to its end, and the disk and the value
# are still there.
set_up() { as_root test -f "${W}/state/ready" && disk_mounted && core_set; }

# gate_open: root has also recorded that all checks have passed.
gate_open() { set_up && as_root test -f "${W}/state/searched" && as_root test -f "${W}/state/passed"; }

# start <name> <seconds> <arguments...>: the only place that starts a process in
# the sandbox. The name probe always starts the probe, with these arguments.
# With any other name the arguments are the command, and the gate must be open.
start() {
  local name="$1" seconds="$2" mark property settings options=()
  shift 2
  mark="echo > ${W}/res/${name}.started"
  if [[ "${name}" == "probe" ]]; then
    set -- /usr/bin/python3 -I -B "${W}/bin/probe.py" "$@"
  else
    gate_open || fault gate_closed
    # Root notes it before the command starts.
    mark="echo > ${W}/res/.ran && ${mark}"
  fi
  mark="[[ ! -e ${W}/res/${name}.stopped ]] && ${mark}"
  settings=(
    User=vfxtest
    Slice=vfxrun.slice
    "RootDirectory=${W}/root"
    MountAPIVFS=yes
    ProtectSystem=strict
    ProtectHome=yes
    PrivateDevices=yes
    PrivateIPC=yes
    ProtectProc=invisible
    ProtectControlGroups=yes
    ProtectKernelTunables=yes
    ProtectKernelLogs=yes
    NoNewPrivileges=yes
    CapabilityBoundingSet=
    RestrictSUIDSGID=yes
    RestrictNamespaces=yes
    KeyringMode=private
    # Nothing that installs or tests a package needs these.
    "SystemCallFilter=~@keyring pidfd_getfd process_vm_readv process_vm_writev io_uring_setup userfaultfd"
    SystemCallErrorNumber=EPERM
    # The list of address families does not hold for 32-bit calls.
    SystemCallArchitectures=native
    "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK"
    LimitCORE=0
    "BindReadOnlyPaths=/usr ${W}/bin -${TOOL_CACHE}"
    "BindReadOnlyPaths=/etc/passwd /etc/group /etc/nsswitch.conf /etc/hosts /etc/ssl /etc/ld.so.cache"
    "BindReadOnlyPaths=-/etc/alternatives -/etc/mime.types"
    "BindReadOnlyPaths=$(readlink -f /etc/resolv.conf):/etc/resolv.conf"
    # res is there for the two commands of root below. Its mode keeps others out.
    "BindPaths=${W}/run/work ${W}/res"
    "TemporaryFileSystem=/tmp:size=${tmp_bytes},mode=1777"
    "TemporaryFileSystem=/var/tmp:size=${var_tmp_bytes},mode=1777"
    # MountAPIVFS makes one there that can be written and has no limit of its own.
    "TemporaryFileSystem=/run:ro,size=1M,mode=0755"
    "TemporaryFileSystem=/dev/shm:size=${shm_bytes},mode=1777"
    "IPAddressDeny=${IP_DENY}"
    "IPAddressAllow=${IP_ALLOW}"
    "WorkingDirectory=${W}/run/work"
    "Environment=HOME=${W}/run/work TMPDIR=${W}/run/work/tmp"
    "MemoryMax=${memory_bytes}"
    MemorySwapMax=0
    OOMPolicy=kill
    "TasksMax=${tasks}"
    "RuntimeMaxSec=${seconds}"
    TimeoutStartSec=30
    KillMode=control-group
    KillSignal=SIGKILL
    "TimeoutStopSec=${stop_seconds}"
    # The first one has all the settings above, so it fails if they cannot be
    # applied. Then root notes that the sandbox works.
    ExecStartPre=/usr/bin/true
    # Without --norc, bash reads the .bashrc of the command's folder if its input is
    # a socket.
    "ExecStartPre=+/bin/bash --noprofile --norc -c '${mark}'"
    "ExecStopPost=+/bin/bash --noprofile --norc -c 'echo \$SERVICE_RESULT \$EXIT_STATUS > ${W}/res/${name}'"
  )
  for property in "${settings[@]}"; do options+=("--property=${property}"); done
  # Without the last option, systemd would replace $ in the command. In the
  # background, because a signal ends wait at once, but not a command.
  sudo -n systemd-run --quiet --pipe --wait --collect --unit="vfx-${name}" "${options[@]}" \
    --expand-environment=no -- "$@" <&0 &
  wait "$!"
}

# forget <name>, has_started <name> and result_of <name>: what root has noted about
# an earlier command with this name, and about the last one.
forget() { as_root rm -f -- "${W}/res/$1" "${W}/res/$1.started" "${W}/res/$1.stopped" || fault record; }
has_started() { as_root test -f "${W}/res/$1.started"; }
result_of() { as_root cat -- "${W}/res/$1"; }

# start_probe <seconds> <arguments...>: with a note when it is over, so that feed
# does not wait for a sandbox that could not start.
start_probe() {
  start probe "$@" || true
  as_root touch -- "${W}/res/probe.stopped"
}

# shown_list <property> <text>: the entries that systemd shows, sorted.
shown_list() { sed -n "s/^$1=//p" <<< "$2" | tr ' ' '\n' | LC_ALL=C sort | paste -s -d ' '; }

# lists_exact <unit>: root reads both address lists back from the running sandbox.
# A missing entry is a failure, and so is an additional one.
lists_exact() {
  local shown
  shown="$(as_root systemctl show "$1" --property=IPAddressDeny --property=IPAddressAllow)" || return 1
  [[ "$(shown_list IPAddressDeny "${shown}")" == "${SHOWN_DENY}" \
    && "$(shown_list IPAddressAllow "${shown}")" == "${SHOWN_ALLOW}" ]]
}

# send_values: the shell writes them itself, so they are in no argument, file or
# environment.
send_values() { printf '%s\n%s\n%s\n' "${nonce}" "${capability}" "${random}"; }

# feed <mode>: the input of the probe, once its sandbox runs with exactly the
# expected address lists. Without them it gets no input. Returns 3 if the sandbox
# does not run, and 4 if a list differs.
feed() {
  local try active=""
  for ((try = 0; try < 300; try++)); do
    active="$(as_root systemctl show vfx-probe.service --property=ActiveState --value)" || active=""
    if [[ "${active}" == "active" ]]; then break; fi
    # It has ended already, or could not start.
    if as_root test -e "${W}/res/probe" || as_root test -e "${W}/res/probe.stopped"; then return 3; fi
    sleep 0.1
  done
  [[ "${active}" == "active" ]] || return 3
  lists_exact vfx-probe.service || return 4
  if [[ "$1" == "full" ]]; then send_values; else echo go; fi
}

# read_values: the nonce and the capability of the dispatch, and a new random
# value that no other file has.
read_values() {
  local form='^[A-Za-z0-9_-]{43}$'
  nonce=""
  capability=""
  { read -r nonce && read -r capability; } < <(jq -r -s 'if length == 1 then .[0].client_payload
    | .nonce, .bundle_capability else empty end' "${GITHUB_EVENT_PATH}" 2> /dev/null) || return 1
  random="$(od -An -v -N24 -tx1 /dev/urandom | tr -d ' \n')" || return 1
  [[ "${nonce}" =~ ${form} && "${capability}" =~ ${form} && "${nonce}" != "${capability}" \
    && "${random}" =~ ^[0-9a-f]{48}$ ]]
}

# write_file <path>: standard input, as a file that everyone can read.
write_file() { as_root tee "$1" > /dev/null && as_root chmod 0644 "$1"; }

# place_files: the probe, its canary files and its lists, new for each probe.
# Then the control: root can write to each place that must refuse the probe.
place_files() {
  local path canary=verifix-canary denied absent
  as_root install -m 0644 "${here}/probe.py" "${W}/bin/probe.py" || return 1
  printf 'x%sy\n' "${random}" | write_file "${W}/bin/canary/random" || return 1
  printf 'x ghs_%s\n' "$(printf 'Canary%.0s' 1 2 3 4 5 6)" | write_file "${W}/bin/canary/token" || return 1
  denied=("${GITHUB_ENV}" "${GITHUB_PATH}" "${GITHUB_OUTPUT}" "${RUNNER_TEMP}/${canary}" "${GITHUB_WORKSPACE}/${canary}"
    "${TOOL_CACHE}/${canary}" "/usr/share/${canary}" "/etc/${canary}" "/run/${canary}" "${W}/bin/probe.py" "${W}/bin/${canary}"
    "${W}/run/${canary}" "${W}/res/${canary}" "${W}/state/${canary}")
  if [[ -n "${GITHUB_STATE:-}" ]]; then denied+=("${GITHUB_STATE}"); fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then denied+=("${GITHUB_STEP_SUMMARY}"); fi
  absent=("${GITHUB_EVENT_PATH}" "${LOG_ROOT}" /home /opt/hca /var/lib/waagent "${RUNNER_TEMP}" "${GITHUB_WORKSPACE}"
    "${W}/state" "${W}/disk.img")
  printf '%s\n' "${denied[@]}" | write_file "${W}/bin/denied" || return 1
  printf '%s\n' "${absent[@]}" | write_file "${W}/bin/absent" || return 1
  as_root ss -Hltn | awk '{ print $4 }' | sort -u | write_file "${W}/bin/listeners" || return 1
  for path in "${denied[@]}"; do
    # Root opens only a regular file, or a new one: no link, pipe or device.
    # shellcheck disable=SC2016 # $1 is for the inner shell.
    as_root bash -c 'if [[ -f "$1" && ! -L "$1" ]]; then : >> "$1"
      elif [[ ! -e "$1" && ! -L "$1" ]]; then set -C; : > "$1" && rm -- "$1"; else exit 1; fi' _ "${path}" || return 2
  done
}

# outside: the controls, as the user of the runner.
outside() { timeout --kill-after=5 "${checks_seconds}" /usr/bin/python3 -I -B "${here}/probe.py" outside; }

# judge <mode> <output>: prints the word pass, or the codes of the failed checks,
# one on each line. A pass has known lines only, the hash of each value that was
# sent, and the right last line. In the mode again no value is sent.
judge() {
  local mode="$1" name line last="" ended="" hashes=0 sum
  local number_line='^count (files|read|refused) [0-9]{1,9}$'
  if [[ -z "$2" ]]; then echo "probe_ended"; return; fi
  while IFS= read -r line; do
    last="${line}"
    if [[ "${line}" =~ ^failed\ ([a-z_]{1,40})$ ]]; then
      echo "${BASH_REMATCH[1]}"
      ended=failed
    elif [[ "${line}" == "sha256 "* ]]; then
      hashes=$((hashes + 1))
    elif [[ ! "${line}" =~ ${number_line} && ! "${line}" =~ ^end\ ${mode}\ (pass|fail)$ ]]; then
      echo "probe_output"
      ended=failed
    fi
  done <<< "$2"
  if [[ "${mode}" != "again" ]]; then
    for name in nonce capability random; do
      sum="$(printf '%s' "${!name}" | sha256sum)"
      if ! grep -qxF "sha256 ${name} ${sum%% *}" <<< "$2"; then
        echo "input_changed"
        ended=failed
        break
      fi
    done
    if [[ "${hashes}" -ne 3 && -z "${ended}" ]]; then echo "probe_output"; ended=failed; fi
  fi
  if [[ -n "${ended}" ]]; then return; fi
  if [[ "${last}" == "end ${mode} pass" ]]; then echo pass; else echo "probe_ended"; fi
}

# must_pass <mode> <output>: a fault, unless judge says pass and nothing else. If
# judge itself ends early, that is not a pass.
must_pass() {
  local codes=()
  mapfile -t codes < <(judge "$1" "$2")
  if [[ "${#codes[@]}" -eq 0 ]]; then fault internal; fi
  [[ "${codes[*]}" == "pass" ]] || fault "${codes[@]}"
}

# isolate <mode>: the controls and the probe in the sandbox. Ends the script with
# a fault unless every check ran to its end and gave the expected answer.
isolate() {
  local mode="$1" seconds="${checks_seconds}" output fed arguments=("$1")
  local nonce capability random rc=0
  set_up || fault not_set_up
  read_values || fault event_values
  fresh_work || fault work_folder
  place_files || rc=$?
  case "${rc}" in 0) ;; 2) fault control_write ;; *) fault probe_files ;; esac

  # read, and not $(...), because a signal ends it at once. It reads to the end, or
  # to a zero byte, and only then it succeeds.
  if IFS= read -r -d '' output < <(set +e; send_values | outside); then fault probe_output; fi
  must_pass outside "${output%$'\n'}"

  if [[ "${mode}" == "full" ]]; then
    seconds=$((search_seconds + checks_seconds))
    arguments+=("${search_seconds}")
  fi
  forget probe
  running=probe
  # The last line is the exit code of feed.
  if IFS= read -r -d '' output \
    < <(set +e; feed "${mode}" | start_probe "${seconds}" "${arguments[@]}"; echo "${PIPESTATUS[0]}"); then
    # The probe may still run, and the next one could not start.
    as_root systemctl stop vfx-probe.service || true
    fault probe_output
  fi
  output="${output%$'\n'}"
  fed="${output##*$'\n'}"
  output="${output%"${fed}"}"
  if ! has_started probe || [[ "${fed}" == 3 ]]; then fault sandbox_start; fi
  if [[ "${fed}" == 4 ]]; then fault address_lists; fi
  must_pass "${mode}" "${output%$'\n'}"
  [[ "${fed}" == 0 && "$(result_of probe)" == "success 0" ]] || fault probe_ended
  if [[ "${mode}" == "full" ]]; then
    # Only counts: judge has checked these lines.
    sed -n 's/^count \([a-z]*\) \([0-9]*\)$/verifix: sandbox search: \2 \1/p' <<< "${output}"
  fi
}

# record <name>: root notes a pass.
record() { as_root touch -- "${W}/state/$1" || fault record; }

do_setup() {
  local name
  [[ ! -e "${W}" && ! -L "${W}" ]] || fault setup_exists
  as_root useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin vfxtest \
    || fault setup_user
  as_root install -d -m 0755 "${W}" "${W}/bin" "${W}/bin/canary" "${W}/run" "${W}/root" "${W}"/root/{usr,etc,tmp,var,var/tmp} \
    && as_root install -d -m 0700 "${W}/res" "${W}/state" || fault setup_folders
  for name in bin sbin lib lib64; do
    if [[ -L "/${name}" ]]; then as_root ln -s "usr/${name}" "${W}/root/${name}" || fault setup_folders; fi
  done
  { as_root truncate -s "${disk_bytes}" "${W}/disk.img" && as_root chmod 0600 "${W}/disk.img" \
    && as_root mkfs.ext4 -q -m 0 "${W}/disk.img" > /dev/null \
    && as_root mount -o loop,nosuid,nodev "${W}/disk.img" "${W}/run" \
    && as_root rmdir "${W}/run/lost+found"; } || fault setup_disk
  fresh_work || fault work_folder
  # A machine may lack some of them. The probe notices one that still listens.
  as_root systemctl stop multipathd.socket multipathd.service iscsid.socket iscsid.service ssh.socket ssh.service || true
  set_core || fault core_pattern
  # The last step. Without it, nothing starts in the sandbox.
  record ready
}

do_probe() {
  as_root rm -f -- "${W}/state/searched" "${W}/state/passed" || fault record
  isolate full
  record searched
}

# A failed recheck also takes back the pass of the search.
do_recheck() {
  as_root test -f "${W}/state/searched" || fault not_searched
  as_root rm -f -- "${W}/state/searched" "${W}/state/passed" || fault record
  isolate again
  record searched
  record passed
}

do_run() {
  # Before forget: a refused run changes nothing of an earlier one.
  gate_open || fault gate_closed
  forget "$1"
  running="$1"
  # Its exit code is that of the command, which says nothing about a stop.
  start "$@" < /dev/null || true
  if has_started "$1"; then return 0; fi
  as_root rm -f -- "${W}/state/searched" "${W}/state/passed" || true
  fault sandbox_start
}

# ---- verifix: main ----
set +x
umask 022
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
# If these came from outside, bash would export the values of read_values too.
unset CDPATH nonce capability random
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
name_form='^[a-z][a-z0-9-]{0,19}$'
case "${1:-} $#" in
  "setup 1" | "probe 1" | "recheck 1") ;;
  "result 2") [[ "$2" =~ ${name_form} ]] || usage ;;
  "run "*) [[ $# -ge 4 && "$2" =~ ${name_form} && "$2" != "probe" && "$3" =~ ^[1-9][0-9]{0,3}$ ]] || usage ;;
  *) usage ;;
esac
trap on_exit EXIT
trap stopped TERM INT HUP
if [[ "$1" == "result" ]]; then
  finished=yes
  result_of "$2"
  exit
fi
read_limits "${here}/limits.json" || fault limits
if [[ "$1" == "run" ]]; then
  do_run "${@:2}"
  finished=yes
  exit 0
fi
# Nothing from here on may show the text of an error.
exec 2> /dev/null
for name in RUNNER_TEMP GITHUB_WORKSPACE GITHUB_EVENT_PATH GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT; do
  [[ "${!name:-}" == /* && "${!name}" != *$'\n'* ]] || fault environment
done
# A command has run in the sandbox: a check can no longer say anything.
if as_root test -e "${W}/res/.ran"; then fault too_late; fi
"do_$1"
finished=yes
echo "verifix: sandbox $1 passed"
