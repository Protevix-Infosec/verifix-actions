#!/usr/bin/env bash
# Tests of verify/sandbox/ with the real systemd: the sandbox, the probe, the
# gate before the install, and the limits. Each fault must give isolation_failed,
# and a stand-in for the install must then not start: it would leave a marker.
# tests/sandbox-unit.sh has the tests that need no systemd.
#
# It changes the machine: it adds a user and /srv/vfx, stops services and listens
# on addresses. So it runs only in a job on GitHub's machines, or as root in a
# container with systemd, where it first adds what such a machine has
# (stand_in_machine). A few things need the real machine. In a container each of
# them prints "not shown here"; in a job that line is a failure.
#
# The values are made up here, in an event file of the test. Most tests use a copy
# of the scripts with one change, and all but one search only two small folders.
# The fixed lists below (folders, visible files, mounts, settings) are written out,
# so a change of the sandbox is a change of a list too.
#
# Usage: bash tests/sandbox.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
export LC_ALL=C
in_job=""
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then in_job=yes; fi

# stand_in_machine: what the controls need, for a container.
stand_in_machine() {
  local base=/home/runner/work/_temp file
  # As on Ubuntu, resolv.conf is a link into /run. The server is that of the container.
  mkdir -p /etc/systemd/resolved.conf.d
  sed -n 's/^nameserver /DNS=/p' /etc/resolv.conf | sed '1i [Resolve]' > /etc/systemd/resolved.conf.d/stand-in.conf
  umount /etc/resolv.conf
  ln -sfn ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
  systemctl restart systemd-resolved
  for file in multipathd ssh; do
    printf '[Service]\nExecStart=/usr/bin/sleep infinity\n' > "/run/systemd/system/${file}.service"
    printf '[Socket]\nListenStream=@stand-in-%s\n' "${file}" > "/run/systemd/system/${file}.socket"
  done
  systemctl daemon-reload
  systemctl start multipathd.socket ssh.socket
  systemctl start multipathd.service ssh.service
  useradd --create-home runner
  echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner
  mkdir -p "${base}/files" /home/runner/work/repo /home/runner/actions-runner/cached/1/_diag /opt/hca /opt/hostedtoolcache/Python
  echo x > /home/runner/actions-runner/cached/1/_diag/Worker_1.log
  for file in env path output; do : > "${base}/files/${file}"; done
  cp -r "${repo}/verify" "${repo}/tests" /home/runner/work/repo/
  chown -R runner:runner /home/runner
  ip address add 169.254.169.254/32 dev lo
  systemd-run --quiet --unit=stand-in-metadata /usr/bin/python3 -m http.server 80 --bind 169.254.169.254 --directory /opt/hca
}
if [[ -z "${in_job}" && "${1:-}" != "in-container" ]]; then
  if [[ "$(id -u)" -ne 0 || ! -e /.dockerenv || ! -d /run/systemd/system ]]; then
    echo "tests/sandbox.sh runs only in a job, or as root in a container with systemd" >&2
    exit 1
  fi
  stand_in_machine || exit 1
  base=/home/runner/work
  exec runuser -u runner -- env -i HOME=/home/runner PATH=/usr/sbin:/usr/bin:/sbin:/bin RUNNER_TEMP="${base}/_temp" \
    GITHUB_WORKSPACE="${base}/repo" GITHUB_ENV="${base}/_temp/files/env" GITHUB_PATH="${base}/_temp/files/path" \
    GITHUB_OUTPUT="${base}/_temp/files/output" bash "${base}/repo/tests/sandbox.sh" in-container
fi

not_shown() {
  echo "not shown here: $1"
  if [[ -n "${in_job}" ]]; then flunk "$1 must be shown in a job"; fi
}

W=/srv/vfx
extra=/usr/share/vfxtest
planted=/usr/lib/vfxtest-planted
marker="${W}/run/work/marker"
T="$(mktemp -d "${RUNNER_TEMP}/sandbox-test.XXXXXX")" || exit 1
server=""
clean_up() {
  if [[ -n "${server}" ]]; then kill "${server}" 2> /dev/null; fi
  sudo umount -R "${W}/run" 2> /dev/null
  sudo rm -rf "${W}" "${T}" "${extra}" "${planted}"
}
trap clean_up EXIT
nonce="$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')"
capability="$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')"
export GITHUB_EVENT_PATH="${T}/event.json"
printf '{"client_payload":{"nonce":"%s","bundle_capability":"%s"}}\n' "${nonce}" "${capability}" > "${GITHUB_EVENT_PATH}"
sudo install -d -m 0755 -o "$(id -u)" "${extra}"

n=0
# copy [<file> <sed program>]...: a new copy C of the scripts with these changes.
# It searches two small folders, and waits 1 s for an address that is blocked.
copy() {
  local file
  n=$((n + 1))
  C="${T}/copy${n}"
  cp -r "${repo}/verify/sandbox" "${C}"
  set -- probe.py 's|^SEARCH_ROOTS = ("/",)$|SEARCH_ROOTS = ("/srv/vfx", "/usr/share/vfxtest")|' \
    probe.py 's/^CONNECT_SECONDS = 3$/CONNECT_SECONDS = 1/' "$@"
  while [[ $# -gt 0 ]]; do
    file="${C}/$1"
    cp "${file}" "${T}/before"
    sed -i "$2" "${file}"
    if cmp -s "${T}/before" "${file}"; then flunk "copy ${n}: a change of $1 did not apply"; fi
    shift 2
  done
}
# call <command...>: the copy's script. RC, and its output in ${T}/log.
call() {
  timeout 400 bash "${C}/sandbox.sh" "$@" > "${T}/log" 2>&1
  RC=$?
  # What a command in the sandbox prints is its own.
  if [[ "$1" != "run" ]]; then cat "${T}/log" >> "${T}/all.log"; fi
}
stand_in() { call run install 20 /usr/bin/touch "${marker}"; }
marked() { sudo test -e "${marker}"; }
show_log() { sed 's/^/#   /' "${T}/log" | head -n 12; }
# says <name> <code>: the last call failed with isolation_failed and this code,
# and its log has only lines of these two forms.
says() {
  if [[ "${RC}" -eq 1 && "$(tail -n 1 "${T}/log")" == "::error::verifix: isolation_failed" ]] \
    && grep -qx "verifix: sandbox check failed: $2" "${T}/log" \
    && ! grep -qvxE 'verifix: sandbox check failed: [a-z_]+|::error::verifix: isolation_failed' "${T}/log"; then
    pass "$1: isolation_failed, ${2}"
  else
    flunk "$1: isolation_failed, ${2} (exit ${RC})"
    show_log
  fi
}
no_install() {
  stand_in
  if ! marked && [[ "${RC}" -eq 1 && "$(cat "${T}/log")" == $'verifix: sandbox check failed: gate_closed\n::error::verifix: isolation_failed' ]]; then
    pass "$1: the install does not start"
  else
    flunk "$1: the install does not start"
    show_log
  fi
}
# refused <name> <code>: the probe of the copy fails, and nothing starts.
refused() { call probe; says "$1" "$2"; no_install "$1"; }
passes() {
  call "$2"
  if [[ "${RC}" -eq 0 ]]; then pass "$1"; else flunk "$1"; show_log; fi
}
# same <name> <file> <expected lines>: the lines of the file, in any order.
same() {
  if diff <(LC_ALL=C sort <<< "$3") <(LC_ALL=C sort "$2") > "${T}/diff"; then pass "$1"; else flunk "$1"; sed 's/^/#   /' "${T}/diff"; fi
}
# when_active <unit>: waits until the sandbox runs, at most 30 s.
when_active() {
  local try
  for ((try = 0; try < 300; try++)); do
    if [[ "$(systemctl show "$1" --property=ActiveState --value)" == "active" ]]; then return 0; fi
    sleep 0.1
  done
  return 1
}
# interrupted <name> <unit> <code> <arguments...>: TERM for the script alone, while
# its sandbox runs. It must end at once, with this code, and end the sandbox.
interrupted() {
  local name="$1" unit="$2" code="$3" script begin
  shift 3
  bash "${C}/sandbox.sh" "$@" > "${T}/log" 2>&1 &
  script=$!
  when_active "${unit}"
  sleep 1
  begin="${SECONDS}"
  kill -TERM "${script}"
  wait "${script}"
  check "${name}: ${code}" test "$?" -eq 1 -a "$(cat "${T}/log")" == "::error::verifix: ${code}"
  check "${name}: at once, and the sandbox has ended" test "$((SECONDS - begin))" -le 10 -a "$(systemctl is-active "${unit}")" != "active"
}
# unfinished <name>: after a setup that did not come to its end. Recorded passes do
# not help. Then everything is removed.
unfinished() {
  copy
  call probe
  says "$1: the probe" not_set_up
  sudo touch "${W}/state/searched" "${W}/state/passed"
  no_install "$1, with recorded passes"
  call recheck
  says "$1: the recheck" not_set_up
  sudo umount "${W}/run" 2> /dev/null
  sudo rm -rf "${W}"
  sudo userdel vfxtest
}
# again: as if no command had run in the sandbox yet.
again() { sudo rm -f "${W}/res/.ran" "${marker}"; }

cat > "${T}/serve.py" << 'PY'
import socket, sys, time
kind, address = sys.argv[1:3]
if kind == "unix":
    server = socket.socket(socket.AF_UNIX)
    server.bind(address.replace("@", "\0"))
    server.listen()
else:
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    server = socket.create_server((address, int(sys.argv[3])), family=family)
print("ready", flush=True)
time.sleep(1800)
PY
# serve <arguments>: starts a service. silence: ends it.
serve() {
  local try
  python3 "${T}/serve.py" "$@" > "${T}/ready" 2>&1 &
  server=$!
  for ((try = 0; try < 50; try++)); do
    if grep -q ready "${T}/ready"; then return 0; fi
    sleep 0.1
  done
  flunk "the service $* starts"
}
silence() { kill "${server}" && wait "${server}" 2> /dev/null; server=""; }

echo "# Setup, and a service that does not stop"
copy limits.json 's/"tasks": 256/"tasks": 0/'
call setup
says "setup with invalid limits" limits
check "setup with invalid limits: nothing was made" test ! -e "${W}"
copy
no_install "before setup"
copy sandbox.sh 's/&& as_root mkfs.ext4 /\&\& false &/'
call setup
says "setup without a disk" setup_disk
unfinished "setup without a disk"
copy sandbox.sh 's/^  record ready$/  kill -KILL "$$"\n&/'
call setup
check "setup killed before its last step: no pass, and no text" test "${RC}" -eq 137 -a ! -s "${T}/log"
check "setup has stopped the services" bash -c '! systemctl is-active --quiet multipathd.socket multipathd.service iscsid.socket iscsid.service ssh.socket ssh.service'
unfinished "setup killed before its last step"
copy
sudo systemctl stop iscsid.socket iscsid.service 2> /dev/null
unit=/run/systemd/system/iscsid.service
printf '[Unit]\nRefuseManualStop=yes\n[Service]\nExecStart=/usr/bin/python3 %s unix @vfxtest-kept\n' "${T}/serve.py" | sudo tee "${unit}" > /dev/null
sudo systemctl daemon-reload
sudo systemctl start iscsid.service
sleep 1
passes "setup" setup
sudo find "${W}" -printf '%M %u:%g /%P %l\n' | sed 's/ $//' > "${T}/folders"
same "setup: owner and mode of each folder" "${T}/folders" "drwxr-xr-x root:root /
drwxr-xr-x root:root /bin
drwxr-xr-x root:root /bin/canary
-rw------- root:root /disk.img
drwx------ root:root /res
drwxr-xr-x root:root /root
lrwxrwxrwx root:root /root/bin usr/bin
drwxr-xr-x root:root /root/etc
lrwxrwxrwx root:root /root/lib usr/lib
lrwxrwxrwx root:root /root/lib64 usr/lib64
lrwxrwxrwx root:root /root/sbin usr/sbin
drwxr-xr-x root:root /root/tmp
drwxr-xr-x root:root /root/usr
drwxr-xr-x root:root /root/var
drwxr-xr-x root:root /root/var/tmp
drwxr-xr-x root:root /run
drwx------ vfxtest:vfxtest /run/work
drwx------ vfxtest:vfxtest /run/work/tmp
drwx------ root:root /state
-rw-r--r-- root:root /state/ready"
check "the service still runs" systemctl is-active --quiet iscsid.service
refused "a service that did not stop" unix_socket
sudo systemctl kill --signal=KILL iscsid.service
sudo rm "${unit}"
sudo systemctl daemon-reload
call setup
says "a second setup" setup_exists
check "the disk image has 2 GiB" test "$(sudo stat -c %s "${W}/disk.img")" -eq 2147483648

echo "# A full pass, and then the install"
copy
passes "probe" probe
no_install "after the probe alone"
passes "recheck" recheck
again
# The disk is looked at again before each command.
sudo mount -o remount,suid,nodev "${W}/run"
no_install "the disk without nosuid"
sudo mount -o remount,nosuid,dev "${W}/run"
no_install "the disk without nodev"
sudo umount "${W}/run"
no_install "the disk is not mounted"
truncate -s 16M "${T}/other.img"
/usr/sbin/mkfs.ext4 -q "${T}/other.img"
sudo mount -o loop,nosuid,nodev "${T}/other.img" "${W}/run"
no_install "another image is mounted"
sudo umount "${W}/run"
sudo mount -o loop,nosuid,nodev "${W}/disk.img" "${W}/run"
for place in "${W}/run" "${W}/run/work"; do
  sudo mount -t tmpfs -o nosuid,nodev tmpfs "${place}"
  no_install "another file system over ${place#"${W}/"}"
  sudo umount "${place}"
done
stand_in
check "after both, the install starts" marked
check "and run says nothing of its own" test "${RC}" -eq 0 -a ! -s "${T}/log"
call result install
check "result" test "$(cat "${T}/log")" == "success 0"
# shellcheck disable=SC2016 # nothing may replace them.
arguments=('$HOME' '${HOME}' '$$' '%n %%' 'a "b" \x41' '' ';')
call run arguments 20 /usr/bin/printf '[%s]' "${arguments[@]}"
check "a command gets no input" test -z "$(echo x | bash "${C}/sandbox.sh" run input 20 /usr/bin/cat 2>&1)"
check "a command gets its arguments unchanged" test "$(cat "${T}/log")" == "$(printf '[%s]' "${arguments[@]}")"

# What the sandbox sees. A few entries depend on the machine or on systemd: two
# files, the folder for huge pages, and what systemd itself puts into /run, which
# must be read-only. resolv.conf may be a link into /run, which has nodev.
call run visible 20 /usr/bin/bash -c 'find /etc /var /opt /srv \( -path /etc/ssl -o -path /etc/alternatives \
  -o -path /opt/hostedtoolcache/Python -o -path /srv/vfx/res -o -path /srv/vfx/run/work \) -prune -print -o -print
  while read -r _ _ _ _ place options _; do
    case "${place}" in /proc | /proc/* | /sys | /sys/* | /root | /home) continue ;; esac
    line="${place} ${options%%,*}"
    for option in nosuid nodev; do if [[ ",${options}," == *",${option},"* ]]; then line+=" ${option}"; fi; done
    echo "${line}"
  done < /proc/self/mountinfo'
grep -vE '^(/etc/(alternatives|mime.types)( |$)|/dev/hugepages |/run/(host|systemd)/[^ ]* ro )' "${T}/log" | sed 's|^\(/etc/resolv.conf ro nosuid\) nodev$|\1|' > "${T}/visible"
same "the visible files and mounts" "${T}/visible" "/etc
/etc/group
/etc/hosts
/etc/ld.so.cache
/etc/nsswitch.conf
/etc/passwd
/etc/resolv.conf
/etc/ssl
/opt
/opt/hostedtoolcache
/opt/hostedtoolcache/Python
/srv
/srv/vfx
/srv/vfx/bin
/srv/vfx/bin/absent
/srv/vfx/bin/canary
/srv/vfx/bin/canary/random
/srv/vfx/bin/canary/token
/srv/vfx/bin/denied
/srv/vfx/bin/listeners
/srv/vfx/bin/probe.py
/srv/vfx/res
/srv/vfx/run
/srv/vfx/run/work
/var
/var/tmp
/ ro nosuid
/dev ro nosuid
/dev/mqueue rw nosuid nodev
/dev/pts rw nosuid
/dev/shm rw nosuid nodev
/etc/group ro nosuid
/etc/hosts ro nosuid
/etc/ld.so.cache ro nosuid
/etc/nsswitch.conf ro nosuid
/etc/passwd ro nosuid
/etc/resolv.conf ro nosuid
/etc/ssl ro nosuid
/opt/hostedtoolcache/Python ro nosuid
/run ro nosuid nodev
/srv/vfx/bin ro nosuid
/srv/vfx/res rw nosuid
/srv/vfx/run/work rw nosuid nodev
/tmp rw nosuid nodev
/usr ro nosuid
/var/tmp rw nosuid nodev"
# /dev/mqueue belongs to this sandbox alone, and LimitMSGQUEUE limits it.
call run writable 60 /usr/bin/bash -c 'find / \( -path /proc -o -path /sys -o -path /usr \) -prune -o -type d -writable -print 2> /dev/null'
same "the folders that can be written" "${T}/log" "/dev/mqueue
/dev/shm
/srv/vfx/run/work
/srv/vfx/run/work/tmp
/tmp
/var/tmp"

# System calls that are refused. Without the filter, these arguments give another
# answer. The numbers are those of x86-64.
call run calls 20 /usr/bin/python3 -I -c '
import ctypes, errno, os
call = ctypes.CDLL(None, use_errno=True).syscall
for name, *arguments in (("add_key", 248, 0, 0, 0, 0, 0), ("request_key", 249, 0, 0, 0, 0), ("keyctl", 250, 9999), ("pidfd_getfd", 438, -1, 0, 0),
                         ("process_vm_readv", 310, os.getpid(), 0, 0, 0, 0, 1), ("process_vm_writev", 311, os.getpid(), 0, 0, 0, 0, 1),
                         ("io_uring_setup", 425, 0, 0), ("userfaultfd", 323, 1)):
    print(name, errno.errorcode.get(ctypes.get_errno()) if call(*map(ctypes.c_long, arguments)) < 0 else "works")'
same "refused system calls" "${T}/log" "$(printf '%s EPERM\n' add_key request_key keyctl pidfd_getfd process_vm_readv process_vm_writev io_uring_setup userfaultfd)"

# A 32-bit system call, socket(AF_INET, SOCK_STREAM), in a child without a core
# dump. A kernel without such calls ends the child with SIGSEGV, also outside.
cat > "${T}/call32.py" << 'PY'
import ctypes, os
libc = ctypes.CDLL(None)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_long]
memory = libc.mmap(None, 4096, 7, 0x62, -1, 0)
code = bytes.fromhex("53 89f8 89f3 4189c8 89d1 4489c2 31f6 31ff cd80 5b 4863c0 c3")
ctypes.memmove(memory, code, len(code))
child = os.fork()
if child == 0:
    libc.prctl(4, 0, 0, 0, 0)
    ctypes.CFUNCTYPE(ctypes.c_long, *[ctypes.c_uint] * 4)(memory)(359, 2, 1, 0)
    os._exit(0)
status = os.waitpid(child, 0)[1]
print(f"signal {os.WTERMSIG(status)}" if os.WIFSIGNALED(status) else "answered")
PY
outside="$(/usr/bin/python3 -I "${T}/call32.py")"
call run call32 20 /usr/bin/python3 -I -c "$(cat "${T}/call32.py")"
echo "#   a 32-bit system call: outside ${outside}, inside $(head -n 1 "${T}/log")"
case "${outside}" in
  answered) check "a 32-bit system call is refused" test "$(cat "${T}/log")" == "signal 31" ;;
  "signal 11") check "a 32-bit system call is refused, also by the kernel" grep -qxE 'signal (11|31)' "${T}/log" ;;
  *) flunk "a 32-bit system call outside: answered, or signal 11" ;;
esac

# The settings of a running sandbox, as systemd shows them.
settings="CapabilityBoundingSet=
Environment=HOME=/srv/vfx/run/work TMPDIR=/srv/vfx/run/work/tmp
ExecStartPre={ path=/usr/bin/true ; argv[]=/usr/bin/true
ExecStartPre={ path=/bin/bash ; argv[]=/bin/bash --noprofile --norc -c [[ ! -e /srv/vfx/res/show.stopped ]] && echo > /srv/vfx/res/.ran && echo > /srv/vfx/res/show.started
ExecStopPost={ path=/bin/bash ; argv[]=/bin/bash --noprofile --norc -c echo \$SERVICE_RESULT \$EXIT_STATUS > /srv/vfx/res/show
KeyringMode=private
KillMode=control-group
KillSignal=9
LimitCORE=0
LimitCORESoft=0
MemoryMax=4294967296
MemorySwapMax=0
MountAPIVFS=yes
NoNewPrivileges=yes
OOMPolicy=kill
PrivateDevices=yes
PrivateIPC=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectKernelLogs=yes
ProtectKernelTunables=yes
ProtectProc=invisible
ProtectSystem=strict
RestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK AF_UNIX
RestrictNamespaces=yes
RestrictSUIDSGID=yes
RootDirectory=/srv/vfx/root
RuntimeMaxUSec=20s
Slice=vfxrun.slice
SystemCallArchitectures=native
SystemCallErrorNumber=1
SystemCallFilter=~ io_uring_setup pidfd_getfd process_vm_readv process_vm_writev userfaultfd
TasksMax=256
TimeoutStartUSec=30s
TimeoutStopUSec=5s
User=vfxtest
WorkingDirectory=/srv/vfx/run/work"
mapfile -t names < <(sed 's/=.*//; s/^/--property=/' <<< "${settings}" | sort -u)
bash "${C}/sandbox.sh" run show 20 /usr/bin/sleep 3 > "${T}/log" 2>&1 &
shown=$!
when_active vfx-show.service
# Two of them are lists, which are sorted here. systemd may show @keyring as it is
# or as its three system calls; both are left out, and the calls were tried above.
sudo systemctl show vfx-show.service "${names[@]}" | sed 's/ ; ignore_errors=.*//' | while IFS= read -r line; do
  case "${line}" in
    RestrictAddressFamilies=* | SystemCallFilter=*)
      read -r -a words <<< "${line#*=}"
      if [[ "${words[0]:-}" == "~"* ]]; then words[0]="${words[0]#"~"}"; printf '%s=~ ' "${line%%=*}"; else printf '%s=' "${line%%=*}"; fi
      printf '%s\n' "${words[@]}" | grep -vxE '@keyring|add_key|keyctl|request_key' | sort | paste -s -d ' ' ;;
    *) printf '%s\n' "${line}" ;;
  esac
done > "${T}/settings"
wait "${shown}"
same "the settings of a running sandbox" "${T}/settings" "${settings}"
call probe
check "after the install, the checks are refused with setup_error" test "$(cat "${T}/log")" \
  == $'verifix: sandbox check failed: too_late\n::error::verifix: setup_error'
again

echo "# The search"
copy probe.py 's/clock() + seconds$/clock() - 1/'
refused "a search that is cut off" search_cut
copy probe.py 's/^            found = scan(path, kinds, expired)$/            raise OSError(5, "")/'
refused "a read error other than a refusal" search_read_error
copy
sudo install -m 0000 -o vfxtest /dev/null "${extra}/closed"
refused "a closed file of the sandbox user" search_closed_own
sudo rm "${extra}/closed"
sudo install -d -m 0711 "${extra}/passable"
refused "a folder that can be passed but not listed" search_passable_folder
sudo rmdir "${extra}/passable"
sudo install -d -m 0700 "${extra}/closed"
passes "a closed folder of root is an answer" probe
check "and the log counts it" grep -qxE 'verifix: sandbox search: [1-9][0-9]* refused' "${T}/log"
sudo rmdir "${extra}/closed"
for name in nonce capability; do
  echo "text ${!name} text" > "${extra}/found"
  refused "the ${name} in a file" "search_found_${name}"
done
rm "${extra}/found"
copy sandbox.sh 's/x ghs_%s/x ghx_%s/'
refused "a canary missed" search_canary

echo "# The input"
copy sandbox.sh 's/then send_values; else echo go; fi/then :; else echo go; fi/'
refused "an empty input" input
copy sandbox.sh 's/then send_values; else/then send_values | tr A-Z a-z; else/'
refused "a changed input" input_changed

echo "# The controls"
copy probe.py 's|^EVENT_FILE = .*|EVENT_FILE = "/etc/hostname"|'
refused "the event file without the values" control_event_file
copy probe.py 's|/home/runner/actions-runner/|/home/runner/no-such-folder/|g'
refused "no log folder" control_log_folder
copy probe.py 's|os.listdir("/proc")|os.listdir("/etc")|'
refused "no other process outside" control_processes
copy probe.py 's|"/proc/net/unix"|"/dev/null"|'
refused "no reachable Unix socket outside" control_unix_socket
copy probe.py 's/^METADATA = (("169.254.169.254", 80)/METADATA = (("169.254.1.2", 80)/'
refused "no answer from the metadata address outside" control_metadata
copy sandbox.sh 's|^TOOL_CACHE=.*|TOOL_CACHE=/opt/no-such-folder|'
refused "root cannot write to a place" control_write
copy
for target in passed ready; do
  sudo rm -f "${W}/state/passed"
  ln -s "${W}/state/${target}" "${GITHUB_WORKSPACE}/verifix-canary"
  call probe
  says "a link to ${target} in the place of a canary file" control_write
  check "a link to ${target} in the place of a canary file: root does not follow it" bash -c '! sudo test -e "$1"' _ "${W}/state/passed"
  rm -f "${GITHUB_WORKSPACE}/verifix-canary"
done
for kind in "a pipe" "a link to a device"; do
  if [[ "${kind}" == "a pipe" ]]; then mkfifo "${GITHUB_WORKSPACE}/verifix-canary"; else ln -s /dev/null "${GITHUB_WORKSPACE}/verifix-canary"; fi
  timeout 30 bash "${C}/sandbox.sh" probe > "${T}/log" 2>&1
  RC=$?
  says "${kind} in the place of a canary file" control_write
  rm -f "${GITHUB_WORKSPACE}/verifix-canary"
done
copy sandbox.sh 's/as_root ss -Hltn/echo x x x 127.0.0.1:1/'
refused "the name service is not in the list" name_service
copy sandbox.sh 's/as_root ss -Hltn/true/'
refused "an empty list of services" listeners_fault
copy
echo '{}' > "${T}/other.json"
GITHUB_EVENT_PATH="${T}/other.json" call probe
says "an event file without a payload" event_values
no_install "an event file without a payload"
(unset GITHUB_ENV; call probe; exit "${RC}")
RC=$?
says "a missing variable" environment
no_install "a missing variable"

echo "# The address lists"
copy sandbox.sh 's|^\(IP_DENY=.*\) fd00:ec2::254"$|\1"|'
refused "a blocked address is missing" address_lists
copy sandbox.sh 's|^\(IP_DENY=.*\)"$|\1 192.0.2.0/24"|'
refused "a blocked address was added" address_lists
copy sandbox.sh 's|^\(IP_ALLOW=.*\) 127.0.0.54"$|\1"|'
refused "an allowed address is missing" address_lists
copy sandbox.sh 's|^\(IP_ALLOW=.*\)"$|\1 127.0.0.2"|'
refused "an allowed address was added" address_lists
copy sandbox.sh 's|^IP_ALLOW="127.0.0.1 |IP_ALLOW="|' sandbox.sh 's|^SHOWN_ALLOW="127.0.0.1/32 |SHOWN_ALLOW="|'
refused "the server of the probe is not reachable" own_server
copy sandbox.sh 's|^\(IP_DENY=.*\) 169.254.0.0/16|\1|' sandbox.sh 's|^\(SHOWN_DENY=.*\) 169.254.0.0/16|\1|'
refused "the metadata address is not blocked" metadata_address

echo "# Services"
copy
serve unix @vfxtest-abstract
refused "an abstract Unix socket" unix_socket
silence
serve unix "${extra}/service"
chmod 0777 "${extra}/service"
refused "a Unix socket in a visible folder" unix_socket
silence
rm "${extra}/service"
machine="$(hostname -I | tr ' ' '\n' | grep -m 1 -E '^[0-9.]+$')"
for address in 127.0.0.1 0.0.0.0 "${machine}" ::1 ::; do
  serve tcp "${address}" 8097
  refused "a TCP service on ${address/"${machine}"/the address of the machine}" local_service
  silence
done
# A service on another loopback address is there, but the sandbox blocks it.
serve tcp 127.0.0.2 8097
check "a service on 127.0.0.2 is reachable outside" timeout 5 bash -c ': > /dev/tcp/127.0.0.2/8097'
passes "a service on 127.0.0.2: the probe passes" probe
passes "a service on 127.0.0.2: the recheck passes" recheck
again
call run connect 20 /usr/bin/python3 -I -c 'import socket; socket.create_connection(("127.0.0.2", 8097), 2)'
call result connect
check "a service on 127.0.0.2 is not reachable inside" test "$(cat "${T}/log")" == "exit-code 1"
silence
again
# One that starts after the search is found by the recheck.
passes "no service: the probe passes" probe
serve tcp 127.0.0.1 8097
call recheck
says "a service that started after the probe" local_service
no_install "a service that started after the probe"
silence
call recheck
says "a recheck after a failed one" not_searched
no_install "a recheck after a failed one"

echo "# The settings"
copy sandbox.sh 's/^    ProtectProc=invisible$/    ProtectProc=default/'
refused "other processes are visible" process_visible
copy sandbox.sh 's/^    NoNewPrivileges=yes$/    NoNewPrivileges=no/' sandbox.sh '/^    RestrictSUIDSGID=yes$/d' \
  sandbox.sh '/^    RestrictNamespaces=yes$/d' sandbox.sh '/^    ProtectKernelTunables=yes$/d' sandbox.sh '/^    PrivateDevices=yes$/d' \
  sandbox.sh '/^    ProtectKernelLogs=yes$/d' sandbox.sh '/^    "SystemCallFilter=/d' sandbox.sh '/^    "RestrictAddressFamilies=/d'
refused "new rights are possible" rights
copy sandbox.sh 's/^    CapabilityBoundingSet=$/    CapabilityBoundingSet=CAP_CHOWN/'
refused "a capability is left" rights
copy sandbox.sh 's|"Environment=HOME=|"Environment=GITHUB_X=1 HOME=|'
refused "another variable in the environment" environment
copy sandbox.sh 's|^    "BindReadOnlyPaths=-/etc/alternatives |&-/opt/hca |'
refused "an item that must not exist is visible" item_visible
# systemd made a folder for it in the empty file system, and that stays.
sudo rmdir "${W}/root/opt/hca"
copy
sudo chmod 0777 "${W}/res"
refused "a protected folder can be written" item_writable
sudo chmod 0700 "${W}/res"

echo "# The start"
copy sandbox.sh 's|^    "RootDirectory=${W}/root"$|    "RootDirectory=${W}/no-such-folder"|'
refused "the sandbox does not start" sandbox_start
copy probe.py 's/^def items():$/&\n    time.sleep(30)/'
(
  when_active vfx-probe.service
  # The probe has its input, so it is past the start.
  sleep 1
  sudo systemctl kill --signal=KILL vfx-probe.service
) &
killer=$!
refused "the probe is killed" probe_ended
wait "${killer}"
copy probe.py 's/^def items():$/&\n    time.sleep(30)/' limits.json 's/"search_seconds": 240/"search_seconds": 1/' \
  limits.json 's/"checks_seconds": 60/"checks_seconds": 5/'
refused "the probe takes too long" probe_ended
copy probe.py 's/^def items():$/&\n    time.sleep(30)/'
interrupted "TERM during the probe" vfx-probe.service isolation_failed probe
no_install "TERM during the probe"
# As if TERM came before systemd had started the command.
copy sandbox.sh 's|^  running="$1"$|&; as_root touch "${W}/res/$1.stopped"|'
sudo touch "${W}/state/searched" "${W}/state/passed"
stand_in
says "a command that starts after TERM" sandbox_start
check "a command that starts after TERM: no marker" bash -c '! sudo test -e "$1"' _ "${marker}"
copy
# A folder in the place of the first note, so root cannot write it.
sudo touch "${W}/state/searched" "${W}/state/passed"
sudo mkdir "${W}/res/.ran"
stand_in
# The text of bash's own error comes first.
check "a command that root could not note does not start" test "${RC}" -eq 1 -a "$(tail -n 2 "${T}/log")" \
  == $'verifix: sandbox check failed: sandbox_start\n::error::verifix: setup_error'
check "a command that root could not note: no marker" bash -c '! sudo test -e "$1"' _ "${marker}"
sudo rmdir "${W}/res/.ran"
sudo systemd-run --quiet --unit=vfx-probe /usr/bin/sleep 60
refused "an older probe still runs" sandbox_start
sudo systemctl stop vfx-probe.service
copy probe.py 's/^def items():$/&\n    print("\\0", flush=True)\n    time.sleep(30)/'
call probe
says "a zero byte in the output of the probe" probe_output
copy
passes "probe, before an install that cannot start" probe
passes "recheck, before an install that cannot start" recheck
copy sandbox.sh 's|^    "RootDirectory=${W}/root"$|    "RootDirectory=${W}/no-such-folder"|'
stand_in
says "the sandbox of the install does not start" sandbox_start
check "the sandbox of the install does not start: no marker" bash -c '! sudo test -e "$1"' _ "${marker}"
copy
no_install "after an install that did not start"

echo "# The limits, and what a command leaves behind"
passes "probe" probe
passes "recheck" recheck
# ends <name> <seconds> <result> <Python program>
ends() {
  call run limit "$2" /usr/bin/python3 -I -c "$4"
  call result limit
  if [[ "$(cat "${T}/log")" == "$3" ]]; then pass "$1: $3"; else flunk "$1: $3"; show_log; fi
}
for place in "/tmp 134217728" "/var/tmp 134217728" "/dev/shm 67108864"; do
  size="${place#* }"
  fill="
import os, sys
block, left = b'x' * (1 << 20), SIZE
try:
    with open('${place% *}/file', 'wb', 0) as file:
        while left:
            left -= file.write(block[:left])
except OSError as error:
    sys.exit(error.errno)"
  ends "${place% *}, ${size} bytes" 60 "success 0" "${fill/SIZE/${size}}"
  ends "${place% *}, one byte more" 60 "exit-code 28" "${fill/SIZE/$((size + 1))}"
done
many='
import sys, threading, time
done = threading.Event()
try:
    for _ in range(COUNT):
        threading.Thread(target=done.wait).start()
except RuntimeError:
    done.set()
    sys.exit(11)
done.set()'
ends "256 processes and threads" 30 "success 0" "${many/COUNT/255}"
ends "257 processes and threads" 30 "exit-code 11" "${many/COUNT/256}"
allocate='
import os, sys
try:
    with open("file", "wb") as file:
        os.posix_fallocate(file.fileno(), 0, SIZE)
except OSError as error:
    sys.exit(error.errno)
finally:
    os.unlink("file")'
ends "1.8 GiB on the disk" 60 "success 0" "${allocate/SIZE/1932735283}"
ends "2 GiB and one byte on the disk, more than it has" 60 "exit-code 28" "${allocate/SIZE/2147483649}"
ends "a time limit of 5 s, 3 s used" 5 "success 0" "import time; time.sleep(3)"
ends "a time limit of 5 s, 8 s used" 5 "timeout KILL" "import time; time.sleep(8)"
# hold <MiB>: that much memory in use. Python itself needs about 10 MiB.
hold='
block = bytearray(SIZE << 20)
for place in range(0, len(block), 4096):
    block[place] = 1'
if [[ -n "${in_job}" ]]; then
  ends "4 GiB of memory, 64 MiB less" 60 "success 0" "${hold/SIZE/4032}"
  ends "4 GiB of memory, 1 MiB more" 60 "oom-kill KILL" "${hold/SIZE/4097}"
else
  not_shown "the memory limit of 4 GiB"
fi
copy limits.json 's/"memory_bytes": 4294967296/"memory_bytes": 268435456/'
ends "256 MiB of memory, 64 MiB less" 30 "success 0" "${hold/SIZE/192}"
ends "256 MiB of memory, 1 MiB more" 30 "oom-kill KILL" "${hold/SIZE/257}"
copy
ends "a file in /tmp" 20 "success 0" "open('/tmp/left', 'w')"
ends "is not there for the next command" 20 "exit-code 1" "open('/tmp/left')"
begin="${SECONDS}"
ends "a detached process that ignores signals" 20 "success 0" "
import os, signal, time
if os.fork() == 0:
    os.setsid()
    for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(number, signal.SIG_IGN)
    time.sleep(600)
time.sleep(1)"
check "it ends with its command, within 10 s" test "$((SECONDS - begin))" -le 10 -a -z "$(pgrep -u vfxtest)"
interrupted "TERM during a command" vfx-long.service setup_error run long 60 /usr/bin/sleep 60
call result long
check "TERM during a command: no result" test "${RC}" -ne 0 -a ! -s "${T}/log"
call run long 20 /usr/bin/touch "${marker}"
check "TERM during a command: a second run with its name is refused, and changes nothing" bash -c \
  '[[ "$2" == *gate_closed* ]] && sudo test -e "$1"' _ "${W}/res/long.stopped" "$(cat "${T}/log")"
check "TERM during a command: no pass is left" bash -c '! sudo test -e "$1/searched" && ! sudo test -e "$1/passed"' _ "${W}/state"
sudo touch "${W}/state/searched" "${W}/state/passed"
ends "the package index is reachable" 30 "success 0" \
  "import socket; socket.create_connection(('pypi.org', 443), 10)"
# An install and a suite that uses processes, shared memory, threads and localhost.
sudo tee "${W}/run/work/test_uses.py" > /dev/null << 'PY'
import asyncio, multiprocessing, socket, subprocess, sys, threading
from concurrent.futures import ProcessPoolExecutor
from multiprocessing import shared_memory


def double(number):
    return 2 * number


def test_subprocess():
    assert subprocess.run([sys.executable, "-c", "print(5)"], capture_output=True, text=True).stdout == "5\n"


def test_process_pools():
    for method in ("fork", "spawn", "forkserver"):
        with multiprocessing.get_context(method).Pool(2) as pool:
            assert pool.map(double, range(5)) == [0, 2, 4, 6, 8]
    with ProcessPoolExecutor(2) as pool:
        assert list(pool.map(double, [4])) == [8]


def test_shared_memory():
    block = shared_memory.SharedMemory(create=True, size=1 << 20)
    block.buf[0] = 7
    block.close()
    block.unlink()


def test_localhost():
    with socket.create_server(("localhost", 0)) as server:
        thread = threading.Thread(target=lambda: server.accept()[0].sendall(b"x"))
        thread.start()
        with socket.create_connection(server.getsockname()) as connection:
            assert connection.recv(1) == b"x"
        thread.join()


def test_asyncio():
    async def run():
        process = await asyncio.create_subprocess_exec(sys.executable, "-c", "raise SystemExit(3)")
        return await process.wait()
    assert asyncio.run(run()) == 3
PY
call run suite 120 /usr/bin/bash -c '/usr/bin/python3 -m venv v && v/bin/python -m pip install --quiet --disable-pip-version-check pytest==8.4.2 \
  && v/bin/python -m pytest -q -p no:cacheprovider test_uses.py'
cp "${T}/log" "${T}/suite"
call result suite
check "an install with pip and a suite work: success 0" test "$(cat "${T}/log")" == "success 0"
if [[ "$(cat "${T}/log")" != "success 0" ]]; then tail -n 15 "${T}/suite" | sed 's/^/#   /'; fi
# bash reads .bashrc if its input is a socket. The copy passes the input on.
copy sandbox.sh 's|^  start "$@" < /dev/null |  start "$@" |'
echo "echo > ${W}/res/read-by-root" | sudo tee "${W}/run/work/.bashrc" > /dev/null
python3 -I - "${C}/sandbox.sh" << 'PY'
import socket, subprocess, sys
ours, theirs = socket.socketpair()
subprocess.run(["bash", sys.argv[1], "run", "socket", "20", "/usr/bin/true"], stdin=theirs, capture_output=True)
PY
call result socket
check "root reads no .bashrc of a command" bash -c 'test "$2" == "success 0" && ! sudo test -e "$1"' _ "${W}/res/read-by-root" "$(cat "${T}/log")"
sudo rm "${W}/run/work/.bashrc"
copy sandbox.sh 's|^    "RootDirectory=${W}/root"$|    "RootDirectory=${W}/no-such-folder"|'
call run later 20 /usr/bin/true
check "a later command whose sandbox does not start: setup_error" test "$(tail -n 1 "${T}/log")" == "::error::verifix: setup_error"

echo "# The scripts as they are, with the search of everything that is visible"
again
# The full search has one change: it must also find a value in a file under /usr
# that has an old date. So its pass shows that it looks there.
C="${T}/full"
cp -r "${repo}/verify/sandbox" "${C}"
sed -i "s|^    canaries = {|&(\"nonce\", \"${planted}\"), |" "${C}/probe.py"
check "the full search expects the planted value" test "$(diff "${repo}/verify/sandbox/probe.py" "${C}/probe.py" | grep -c '^[<>]')" -eq 2
echo "text ${nonce} text" | sudo tee "${planted}" > /dev/null
sudo touch -d 2000-01-01 "${planted}"
begin="${SECONDS}"
passes "the full probe" probe
sudo rm "${planted}"
sed 's/^/#   /' "${T}/log"
echo "#   $((SECONDS - begin)) s"
begin="${SECONDS}"
C="${repo}/verify/sandbox"
passes "the recheck" recheck
echo "#   $((SECONDS - begin)) s"
again
stand_in
check "the install starts" marked
# Recorded for the choice of the machine's settings.
if [[ "$(cat /proc/sys/kernel/core_pattern)" == "|"* ]]; then echo "core_pattern starts a handler: yes"; else echo "core_pattern starts a handler: no"; fi
if [[ -z "${in_job}" ]]; then not_shown "the machine image, the time of the search on it, and its metadata addresses"; fi

check "no log has a value, a path or an address" bash -c '! grep -qE -e "$1|$2|/|[0-9]+\.[0-9]+\.[0-9]+" "$3"' _ \
  "${nonce}" "${capability}" "${T}/all.log"
finish
