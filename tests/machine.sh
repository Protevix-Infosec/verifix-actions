# shellcheck shell=bash
# For the tests that need the real systemd, tests/sandbox.sh, tests/regression.sh
# and one run of tests/verify-e2e.sh. Sourced, not run. They change the machine, so
# they run only in a job on GitHub's machines, or as root in a container with
# systemd, where this first adds what such a machine has. Needs ${repo} and ${here}.
# One job runs the first two on the same machine, so each leaves it as it was.
in_job=""
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then in_job=yes; fi

# stand_in_machine: what the controls need, for a container. Once in each container.
stand_in_machine() {
  local base=/home/runner/work/_temp file
  if [[ -e /run/vfxtest-stand-in ]]; then return; fi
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
  # shellcheck disable=SC2154 # set by the test that sources this file.
  cp -r "${repo}/verify" "${repo}/tests" "${repo}/.github" /home/runner/work/repo/
  chown -R runner:runner /home/runner
  ip address add 169.254.169.254/32 dev lo
  systemd-run --quiet --unit=stand-in-metadata /usr/bin/python3 -m http.server 80 --bind 169.254.169.254 --directory /opt/hca \
    && touch /run/vfxtest-stand-in
}

# on_machine <script> [arguments]: returns in a job, and in the call that this
# itself makes. In a container it runs the script again, as the user runner.
on_machine() {
  local script="$1" base=/home/runner/work
  if [[ -n "${in_job}" || "${2:-}" == "in-container" ]]; then return; fi
  if [[ "$(id -u)" -ne 0 || ! -e /.dockerenv || ! -d /run/systemd/system ]]; then
    echo "tests/${script} runs only in a job, or as root in a container with systemd" >&2
    exit 1
  fi
  stand_in_machine || no_setup "the container has no stand-in for the machine"
  exec runuser -u runner -- env -i HOME=/home/runner PATH=/usr/sbin:/usr/bin:/sbin:/bin RUNNER_TEMP="${base}/_temp" \
    GITHUB_WORKSPACE="${base}/repo" GITHUB_ENV="${base}/_temp/files/env" GITHUB_PATH="${base}/_temp/files/path" \
    GITHUB_OUTPUT="${base}/_temp/files/output" bash "${base}/repo/tests/${script}" in-container
}

# no_setup <reason>: ends the test, without a count of cases.
no_setup() { echo "::error::tests/${0##*/}: the setup did not work: $1" >&2; exit 1; }

# What a test makes outside its temporary folder, itself or with the setup of the
# sandbox, and the user vfxtest. The setup also stops these services and sets
# kernel.core_pattern. In a container that is the value of the whole machine.
vfxtest_paths=(/srv/vfx /usr/share/vfxtest /usr/lib/vfxtest-planted /run/systemd/system/iscsid.service)
vfxtest_stops=(multipathd.socket multipathd.service iscsid.socket iscsid.service ssh.socket ssh.service)
vfxtest_active=()
vfxtest_failed=""
core_pattern=/proc/sys/kernel/core_pattern
vfxtest_core=""
vfxtest_tries=300

# vfxtest_there: prints what is there of it.
vfxtest_there() {
  local path
  for path in "${vfxtest_paths[@]}"; do
    if sudo test -e "${path}" || sudo test -L "${path}"; then echo "${path}"; fi
  done
  if getent passwd vfxtest > /dev/null || getent group vfxtest > /dev/null; then echo "the user vfxtest"; fi
  if systemctl is-active --quiet vfxrun.slice; then echo vfxrun.slice; fi
  systemctl list-units --all --plain --no-legend 'vfx-*.service' vfxtest-left.service | awk '{ print $1 }'
}

# take_machine: before the first change. Something that is there already is not of
# this test, so the test changes nothing. After it, all of it may be removed.
take_machine() {
  local there unit
  there="$(vfxtest_there | paste -sd ' ')"
  if [[ -n "${there}" ]]; then no_setup "already there: ${there}"; fi
  for unit in "${vfxtest_stops[@]}"; do
    if systemctl is-active --quiet "${unit}"; then vfxtest_active+=("${unit}"); fi
  done
  if systemctl is-failed --quiet iscsid.service; then vfxtest_failed=yes; fi
  vfxtest_core="$(cat "${core_pattern}")" || no_setup "kernel.core_pattern cannot be read"
}

# end_children: ends what this script has started itself and what came from that, and
# waits about 30 s. A command of root ends on its own, and its caller waits for it. All
# are stopped before the first one gets TERM, so that hardly any can start another one
# that is not seen. Fails if something still runs after that, or cannot be listed.
end_children() {
  local try pid new told="" found=() own=()
  for ((try = 0; try < vfxtest_tries; try++)); do
    # The processes of this search are not listed, but it must have seen them: only
    # then its last word is "end". Without it, the search is made again.
    read -ra found <<< "$(self="${BASHPID}"
      ps -eo pid=,ppid=,stat= | awk -v script="$$" -v self="${self}" -v known="${own[*]}" '
        { up[$1] = $2; if ($3 !~ /^Z/) live[$1] = 1 }
        END {
          n = split(script " " known, list, " ")
          for (i = 1; i <= n; i++) top[list[i]] = 1
          delete live[script]
          for (pid in live) for (p = pid; p > 1 && p != self; p = up[p]) if (p in top) { printf "%s ", pid; break }
          if (script in up && self in up) printf "end"
        }')"
    if [[ "${found[*]}" == *end ]]; then
      unset "found[-1]"
      new=""
      for pid in "${found[@]}"; do if [[ " ${own[*]} " != *" ${pid} "* ]]; then new=yes; fi; done
      own=("${found[@]}")
      if [[ -n "${told}" ]]; then
        if [[ "${#own[@]}" -eq 0 ]]; then return 0; fi
      elif [[ -n "${new}" && "${try}" -lt 50 ]]; then
        kill -STOP "${own[@]}" 2> /dev/null
      else
        kill -TERM "${own[@]}" 2> /dev/null
        kill -CONT "${own[@]}" 2> /dev/null
        told=yes
      fi
    fi
    sleep 0.1
  done
  sudo kill -KILL "${own[@]}" 2> /dev/null
  return 1
}

# leave_machine: removes all of it, and starts the services again that ran before.
# Fails if something is left or still ran, or one of them does not start.
leave_machine() {
  local there unit rc=0
  # After TERM, a setup could go on and make all of it again.
  end_children || { echo "::error::tests/${0##*/}: its own processes did not end" >&2; rc=1; }
  sudo systemctl stop 'vfx-*.service' vfxtest-left.service vfxrun.slice 2> /dev/null
  if [[ "$(cat "${core_pattern}")" != "${vfxtest_core}" ]]; then printf '%s\n' "${vfxtest_core}" | sudo tee "${core_pattern}" > /dev/null; fi
  while mountpoint -q /srv/vfx/run; do sudo umount -R /srv/vfx/run || break; done
  if [[ -e /run/systemd/system/iscsid.service ]]; then sudo systemctl kill --signal=KILL iscsid.service 2> /dev/null; fi
  sudo rm -rf --one-file-system "${vfxtest_paths[@]}"
  sudo systemctl daemon-reload
  sudo systemctl reset-failed 'vfx-*.service' vfxtest-left.service 2> /dev/null
  # tests/sandbox.sh ends its own service of this name with KILL.
  if [[ -z "${vfxtest_failed}" ]]; then sudo systemctl reset-failed iscsid.service 2> /dev/null; fi
  if getent passwd vfxtest > /dev/null; then sudo userdel vfxtest; fi
  for unit in "${vfxtest_active[@]}"; do
    systemctl is-active --quiet "${unit}" || sudo systemctl start "${unit}" \
      || { echo "::error::tests/${0##*/}: not started again: ${unit}" >&2; rc=1; }
  done
  there="$({ vfxtest_there; if [[ "$(cat "${core_pattern}")" != "${vfxtest_core}" ]]; then echo kernel.core_pattern; fi; } | paste -sd ' ')"
  if [[ -n "${there}" ]]; then echo "::error::tests/${0##*/}: left on the machine: ${there}" >&2; rc=1; fi
  return "${rc}"
}

not_shown() {
  echo "not shown here: $1"
  if [[ -n "${in_job}" ]]; then flunk "$1 must be shown in a job"; fi
}
