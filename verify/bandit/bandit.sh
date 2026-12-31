#!/usr/bin/env bash
# Bandit 1.9.4 for the cross-engine check of a verify job (Verifix ADR-0011,
# ADR-0020, ADR-0030 sections 6 and 7). Dormant: no workflow calls it yet.
#
#   bandit.sh install [seconds]
#       Creates $RUNNER_TEMP/verifix-bandit, a virtual environment holding
#       exactly requirements/bandit-1.9.4.lock.txt, from PyPI.
#   bandit.sh run <target dir> <covered.json> <out.json> [seconds]
#       Scans the whole target. <covered.json> is a JSON array of
#       repository-relative .py paths. <out.json> must not exist yet, and
#       neither must <out.json>.part, which holds the document until it is done.
#
# [seconds], 1 or more, is for a job with little time left. It lowers the time
# limit of pip for install and of the Bandit engine for run, and never raises
# one. The other steps come on top, and not all of them have a limit: the check
# of the system Python, making the virtual environment and the check of the
# installed packages have none. So the caller must put its own limit around the
# whole script, one that ends every process it started: timeout makes process
# groups of its own.
#
# Run both before any repository code runs. Neither one executes repository
# code or reads its configuration.
#
# Exit 0 means that Bandit reported no error and scanned every covered file and
# every other .py and .pyw file, except those that are not covered and whose
# path it excludes by default (see EXCLUDED). Those are the skipped files:
# <out.json> counts them, and the log names and counts them. Files below a
# directory named exactly .git are Git's own, not files of the repository, so
# they are neither named nor counted. .github and other names that only contain
# .git are.
#
# On any other exit there is no usable result. No file is written if the
# arguments, the limits, the covered list or the target are refused, if the
# target cannot be read or takes too long to walk, if the installed version is
# wrong, or if the document or the log cannot be written. A special file named
# like Python, a problem with the engine's run or output, any other file it did
# not scan, and skipped files over a limit write a document with run_status
# "error".
#
# A link named like Python must lead to a file of the repository or to a
# directory. If one does not, and its path is not excluded, the engine does not
# run and the code is bandit_file_skipped (see check_links).
#
# ../limits.json limits the number of skipped files, the bytes of one name and
# of all printed lines, and the time to list them (see check_listed). Nothing
# else sets these limits. Over any of them the run is an error,
# bandit_skipped_limit: the list is never cut short.
#
# <out.json> is a local, interim format, NOT the callback contract:
#   {engine, engine_version, run_status: "ok" | "error", error_code: code | null,
#    files: [{path, status: "scanned" | "error",
#             results: [{check_id, cwe, line}]}],
#    skipped_count: integer | null}
# It says what Bandit reported. Clean or not clean is decided elsewhere. It has
# no name of a skipped file. skipped_count is null when run_status is "error":
# what was skipped is not known. error_code is null when run_status is "ok".
# Otherwise it is the code in the log, one of:
#   bandit_special_file, bandit_timeout, bandit_killed, bandit_crashed,
#   bandit_internal_error, bandit_output_invalid, bandit_file_skipped,
#   bandit_exit_mismatch, bandit_file_not_scanned, bandit_skipped_limit
#
# Logs carry fixed codes and counts, with one exception: after a run that is
# ok, one line for each skipped file (see SKIPPED_PREFIX and check_listed).
# Nothing is printed until every limit has passed and the document is written, as
# <out.json>.part. Its rename to <out.json> is the last step of a run that is ok,
# so whatever stops the script before that, even SIGKILL, leaves no <out.json>.
# The counts line comes before that step and so does not say that the run is ok:
# the exit code and <out.json> do. If the log or that rename fails, names may
# already be in the log, but there is no document. The caller must require exit 0
# and open only <out.json> itself, never the .part file. An error document is put
# in place first, and then its code is printed.
#
# Names of covered files, results and source never go to the log. Bandit's output
# holds source text and file names, so it stays in a private directory that is
# removed before the script ends.
#
# Functions are above the "verifix: main" line, so that tests can source them.
set -euo pipefail
fail() { echo "::error::verifix: $1"; exit 1; }
BANDIT_VERSION="1.9.4"
BANDIT_TIMEOUT_S=600
BANDIT_INSTALL_TIMEOUT_S=300
# Each file the engine writes, standard error included, stays below this.
BANDIT_MAX_OUTPUT_BYTES=268435456
# The engine's address space. A runner has 16 GiB of memory.
BANDIT_MAX_MEMORY_KIB=8388608
# Each of the two walks of the target before the engine starts. The first one
# shares its time with check_links. The same value as skipped_seconds, which
# limits the third walk. A tree of 1,000,000 files takes about a second.
BANDIT_WALK_TIMEOUT_S=30
# Starts the log line of a skipped file. A name follows it.
SKIPPED_PREFIX="verifix: bandit skipped: "
# Bandit 1.9.4 skips, without an error, every path that has one of these
# strings anywhere (its core/constants.py). It also skips a path that holds the
# literal text "*.egg". That is not ordinary, so it is not listed here, and a
# Python file there is an error.
EXCLUDED=(.svn CVS .bzr .hg .git __pycache__ .tox .eggs)
SYSTEM_PYTHON=/usr/bin/python3
SYSTEM_FIND=/usr/bin/find

# lower_limit <limit> [seconds]: prints the smaller of the two, or the limit if
# there is no second argument. Fails unless [seconds] is a whole number from 1:
# timeout would read 0 as "no limit".
lower_limit() {
  [[ $# -eq 1 || "$2" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  if [[ $# -eq 2 ]] && (( $2 < $1 )); then echo "$2"; else echo "$1"; fi
}

# clean_env <home> <command...>: nothing from the runner's environment, so no
# PIP_*, PYTHON* or proxy variable. PIP_CONFIG_FILE=/dev/null makes pip read no
# configuration file at all; its --isolated alone still reads /etc/pip.conf.
clean_env() {
  local home="$1"
  shift
  env -i PATH=/usr/bin:/bin LANG=C.UTF-8 HOME="${home}" PIP_CONFIG_FILE=/dev/null "$@"
}

# check_temp: RUNNER_TEMP is a directory outside the workspace.
check_temp() {
  local temp workspace
  temp="$(realpath -e -- "${RUNNER_TEMP:-}" 2> /dev/null)" || fail "bandit_temp_invalid"
  [[ -d "${temp}" ]] || fail "bandit_temp_invalid"
  if [[ -n "${GITHUB_WORKSPACE:-}" ]]; then
    workspace="$(realpath -m -- "${GITHUB_WORKSPACE}")"
    [[ "${temp}/" != "${workspace}/"* ]] || fail "bandit_temp_invalid"
  fi
}

# check_python <python> <home>: the lock is for CPython 3.12 on x86_64 only.
check_python() {
  local out
  out="$(cd "$2" && clean_env "$2" "$1" -I -c 'import platform, sys
print(sys.implementation.name, "%d.%d" % sys.version_info[:2], sys.platform, platform.machine())' 2> /dev/null)" \
    || fail "bandit_python_version"
  [[ "${out}" == "cpython 3.12 linux x86_64" ]] || fail "bandit_python_version"
}

# check_bandit <venv> <home>: exactly the pinned Bandit, on Python 3.12.
check_bandit() {
  local out
  out="$(cd "$2" && clean_env "$2" timeout 60 "$1/bin/python" -I "$1/bin/bandit" --version 2> /dev/null)" \
    || fail "bandit_version"
  [[ "${out}" == "bandit ${BANDIT_VERSION}"$'\n'"  python version = 3.12."* ]] || fail "bandit_version"
}

# install_bandit <python> <lock> <venv> <home>. -I and an empty working
# directory keep planted modules off sys.path. pip does not say which failure
# it was (hash, index, missing wheel), so they share one code. --no-deps means
# that only pip check sees an incomplete lock.
install_bandit() {
  local python="$1" lock="$2" venv="$3" home="$4"
  check_python "${python}" "${home}"
  [[ ! -e "${venv}" && ! -L "${venv}" ]] || fail "bandit_venv_exists"
  (cd "${home}" && clean_env "${home}" "${python}" -I -m venv "${venv}") > /dev/null 2>&1 || fail "bandit_venv_failed"
  (cd "${home}" && clean_env "${home}" timeout --kill-after=10 "${BANDIT_INSTALL_TIMEOUT_S}" \
    "${venv}/bin/python" -I -m pip install --require-hashes --only-binary=:all: --no-deps --isolated \
    --index-url https://pypi.org/simple/ --no-input --no-cache-dir --disable-pip-version-check \
    -r "${lock}") > /dev/null 2>&1 || fail "bandit_install_failed"
  (cd "${home}" && clean_env "${home}" "${venv}/bin/python" -I -m pip check --isolated \
    --disable-pip-version-check) > /dev/null 2>&1 || fail "bandit_lock_incomplete"
  check_bandit "${venv}" "${home}"
}

# check_covered <covered.json> <real target> <out>: writes the checked list.
# Paths follow scan.yml's rule for a path Verifix can express, and must be
# regular files reached without a symlink.
check_covered() {
  local covered="$1" target="$2" out="$3" path
  jq -c -s '
    def bad_char:
      (explode | any(. < 32 or (. >= 127 and . <= 159) or (. >= 64976 and . <= 65007)
        or (. % 65536) >= 65534 or . == 65533))
      or test("\\p{Cf}|\\p{Zl}|\\p{Zp}");
    def good_path:
      type == "string" and utf8bytelength <= 1024 and endswith(".py")
      and (bad_char | not) and (contains("\\") | not)
      and (test("^[A-Za-z][A-Za-z0-9+.-]*:") | not)
      and (split("/") | all(. != "" and . != "." and . != ".."));
    if length == 1 and (.[0] | type == "array" and length > 0 and all(.[]; good_path)
      and length == (unique | length))
    then .[0] else error("covered") end
  ' 2> /dev/null < "${covered}" > "${out}" || fail "bandit_covered_list_invalid"
  while IFS= read -r path; do
    path="${target}/${path}"
    [[ -f "${path}" && "$(realpath -e -- "${path}" 2> /dev/null)" == "${path}" ]] \
      || fail "bandit_covered_file_invalid"
  done < <(jq -r '.[]' "${out}")
}

# run_bandit <venv> <ini> <work>: the engines.json arguments, on <work>/target.
# Prints Bandit's exit code if it is one Verifix accepts, or an error code.
# timeout gives 137 both when it had to kill the engine and when something else
# did, such as the kernel when memory runs out. Only the first takes at least
# the whole time limit.
run_bandit() {
  local venv="$1" ini="$2" work="$3" rc=0 start
  mkdir "${work}/cwd"
  start=${SECONDS}
  (
    cd "${work}/cwd" || exit 125
    ulimit -v "${BANDIT_MAX_MEMORY_KIB}" || exit 125
    ulimit -f "$((BANDIT_MAX_OUTPUT_BYTES / 1024))" || exit 125
    clean_env "${work}/home" timeout --kill-after=10 "${BANDIT_TIMEOUT_S}" \
      "${venv}/bin/python" -I "${venv}/bin/bandit" \
      -r -f json -q --ignore-nosec --ini "${ini}" "${work}/target"
  ) < /dev/null > "${work}/raw.json" 2> "${work}/stderr" || rc=$?
  case "${rc}" in
    0 | 1) echo "${rc}" ;;
    124) echo bandit_timeout ;;
    137) if (( SECONDS - start >= BANDIT_TIMEOUT_S )); then echo bandit_timeout; else echo bandit_killed; fi ;;
    *) echo bandit_crashed ;;
  esac
}

# check_stderr <file>: Bandit reports a check that raised only here, with exit
# 0 or 1 and nothing in errors. So any line is an error, except Python's own
# warnings about odd literals in the scanned source. A file at the size limit
# may have lost lines, so it is an error too.
check_stderr() {
  local rc=0 size
  size="$(stat -c %s "$1")" || return 1
  (( size < BANDIT_MAX_OUTPUT_BYTES )) || return 1
  LC_ALL=C grep -a -q -v -E \
    $'^(\\[warnings\\]\tWARNING\tinvalid (escape sequence|octal escape sequence|[a-z]+ literal).*)?$' "$1" || rc=$?
  [[ "${rc}" -eq 1 ]]
}

# check_output <raw> <root> <covered> <exit code>: prints ok or an error code.
# Bandit starts a file's metrics entry before it parses it, so an unparseable
# file is in both metrics and errors. Metrics alone do not mean scanned.
check_output() {
  local raw="$1" root="$2" covered="$3" rc="$4" size
  size="$(stat -c %s "${raw}")" || return 1
  if (( size == 0 || size >= BANDIT_MAX_OUTPUT_BYTES )); then
    echo bandit_output_invalid
    return
  fi
  jq -r -s --arg root "${root}/" --argjson rc "${rc}" --slurpfile covered "${covered}" '
    def whole($min): type == "number" and . == floor and . >= $min and . <= 2147483647;
    def good_result($metrics):
      type == "object"
      and (.filename | type == "string" and startswith($root))
      and (.filename as $f | $metrics | has($f))
      and (.test_id | type == "string" and test("\\AB[0-9]{3}\\z"))
      and (.line_number | whole(1))
      and (.issue_cwe | type == "object" and (. == {} or (.id | whole(1))));
    if length != 1 then "bandit_output_invalid" else .[0]
    | if type != "object" or (.results | type) != "array" or (.errors | type) != "array"
         or (.metrics | type) != "object" then "bandit_output_invalid"
      elif .metrics as $m | any(.results[]; good_result($m) | not) then "bandit_output_invalid"
      elif (.errors | length) > 0 then "bandit_file_skipped"
      elif ((.results | length) > 0) != ($rc == 1) then "bandit_exit_mismatch"
      elif .metrics as $m | any($covered[0][]; ($root + .) as $f | $m | has($f) | not) then "bandit_file_not_scanned"
      else "ok" end
    end
  ' "${raw}" 2> /dev/null || echo bandit_output_invalid
}

# read_limits <limits.json> <home>: prints the four limits on the skipped files,
# in the order check_listed takes them. The file must be a regular file with one
# JSON object that has exactly these keys, once each, and whole numbers from 1
# to the bound given here, which only catches a slip.
read_limits() {
  [[ -f "$1" && ! -L "$1" ]] || return 1
  (cd "$2" && clean_env "$2" "${SYSTEM_PYTHON}" -I -c '
import json, sys
bounds = {"skipped_files": 100000, "skipped_name_bytes": 65536,
          "skipped_total_bytes": 16777216, "skipped_seconds": 600}
def closed(pairs):
    if sorted(key for key, _ in pairs) != sorted(bounds):
        sys.exit(1)
    return dict(pairs)
with open(sys.argv[1], encoding="utf-8") as file:
    limits = json.loads(file.read(), object_pairs_hook=closed)
if type(limits) is not dict:
    sys.exit(1)
for key, bound in bounds.items():
    if type(limits[key]) is not int or not 1 <= limits[key] <= bound:
        sys.exit(1)
print(*(limits[key] for key in bounds))
' "$1") 2> /dev/null
}

# check_listed <raw> <root> <home> <files> <name bytes> <total bytes> <seconds>:
# fails unless Bandit listed every .py and .pyw file whose path it does not
# exclude. It says nothing about a file it could not reach, for example below a
# path that is too long. find walks with relative names, so it has no such
# limit. Names are compared as bytes. The excluded ones that Bandit did not list
# are no error: .github holds Python files in many ordinary repositories, and
# check_output refuses a covered one. find does not enter a directory named
# exactly .git: Git tracks no path with such a part.
#
# Prints the number of skipped files on the first line, then the finished log
# line of each, sorted by the bytes of the name before escaping. The scanned
# repository chooses the names, and GitHub reads commands from the log: "::" at
# the start of a line, "##[" anywhere in one. So only ASCII letters, digits and
# . _ - / stay as they are, and every other byte is written as \xHH. No command,
# line break or invisible character is left, and every name can be read back.
#
# The skipped files have four limits. A value at its limit passes:
#   files        how many there are.
#   name bytes   one repository-relative name, without "./", before escaping.
#   total bytes  all the log lines: SKIPPED_PREFIX, the escaped name and the
#                line feed of each.
#   seconds      wall time for all of this function's work.
# It stops at the first problem it meets. Exit codes: 0 with the whole list; 3
# over one of the first three limits; 124, from timeout, over the last; 137 if
# timeout had to kill the process 5 seconds later, or if something else killed
# it; anything else for a file that is not listed or for a failure of its own.
# Only the output of exit 0 may be used.
#
# find is a child of the Python process, so timeout ends both: it signals their
# process group. If that is enough, it returns 124 whatever they return. The
# handler makes Python kill find before it ends, in case find ignores the signal.
# It is set only after the JSON is read: a handler has to wait for that, and the
# default action does not.
check_listed() {
  (cd "$3" && clean_env "$3" timeout --kill-after=5 "$7" "${SYSTEM_PYTHON}" -I -c '
import json, os, signal, subprocess, sys
raw, root, find, files, name_bytes, total_bytes, prefix, *excluded = map(os.fsencode, sys.argv[1:])
files, name_bytes, total_bytes = int(files), int(name_bytes), int(total_bytes)
with open(raw, "rb") as file:
    listed = {os.fsencode(name) for name in json.load(file)["metrics"]}
plain = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-/"
def escape(name):
    return b"".join(b"%c" % byte if byte in plain else b"\\x%02x" % byte for byte in name)
skipped, total, rest = [], 0, b""
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
walk = subprocess.Popen(
    [find, ".", "-type", "d", "-name", ".git", "-prune", "-o",
     "(", "-name", "*.py", "-o", "-name", "*.pyw", ")", "!", "-xtype", "d", "-print0"],
    cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
try:
    while chunk := os.read(walk.stdout.fileno(), 65536):
        *names, rest = (rest + chunk).split(b"\0")
        for name in names:
            if root + name[1:] in listed:
                continue
            if not any(s in name for s in excluded):
                sys.exit(1)
            name = name[2:]
            if len(skipped) >= files or len(name) > name_bytes:
                sys.exit(3)
            line = prefix + escape(name) + b"\n"
            total += len(line)
            if total > total_bytes:
                sys.exit(3)
            skipped.append((name, line))
    if rest or walk.wait() != 0:
        sys.exit(1)
finally:
    walk.kill()
    walk.wait()
sys.stdout.buffer.write(b"%d\n" % len(skipped) + b"".join(line for _, line in sorted(skipped)))
' "$1" "$2" "${SYSTEM_FIND}" "$4" "$5" "$6" "${SKIPPED_PREFIX}" "${EXCLUDED[@]}") 2> /dev/null
}

# write_result <ok or error code> <raw> <root> <covered> <skipped> <out>: the
# interim document. <skipped> is the output of check_listed. It is refused if
# its count is not its number of lines, or if a line is not safe to print.
# With an error code, <raw> and <skipped> are not read: the run and every
# covered file have status error, and skipped_count is null.
write_result() {
  local code="$1" raw="$2" root="$3" covered="$4" skipped="$5" out="$6"
  if [[ "${code}" != "ok" ]]; then
    raw=/dev/null
    skipped=/dev/null
  fi
  jq -n -c --arg version "${BANDIT_VERSION}" --arg code "${code}" --arg root "${root}/" \
    --arg prefix "${SKIPPED_PREFIX}" --slurpfile covered "${covered}" --slurpfile raw "${raw}" \
    --rawfile skipped "${skipped}" '
    ($code == "ok") as $ok
    | ($skipped | split("\n")) as $lines
    | (($lines | length) - 2) as $count
    | if $ok then
        if ($raw | length) != 1 then error("raw")
        elif $count < 0 or $lines[-1] != "" or $lines[0] != ($count | tostring) then error("skipped")
        elif all($lines[1:-1][]; startswith($prefix)
          and (ltrimstr($prefix) | test("\\A[A-Za-z0-9._/\\\\-]+\\z"))) | not then error("skipped")
        else . end
      elif $code | test("\\Abandit_[a-z_]+\\z") | not then error("code")
      else . end
    | (if $ok then $raw[0].results else [] end
        | map({path: (.filename | ltrimstr($root)),
               result: {check_id: .test_id, cwe: (.issue_cwe.id // null), line: .line_number}})
        | group_by(.path) | map({key: .[0].path, value: (map(.result) | unique_by([.line, .check_id, .cwe]))})
        | from_entries) as $by_path
    | {engine: "bandit", engine_version: $version, run_status: (if $ok then "ok" else "error" end),
       error_code: (if $ok then null else $code end),
       files: ($covered[0] | sort | map({path: ., status: (if $ok then "scanned" else "error" end),
                                         results: ($by_path[.] // [])})),
       skipped_count: (if $ok then $count else null end)}
  ' > "${out}" 2> /dev/null
}

# walk_target <find arguments...>: find, with a time limit. Standard input is
# /dev/null, as it is for the engine, so a link to /dev/stdin looks the same.
walk_target() {
  timeout --kill-after=5 "${BANDIT_WALK_TIMEOUT_S}" find "$@" < /dev/null
}

# check_walk <exit code of walk_target>: a walk that did not end by itself
# without an error has not seen the whole target, so the target is refused.
check_walk() {
  case "$1" in
    0) ;;
    124) fail "bandit_target_timeout" ;;
    *) fail "bandit_target_unreadable" ;;
  esac
}

# check_links <links> <root> <home> <seconds>: fails unless every link in <links>
# leads to a file of the repository. <links> has the names of the links named like
# Python, relative to <root> and NUL-terminated. Two kinds of link are not files
# to scan, so they always pass: one whose path Bandit excludes, and one to a
# directory. The end of a chain counts, and a link that leads to no file is
# refused too. No link is opened here.
#
# Exit codes: 0 if they all do; 3 if one leads out of <root>, into a directory
# named .git, or nowhere; 137 over the time limit, or if something else killed it;
# anything else for a failure of its own. Prints nothing.
check_links() {
  (cd "$3" && clean_env "$3" timeout -s KILL "$4" "${SYSTEM_PYTHON}" -I -c '
import os, sys
links, root, *excluded = map(os.fsencode, sys.argv[1:])
with open(links, "rb") as file:
    *names, rest = file.read().split(b"\0")
if rest:
    sys.exit(1)
for name in names:
    path = root + b"/" + name
    if any(s in name for s in excluded) or os.path.isdir(path):
        continue
    try:
        end = os.path.realpath(path, strict=True)
    except OSError:
        sys.exit(3)
    if not end.startswith(root + b"/") or b".git" in end[len(root):].split(b"/"):
        sys.exit(3)
' "$1" "$2" "${EXCLUDED[@]}") > /dev/null 2>&1
}

# verify_target <venv> <ini> <target> <covered.json> <out.json> <work> <limits.json>
verify_target() {
  local venv="$1" ini="$2" target="$3" covered="$4" out="$5" work="$6" real special code rc limits summary
  local start left links=ok
  limits="$(read_limits "$7" "${work}/home")" || fail "bandit_limits_invalid"
  read -r -a limits <<< "${limits}"
  [[ ! -e "${out}" && ! -L "${out}" && ! -e "${out}.part" && ! -L "${out}.part" ]] || fail "bandit_output_exists"
  real="$(realpath -e -- "${target}" 2> /dev/null)" || fail "bandit_target_invalid"
  [[ -d "${real}" && "${work}/" != "${real%/}/"* ]] || fail "bandit_target_invalid"
  check_covered "${covered}" "${real}" "${work}/covered.json"
  check_bandit "${venv}" "${work}/home"
  # Bandit skips a directory it cannot list without an error. This walk enters
  # every directory, and lists the links named like Python for check_links, which
  # gets what is left of the time of the walk, and at least a second.
  start=${SECONDS}
  rc=0
  { LC_ALL=C walk_target "${real}" -type l \( -name '*.py' -o -name '*.pyw' \) -printf '%P\0' > "${work}/links"; } \
    2> /dev/null || rc=$?
  check_walk "${rc}"
  left=$((BANDIT_WALK_TIMEOUT_S - (SECONDS - start)))
  if (( left < 1 )); then left=1; fi
  rc=0
  { check_links "${work}/links" "${real}" "${work}/home" "${left}"; } 2> /dev/null || rc=$?
  case "${rc}" in
    3) links=refused ;;
    137) fail "bandit_target_timeout" ;;
    *) check_walk "${rc}" ;;
  esac
  # A device, FIFO or socket, or a link to one, may never end when read.
  rc=0
  { special="$(walk_target "${real}" \( -name '*.py' -o -name '*.pyw' \) -xtype b,c,p,s -printf x -quit)"; } \
    2> /dev/null || rc=$?
  # find fails on a link that leads to itself. If check_links refused a link, the
  # run is an error with a code already, so this walk need not succeed.
  [[ "${links}" != "ok" ]] || check_walk "${rc}"
  # Bandit applies its excluded strings to the part of the path above the
  # target too: all of /work/user.github.io, for example. This link gives it a
  # path without them. A covered file whose own path has one is not scanned,
  # which is an error.
  ln -s -- "${real}" "${work}/target"

  if [[ -n "${special}" ]]; then
    code=bandit_special_file
  elif [[ "${links}" != "ok" ]]; then
    code=bandit_file_skipped
  else
    rc="$(run_bandit "${venv}" "${ini}" "${work}")"
    if [[ "${rc}" != "0" && "${rc}" != "1" ]]; then
      code="${rc}"
    elif ! check_stderr "${work}/stderr"; then
      code=bandit_internal_error
    else
      code="$(check_output "${work}/raw.json" "${work}/target" "${work}/covered.json" "${rc}")" || code=bandit_output_invalid
      if [[ "${code}" == "ok" ]]; then
        rc=0
        # If the subshell in check_listed is killed, this shell itself says so,
        # with the text of the script.
        { check_listed "${work}/raw.json" "${work}/target" "${work}/home" "${limits[@]}" > "${work}/skipped.txt"; } 2> /dev/null || rc=$?
        case "${rc}" in
          0) ;;
          3 | 124) code=bandit_skipped_limit ;;
          *) code=bandit_file_not_scanned ;;
        esac
      fi
    fi
  fi
  write_result "${code}" "${work}/raw.json" "${work}/target" "${work}/covered.json" "${work}/skipped.txt" \
    "${work}/result.json" || fail "bandit_result_failed"
  # Next to <out.json>, so on the same file system: the rename is one step.
  # Something may be there since the first check. noclobber refuses a file and a
  # link, but would open a device or a FIFO. The exit trap deletes ${staged}, so
  # it is set only once the redirection has created the file.
  [[ ! -e "${out}.part" || -f "${out}.part" ]] || fail "bandit_result_failed"
  set -C
  { { staged="${out}.part"; cat -- "${work}/result.json"; } > "${out}.part"; } 2> /dev/null || fail "bandit_result_failed"
  set +C
  if [[ "${code}" != "ok" ]]; then
    mv -T -- "${staged}" "${out}" 2> /dev/null || fail "bandit_result_failed"
    staged=""
    fail "${code}"
  fi
  summary="$(jq -r '"\(.files | length) covered files, \([.files[].results[]] | length) results, \(.skipped_count) skipped files"' \
    "${staged}" 2> /dev/null)" || fail "bandit_result_failed"
  # tail copies the finished lines of check_listed, after the count. The log is
  # the only place that names these files, so without it there is no result. A
  # reader that has gone away is then an error like any other, not a signal.
  trap '' PIPE
  { tail -n +2 -- "${work}/skipped.txt" && echo "verifix: bandit ${BANDIT_VERSION}: ${summary}"; } 2> /dev/null \
    || fail "bandit_result_failed"
  # Before the rename, so that nothing is left to do after it. If this fails, the
  # exit trap tries again.
  rm -rf -- "${work}" 2> /dev/null || true
  # From here TERM, INT and HUP, the signals a cancelled job may send, no longer
  # end the script. Others still can, also just after the rename, so the caller
  # must still require exit 0, and must open only the exact final name.
  trap '' TERM INT HUP
  mv -T -- "${staged}" "${out}" 2> /dev/null || fail "bandit_result_failed"
  staged=""
}

# ---- verifix: main ----
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check_temp
RUNNER_TEMP="$(realpath -e -- "${RUNNER_TEMP}")"
venv="${RUNNER_TEMP}/verifix-bandit"
# Digits only: a random name could contain a string Bandit excludes.
work="${RUNNER_TEMP}/verifix-bandit-work.$$"
mkdir -m 0700 -- "${work}" 2> /dev/null || fail "bandit_temp_invalid"
# Set by verify_target while a .part file that it created is there. The trap also
# runs on a signal. A cleanup that fails does not change the exit code.
staged=""
trap '{ rm -rf -- "${work}" || true; [[ -z "${staged}" ]] || rm -f -- "${staged}" || true; } 2> /dev/null' EXIT
mkdir "${work}/home"
case "${1:-} $#" in
  "install 1" | "install 2")
    BANDIT_INSTALL_TIMEOUT_S="$(lower_limit "${BANDIT_INSTALL_TIMEOUT_S}" "${@:2}")" || fail "bandit_usage"
    [[ ! -e "${venv}" && ! -L "${venv}" ]] || fail "bandit_venv_exists"
    # A failed install leaves nothing behind for a later run to pick up.
    trap 'rm -rf -- "${work}" "${venv}"' EXIT
    install_bandit "${SYSTEM_PYTHON}" "${here}/../../requirements/bandit-1.9.4.lock.txt" "${venv}" "${work}/home"
    trap 'rm -rf -- "${work}"' EXIT
    echo "verifix: bandit ${BANDIT_VERSION} installed from the hash-locked file"
    ;;
  "run 4" | "run 5")
    BANDIT_TIMEOUT_S="$(lower_limit "${BANDIT_TIMEOUT_S}" "${@:5}")" || fail "bandit_usage"
    verify_target "${venv}" "${here}/bandit.ini" "$2" "$3" "$4" "${work}" "${here}/../limits.json"
    ;;
  *) fail "bandit_usage" ;;
esac
