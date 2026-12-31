# shellcheck shell=bash
# For the two tests that need the real systemd, tests/sandbox.sh and
# tests/regression.sh. Sourced, not run. They change the machine, so they run only
# in a job on GitHub's machines, or as root in a container with systemd, where
# this first adds what such a machine has. Needs ${repo} and ${here}.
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
  # shellcheck disable=SC2154 # set by the test that sources this file.
  cp -r "${repo}/verify" "${repo}/tests" /home/runner/work/repo/
  chown -R runner:runner /home/runner
  ip address add 169.254.169.254/32 dev lo
  systemd-run --quiet --unit=stand-in-metadata /usr/bin/python3 -m http.server 80 --bind 169.254.169.254 --directory /opt/hca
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
  stand_in_machine || exit 1
  exec runuser -u runner -- env -i HOME=/home/runner PATH=/usr/sbin:/usr/bin:/sbin:/bin RUNNER_TEMP="${base}/_temp" \
    GITHUB_WORKSPACE="${base}/repo" GITHUB_ENV="${base}/_temp/files/env" GITHUB_PATH="${base}/_temp/files/path" \
    GITHUB_OUTPUT="${base}/_temp/files/output" bash "${base}/repo/tests/${script}" in-container
}

not_shown() {
  echo "not shown here: $1"
  if [[ -n "${in_job}" ]]; then flunk "$1 must be shown in a job"; fi
}
