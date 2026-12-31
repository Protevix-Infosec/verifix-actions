#!/usr/bin/env bash
# Tests of verify/regression/: junit.py with files made here, and regression.sh
# with a stand-in for sandbox.sh. No test and no install really runs here:
# tests/regression.sh does that in the real sandbox. Needs bash, jq, coreutils
# and /usr/bin/python3; no root, no systemd and no network.
# tests/verify-unit.sh runs this file.
#
# Usage: bash tests/regression-unit.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
export LC_ALL=C

# ---------------------------------------------------------------- junit.py
J="${T}/junit"
mkdir "${J}"
junit() { timeout 60 /usr/bin/python3 -I -B "${repo}/verify/regression/junit.py" "$@"; }
# suite <tests> <failures> <errors> <skipped> <test cases>: a file as pytest writes it.
suite() {
  printf '<?xml version="1.0" encoding="utf-8"?><testsuites name="pytest tests"><testsuite name="pytest" errors="%s" failures="%s" skipped="%s" tests="%s" time="0.1">%s</testsuite></testsuites>' \
    "$3" "$2" "$4" "$1" "$5"
}
# tc <class name> <name> [failure, error or skipped]
tc() {
  if [[ $# -eq 2 ]]; then printf '<testcase classname="%s" name="%s" time="0"/>' "$1" "$2"; return; fi
  printf '<testcase classname="%s" name="%s" time="0"><%s message="VFXCANARY">VFXCANARY</%s></testcase>' "$1" "$2" "$3" "$3"
}
# reads <name> <expected line>: what read says about ${J}/x.xml.
reads() { check "read: $1" test "$(junit read "${J}/x.xml" 2>&1)" == "$2"; }

echo "# junit.py read"
suite 3 0 0 1 "$(tc t.a one)$(tc t.a two)$(tc t.a three skipped)" > "${J}/x.xml"
reads "green" "2 0 1 green"
suite 4 1 1 1 "$(tc t.a one)$(tc t.a two failure)$(tc t.a three error)$(tc t.a four skipped)" > "${J}/x.xml"
reads "a failure and an error" "1 2 1 failures"
suite 1 0 1 0 "$(tc "" tests.test_a error)" > "${J}/x.xml"
reads "a file that cannot be imported" "0 1 0 failures"
suite 0 0 0 0 "" > "${J}/x.xml"
reads "no tests" "0 0 0 empty"
suite 2 0 0 2 "$(tc t.a one skipped)$(tc t.a two skipped)" > "${J}/x.xml"
reads "all skipped" "0 0 2 empty"
suite 1000000 0 0 0 "$(tc t.a one)" > "${J}/x.xml"
reads "the highest count" "1000000 0 0 green"
suite 1000001 0 0 0 "$(tc t.a one)" > "${J}/x.xml"
reads "a count over the limit" "null 0 0 invalid"
suite 1 1 1 0 "$(tc t.a one failure)$(tc t.a one error)" > "${J}/x.xml"
reads "a test that fails in the call and in the teardown" "null 2 0 failures"
suite x 1 0 0 "$(tc t.a one failure)" > "${J}/x.xml"
reads "a failure, and no number of tests" "null 1 0 failures"
suite 1 1 1 0 "$(tc t.a one)" > "${J}/x.xml"
reads "failures without a failed test, and no number of passed ones" "null 2 0 invalid"
suite 2 1 0 x "$(tc t.a one failure)" > "${J}/x.xml"
reads "a failure, and no number of skipped tests" "null 1 null invalid"
suite 2 1 0 1 '<testcase classname="t.a" name="one"><failure/><skipped/></testcase>' > "${J}/x.xml"
reads "a failed test stays failed if it is also skipped" "0 1 1 failures"
suite 1 0 0 2 "$(tc t.a one)" > "${J}/x.xml"
reads "fewer than no test passed" "null 0 2 invalid"
for bad in "" x -1 1.5 +1 " 1" 0x1 9999999999 '&#1633;'; do
  suite 3 "${bad}" 0 0 "$(tc t.a one)" > "${J}/x.xml"
  reads "failures=\"${bad}\"" "null null 0 invalid"
done
suite 2 0 0 0 "$(tc t.a one)$(tc t.a two failure)" > "${J}/x.xml"
reads "a failed test that is not in the counts" "2 0 0 invalid"
suite 2 1 0 0 "$(tc t.a one)$(tc t.a two)" > "${J}/x.xml"
reads "a failure in the counts without a failed test" "1 1 0 invalid"
suite 5 0 0 0 "" > "${J}/x.xml"
reads "passed tests in the counts without a test" "5 0 0 invalid"
printf '<testsuite tests="1" failures="0" errors="0" skipped="0">%s</testsuite>' "$(tc t.a one)" > "${J}/x.xml"
reads "a suite as the root" "1 0 0 green"
one="$(suite 1 0 0 0 "$(tc t.a one)")"
part="${one#*pytest tests\">}"
part="${part%</testsuites>}"
printf '<testsuites>%s%s</testsuites>' "${part}" "${part}" > "${J}/x.xml"
reads "two suites are added up" "2 0 0 green"
# invalid <name> <text>
invalid() { printf '%s' "$2" > "${J}/x.xml"; reads "$1" "null null null invalid"; }
invalid "an empty file" ""
invalid "not XML" "VFXCANARY"
invalid "cut off" "${one%</testsuites>}"
invalid "text after the end" "${one}x"
invalid "another root" "<html>${part}</html>"
invalid "a suite in a suite" "<testsuites><testsuite tests=\"1\" failures=\"0\" errors=\"0\" skipped=\"0\">${part}</testsuite></testsuites>"
invalid "a test outside a suite" "<testsuites>$(tc t.a one)</testsuites>"
invalid "a test in a test" "$(suite 1 0 0 0 "<testcase classname=\"a\" name=\"b\">$(tc t.a one)</testcase>")"
invalid "a test without a class name" "$(suite 1 0 0 0 '<testcase name="b"/>')"
invalid "a test without a name" "$(suite 1 0 0 0 '<testcase classname="b"/>')"
invalid "a document type" "<!DOCTYPE testsuites>${part}"
invalid "an entity" "<!DOCTYPE t [<!ENTITY a \"b\">]>${part}"
invalid "an external entity" "<!DOCTYPE t [<!ENTITY a SYSTEM \"file:///etc/passwd\">]><testsuites>&a;</testsuites>"
printf '<?xml version="1.0" encoding="iso-8859-1"?>%s' "${part/t.a/t.\\351}" | sed 's/\\351/\xe9/' > "${J}/x.xml"
reads "bytes that are not UTF-8, in a file that names another encoding" "null null null invalid"
long="$(head -c 4096 /dev/zero | tr '\0' .)"
suite 1 0 0 0 "$(tc "${long}" "${long}")" > "${J}/x.xml"
reads "a class name of 4096 characters" "1 0 0 green"
suite 1 0 0 0 "$(tc "${long//./é}" one)" > "${J}/x.xml"
reads "a class name of 4096 characters with two bytes" "1 0 0 green"
invalid "a class name of 4097 characters" "$(suite 1 0 0 0 "$(tc "${long}." one)")"
suite 1 0 0 0 "$(tc t.a "one[${long}${long}]")" > "${J}/x.xml"
reads "a name with a long parameter" "1 0 0 green"
rm "${J}/x.xml"
reads "no file" "null null null invalid"

echo "# junit.py compare"
# compare <name> <expected> <cases of run 1> <of run 2> <of run 3>: each run is
# "<tests> <failures> <errors> <skipped> <test cases>".
compare() {
  local i args
  for i in 1 2 3; do
    args="${*:i+2:1}"
    # shellcheck disable=SC2046 # the four numbers.
    suite $(cut -d ' ' -f 1-4 <<< "${args}") "$(cut -d ' ' -f 5- <<< "${args}")" > "${J}/$i.xml"
  done
  check "compare: $1: $2" test "$(junit compare "${J}/1.xml" "${J}/2.xml" "${J}/3.xml" 2>&1)" == "$2"
}
red="2 1 0 0 $(tc t.a one failure)$(tc t.a two)"
green="2 0 0 0 $(tc t.a one)$(tc t.a two)"
compare "the same test" failed "${red}" "${green}" "${red}"
compare "an error in run 3" failed "${red}" "${green}" "2 0 1 0 $(tc t.a one error)$(tc t.a two)"
compare "another test in run 3" flaky "${red}" "${green}" "2 1 0 0 $(tc t.a one)$(tc t.a two failure)"
compare "the test is missing in run 2" flaky "${red}" "1 0 0 0 $(tc t.a two)" "${red}"
compare "the test was skipped in run 2" flaky "${red}" "2 0 0 1 $(tc t.a one skipped)$(tc t.a two)" "${red}"
compare "the same name in another class" flaky "${red}" "2 0 0 0 $(tc t.b one)$(tc t.a two)" "${red}"
compare "a pair twice, both passed in run 2" failed "${red}" "3 0 0 0 $(tc t.a one)$(tc t.a one)$(tc t.a two)" "${red}"
compare "a pair twice, one skipped in run 2" flaky "${red}" "3 0 0 1 $(tc t.a one)$(tc t.a one skipped)$(tc t.a two)" "${red}"
compare "a pair twice, one of them failed in runs 1 and 3" failed "2 1 0 0 $(tc t.a one)$(tc t.a one failure)" "${green}" \
  "2 1 0 0 $(tc t.a one failure)$(tc t.a one)"
broken="2 0 1 0 $(tc "" tests.test_a error)$(tc tests.test_b two)"
whole="3 0 0 0 $(tc tests.test_a one)$(tc tests.test_a.TestX three)$(tc tests.test_b two)"
compare "a file that cannot be imported" failed "${broken}" "${whole}" "${broken}"
compare "a file that cannot be imported, with its tests in a class" failed "${broken}" \
  "2 0 0 0 $(tc tests.test_a.TestX three)$(tc tests.test_b two)" "${broken}"
compare "a file that cannot be imported, with no test in a class" failed "${broken}" \
  "2 0 0 0 $(tc tests.test_a one)$(tc tests.test_b two)" "${broken}"
compare "a test with a long parameter" failed "1 1 0 0 $(tc t.a "one[${long}${long}]" failure)" \
  "1 0 0 0 $(tc t.a "one[${long}${long}]")" "1 1 0 0 $(tc t.a "one[${long}${long}]" failure)"
compare "a long parameter with another end" flaky "1 1 0 0 $(tc t.a "one[${long}${long}]" failure)" \
  "1 0 0 0 $(tc t.a "one[${long}${long}]")" "1 1 0 0 $(tc t.a "one[${long}${long}.]" failure)"
compare "a file with a longer name does not count" flaky "${broken}" "2 0 0 0 $(tc tests.test_ab one)$(tc tests.test_b two)" "${broken}"
compare "no test of that file in run 2" flaky "${broken}" "1 0 0 0 $(tc tests.test_b two)" "${broken}"
compare "its tests were skipped in run 2" flaky "${broken}" "2 0 0 1 $(tc tests.test_a one skipped)$(tc tests.test_b two)" "${broken}"
compare "the file could be imported in run 3" flaky "${broken}" "${whole}" "3 1 0 0 $(tc tests.test_a one)$(tc tests.test_a.TestX three)$(tc tests.test_b two failure)"
both="2 2 0 0 $(tc t.a one failure)$(tc t.a two failure)"
compare "two tests" failed "${both}" "${green}" "${both}"
twice="1 1 1 0 $(tc t.a one failure)$(tc t.a one error)"
compare "a test that fails in the call and in the teardown" failed "${twice}" "1 0 0 0 $(tc t.a one)" "${twice}"
# The class of a test can have the name of the broken file. If the test was there in
# run 1 or run 3, it is of another file.
other="2 0 1 0 $(tc "" tests.test_a error)$(tc tests.test_a one)"
fixed="2 0 0 0 $(tc tests.test_a one)$(tc tests.test_b two)"
compare "a file that cannot be imported, its only test was in both red runs" flaky "${other}" "${fixed}" "${other}"
compare "a file that cannot be imported, its only test was in run 1" flaky "${other}" "${fixed}" "${broken}"
compare "a file that cannot be imported, its only test was in run 3" flaky "${broken}" "${fixed}" "${other}"
compare "an error without any name" flaky "1 0 1 0 $(tc "" "" error)" "1 0 0 0 $(tc "" one)" "1 0 1 0 $(tc "" "" error)"
compare "run 1 is green" setup_error "${green}" "${green}" "${red}"
compare "run 3 is green" setup_error "${red}" "${green}" "${green}"
compare "run 2 is red" setup_error "${red}" "${red}" "${red}"
compare "run 1 has contradictory counts" setup_error "2 0 0 0 $(tc t.a one failure)$(tc t.a two)" "${green}" "${red}"
for i in 1 2 3; do
  compare "(control)" failed "${red}" "${green}" "${red}"
  rm "${J}/$i.xml"
  check "compare: no file of run $i: setup_error" test "$(junit compare "${J}/1.xml" "${J}/2.xml" "${J}/3.xml" 2>&1)" == "setup_error"
done

echo "# junit.py take"
# takes <name> <exit code> <limit>: of ${J}/t.
takes() {
  local rc=0
  junit take "${J}/t" "$3" > "${J}/got" 2> "${J}/err" || rc=$?
  check "take: $1: exit $2" test "${rc}:$(cat "${J}/err")" == "$2:"
}
printf 'VFX\0\n' > "${J}/t"
takes "a file of exactly the limit" 0 5
check "take: the bytes are the same" cmp "${J}/t" "${J}/got"
takes "one byte more" 3 4
check "take: one byte more: nothing is written" test ! -s "${J}/got"
truncate -s 100G "${J}/t"
takes "a very large sparse file" 3 8388608
rm "${J}/t"
takes "no file" 4 5
echo x > "${J}/u"
ln -s u "${J}/t"
takes "a link" 4 5
rm "${J}/t"
ln "${J}/u" "${J}/t"
takes "a file with two names" 4 5
rm "${J}/t"
mkfifo "${J}/t"
takes "a FIFO" 4 5
rm "${J}/t"
mkdir "${J}/t"
takes "a folder" 4 5
for args in "" "take x" "take x 0" "take x 1x" "read" "compare a b" "read a b" "other a"; do
  # shellcheck disable=SC2086 # split on purpose.
  check "junit.py '${args}': exit 1, and no output" test "$(junit ${args} 2>&1; echo "$?")" == "1"
done

# ---------------------------------------------------------- regression.sh
split_step "${repo}/verify/regression/regression.sh" "${T}/lib" "${T}/main" || exit 1

echo "# classify"
# class <expected> <how it ended> <capped> <verdict> <limits>
class() { check "classify: '$2' '$3' '$4' '$5': $1" test "$(bash -c 'source "$1"; classify "${@:2}"' _ "${T}/lib" "${@:2}")" == "$1"; }
class green "success 0" "" green clear
class green "success 0" "" green reached
class no_tests "success 0" "" empty clear
for verdict in failures invalid ""; do class setup_error "success 0" "" "${verdict}" clear; done
class output_capped "success 0" yes green clear
class output_capped "exit-code 1" "" large clear
class output_capped "exit-code 5" yes empty reached
for verdict in green failures empty invalid; do
  class no_tests "exit-code 5" "" "${verdict}" reached
  class timeout "timeout KILL" yes "${verdict}" reached
  class setup_error "oom-kill KILL" yes "${verdict}" clear
  for reason in "exit-code 1" "exit-code 2" "exit-code 255" "signal SEGV" "core-dump ABRT" "success TERM"; do
    class red "${reason}" "" "${verdict}" clear
    class setup_error "${reason}" "" "${verdict}" reached
  done
  for reason in "" "success" "success 1" "success 00" "exit-code" "exit-code 0" "resources 1" "start-limit-hit 0" "watchdog ABRT" $'success 0\nsuccess 0'; do
    class setup_error "${reason}" "" "${verdict}" clear
  done
done

# The whole script, with a stand-in for sandbox.sh. as_root runs the command
# without root: owners cannot be set here, and are only noted.
n=0
fresh() {
  n=$((n + 1))
  D="${T}/$n"
  S="${D}/plan"
  mkdir -p "${D}/verify/regression" "${D}/verify/sandbox" "${D}/rt" "${D}/vfx/run/work" "${D}/vfx/res" "${S}" \
    "${D}/cache/3.12.4/x64/bin" "${D}/cache/3.12.13/x64/bin" "${D}/cache/3.12.99/x64/bin" "${D}/cache/3.11.9/x64/bin" \
    "${D}/original/app/.git" "${D}/original/.git"
  touch "${D}/cache/3.12.4/x64.complete" "${D}/cache/3.12.13/x64.complete" "${D}/cache/3.11.9/x64.complete"
  for file in "${D}"/cache/3.12.*/x64/bin/python3.12 "${D}/cache/3.11.9/x64/bin/python3.11"; do
    file="${file/\*/4}"
    printf '#!/bin/sh\n' > "${file}"
    chmod 755 "${file}"
  done
  for file in 13 99; do cp "${D}/cache/3.12.4/x64/bin/python3.12" "${D}/cache/3.12.${file}/x64/bin/"; done
  printf 'flask\n' > "${D}/original/requirements.txt"
  echo old > "${D}/original/app/db.py"
  echo same > "${D}/original/app/run.py"
  ln -s /etc/passwd "${D}/original/link"
  cp -R -P "${D}/original" "${D}/patched"
  echo new > "${D}/patched/app/db.py"
  echo '["app/db.py","app/run.py"]' > "${D}/covered.json"
  echo "max 7" | tee "${D}/pids" > "${D}/pids.local"
  printf 'proc /proc proc rw,nosuid 0 0\ncgroup2 /sys/fs/cgroup cgroup2 rw,nosuid,nsdelegate 0 0\n' > "${D}/mounts"
  printf 'populated 0\nfrozen 0\n' > "${D}/events"
  cp "${repo}/verify/regression/junit.py" "${D}/verify/regression/"
  cp "${repo}/verify/sandbox/limits.json" "${D}/verify/sandbox/"
  # shellcheck disable=SC2016 # the variables of the script.
  {
    cat "${T}/lib"
    printf 'W=%q TOOL_CACHE=%q COUNTER=%q SLICE_EVENTS=%q MOUNTS=%q\n' "${D}/vfx" "${D}/cache" "${D}/pids" "${D}/events" "${D}/mounts"
    printf 'export D=%q S=%q\n' "${D}" "${S}"
    echo 'as_root() {
      local args=("$@")
      if [[ "$1" == timeout ]]; then echo "$3" >> "${D}/times"; args=("${@:4}"); fi
      if [[ -e "${S}/fail" && "${args[*]}" == *"$(cat "${S}/fail")"* ]]; then return "$(cat "${S}/fail.code" 2> /dev/null || echo 1)"; fi
      case "${args[0]}" in
        systemctl) echo "${args[*]}" >> "${D}/calls"; return 0 ;;
        chown) echo "${args[*]:1:3}" >> "${D}/owners"; return 0 ;;
        install) args=(install "${args[@]:1:1}" "${args[@]:6}") ;;
      esac
      "${args[@]}" 2> /dev/null
    }'
    if [[ -n "${1:-}" ]]; then echo "$1"; fi
    echo '# ---- verifix: main ----'
    cat "${T}/main"
  } > "${D}/verify/regression/regression.sh"
  # What sandbox.sh does here: a file in the plan for each call. <name>.start is
  # its exit code, <name>.result what systemd says, <name>.xml the JUnit file and
  # <name>.do a script that runs in work/.
  cat > "${D}/verify/sandbox/sandbox.sh" << 'EOF'
#!/bin/bash
echo "$*" | head -n 1 | cut -d ' ' -f 1-7 >> "${D}/calls"
work="${D}/vfx/run/work"
case "$1" in
  recheck)
    cat "${S}/recheck" 2> /dev/null
    exit "$(cat "${S}/recheck.code" 2> /dev/null || echo 0)" ;;
  result) cat "${D}/vfx/res/$2" ;;
  run)
    code="$(cat "${S}/$2.start" 2> /dev/null || echo 0)"
    if [[ "${code}" -ne 0 ]]; then
      [[ ! -e "${S}/$2.ran" ]] || touch "${D}/vfx/res/.ran"
      exit "${code}"
    fi
    touch "${D}/vfx/res/.ran"
    cat >> "${D}/stdin"
    ls -A "${work}" | paste -sd ' ' > "${D}/$2.work"
    ls -A "${work}/tree" | paste -sd ' ' > "${D}/$2.tree"
    cp "${work}/tree/app/db.py" "${D}/$2.db"
    printf '%s\n' "${@:4}" > "${D}/$2.argv"
    if [[ "$2" == install ]]; then mkdir -p "${work}/venv/lib/python3.12/site-packages" "${work}/venv/lib/python3.11/site-packages"; fi
    [[ ! -e "${S}/$2.xml" ]] || cp "${S}/$2.xml" "${work}/junit.xml"
    if [[ -e "${S}/$2.do" ]]; then (cd "${work}" && bash "${S}/$2.do"); fi
    cat "${S}/$2.result" 2> /dev/null > "${D}/vfx/res/$2" || echo "success 0" > "${D}/vfx/res/$2" ;;
esac
EOF
}
# plan <run> <red, green or a result> [test cases in the form of compare]
plan() {
  local line="${3:-}"
  case "$2" in
    red) echo "exit-code 1" > "${S}/$1.result"; line="${line:-${red}}" ;;
    green) echo "success 0" > "${S}/$1.result"; line="${line:-${green}}" ;;
    *) echo "$2" > "${S}/$1.result" ;;
  esac
  if [[ -n "${line}" ]]; then
    # shellcheck disable=SC2046 # the four numbers.
    suite $(cut -d ' ' -f 1-4 <<< "${line}") "$(cut -d ' ' -f 5- <<< "${line}")" > "${S}/$1.xml"
  fi
}
# go [seconds left] [profile]: runs the script, with a narrow umask and something on
# standard input. RC, and OUT with the result. END is another end of the job.
END=""
go() {
  local up
  read -r up _ < /proc/uptime
  RC=0
  (umask 077 && RUNNER_TEMP="${D}/rt" timeout 100 bash "${D}/verify/regression/regression.sh" "${D}/original" "${D}/patched" \
    "${D}/covered.json" "${2:-python-3.12}" "${D}/out.json" "${END:-$((${up%%.*} + ${1:-1000}))}" <<< VFXCANARY) \
    > "${D}/log" 2> "${D}/stderr" || RC=$?
  OUT="$(cat "${D}/out.json" 2> /dev/null)"
}
# gives <name> <status> [passed failed skipped] [calls of run]: exit 0, exactly
# this object, nothing left over and only fixed lines in the log.
gives() {
  local counts="${3:-null null null}" want
  # shellcheck disable=SC2086 # three values.
  want="$(printf '{"status":"%s","passed":%s,"failed":%s,"skipped":%s}' "$2" ${counts})"
  if [[ "${RC}:${OUT}" == "0:${want}" ]]; then pass "$1: $2"; else
    flunk "$1 (exit ${RC}, got ${OUT}, wanted ${want})"
    sed 's/^/#   /' "${D}/log" "${D}/stderr"
  fi
  if [[ -n "${4:-}" ]]; then
    check "$1: these ran: $4" test "$(sed -n 's/^run \([a-z0-9]*\) .*/\1/p' "${D}/calls" 2> /dev/null | paste -sd ' ')" == "${4/none/}"
  fi
  check "$1: the log is clean, and nothing is left" bash -c \
    '[[ ! -s "$1/stderr" && -z "$(ls -A "$1/rt")" && ! -e "$1/out.json.part" ]] && ! grep -qvE "^verifix: [a-z0-9_,: ]+$" "$1/log"' _ "${D}"
}

echo "# The sequence of runs"
fresh
go
gives "run 1 leaves no JUnit file" setup_error "" "install run1"
fresh
plan run1 green
# shellcheck disable=SC2016 # the variable of the stand-in.
echo 'ls -A "${D}"/rt/* > "${D}/seen"' > "${S}/run1.do"
go
gives "run 1 green" passed "2 0 0" "install run1"
check "the files of the search are gone before run 1" test -e "${D}/seen" -a ! -s "${D}/seen"
check "the commands get no input" test -e "${D}/stdin" -a ! -s "${D}/stdin"
check "the mode of the result does not depend on the umask" test "$(stat -c %a "${D}/out.json")" == 644
check "the calls, in this order" test "$(cut -d ' ' -f 1,2 "${D}/calls" | paste -sd ,)" == \
  "systemctl start,recheck,run install,result install,run run1,result run1"
check "the install gets the newest complete Python and the file" test "$(tail -n 3 "${D}/install.argv" | paste -sd ' ')" == \
  "${D}/cache/3.12.13/x64/bin/python3.12 -r requirements.txt"
check "the work folder of the install is new" test "$(cat "${D}/install.work")" == "tmp tree"
check "the work folder of a run also has the environment" test "$(cat "${D}/run1.work")" == "tmp tree venv"
check "the copy has every file but .git" test "$(cat "${D}/run1.tree")" == "app link requirements.txt"
check "the install and run 1 have the patched tree" test "$(cat "${D}/install.db" "${D}/run1.db" | paste -sd ' ')" == "new new"
check "the environment is given to root, the trees to the sandbox user" test "$(sort -u "${D}/owners" | paste -sd ,)" == \
  "-R -h root:root,-R -h vfxtest:vfxtest"
seconds="$(sed -n 's/^run [a-z0-9]* \([0-9]*\) .*/\1/p' "${D}/calls" | paste -sd ' ')"
check "the commands get the limits, less 10 seconds" bash -c '(( $1 <= 290 && $1 > 280 && $2 <= 190 && $2 > 180 ))' _ ${seconds}
fresh
plan run1 red
plan run2 red
go
gives "run 1 red, run 2 red" baseline_failed "1 1 0" "install run1 run2"
check "run 2 has the original tree" test "$(cat "${D}/run2.db")" == "old"
fresh
plan run1 red
plan run2 green
plan run3 green
go
gives "red, green, green" flaky "1 1 0" "install run1 run2 run3"
check "run 3 has the patched tree" test "$(cat "${D}/run3.db")" == "new"
fresh
plan run1 red
plan run2 green
plan run3 red
go
gives "red, green, red, the same test" failed "1 1 0" "install run1 run2 run3"
fresh
plan run1 red "${twice}"
plan run2 green
plan run3 red "${twice}"
go
gives "red, green, red, and passed is null" failed "null 2 0" "install run1 run2 run3"
fresh
plan run1 red
plan run2 green
plan run3 red "2 1 0 0 $(tc t.a one)$(tc t.a two failure)"
go
gives "red, green, red, another test" flaky "1 1 0" "install run1 run2 run3"
for run in run1 run3; do
  fresh
  plan run1 red
  plan run2 green
  plan run3 red
  rm "${S}/${run}.xml"
  go
  counts="1 1 0"
  [[ "${run}" == run3 ]] || counts=""
  gives "red, green, red, ${run} without a JUnit file" setup_error "${counts}" "install run1 run2 run3"
  fresh
  plan run1 red
  plan run2 green
  plan run3 red
  plan "${run}" "exit-code 1" "${green}"
  go
  counts="1 1 0"
  [[ "${run}" == run3 ]] || counts="2 0 0"
  gives "red, green, red, ${run} shows no failure" setup_error "${counts}" "install run1 run2 run3"
done
fresh
plan run1 "signal SEGV"
plan run2 "signal SEGV"
go
gives "a crash in both" baseline_failed "" "install run1 run2"
# Verifix never adds pytest. Python then ends with 1, on both trees.
fresh
plan run1 "exit-code 1"
plan run2 "exit-code 1"
go
gives "pytest is not in the requirements" baseline_failed "" "install run1 run2"

echo "# How a run ends"
# ends <name> <run> <status> <result> [test cases]: the run before it are red and
# green.
ends() {
  fresh
  plan run1 red
  plan run2 green
  plan run3 red
  rm "${S}/$2.xml"
  plan "$2" "$4" "${5:-}"
}
for run in run1 run2 run3; do
  ran="install run1 run2 run3"
  ran="${ran%"${run}"*}${run}"
  counts="1 1 0"
  [[ "${run}" != run1 ]] || counts=""
  ends "timeout" "${run}" timeout "timeout KILL"
  go
  gives "${run}: time limit" timeout "${counts}" "${ran}"
  ends "memory" "${run}" setup_error "oom-kill KILL"
  go
  gives "${run}: memory" setup_error "${counts}" "${ran}"
  ends "exit 5" "${run}" no_tests "exit-code 5" "0 0 0 0 "
  go
  [[ "${run}" != run1 ]] || counts="0 0 0"
  gives "${run}: exit 5" no_tests "${counts}" "${ran}"
  ends "skipped" "${run}" no_tests "success 0" "1 0 0 1 $(tc t.a one skipped)"
  go
  [[ "${run}" != run1 ]] || counts="0 0 1"
  gives "${run}: all skipped" no_tests "${counts}" "${ran}"
  ends "exit 0" "${run}" setup_error "success 0" "${red}"
  go
  [[ "${run}" != run1 ]] || counts="1 1 0"
  gives "${run}: exit 0, but a failure in the file" setup_error "${counts}" "${ran}"
  [[ "${run}" != run1 ]] || counts=""
  ends "exit 0" "${run}" setup_error "success 0"
  go
  gives "${run}: exit 0 without a file" setup_error "${counts}" "${ran}"
  ends "refused" "${run}" setup_error "success 0" "${green}"
  echo 1 > "${S}/${run}.start"
  go
  gives "${run}: the sandbox did not start" setup_error "${counts}" "${ran}"
  # A refused start leaves an older result with this name, and here it is good.
  ends "refused" "${run}" setup_error "success 0" "${green}"
  echo 1 > "${S}/${run}.start"
  echo "success 0" > "${D}/vfx/res/${run}"
  cp "${S}/${run}.xml" "${D}/vfx/run/work/junit.xml"
  go
  gives "${run}: the start is refused, with an older good result" setup_error "${counts}" "${ran}"
  check "${run}: the older result is still there (control), and is not asked for" test \
    "$(cat "${D}/vfx/res/${run}"):$(grep -c "^result ${run}$" "${D}/calls")" == "success 0:0"
  ends "output" "${run}" output_capped "success 0" "${green}"
  echo 'head -c 1048577 /dev/zero' > "${S}/${run}.do"
  go
  [[ "${run}" != run1 ]] || counts="2 0 0"
  gives "${run}: one byte of output too much" output_capped "${counts}" "${ran}"
  ends "JUnit" "${run}" output_capped "success 0"
  echo 'truncate -s 8388609 junit.xml' > "${S}/${run}.do"
  go
  [[ "${run}" != run1 ]] || counts=""
  gives "${run}: a JUnit file that is too large" output_capped "${counts}" "${ran}"
done
fresh
plan run1 green
echo 'head -c 1048576 /dev/zero; echo x > /dev/null' > "${S}/run1.do"
go
gives "exactly the limit of output" passed "2 0 0"
for do in 'mv junit.xml x; ln -s x junit.xml' 'ln junit.xml x' 'rm junit.xml; mkfifo junit.xml' 'rm junit.xml; mkdir junit.xml'; do
  fresh
  plan run1 green
  echo "${do}" > "${S}/run1.do"
  go
  gives "the JUnit file is something else (${do})" setup_error "" "install run1"
done
# limit <name> <change> <script>: a red run 1 that reached a limit.
fresh
plan run1 red
# shellcheck disable=SC2016 # the variable of the stand-in.
echo 'echo "max 8" > "${D}/pids"' > "${S}/run1.do"
go
gives "red, and the process limit was reached" setup_error "1 1 0" "install run1"
fresh
plan run1 green
# shellcheck disable=SC2016 # the variable of the stand-in.
echo 'echo "max 8" > "${D}/pids"' > "${S}/run1.do"
go
gives "green, and the process limit was reached" passed "2 0 0"
for text in "" "max x" "min 7"; do
  fresh
  echo "${text}" > "${D}/pids"
  plan run1 red
  go
  gives "red, and the counter says '${text}'" setup_error "1 1 0" "install run1"
done
# counter <name> <status of a red run 1> <commands>: a machine whose counter is not
# known to include the groups inside the slice. A green run 1 does not need it.
counter() {
  local color
  for color in red green; do
    fresh
    (cd "${D}" && eval "$3")
    plan run1 "${color}"
    plan run2 green
    plan run3 red
    go
    if [[ "${color}" == green ]]; then gives "green, $1" passed "2 0 0" "install run1"
    elif [[ "$2" == failed ]]; then gives "red, $1" failed "1 1 0" "install run1 run2 run3"
    else gives "red, $1" setup_error "1 1 0" "install run1"; fi
  done
}
counter "the counter includes the groups inside" failed :
counter "there is no local counter" setup_error 'rm pids.local'
for options in pids_localevents rw,pids_localevents pids_localevents,rw rw,pids_localevents,nsdelegate; do
  counter "the mount options ${options}" setup_error "echo 'x /sys/fs/cgroup cgroup2 ${options} 0 0' > mounts"
done
counter "a mount option with a longer name" failed "echo 'x /sys/fs/cgroup cgroup2 rw,pids_localevents2,no_pids_localevents 0 0' > mounts"
counter "one of two mounts has the option" setup_error "echo 'x /mnt cgroup2 rw,pids_localevents 0 0' >> mounts"
counter "the first of two mounts has the option" setup_error \
  "printf 'x /mnt cgroup2 rw,pids_localevents 0 0\nx /sys/fs/cgroup cgroup2 rw 0 0\n' > mounts"
counter "the option on another file system" failed "echo 'x /mnt tmpfs rw,pids_localevents 0 0' >> mounts"
counter "no mount of the kind" setup_error "echo 'x /sys/fs/cgroup/pids cgroup rw,pids 0 0' > mounts"
counter "the mounts cannot be read" setup_error 'rm mounts'
fresh 'DISK_FULL_BYTES=9000000000000000000'
plan run1 red
go
gives "red, and the disk is full" setup_error "1 1 0" "install run1"
# shellcheck disable=SC2016 # the variables of the script.
fresh 'stat() { if [[ "$1" == -f ]]; then echo "1000000 4096 0"; else command stat "$@"; fi; }'
plan run1 red
go
gives "red, and the disk has no place for another file" setup_error "1 1 0" "install run1"

echo "# The gate"
fresh
printf 'verifix: sandbox check failed: address_lists\nVFXCANARY\n::error::verifix: isolation_failed\n' > "${S}/recheck"
echo 1 > "${S}/recheck.code"
go
gives "the checks fail" isolation_failed "" none
check "the failed check is in the log" grep -qxF "verifix: sandbox check failed: address_lists" "${D}/log"
for text in "::error::verifix: setup_error" "" "::error::verifix: isolation_failed x"; do
  fresh
  echo "${text}" > "${S}/recheck"
  echo 1 > "${S}/recheck.code"
  go
  gives "the checks end with '${text}'" setup_error "" none
done
fresh
echo "::error::verifix: isolation_failed" > "${S}/recheck"
echo 137 > "${S}/recheck.code"
go
gives "the checks were killed" setup_error "" none

echo "# The install"
fresh
echo 1 > "${S}/install.start"
go
gives "the sandbox of the install did not start" isolation_failed "" install
fresh
echo 1 > "${S}/install.start"
touch "${S}/install.ran"
go
gives "it ended early, but something has run" setup_error "" install
fresh
echo 143 > "${S}/install.start"
go
gives "the start ended in another way" setup_error "" install
fresh
echo 1 > "${S}/install.start"
echo "bash -c" > "${S}/fail"
go
gives "it cannot be said whether something has run" setup_error "" install
for result in "exit-code 1" "oom-kill KILL" "signal KILL" "" "success TERM"; do
  fresh
  echo "${result}" > "${S}/install.result"
  go
  gives "the install ends with '${result}'" setup_error "" install
done
fresh
echo "timeout KILL" > "${S}/install.result"
go
gives "the install reaches its limit" timeout "" install
fresh
plan run1 green
echo 'head -c 3000000 /dev/zero' > "${S}/install.do"
go
gives "a lot of output of the install" passed "2 0 0"
for do in 'rm -r venv' 'mv venv x; ln -s x venv' 'rm -r venv; touch venv'; do
  fresh
  plan run1 green
  echo "${do}" > "${S}/install.do"
  go
  gives "no environment after the install (${do})" setup_error "" install
done
# in_venv <name> <status> <path in the environment> [profile]
in_venv() {
  fresh
  plan run1 green
  echo "mkdir -p '$(dirname "$3")'; echo x > '$3'" > "${S}/install.do"
  go 1000 "${4:-python-3.12}"
  if [[ "$2" == passed ]]; then gives "$1" passed "2 0 0"; else gives "$1" setup_error "" install; fi
}
in_venv "a patched file in site-packages" setup_error venv/lib/python3.12/site-packages/app/db.py
in_venv "a patched file in site-packages, Python 3.11" setup_error venv/lib/python3.11/site-packages/app/db.py python-3.11
in_venv "a patched file at the top of the environment" setup_error venv/app/db.py
in_venv "a covered file that is not patched" passed venv/lib/python3.12/site-packages/app/run.py
in_venv "another file with the name of a patched one" passed venv/lib/python3.12/site-packages/other/db.py
for file in app/db.pyc app/db.so app/db.cpython-312-x86_64-linux-gnu.so db.py; do
  in_venv "a module with the path of a patched file: ${file}" setup_error "venv/lib/python3.12/site-packages/${file}"
done
in_venv "a checkout of pip in the environment" setup_error venv/src/name/app/db.py
in_venv "a checkout of pip in the environment, with a folder src" setup_error venv/src/name/src/app/db.py
# lines <first> <last>: different lines of text.
lines() { seq -f 'line_%g' "$1" "$2"; }
# After the install nothing in the sandbox may write to the environment.
for command in "chown -R -h root:root" "chmod -R u+rwX,go+rX,go-w,ug-s"; do
  fresh
  plan run1 green
  echo "${command}" > "${S}/fail"
  go
  gives "the environment cannot be closed (${command%% *})" setup_error "" install
done
# copy_in <name> <status> <path in the environment> <content> [original text]: of a
# patched file backend/lib/db.py. The patched one has one line more.
copy_in() {
  fresh
  plan run1 green
  mkdir -p "${D}/original/backend/lib" "${D}/patched/backend/lib"
  printf '%s\n' "${5:-$(lines 1 20)}" > "${D}/original/backend/lib/db.py"
  printf '%s\nnew = 1\n' "${5:-$(lines 1 20)}" > "${D}/patched/backend/lib/db.py"
  echo '["backend/lib/db.py"]' > "${D}/covered.json"
  printf '%s' "$4" > "${D}/content"
  echo "mkdir -p '$(dirname "$3")'; cp '${D}/content' '$3'" > "${S}/install.do"
  go
  if [[ "$2" == passed ]]; then gives "$1" passed "2 0 0"; else gives "$1" setup_error "" install; fi
}
site=venv/lib/python3.12/site-packages
copy_in "a package from another folder" setup_error "${site}/lib/db.py" x
copy_in "the original file, with another name" setup_error "${site}/new/other.py" "$(lines 1 20)"$'\n'
copy_in "the patched file, with another name" setup_error "${site}/new/other.py" "$(lines 1 20)"$'\nnew = 1\n'
copy_in "a small file with the same content" setup_error "${site}/new/other.py" $'from a import b\n' "from a import b"
# similar <status> <content> [original text]: a file with the same name, in another
# package.
cases=0
similar() { copy_in "similar file, case $((++cases))" "$1" "${site}/new/db.py" "${@:2}"; }
similar setup_error $'x\n\t'"$(lines 1 10)"$'  \ny\n'
similar passed $'x\n'"$(lines 1 9)"$'\ny\n'
similar setup_error "$(lines 1 11)"$'\ny\n' "$(lines 1 22)"
similar passed "$(lines 1 10)"$'\ny\n' "$(lines 1 22)"
similar passed "$(lines 1 9; lines 1 9)"$'\ny\n'
similar setup_error "$(lines 1 6)"$'\ny\n' "$(lines 1 10; lines 1 10; lines 1 10)"
similar setup_error "$(lines 1 9)"$'\ny\n' "$(lines 1 9)"
similar setup_error "$(lines 1 2)"$'\ny\n' "$(lines 1 2)"
similar setup_error "$(lines 1 8)"$'\ny\n' "$(lines 1 9)"
similar setup_error "$(lines 1 6)"$'\ny\n' "$(lines 1 12)"
similar passed "$(lines 1 5)"$'\ny\n' "$(lines 1 12)"
similar setup_error "$(lines 1 8)"$'\ny\n' "$(lines 1 16)"
similar setup_error "$(lines 1 9)"$'\ny\n' "$(lines 1 18)"
common=$'import a\nimport b'
similar setup_error "$(lines 1 10)"$'\n'"${common}"$'\ny\n' "$(lines 1 22)"$'\n'"${common}"
common+=$'\nimport c\nimport d\nimport e'
similar passed "$(lines 1 9)"$'\n'"${common}"$'\ny\n' "$(lines 1 22)"$'\n'"${common}"
for common in $'import a\nimport b' $'from a import b\nfrom b import c' $'# a b c\n#d e f' $'abc\n]'; do
  similar passed "${common}"$'\ny\n' "${common}"$'\nline_1'
done
similar passed $'import a\ny\n' "import a"
similar setup_error $'abcd\nimport a\ny\n' $'abcd\nimport a'
similar setup_error $'from_a = 1\nimport_b = 2\ny\n' $'from_a = 1\nimport_b = 2'
# Bytes that are not UTF-8, and no line break at the end.
similar setup_error $'\xff\xfe\ny\n\xe9\xff = 1' $'\xe9\xff = 1'
similar passed $'\xff\xfe\ny\n\xe9\xfe = 1' $'\xe9\xff = 1'
common=$'line_1\nline_2\nimport a\nimport b'
similar setup_error "${common}"$'\ny\n' "${common}"$'\nimport c\nimport d'
copy_in "another file, case 1" passed "${site}/new/other.py" $'x\n'"$(lines 1 10)"$'\ny\n'
# copies_in <name> <status> <commands>: the environment after these commands, which
# run in the folder of the packages.
copies_in() {
  fresh "${4:-}"
  plan run1 green
  lines 1 20 > "${D}/original/app/db.py"
  { lines 1 20; echo "new = 1"; } > "${D}/patched/app/db.py"
  printf 'cd %s\nmkdir a b\n%s\n' "${site}" "$3" > "${S}/install.do"
  go
  if [[ "$2" == passed ]]; then gives "$1" passed "2 0 0"; else gives "$1" setup_error "" install; fi
}
copies_in "two files that are not similar" passed 'seq -f line_%g 1 9 > a/db.py; seq -f line_%g 10 18 > b/db.py'
copies_in "two files, the last one is similar" setup_error 'echo x > a/db.py; seq -f line_%g 1 12 > b/db.py'
copies_in "a similar file with a NUL byte" setup_error '{ printf "x\0y\n"; seq -f line_%g 1 12; } > a/db.py'
# several_in <name> <status> <commands>: the same with three patched files of one
# size, app/db.py, lib/db.py and app/other.py. Their lines start with one, two and six.
several_in() {
  local tree
  fresh
  plan run1 green
  for tree in "${D}/original" "${D}/patched"; do
    mkdir "${tree}/lib"
    seq -f 'one_%g' 1 20 > "${tree}/app/db.py"
    seq -f 'two_%g' 1 20 > "${tree}/lib/db.py"
    seq -f 'six_%g' 1 20 > "${tree}/app/other.py"
  done
  for tree in app/db.py lib/db.py app/other.py; do echo "new = 1" >> "${D}/patched/${tree}"; done
  echo '["app/db.py","lib/db.py","app/other.py"]' > "${D}/covered.json"
  printf 'cd %s\nmkdir a b\n%s\n' "${site}" "$3" > "${S}/install.do"
  go
  if [[ "$2" == passed ]]; then gives "$1" passed "2 0 0"; else gives "$1" setup_error "" install; fi
}
several_in "several patched files, no copy" passed 'echo x > a/db.py; echo x > b/other.py; seq -f no1_%g 1 20 > a/x.py'
for text in one two six; do
  several_in "several patched files, the same content as ${text}" setup_error "seq -f ${text}_%g 1 20 > a/x.py"
done
several_in "several patched files, similar to the first" setup_error 'seq -f one_%g 1 15 > a/db.py; echo x > b/other.py'
several_in "several patched files, similar to the second" setup_error 'seq -f two_%g 1 15 > a/db.py; echo x > b/other.py'
several_in "several patched files, similar to the third" setup_error 'echo x > a/db.py; seq -f six_%g 1 15 > b/other.py'
# A part of the search that fails, and the same without the failure.
# shellcheck disable=SC2016 # the variables of the script.
for part in 'cmp() { if [[ "$3" == */run/venv/* ]]; then return 2; fi; command cmp "$@"; }; export -f cmp' \
  'printf() { if [[ "$1" == "%s\0" ]]; then return 1; fi; builtin printf "$@"; }; export -f printf' \
  'stat() { if [[ "$*" == "-c %s -- "* ]]; then return 1; fi; command stat "$@"; }; export -f stat' \
  'find() { local rc=0; command find "$@" || rc=$?; if [[ "$1" == */run/venv ]]; then rm "${list}"; fi; return "${rc}"; }; export -f find' \
  'xargs() { rm "${venv}"/lib/python3.12/site-packages/a/db.py; command xargs "$@"; }; export -f xargs' \
  'xargs() { return 1; }; export -f xargs' 'xargs() { return 125; }; export -f xargs' \
  'xargs() { return 127; }; export -f xargs' 'xargs() { return 137; }; export -f xargs' :; do
  status=setup_error
  if [[ "${part}" == : ]]; then status=passed; fi
  copies_in "a part of the search fails: ${part%%()*}" "${status}" \
    'echo x > a/db.py; head -c "$(wc -c < ../../../../tree/app/db.py)" /dev/zero > b/same-size' "${part}"
done
copy_in "a very large file with the name" setup_error "${site}/new/db.py" "$(head -c 4194305 /dev/zero | tr '\0' x)"
fresh
plan run1 green
echo 'mkdir venv/closed; touch venv/closed/x; mkfifo venv/pipe' > "${S}/install.do"
go
gives "a folder and a FIFO in the environment do no harm" passed "2 0 0"
# shellcheck disable=SC2016 # the variables of the script.
fresh 'find() { if [[ "$1" == */run/venv ]]; then return 1; fi; command find "$@"; }; export -f find'
plan run1 green
go
gives "the environment cannot be searched" setup_error "" install
# searched <name> <status> <changes to the script>: the search has its own shell, so
# the stand-ins are exported.
searched() {
  fresh "$3"
  plan run1 green
  go
  if [[ "$2" == passed ]]; then gives "$1" passed "2 0 0"; else gives "$1" setup_error "" install; fi
}
# The list of the files, with its exact size and one byte more. One file has a long
# path, and the rest of the list has 9 bytes.
for bytes in 8192 8193; do
  status=passed
  if [[ "${bytes}" -eq 8193 ]]; then status=setup_error; fi
  searched "a list of ${bytes} bytes, with a limit of 8192" "${status}" "LIST_MAX_BYTES=8192
find() { if [[ \"\$1\" == */run/venv ]]; then printf '1\\0x\\0'; head -c $((bytes - 9)) /dev/zero | tr '\\0' x; printf '\\0'; else command find \"\$@\"; fi; }; export -f find"
done
# A list that ends early. The first file has 18 bytes in it, the second one 20 and
# the mark 4. So 18 is between two files, and 38 is before the mark.
for bytes in 0 1 2 4 7 12 18 19 20 26 37 38 39 40 42; do
  status=setup_error
  if [[ "${bytes}" -eq 42 ]]; then status=passed; fi
  searched "a list of 42 bytes, of which ${bytes} are there" "${status}" "find() { if [[ \"\$1\" == */run/venv ]]; then printf '7\\0name\\0/none/name\\0008\\0other\\0/none/other\\0'; else command find \"\$@\"; fi; }
printf() { builtin printf \"\$@\"; if [[ \"\$1\" == 'end\\0' ]]; then stat -c %s \"\${list}\" > \"\${D}/list.size\"; truncate -s ${bytes} \"\${list}\"; fi; }
export -f find printf"
  check "a list of 42 bytes, of which ${bytes} are there: it had 42" test "$(cat "${D}/list.size")" == 42
done
# shellcheck disable=SC2016 # the variables of the script, here and below.
searched "the files of the search are gone before the result is written" setup_error 'LIST_MAX_BYTES=1024
find() { if [[ "$1" == */run/venv ]]; then yes; else command find "$@"; fi; }; export -f find
mv() { ls -A "${RUNNER_TEMP}" > "${D}/at-end"; command mv "$@"; }'
check "the files of the search are gone: nothing was there" test -e "${D}/at-end" -a ! -s "${D}/at-end"
# The time of the search. Each part of it is stopped.
slow='if [[ "$1" == */run/venv ]]; then sleep 3; fi; command find "$@"; }; export -f find'
searched "a search that takes 3 seconds of 20" passed "COPY_CHECK_S=20; find() { ${slow}"
# Only the search is timed. The rest of a case can be slow on a busy machine.
timed='COPY_CHECK_S=1
eval "$(declare -f patched_in_venv | sed "1s/patched_in_venv/real_search/")"
patched_in_venv() { local rc=0; now > "${D}/from"; real_search || rc=$?; now > "${D}/to"; return "${rc}"; }'
stopped() { check "$1: it was stopped" test "$(($(cat "${D}/to") - $(cat "${D}/from")))" -le 6; }
searched "a search that takes 30 seconds of 1" setup_error "${timed}; find() { ${slow/sleep 3/sleep 30}"
stopped "a search that takes 30 seconds of 1"
searched "a search that ignores the first signal" setup_error "${timed}; find() { trap '' TERM; ${slow/sleep 3/sleep 30}"
stopped "a search that ignores the first signal"
searched "the search gets no input" passed 'find() { if [[ "$1" == */run/venv ]]; then cat > "${D}/search.in"; fi; command find "$@"; }; export -f find'
check "the search gets no input: it was empty" test -e "${D}/search.in" -a ! -s "${D}/search.in"
fresh "${timed}; xargs() { sleep 30; }; export -f xargs"
plan run1 green
echo "mkdir '${site}/new'; echo x > '${site}/new/db.py'" > "${S}/install.do"
go
gives "the comparison of two files takes too long" setup_error "" install
stopped "the comparison of two files takes too long"
# Many files with the name of a patched one are no reason to stop.
fresh 'COPY_CHECK_S=10'
plan run1 green
lines 1 50 > "${D}/content"
echo "for i in {1..1500}; do mkdir ${site}/p\$i; cp ../../../content ${site}/p\$i/db.py; done" > "${S}/install.do"
go
gives "1500 files with the name of a patched one" passed "2 0 0"
fresh "${timed}"
plan run1 green
echo "mkdir -p venv/src; cd venv/src; seq 60000 | xargs mkdir" > "${S}/install.do"
go
gives "a very large number of folders takes too long" setup_error "" install
stopped "a very large number of folders takes too long"
# What is left of the phase of the install is the limit, if that is less.
for left in 2 8; do
  status=passed
  if [[ "${left}" -eq 2 ]]; then status=setup_error; fi
  searched "${left} seconds are left of the phase of the install" "${status}" \
    'eval "$(declare -f keep_venv | sed "1s/keep_venv/real_keep_venv/")"
keep_venv() { real_keep_venv; phase_end=$(($(now) + '"${left}"')); }'
done

echo "# Processes that are left"
for text in "populated 1" "" "frozen 0" "populated" "populated 0 0x"; do
  want=setup_error
  # Only the second word counts.
  if [[ "${text}" == "populated 0 0x" ]]; then want=passed; fi
  fresh
  plan run1 green
  # shellcheck disable=SC2016 # the variable of the stand-in.
  printf 'echo "%s" > "${D}/events"\n' "${text}" > "${S}/install.do"
  go
  if [[ "${want}" == passed ]]; then gives "after the install: '${text}'" passed "2 0 0"; else
    gives "after the install: '${text}'" setup_error "" install
    check "after the install: '${text}': the environment was not moved" test -d "${D}/vfx/run/work/venv"
  fi
done
for run in install run1 run2; do
  # After the install, only once the environment is kept: the check before run 1.
  fresh 'eval "$(declare -f keep_venv | sed "1s/keep_venv/real_keep_venv/")"
keep_venv() { real_keep_venv; if [[ -e "${S}/later" ]]; then rm "${SLICE_EVENTS}"; fi; }'
  plan run1 red
  plan run2 green
  plan run3 red
  # shellcheck disable=SC2016 # the variable of the stand-in.
  if [[ "${run}" == install ]]; then touch "${S}/later"; else echo 'rm "${D}/events"' > "${S}/${run}.do"; fi
  go
  counts="1 1 0"
  [[ "${run}" != install ]] || counts=""
  ran="install run1 run2 run3"
  gives "it cannot be said before the copy after ${run}" setup_error "${counts}" "${ran%"${run}"*}${run}"
done
fresh
plan run1 green
: > "${D}/original/app/db.py"
echo ": > ${site}/empty.py" > "${S}/install.do"
go
gives "the original file is empty, and so is one in the environment" passed "2 0 0"
fresh
mkdir "${D}/original/src" "${D}/patched/src"
echo old > "${D}/original/src/x.py"
echo new > "${D}/patched/src/x.py"
echo '["src/x.py"]' > "${D}/covered.json"
echo "echo x > venv/lib/python3.12/site-packages/x.py" > "${S}/install.do"
go
gives "a patched file of the folder src in site-packages" setup_error "" install

echo "# What a repository must have"
fresh
plan run1 green
for name in dev test tests other; do echo x > "${D}/patched/requirements-${name}.txt"; done
go
gives "all requirements files" passed "2 0 0"
check "the files, in this order, and no other" test "$(tail -n 8 "${D}/install.argv" | paste -sd ' ')" == \
  "-r requirements.txt -r requirements-dev.txt -r requirements-test.txt -r requirements-tests.txt"
# lacks <name> <command>: in the folder of the case.
lacks() {
  fresh
  plan run1 green
  (cd "${D}" && eval "$2")
  go
  gives "$1" setup_error "" none
}
lacks "no requirements.txt" "rm patched/requirements.txt; echo x > patched/requirements-dev.txt"
lacks "only in the original tree" "rm patched/requirements.txt"
lacks "poetry.lock" "touch patched/poetry.lock"
lacks "uv.lock" "touch patched/uv.lock"
lacks "Poetry in pyproject.toml" "echo '[tool.poetry.dependencies]' > patched/pyproject.toml"
lacks "uv in pyproject.toml" "echo ' [ tool . uv ]' > patched/pyproject.toml"
lacks "no Python of this version" "rm -r cache/3.12.4 cache/3.12.13"
lacks "a covered list that is not a list" "echo '{}' > covered.json"
fresh
plan run1 green
printf '[tool.pytest.ini_options]\n[tool.uvx]\n# [tool.poetry]\n' > "${D}/patched/pyproject.toml"
go
gives "another pyproject.toml" passed "2 0 0"
fresh
plan run1 green
go 1000 python-3.11
gives "Python 3.11" passed "2 0 0"
check "Python 3.11: the install gets it" grep -qxF "${D}/cache/3.11.9/x64/bin/python3.11" "${D}/install.argv"

echo "# The time that is left"
fresh
go 389
gives "too little for the install" timeout "" none
check "too little for the install: no checks either" test ! -e "${D}/calls"
fresh
plan run1 green
go 393
gives "enough for the install" passed "2 0 0"
# The exact limits, with a clock that stands still at the time in ${D}/now.
clock='now() { cat "${D}/now"; }'
# at <end> [time after the install]: it starts at 1000.
at() {
  fresh "${clock}"
  echo 1000 > "${D}/now"
  plan run1 green
  # shellcheck disable=SC2016 # the variable of the stand-in.
  echo "echo ${2:-1000} > \"\${D}/now\"" > "${S}/install.do"
  END="$1"
  go
  END=""
}
at 1390
gives "exactly 390 seconds are enough for the install" passed "2 0 0"
at 1389
gives "389 seconds are not" timeout "" none
at 1390 1100
gives "exactly 290 seconds are enough for a run" passed "2 0 0"
at 1390 1101
gives "289 seconds are not" timeout "" install
# The checks before the install take the last second.
fresh "${clock}"'
eval "$(declare -f gate | sed "1s/gate/real_gate/")"
gate() { real_gate; echo 1001 > "${D}/now"; }'
echo 1000 > "${D}/now"
plan run1 green
END=1390
go
END=""
gives "too little for the install after the checks" timeout "" none
# The copy of the tree takes what the command would need.
for part in "copy_tree none" "prepare install"; do
  read -r part ran <<< "${part}"
  fresh "eval \"\$(declare -f ${part} | sed '1s/${part}/real_part/')\"
${part}() { real_part \"\$@\"; phase_end=\$((\$(now) + 10)); }"
  plan run1 green
  go
  gives "no time is left for the command after ${part}" timeout "" "${ran}"
done
# shortened <run> <seconds>: the install, or a run, takes so long that the time for
# the next one is over. The end of the job is moved, not the clock.
for run in install run1 run2; do
  fresh 'eval "$(declare -f box | sed "1s/box/real_box/")"
box() { real_box "$@"; if [[ -e "${S}/$1.late" ]]; then end=$(($(now) + 289)); fi; }'
  plan run1 red
  plan run2 green
  plan run3 red
  touch "${S}/${run}.late"
  go
  counts="1 1 0"
  [[ "${run}" != install ]] || counts=""
  ran="install run1 run2 run3"
  gives "too little after ${run}" timeout "${counts}" "${ran%"${run}"*}${run}"
done

echo "# The copy of a tree"
# broken <name> <status> <part of the command> <exit code>
broken() {
  fresh
  plan run1 green
  echo "$3" > "${S}/fail"
  echo "$4" > "${S}/fail.code"
  go
  gives "$1" "$2" "" none
}
broken "the copy fails" setup_error "find ${T}" 1
broken "the copy reaches the limit" timeout "find ${T}" 124
broken "the copy is killed at the limit" timeout "find ${T}" 137
broken "the old folder cannot be removed" setup_error "rm -rf" 1
fresh
plan run1 red
plan run2 green
# shellcheck disable=SC2016 # the variable of the stand-in.
echo 'echo "find ${D}/original" > "${S}/fail"' > "${S}/run1.do"
go
gives "the copy for run 2 fails" setup_error "1 1 0" "install run1"
fresh
plan run1 red
# shellcheck disable=SC2016 # the variable of the stand-in.
echo 'echo "mv -T" > "${S}/fail"' > "${S}/run1.do"
go
gives "the environment cannot be kept" setup_error "1 1 0" "install run1"
fresh
plan run1 red
plan run2 green
plan run3 red
echo 'touch tree/left left; echo x > tree/app/db.py' | tee "${S}/run1.do" > "${S}/run2.do"
go
gives "a run leaves files" failed "1 1 0" "install run1 run2 run3"
check "a run leaves files: the next one has none of them" test \
  "$(cat "${D}/run2.work" "${D}/run3.work" "${D}/run2.tree" "${D}/run3.tree" "${D}/run2.db" "${D}/run3.db" | sort -u | paste -sd ,)" == \
  "app link requirements.txt,new,old,tmp tree venv"

echo "# Wrong arguments and limits"
# refused <name> <code> <arguments...>
refused() {
  local name="$1" code="$2" rc=0
  shift 2
  RUNNER_TEMP="${D}/rt" bash "${D}/verify/regression/regression.sh" "$@" > "${D}/log" 2>&1 || rc=$?
  expect_code "${name}" "${code}" "${D}/log" "${rc}"
  check "${name}: nothing ran, and no result" test ! -e "${D}/calls" -a ! -e "${D}/out.json"
}
fresh
good=("${D}/original" "${D}/patched" "${D}/covered.json" python-3.12 "${D}/out.json" 99999999)
refused "no arguments" regression_usage
refused "one more argument" regression_usage "${good[@]}" x
refused "a relative tree" regression_usage original "${good[@]:1}"
refused "no patched tree" regression_usage "${good[0]}" "${D}/none" "${good[@]:2}"
refused "no covered.json" regression_usage "${good[@]:0:2}" "${D}/none" "${good[@]:3}"
refused "another profile" regression_usage "${good[@]:0:3}" python-3.13 "${good[@]:4}"
refused "a time that is not a number" regression_usage "${good[@]:0:5}" 1x
touch "${D}/out.json.part"
refused "a part of a result is there" regression_usage "${good[@]}"
for program in 'del(.run_seconds)' '.run_seconds = 0' '.run_seconds = "200"' '.output_bytes = 1.5' '[.]'; do
  fresh
  jq "${program}" "${repo}/verify/sandbox/limits.json" > "${D}/verify/sandbox/limits.json"
  refused "limits: ${program}" regression_limits_invalid "${D}/original" "${D}/patched" "${D}/covered.json" python-3.12 "${D}/out.json" 99999999
done
check "the limits of the plan" test "$(jq -c '[.install_seconds, .run_seconds, .spare_seconds, .output_bytes, .junit_bytes]' \
  "${repo}/verify/sandbox/limits.json")" == "[300,200,90,1048576,8388608]"

finish
