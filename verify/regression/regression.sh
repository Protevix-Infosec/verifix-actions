#!/usr/bin/env bash
# The regression run of a verify job (Verifix ADR-0036 sections 1 to 5): installs
# the dependencies of the repository once, runs its tests with pytest at most
# three times, and writes one status and three counts. All code of the repository
# runs in the sandbox, see verify/sandbox/sandbox.sh.
#
#   regression.sh <original> <patched> <covered.json> <profile> <out.json> <end>
#
#   <original>, <patched>   the two trees. They are only read
#   <covered.json>          the covered files, from bundle.py
#   <profile>               python-3.11 or python-3.12
#   <out.json>              must not exist yet, and neither must <out.json>.part
#   <end>                   when the job must be over, in whole seconds of
#                           /proc/uptime
#
# The setup and the probe of the sandbox must have passed. RUNNER_TEMP and the
# variables that sandbox.sh needs come from the environment.
#
# The steps. The first one that decides ends the script:
#   1. the checks of the sandbox again, directly before the install
#   2. the install, on a copy of the patched tree
#   3. run 1 on the patched tree. Green: passed. Red: run 2
#   4. run 2 on the original tree. Red: baseline_failed. Green: run 3
#   5. run 3 on the patched tree again. Green: flaky. Red: the three JUnit files
#      are compared, see junit.py
# No install and no run starts unless its whole limit and spare_seconds are left.
#
# Exit 0 means that <out.json> is there: one object with status, passed, failed
# and skipped, as in ADR-0036 section 2. The counts are those of run 1. Any other
# end leaves no <out.json>, and then verify/body/results.py reports setup_error.
#
#   isolation_failed   only before anything has run in the sandbox: the checks
#                      failed, or the sandbox of the install did not start
#   passed             only after a run that started and ended with 0, for which
#                      systemd says exactly "success 0", and with a green JUnit file
#   failed             only if the same test failed, passed and failed
# Whatever is unclear is neither passed nor failed.
#
# In /srv/vfx/run, on the disk image of the sandbox:
#   work/       new for the install and for each run. It belongs to root, who alone
#               can rename or delete what is not of the sandbox user
#   work/tree   the copy of one tree, always at this path, which an install with
#               "-e ." has written down
#   work/venv   the virtual environment. After the install it belongs to root and
#               cannot be written in the sandbox
#   venv        where it is while work/ is made again. Not in the sandbox
#
# The log has fixed codes only. The output of every command in the sandbox goes
# into a new pipe and is discarded. The limits are in verify/sandbox/limits.json.
#
# Functions are above the "verifix: main" line, so that tests can source them.
set -euo pipefail
W=/srv/vfx
TOOL_CACHE=/opt/hostedtoolcache/Python
COUNTER=/sys/fs/cgroup/vfxrun.slice/pids.events
SLICE_EVENTS=/sys/fs/cgroup/vfxrun.slice/cgroup.events
MOUNTS=/proc/self/mounts
LIMIT_NAMES="install_seconds run_seconds spare_seconds output_bytes junit_bytes"
install_seconds="" run_seconds="" spare_seconds="" output_bytes="" junit_bytes=""
# Kept free at the end of the limit of an install or a run, for the start and the
# stop of the sandbox and for reading the result.
END_RESERVE_S=10
# With less than this left, the disk of the sandbox counts as full.
DISK_FULL_BYTES=1048576
JUNIT_TIMEOUT_S=30
# The search for a copy of a patched file: the largest file that is compared, the
# largest file that the search writes (whole KiB), its time, and the time to kill it.
COPY_MAX_BYTES=4194304
LIST_MAX_BYTES=67108864
COPY_CHECK_S=30
COPY_KILL_S=2
# What runs in the sandbox. Its HOME is work/, where it starts. -I keeps the files
# of the repository out of the module search of venv and pip.
# shellcheck disable=SC2016 # the variables are for the shell in the sandbox.
INSTALL='set -e
"$1" -I -m venv "${HOME}/venv"
shift
cd "${HOME}/tree"
exec "${HOME}/venv/bin/python" -I -m pip install --no-input --disable-pip-version-check --no-cache-dir --quiet "$@"'
# shellcheck disable=SC2016 # the same.
TEST='set -e
cd "${HOME}/tree"
export PATH="${HOME}/venv/bin:${PATH}" VIRTUAL_ENV="${HOME}/venv" LANG=C.UTF-8
exec "${HOME}/venv/bin/python" -m pytest -q --tb=no --color=no --junit-xml="${HOME}/junit.xml"'

fail() { echo "::error::verifix: $1"; exit 1; }

# finish <status>: writes the result, and ends the script. The other files go
# first, so that they do not take the space for it.
finish() {
  rm -rf -- "${work}" 2> /dev/null || true
  { printf '{"status":"%s","passed":%s,"failed":%s,"skipped":%s}\n' "$1" "${passed}" "${failed}" "${skipped}" > "${out}.part"; } \
    2> /dev/null || fail "regression_result_failed"
  # The rename is the last step, so that nothing can fail after it.
  echo "verifix: regression ended, $1" || fail "regression_result_failed"
  mv -T -- "${out}.part" "${out}" 2> /dev/null || fail "regression_result_failed"
  exit 0
}

# read_limits <file>: sets the variables named in LIMIT_NAMES. sandbox.sh checks
# that the file has no other keys than those it knows.
read_limits() {
  local values
  [[ -f "$1" && ! -L "$1" ]] || return 1
  values="$(jq -r -s --arg names "${LIMIT_NAMES}" 'if length == 1 and (.[0] | type) == "object" then .[0] else empty end
    | [.[$names | split(" ")[]]]
    | if all(.[]; type == "number" and . >= 1 and . <= 1000000000000 and floor == .)
      then map(tostring) | join(" ") else empty end' "$1" 2> /dev/null)" || return 1
  [[ "${values}" =~ ^[0-9]+(\ [0-9]+){4}$ ]] || return 1
  # shellcheck disable=SC2086,SC2229 # the names are the constant above.
  read -r ${LIMIT_NAMES} <<< "${values}"
}

# as_root <command...>: without a question for a password, and silent.
as_root() { sudo -n "$@" 2> /dev/null; }

now() {
  local up
  read -r up _ < /proc/uptime
  echo "${up%%.*}"
}

# time_for <seconds>: whether this limit and the spare time are left in the job.
time_for() { (( end - $(now) >= $1 + spare_seconds )); }

# begin <seconds>: a new phase, the install or one run. Everything until its end
# counts: the copy of the tree, the start and the stop.
begin() {
  phase_end=$(($(now) + $1))
  late=""
}

# step <command...>: as root, within the time of the phase. late says that this
# time was the reason for a failure.
step() {
  local rc=0 seconds
  seconds=$((phase_end - $(now)))
  if (( seconds < 1 )); then late=yes; return 1; fi
  as_root timeout --kill-after=5 "${seconds}" "$@" || rc=$?
  if [[ "${rc}" -eq 124 || "${rc}" -eq 137 ]]; then late=yes; fi
  return "${rc}"
}

# late_or_broken: the class of a phase in which a step failed.
late_or_broken() { if [[ -n "${late}" ]]; then echo timeout; else echo setup_error; fi; }

# fresh_work: an empty folder for the next command. The sticky bit: the sandbox
# user can make files in it, but cannot rename or delete the ones of root.
fresh_work() {
  step rm -rf -- "${W}/run/work" \
    && step install -d -o root -g vfxtest -m 1770 "${W}/run/work" \
    && step install -d -o vfxtest -g vfxtest -m 0700 "${W}/run/work/tmp" "${W}/run/work/tree"
}

# copy_tree <tree>: a copy without .git. Links stay links and are never followed.
copy_tree() {
  step find "$1" -mindepth 1 -maxdepth 1 ! -name .git \
    -exec cp -R -P --preserve=mode -t "${W}/run/work/tree" -- '{}' + \
    && step chown -R -h vfxtest:vfxtest "${W}/run/work/tree"
}

# all_ended: the kernel says that no process of the sandbox is left. Without an
# answer it is not so.
all_ended() { [[ "$(awk '$1 == "populated" { print $2 }' "${SLICE_EVENTS}" 2> /dev/null)" == "0" ]]; }

# keep_venv: after the install. chmod comes last: it also takes the right to write
# from additional access rules.
keep_venv() {
  all_ended && as_root test -d "${W}/run/work/venv" && ! as_root test -L "${W}/run/work/venv" \
    && step mv -T -- "${W}/run/work/venv" "${W}/run/venv" \
    && step chown -R -h root:root "${W}/run/venv" \
    && step chmod -R u+rwX,go+rX,go-w,ug-s "${W}/run/venv"
}

# prepare <tree>: a new work/ with a copy of this tree and the environment.
prepare() {
  all_ended || return
  if [[ -n "${venv_used}" ]]; then step mv -T -- "${W}/run/work/venv" "${W}/run/venv" || return; fi
  venv_used=""
  fresh_work && copy_tree "$1" && step mv -T -- "${W}/run/venv" "${W}/run/work/venv" || return
  venv_used=yes
}

# swallow <bytes>: reads the output of a command and forgets it. With a number, it
# returns 3 as soon as there is one byte more. The pipe is closed after that.
swallow() {
  if [[ "$1" == "all" ]]; then cat > /dev/null; return; fi
  head -c "$1" > /dev/null
  if [[ "$(head -c 1 | wc -c)" -ne 0 ]]; then return 3; fi
}

# box <name> <seconds> <bytes of output, or all> <command...>: runs the command in
# the sandbox. started is the exit code of the start, and reason is how the
# command ended. An older result with this name can still be there if the start was
# refused, so the result is read only after a start that ended with 0.
box() {
  local name="$1" seconds="$2" most="$3" codes
  shift 3
  reason=""
  capped=""
  set +e
  bash "${sandbox}" run "${name}" "${seconds}" "$@" < /dev/null 2>&1 | swallow "${most}"
  codes=("${PIPESTATUS[@]}")
  set -e
  started="${codes[0]}"
  if [[ "${codes[1]}" -ne 0 ]]; then capped=yes; fi
  if [[ "${started}" -eq 0 ]]; then reason="$(bash "${sandbox}" result "${name}" 2> /dev/null)" || reason=""; fi
}

# nothing_has_run: root has not noted any command in the sandbox. A question that
# gets no answer is not a yes.
nothing_has_run() {
  # shellcheck disable=SC2016 # $1 is for the inner shell.
  [[ "$(as_root bash -c 'if [[ ! -e "$1" ]]; then echo none; fi' _ "${W}/res/.ran")" == "none" ]]
}

# gate: the last checks before the install.
gate() {
  local log rc=0
  log="$(bash "${sandbox}" recheck 2> /dev/null)" || rc=$?
  grep -x -E 'verifix: sandbox check failed: [a-z_]{1,40}' <<< "${log}" || true
  if [[ "${rc}" -eq 0 ]]; then return; fi
  if [[ "${rc}" -eq 1 && "${log##*$'\n'}" == "::error::verifix: isolation_failed" ]]; then finish isolation_failed; fi
  finish setup_error
}

# find_python: the newest version of the profile in the tool cache of the machine.
find_python() {
  local folder patch best=-1
  python=""
  for folder in "${TOOL_CACHE}/${version}".*/x64; do
    patch="${folder%/x64}"
    patch="${patch##*.}"
    if [[ "${patch}" =~ ^(0|[1-9][0-9]{0,3})$ && -e "${folder}.complete" && -x "${folder}/bin/python${version}" ]] \
      && (( patch > best )); then
      best="${patch}"
      python="${folder}/bin/python${version}"
    fi
  done
  [[ -n "${python}" ]]
}

# other_manager: whether another tool than pip manages the dependencies.
other_manager() {
  local name
  for name in poetry.lock uv.lock; do
    if [[ -e "${patched}/${name}" || -L "${patched}/${name}" ]]; then return 0; fi
  done
  if [[ ! -f "${patched}/pyproject.toml" || -L "${patched}/pyproject.toml" ]]; then return 1; fi
  grep -q -a -E '^[[:space:]]*\[+[[:space:]]*tool[[:space:]]*\.[[:space:]]*(poetry|uv)[[:space:]]*[].]' "${patched}/pyproject.toml"
}

# find_requirements: the arguments with the requirements files of the root folder.
find_requirements() {
  local name
  requirements=(-r requirements.txt)
  [[ -f "${patched}/requirements.txt" ]] || return 1
  for name in dev test tests; do
    if [[ -f "${patched}/requirements-${name}.txt" ]]; then requirements+=(-r "requirements-${name}.txt"); fi
  done
}

# find_changed: the files that the fix changed. Each of them is a covered file.
find_changed() {
  local path covered=()
  changed=()
  jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' "${covered_list}" > /dev/null 2>&1 || return 1
  mapfile -t covered < <(jq -r '.[]' "${covered_list}")
  for path in "${covered[@]}"; do
    if ! cmp -s -- "${original}/${path}" "${patched}/${path}"; then changed+=("${path}"); fi
  done
}

# none_similar <file of a tree>: whether no file on standard input, each name with a
# NUL after it, is similar to this one. An error is a no. One awk reads many files,
# because a name can be there a thousand times. All names start with a slash, so
# awk takes none for a setting.
none_similar() {
  xargs -0 awk '
    function counts(line) { return length(line) >= 4 && line !~ /^(#|(import|from)[ \t])/ }
    function read_lines(file, set,   line, state, number) {
      while ((state = (getline line < file)) > 0) {
        sub(/^[ \t\r\f\v]+/, "", line)
        sub(/[ \t\r\f\v]+$/, "", line)
        if (line != "" && !(line in set)) { set[line] = 1; number++ }
      }
      if (state < 0) exit 1
      close(file)
      return number + 0
    }
    BEGIN {
      whole = read_lines(ARGV[1], want)
      for (line in want) if (counts(line)) counted++
      for (i = 2; i < ARGC; i++) {
        split("", have)
        read_lines(ARGV[i], have)
        common = own = 0
        for (line in have) if (line in want) {
          common++
          if (counts(line)) own++
        }
        if (common * 2 >= whole && (own >= 10 || (counted > 0 && own * 2 >= counted))) exit 1
      }
    }' "$1"
}

# search_copy <original> <patched> <environment> <its site-packages> <new list>
# <changed files...>: looks for a file of the environment that matches a changed
# file by its path or its content, or is similar. Runs in a shell of its own, see
# patched_in_venv. 3 means that the search came to its end and found none. Any
# other end counts as a copy. No loop has a redirection, because bash skips a loop
# if that fails. trees has the changed files, and of_size and of_name have their
# places in it.
search_copy() {
  local original="$1" patched="$2" venv="$3" site="$4" list="$5"
  local path rest place tree file size name places trees=() i
  local -A of_size=() of_name=() same_name=()
  shift 5
  [[ -d "${site}" ]] || return 0
  places=("${site}" "${venv}" "${venv}"/src/* "${venv}"/src/*/src)
  for path in "$@"; do
    rest="${path}"
    while true; do
      for place in "${places[@]}"; do
        for file in "${place}/${rest}" "${place}/${rest}c" "${place}/${rest%.py}".*.so "${place}/${rest%.py}.so"; do
          if [[ -e "${file}" || -L "${file}" ]]; then return 0; fi
        done
      done
      if [[ "${rest}" != */* ]]; then break; fi
      rest="${rest#*/}"
    done
    for tree in "${original}" "${patched}"; do
      # Many packages have empty files.
      if [[ ! -s "${tree}/${path}" ]]; then continue; fi
      size="$(stat -c %s -- "${tree}/${path}")" || return 0
      of_size["${size}"]+=" ${#trees[@]}"
      of_name["${path##*/}"]+=" ${#trees[@]}"
      trees+=("${tree}/${path}")
    done
  done
  # One search, because an environment can have many thousands of files. The mark at
  # the end shows that the whole list was read. No size looks like it.
  { find "${venv}" -type f -printf '%s\0%f\0%p\0' && printf 'end\0'; } > "${list}" 2> /dev/null || return 0
  exec 3< "${list}" || return 0
  while IFS= read -r -d '' -u 3 size && IFS= read -r -d '' -u 3 name && IFS= read -r -d '' -u 3 file; do
    for i in ${of_size["${size}"]:-}; do
      # 1 means that they differ. Anything else is the same content or an error.
      cmp -s -- "${file}" "${trees[i]}"
      if [[ $? -ne 1 ]]; then return 0; fi
    done
    if [[ -n "${of_name["${name}"]:-}" ]]; then
      if (( size > COPY_MAX_BYTES )); then return 0; fi
      if [[ -z "${same_name["${name}"]:-}" ]]; then same_name["${name}"]="${list}.${#same_name[@]}"; fi
      printf '%s\0' "${file}" >> "${same_name["${name}"]}" || return 0
    fi
  done
  if [[ "${size}" != "end" ]]; then return 0; fi
  for name in "${!same_name[@]}"; do
    for i in ${of_name["${name}"]}; do
      none_similar "${trees[i]}" < "${same_name["${name}"]}" || return 0
    done
  done
  return 3
}

# patched_in_venv: the environment has a copy of a file that the fix changed, so
# the tests could use that copy and not the tree. Also yes if the search does not
# come to its end. The whole search has one time limit, COPY_CHECK_S or what is
# left of the phase of the install if that is less, with the time to kill it. So it
# is a part of install_seconds. No file that it writes can be larger than
# LIST_MAX_BYTES, and all of them are gone before the result is written.
patched_in_venv() {
  local rc=0 seconds
  seconds=$((phase_end - $(now) - COPY_KILL_S))
  if (( seconds > COPY_CHECK_S )); then seconds="${COPY_CHECK_S}"; fi
  if (( seconds < 1 )); then return 0; fi
  mkdir -- "${work}/search" 2> /dev/null || return 0
  # timeout ends the whole group of processes.
  # shellcheck disable=SC2016 # the arguments are those of the inner shell.
  (
    ulimit -c 0
    ulimit -f "$((LIST_MAX_BYTES / 1024))"
    timeout --kill-after="${COPY_KILL_S}" "${seconds}" bash --noprofile --norc -c \
      "set -uo pipefail; $(declare -p COPY_MAX_BYTES); $(declare -f none_similar search_copy)"'; search_copy "$@"' _ "${original}" "${patched}" \
      "${W}/run/venv" "${W}/run/venv/lib/python${version}/site-packages" "${work}/search/list" "${changed[@]}"
    # Not the last command: otherwise the log gets a line of bash if it is killed.
    exit "$?"
  ) < /dev/null > /dev/null 2>&1 || rc=$?
  rm -rf -- "${work}/search"
  [[ "${rc}" -ne 3 ]]
}

# process_limit: how often the process limit was reached so far. The counter is that
# of the slice, and the limit that of a service in it. So there is an answer only if
# the kernel also counts what happens in the groups inside: it does since Linux
# 6.11, which has the file .local too, without the mount option pids_localevents.
process_limit() {
  [[ -e "${COUNTER}.local" ]] || return 1
  awk '$3 == "cgroup2" { found = 1; if (("," $4 ",") ~ /,pids_localevents,/) inner = 1 }
    END { exit !(found && !inner) }' "${MOUNTS}" 2> /dev/null || return 1
  awk '$1 == "max" { print $2 }' "${COUNTER}" 2> /dev/null
}

# limits_clear <counter before the run>: neither the process limit nor the end of
# the disk was reached. Without an answer it is not clear.
limits_clear() {
  local after blocks size files
  after="$(process_limit)" || return 1
  [[ "$1" =~ ^[0-9]+$ && "${after}" == "$1" ]] || return 1
  read -r blocks size files < <(stat -f -c '%a %S %d' "${W}/run" 2> /dev/null) || return 1
  [[ "${blocks} ${size} ${files}" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] && (( blocks * size >= DISK_FULL_BYTES && files > 0 ))
}

# classify <how it ended> <stopped for its output> <verdict on the JUnit file>
# <limits>: prints the class of one run, the first row of ADR-0036 section 1 that
# fits. The reason for a stop comes only from systemd. A result that is empty or
# not known here is a setup_error, as is a stop for memory.
classify() {
  local reason="$1" capped="$2" verdict="$3" limits="$4"
  if [[ "${reason}" =~ ^timeout\ [A-Z0-9]+$ ]]; then
    echo timeout
  elif [[ ! "${reason}" =~ ^(success\ (0|[A-Z][A-Z0-9+-]*)|exit-code\ [1-9][0-9]{0,2}|(signal|core-dump)\ [A-Z][A-Z0-9+-]*)$ ]]; then
    echo setup_error
  elif [[ -n "${capped}" || "${verdict}" == "large" ]]; then
    echo output_capped
  elif [[ "${reason}" == "exit-code 5" ]]; then
    echo no_tests
  elif [[ "${reason}" == "success 0" ]]; then
    case "${verdict}" in green) echo green ;; empty) echo no_tests ;; *) echo setup_error ;; esac
  elif [[ "${limits}" != "clear" ]]; then
    echo setup_error
  else
    echo red
  fi
}

# read_junit <name>: takes the JUnit file out of the sandbox and reads it. Sets
# verdict and counts. Without a file that can be used there is no copy of it.
read_junit() {
  local rc=0 line="" copy="${work}/$1.xml"
  verdict=invalid
  counts=(null null null)
  as_root timeout --kill-after=5 "${JUNIT_TIMEOUT_S}" /usr/bin/python3 -I -B "${here}/junit.py" take "${W}/run/work/junit.xml" "${junit_bytes}" \
    > "${copy}" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then rm -f -- "${copy}"; fi
  if [[ "${rc}" -eq 3 ]]; then verdict=large; fi
  if [[ "${rc}" -ne 0 ]]; then return 0; fi
  line="$(junit read "${copy}")" || line=""
  if [[ "${line}" =~ ^((0|[1-9][0-9]*|null)\ ){3}(green|failures|empty|invalid)$ ]]; then
    read -r -a counts <<< "${line% *}"
    verdict="${line##* }"
  fi
}

# junit <arguments...>: the parser, without rights and without the environment.
junit() {
  env -i PATH=/usr/bin:/bin LANG=C.UTF-8 timeout --kill-after=5 "${JUNIT_TIMEOUT_S}" /usr/bin/python3 -I -B "${here}/junit.py" "$@" \
    < /dev/null 2> /dev/null
}

# run_tests <name> <tree>: one run of the tests. Sets class to green, red or the
# status that ends the sequence, and counts.
run_tests() {
  local before limits=reached seconds
  counts=(null null null)
  time_for "${run_seconds}" || { class=timeout; return; }
  begin "${run_seconds}"
  prepare "$2" || { class="$(late_or_broken)"; return; }
  before="$(process_limit)" || before=""
  seconds=$((phase_end - $(now) - END_RESERVE_S))
  if (( seconds < 1 )); then class=timeout; return; fi
  box "$1" "${seconds}" "${output_bytes}" /usr/bin/bash --noprofile --norc -c "${TEST}"
  if [[ "${started}" -ne 0 ]]; then class=setup_error; return; fi
  if limits_clear "${before}"; then limits=clear; fi
  read_junit "$1"
  class="$(classify "${reason}" "${capped}" "${verdict}" "${limits}")"
}

# install_once: ends the script unless the dependencies are installed.
install_once() {
  local seconds
  begin "${install_seconds}"
  { fresh_work && copy_tree "${patched}"; } || finish "$(late_or_broken)"
  seconds=$((phase_end - $(now) - END_RESERVE_S))
  if (( seconds < 1 )); then finish timeout; fi
  box install "${seconds}" all /usr/bin/bash --noprofile --norc -c "${INSTALL}" install "${python}" "${requirements[@]}"
  if [[ "${started}" -eq 1 ]] && nothing_has_run; then finish isolation_failed; fi
  if [[ "${started}" -ne 0 ]]; then finish setup_error; fi
  if [[ "${reason}" == "timeout "* ]]; then finish timeout; fi
  if [[ "${reason}" != "success 0" ]]; then finish setup_error; fi
  keep_venv || finish "$(late_or_broken)"
  if patched_in_venv; then finish setup_error; fi
  echo "verifix: dependencies installed"
}

# ---- verifix: main ----
umask 022
unset CDPATH
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
sandbox="${here}/../sandbox/sandbox.sh"
[[ $# -eq 6 && "$1" == /* && -d "$1" && "$2" == /* && -d "$2" && -f "$3" && "$4" =~ ^python-3\.(11|12)$ && "$5" == /* \
  && "$6" =~ ^(0|[1-9][0-9]{0,11})$ && ! -e "$5" && ! -L "$5" && ! -e "$5.part" && ! -L "$5.part" ]] || fail "regression_usage"
original="$1"
patched="$2"
covered_list="$3"
version="${4#python-}"
out="$5"
end="$6"
passed=null failed=null skipped=null
venv_used="" late="" phase_end=0
read_limits "${here}/../sandbox/limits.json" || fail "regression_limits_invalid"
# The copies of the JUnit files are in here, and go when the script ends.
work="$(mktemp -d "${RUNNER_TEMP}/verifix-regression.XXXXXXXX")" || fail "regression_temp_invalid"
trap 'rm -rf -- "${work}"' EXIT

# Without the time for an install, the checks before it are of no use.
time_for "${install_seconds}" || finish timeout
# The slice stays, so that its counter goes on from one run to the next.
as_root systemctl start vfxrun.slice || true
gate
time_for "${install_seconds}" || finish timeout
if other_manager || ! find_requirements || ! find_python || ! find_changed; then finish setup_error; fi
install_once

run_tests run1 "${patched}"
passed="${counts[0]}" failed="${counts[1]}" skipped="${counts[2]}"
case "${class}" in green) finish passed ;; red) ;; *) finish "${class}" ;; esac
echo "verifix: run 1 was red"
run_tests run2 "${original}"
case "${class}" in green) ;; red) finish baseline_failed ;; *) finish "${class}" ;; esac
run_tests run3 "${patched}"
case "${class}" in green) finish flaky ;; red) ;; *) finish "${class}" ;; esac
verdict="$(junit compare "${work}/run1.xml" "${work}/run2.xml" "${work}/run3.xml")" || verdict=""
case "${verdict}" in failed | flaky) finish "${verdict}" ;; *) finish setup_error ;; esac
