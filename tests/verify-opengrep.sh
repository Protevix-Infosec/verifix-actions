#!/usr/bin/env bash
# Tests of verify/opengrep/opengrep.sh with a stub in place of Opengrep, and the
# comparison of its shared part with the scan step of scan.yml. tests/unit.sh
# tests the shared functions themselves, and tests/e2e.sh runs the script with
# the real engine. Needs bash, jq, perl, yq v4, coreutils and /usr/bin/python3;
# no network.
# tests/verify-unit.sh runs this file.
#
# Usage: bash tests/verify-opengrep.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
script="${repo}/verify/opengrep/opengrep.sh"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
unset GITHUB_WORKSPACE

echo "# The shared part is the text of the scan step in scan.yml"
begin='# ---- begin: shared with scan.yml ----'
end='# ---- end: shared with scan.yml ----'
extract_step "${repo}/.github/workflows/scan.yml" scan scan "${T}/step.sh" || exit 1
split_step "${T}/step.sh" "${T}/step-lib.sh" "${T}/step-main.sh" || exit 1
check "scan.yml: one line starts the function write_results, which is not shared" test \
  "$(grep -c '^# write_results <' "${T}/step-lib.sh")" -eq 1
awk '/^# write_results </ { exit } { print }' "${T}/step-lib.sh" > "${T}/step-shared"
check "opengrep.sh: each marker line is there once, in order" test \
  "$(grep -nxF -e "${begin}" -e "${end}" "${script}" | cut -d : -f 2-)" == "${begin}"$'\n'"${end}"
# shared <script>: the lines between the markers.
shared() { awk -v b="${begin}" -v e="${end}" '$0 == e { exit } f { print } $0 == b { f = 1 }' "$1"; }
shared "${script}" > "${T}/shared"
check "the shared part is byte-identical" cmp "${T}/step-shared" "${T}/shared"
check "it has the limits and all the functions" test "$(grep -cE '^(OPENGREP_[A-Z_]+|MAX_FINDINGS)=|^[a-z_]+\(\) \{' "${T}/shared")" -eq 15
check "above it there are only comments" bash -c '! awk -v b="$2" "\$0 == b { exit } { print }" "$1" | grep -qv "^#"' _ "${script}" "${begin}"
check "nothing below it redefines a shared function or pin" bash -c '
  ! awk -v e="$2" "f { print } \$0 == e { f = 1 }" "$1" | grep -E "^[a-z_]+\(\)|^ *OPENGREP_[A-Z_]+=" \
    | grep -qvE "^(covered_results|check_covered_python|scan_status)\(\)"' _ "${script}" "${end}"
sed 's/^MAX_FINDINGS=50000$/MAX_FINDINGS=50001/' "${script}" > "${T}/changed.sh"
shared "${T}/changed.sh" > "${T}/changed"
check "one changed byte is noticed" bash -c '! cmp -s "$1" "$2"' _ "${T}/step-shared" "${T}/changed"

n=0
# fresh <mode>: a new RUNNER_TEMP with the stub, a small rule index, and a
# target with three files.
fresh() {
  n=$((n + 1))
  D="${T}/$n"
  RT="${D}/rt"
  SCRIPT="${script}"
  mkdir -p "${RT}/verifix-engine" "${RT}/verifix-rules/rules" "${RT}/verifix-rules/meta" "${D}/src/pkg"
  cp "${here}/fixtures/verify/opengrep-stub.sh" "${RT}/verifix-engine/opengrep"
  chmod 755 "${RT}/verifix-engine/opengrep"
  echo "$1" > "${RT}/verifix-engine/mode"
  echo '{"rules":[{"id":"verifix-python-sql-format"},{"id":"python_exec_rule-subprocess-popen-shell-true"}]}' \
    > "${RT}/verifix-rules/meta/rule-index.json"
  echo 'VFXCANARY = 1' | tee "${D}/src/a.py" "${D}/src/pkg/b.py" > "${D}/src/VFXCANARY.py"
  echo '["pkg/b.py","a.py"]' > "${D}/covered.json"
}
# run [seconds]: the whole script.
run() {
  RUNNER_TEMP="${RT}" VFX_PROBE_SECRET=x timeout 120 bash "${SCRIPT}" "${D}/src" "${D}/covered.json" "${D}/out.json" "${1:-900}" \
    > "${D}/log" 2> "${D}/stderr"
  RC=$?
}
# outputs: the names of the output files that are there.
outputs() { find "${D}" -maxdepth 1 -name 'out*' -printf '%f '; }
# clean_up <name>: nothing but the log line, and no private file is left.
clean_up() {
  check "$1: standard error is empty, and nothing is left behind" test \
    "$(cat "${D}/stderr"):$(ls "${RT}" | paste -sd ' '):$(outputs)" == ":verifix-engine verifix-rules:out.json "
}
# is <name> <files jq> <log line>: an ok document with exactly these files.
is() {
  check "$1: exit 0, and this log line" test "${RC}:$(cat "${D}/log")" == "0:verifix: opengrep ok, $3"
  check "$1: the exact document" jq -e "$2"' as $files
    | . == {engine: "opengrep", engine_version: "1.33.1", run_status: "ok", files: $files}' "${D}/out.json"
  clean_up "$1"
}
# is_not_ok <name> <status>: exit 0, and a document with this status, in which
# no file was scanned.
is_not_ok() {
  check "$1: exit 0, and this log line" test "${RC}:$(cat "${D}/log")" \
    == "0:::warning::verifix: opengrep $2, reported without results"
  check "$1: the exact document" jq -e --arg status "$2" --slurpfile covered "${D}/covered.json" '. == {engine: "opengrep",
    engine_version: "1.33.1", run_status: $status,
    files: ($covered[0] | sort | map({path: ., status: "not_scanned", results: []}))}' "${D}/out.json"
  clean_up "$1"
}

echo "# A run that is ok"
fresh clean
run
is clean '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]' \
  "2 covered files, 0 not scanned, 0 results"
check "the engine gets the arguments of scan.yml" test "$(cat "${RT}/verifix-engine/argv")" == "$(printf '%s\n' scan --json --quiet \
  --disable-version-check --disable-nosem --no-git-ignore --x-ignore-semgrepignore-files --config "${RT}/verifix-rules/rules" "${D}/src")"
check "the engine gets nothing from the environment" test \
  "$(grep -vE '^(PWD|SHLVL|_|OLDPWD)=' "${RT}/verifix-engine/env" | cut -d = -f 1 | LC_ALL=C sort | paste -sd ' ')" \
  == "HOME LANG PATH XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME"
fresh findings
run
is findings '[{path: "a.py", status: "scanned", results: [
    {rule_id: "python_exec_rule-subprocess-popen-shell-true", start_line: 3, end_line: 4},
    {rule_id: "verifix-python-sql-format", start_line: 3, end_line: 4}]},
  {path: "pkg/b.py", status: "scanned", results: [{rule_id: "verifix-python-sql-format", start_line: 9, end_line: 10}]}]' \
  "2 covered files, 0 not scanned, 3 results"
check "findings: no source, message or uncovered name" bash -c '! grep -q VFXCANARY "$1"/out.json "$1"/log' _ "${D}"
fresh uncovered-findings
run
is "results only in files that are not covered" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]' \
  "2 covered files, 0 not scanned, 0 results"
fresh uncovered-result-not-scanned
run
check "a result in an uncovered file says nothing about the covered ones" jq -e \
  '.run_status == "ok" and [.files[] | [.status, .results]] == [["scanned", []], ["scanned", []]]' "${D}/out.json"

echo "# Scanned is what Opengrep lists as scanned, not what has no results"
fresh not-scanned
run
is "a covered file that Opengrep does not list" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "not_scanned", results: []}]' \
  "2 covered files, 1 not scanned, 0 results"
for mode in nothing-scanned relative-names; do
  fresh "${mode}"
  run
  is "${mode}" '[{path: "a.py", status: "not_scanned", results: []}, {path: "pkg/b.py", status: "not_scanned", results: []}]' \
    "2 covered files, 2 not scanned, 0 results"
done
fresh clean
echo '["docs/readme.md","a.py"]' > "${D}/covered.json"
run
is "a covered file that is not there" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "docs/readme.md", status: "not_scanned", results: []}]' \
  "2 covered files, 1 not scanned, 0 results"

echo "# A problem is never a run without results"
while read -r mode status; do
  fresh "${mode}"
  run
  is_not_ok "${mode}" "${status}"
done << 'MODES'
result-not-scanned error
no-paths error
paths-null error
no-scanned error
scanned-null error
scanned-text error
scanned-object error
scanned-number error
bad-uncovered error
unknown-rule-uncovered error
outside error
fatal error
other-version error
two-documents error
no-such-mode error
crash error
empty error
killed timeout
skipped incomplete
warning incomplete
MODES
# Some stubs of tests/unit.sh, which has all of them.
for case in "garbage error" "truncated error" "too-many error"; do
  fresh clean
  cp "${here}/fixtures/stubs/${case% *}.sh" "${RT}/verifix-engine/opengrep"
  run
  is_not_ok "stub ${case% *}" "${case#* }"
done
fresh clean
rm "${RT}/verifix-engine/opengrep"
run
is_not_ok "no engine" error
fresh findings
rm "${RT}/verifix-rules/meta/rule-index.json"
run
is_not_ok "no rule index" error
# The checks before the engine runs: a file it would skip or misread.
fresh clean
printf 'x = 1\0\n' > "${D}/src/other.py"
run
is_not_ok "a source file with a NUL byte" incomplete
check "a source file with a NUL byte: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
fresh clean
head -c 1000001 /dev/zero | tr '\0' '/' > "${D}/src/other.js"
run
is_not_ok "a source file over the size limit" incomplete
check "a source file over the size limit: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
fresh clean
printf '#!/bin/tool\n# coding: latin-1\nx = 1\n' > "${D}/src/other.py"
run
is_not_ok "a Python file that declares another encoding" incomplete
check "a Python file that declares another encoding: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
# A check that fails, in a copy of the script, is an error and never ok.
for part in sizes contents; do
  fresh clean
  SCRIPT="${D}/opengrep.sh"
  sed "s/\"\$(check_target_${part} \"\${target}\")\"/\"\$(false)\"/" "${script}" > "${SCRIPT}"
  check "check_target_${part} is replaced in the copy (control)" grep -qF 'status="$(false)" || status="error"' "${SCRIPT}"
  run
  is_not_ok "check_target_${part} fails" error
  check "check_target_${part} fails: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
done

echo "# Every covered file that Opengrep scans as Python must be UTF-8 and parse"
both_scanned='[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]'
# accepts <name>: with the pkg/b.py that is there now, the run is ok.
accepts() {
  run
  is "accepted: $1" "${both_scanned}" "2 covered files, 0 not scanned, 0 results"
}
# refuses <name>: with it, the run is incomplete, and the engine did not run.
refuses() {
  run
  is_not_ok "refused: $1" incomplete
  check "refused: $1: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
}
# python_file <accepts|refuses> <name> <text for printf>
python_file() {
  fresh clean
  # shellcheck disable=SC2059
  printf "$3" > "${D}/src/pkg/b.py"
  "$1" "$2"
}
python_file accepts "plain ASCII" 'def f(x):\n    return x\n'
python_file accepts "an empty file" ''
python_file accepts "UTF-8 text" 'name = "\303\251"\n'
python_file accepts "UTF-8 with a BOM" '\357\273\277x = 1\n'
python_file accepts "a utf-8 cookie on line 1" '# -*- coding: utf-8 -*-\nx = 1\n'
python_file accepts "a UTF-8 cookie on line 2" '#!/bin/tool\n# coding: UTF-8\nx = 1\n'
for encoding in utf8 UTF8 Utf8 utf_8 UTF_8 utf-8; do
  python_file accepts "a ${encoding} cookie on line 1" "# coding: ${encoding}\\nname = \"\\303\\251\"\\n"
  python_file accepts "a ${encoding} cookie on line 2" "#!/bin/tool\\n# -*- coding: ${encoding} -*-\\nx = 1\\n"
done
python_file accepts "a cookie on line 3 is only a comment" '#\n#\n# coding: latin-1\nx = 1\n'
python_file accepts "CRLF line ends" 'if 1:\r\n    x = 1\r\n'
for encoding in unicode_escape raw_unicode_escape utf-7 utf7 latin-1 ascii utf-16 utf8_sig no-such-encoding; do
  python_file refuses "a ${encoding} cookie on line 1" "# coding: ${encoding}\\nx = 1\\n"
  python_file refuses "a ${encoding} cookie on line 2" "#!/bin/tool\\n# coding: ${encoding}\\nx = 1\\n"
done
python_file refuses "a cookie on line 2 after a CR" '#\r# coding: latin-1\nx = 1\n'
python_file refuses "a cookie after an empty line that ends with a CR" ' \r# coding: latin-1\nx = 1\n'
python_file refuses "a BOM and another cookie" '\357\273\277# coding: latin-1\nx = 1\n'
python_file refuses "a byte that is not UTF-8" 'x = "\351"\n'
python_file refuses "a utf8 cookie and a byte that is not UTF-8" '# coding: utf8\nx = "\351"\n'
python_file refuses "a syntax error" 'x = 1\ndef f(:\n'
python_file refuses "an error in the indentation" 'if 1:\nx = 1\n'
python_file refuses "a return outside a function" 'x = 1\nreturn x\n'
fresh clean
{ printf 'x = '; head -c 5000 /dev/zero | tr '\0' '('; printf 1; head -c 5000 /dev/zero | tr '\0' ')'; echo; } > "${D}/src/pkg/b.py"
refuses "5,000 nested parentheses"
fresh clean
{ printf 'x = '; head -c 300000 /dev/zero | tr '\0' '-'; echo 1; } > "${D}/src/pkg/b.py"
refuses "300,000 nested operators"
fresh clean
{ echo 'x = 1'; head -c 999993 /dev/zero | tr '\0' '#'; echo; } > "${D}/src/pkg/b.py"
check "1,000,000 bytes (control)" test "$(stat -c %s "${D}/src/pkg/b.py")" -eq 1000000
accepts "1,000,000 bytes"

fresh clean
rm "${D}/src/pkg/b.py"
refuses "a covered .py file that is not there"
fresh clean
mv "${D}/src/pkg/b.py" "${D}/src/pkg/c.py"
ln -s c.py "${D}/src/pkg/b.py"
refuses "a symlink"
fresh clean
mv "${D}/src/pkg" "${D}/src/real"
ln -s real "${D}/src/pkg"
refuses "a file below a symlink"
fresh clean
rm "${D}/src/pkg/b.py"
mkfifo "${D}/src/pkg/b.py"
start=${SECONDS}
refuses "a FIFO"
check "refused: a FIFO: nothing waits for a writer" test $((SECONDS - start)) -lt 8
fresh clean
echo 'def f(:' > "${D}/src/VFXCANARY.py"
accepts "a file that does not parse and is not covered"
fresh clean
echo 'def f(:' > "${D}/src/notes.txt"
echo '["pkg/b.py","a.py","notes.txt"]' > "${D}/covered.json"
run
check "a covered file with another ending does not have to parse" jq -e '.run_status == "ok"' "${D}/out.json"

# file_is <checked|not-checked|not-selected> <mode> <name> <first line for printf>: a
# covered file with this first line. Only if it is checked, the run depends on whether
# it parses. One that is not-selected is not checked either, because Opengrep does not
# scan it in any language. The stub does not list it as scanned, like the real engine
# (tests/e2e.sh compares the selection), so it must be reported as not scanned.
file_is() {
  local text status what
  for text in 'x = 1' 'def f(:'; do
    fresh clean
    mkdir -p "$(dirname "${D}/src/$3")"
    # shellcheck disable=SC2059
    { printf "$4"; echo "${text}"; } > "${D}/src/$3"
    chmod "$2" "${D}/src/$3"
    jq -n -c --arg name "$3" '["a.py", $name]' > "${D}/covered.json"
    run
    status=ok
    if [[ "$1:${text}" == "checked:def f(:" ]]; then status=incomplete; fi
    what="$1: '${3//$'\n'/\\n}', mode $2, first line '$4', then '${text}'"
    check "${what}: ${status}" jq -e --arg status "${status}" '.run_status == $status' "${D}/out.json"
    if [[ "${status}" == ok ]]; then
      check "${what}: the engine ran" test -e "${RT}/verifix-engine/argv"
    else
      check "${what}: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
    fi
    if [[ "$1" == not-selected ]]; then
      check "${what}: it is reported as not scanned" jq -e --arg name "$3" \
        '[.files[] | {(.path): .status}] | add == {"a.py": "scanned", ($name): "not_scanned"}' "${D}/out.json"
    fi
    clean_up "${what}"
  done
}
file_is checked 644 types.pyi ''
file_is checked 755 types.pyi ''
file_is not-selected 644 types.pyx ''
file_is not-selected 644 pyi ''
file_is not-selected 644 types.PY ''
file_is not-selected 644 $'types.py\n' ''
for word in python python2 python3; do
  file_is checked 755 "tool-${word}" "#!/usr/bin/env ${word}\\n"
  file_is not-selected 644 "tool-${word}" "#!/usr/bin/env ${word}\\n"
done
file_is checked 500 bin/tool '#!/usr/bin/python3\n'
file_is not-selected 455 bin/tool '#!/usr/bin/python3\n'
file_is checked 755 bin/tool '#!/usr/bin/python3 \r\n'
file_is checked 755 server.js '#!/usr/bin/env python3\n'
file_is checked 755 Main.java '#!/usr/bin/env python\n'
file_is not-checked 644 server.js '#!/usr/bin/env python3\n'
file_is not-checked 755 server.js '#!/usr/bin/env node\n'
file_is not-selected 755 tool '#!/usr/bin/python3 -u\n'
file_is not-selected 755 tool '#!/bin/sh\n'
# Names that must reach the check byte for byte.
for name in $'two\nlines' 'js:./python:x' 'python:./a' 'end' ' a  b ' '$(x) *' '-n' 'é' '\u0000' 'a"b'"'"; do
  file_is checked 755 "${name}" '#!/usr/bin/env python3\n'
  file_is checked 755 "sub/${name}/${name}" '#!/usr/bin/env python3\n'
done
fresh clean
printf '#!/usr/bin/env python3\ndef f(:\n' > "${D}/src/tool"
chmod 755 "${D}/src/tool"
accepts "a script that does not parse and is not covered"
fresh clean
printf '#!/usr/bin/env python3\nprint "x"\n' > "${D}/src/tool"
chmod 755 "${D}/src/tool"
echo '["pkg/b.py","a.py","tool"]' > "${D}/covered.json"
refuses "a script for Python 2 only"
for ending in py pyi; do
  for kind in "ln -s a.py" mkfifo mkdir; do
    fresh clean
    ${kind} "${D}/src/x.${ending}"
    jq -n -c --arg name "x.${ending}" '["a.py", $name]' > "${D}/covered.json"
    refuses "a covered .${ending} name that is no file (${kind})"
  done
done
fresh clean
echo '["a.py","x.pyi"]' > "${D}/covered.json"
refuses "a covered .pyi file that is not there"

fresh clean
printf 'x = 1\n' > "${D}/src/two
lines \$(x) *.py"
jq -n -c '["a.py", "two\nlines $(x) *.py"]' > "${D}/covered.json"
mv "${D}/src/two
lines \$(x) *.py" "${D}/src/two
lines \$(x) *.py.x"
refuses "a name with a line break, and the file is not there"
mv "${D}/src/two
lines \$(x) *.py.x" "${D}/src/two
lines \$(x) *.py"
rm "${D}/out.json"
run
check "a name with a line break: the file is found" jq -e '.run_status == "ok"' "${D}/out.json"

# Nothing of the target runs: not the file, and no module next to it.
fresh clean
printf 'open("%s/ran", "w")\n' "${D}" | tee "${D}/src/pkg/b.py" "${D}/src/pkg/tokenize.py" "${D}/src/tokenize.py" "${D}/src/io.py" \
  > "${D}/src/sitecustomize.py"
(cd "${D}/src" && PYTHONPATH="${D}/src" run; exit "${RC}")
RC=$?
is "a file that would write another file" "${both_scanned}" "2 covered files, 0 not scanned, 0 results"
check "a file that would write another file: it did not run" test ! -e "${D}/ran"

# The check itself, without the ones that come before it in the script. Those
# refuse most other encodings first, so only this shows that it does so as well.
part="$(sed -n "/^PYTHON_CHECK='\$/,/^'\$/p" "${script}" | sed '1d;$d')"
for case in 'x = 1  # \303\251\n:0' 'x = 1  # \351\n:1' '\n\n\nx = 1  # \351\n:1' \
  '# coding: utf8\n\n\nx = 1  # \351\n:1' '# coding: utf8\n\n\nx = 1  # \303\251\n:0' \
  '#!/bin/tool\r\n# coding: latin-1\r\nx = 1\r\n:1' '\r# coding: latin-1\nx = 1\n:1' '#\r#\r# coding: latin-1\nx = 1\n:0' \
  '# coding: ascii\nx = 1\n:1' '# coding: utf-7\nx = 1\n:1' '# coding: no-such-encoding\nx = 1\n:1' \
  '# coding: utf--8-sig\nx = 1\n:1'; do
  # shellcheck disable=SC2059
  printf "${case%:*}" > "${T}/part.py"
  /usr/bin/python3 -I -B -c "${part}" "${T}/part.py" 1000000 > /dev/null 2>&1
  check "the check alone gives ${case##*:} for '${case%:*}'" test $? -eq "${case##*:}"
done
/usr/bin/python3 -I -B -c "${part}" "${T}/part.py" 5 > /dev/null 2>&1
check "the check alone refuses a file over its limit" test $? -eq 1

# python_is <command>: a copy of the script, with this in place of Python. The
# first file is pkg/b.py.
python_is() {
  fresh clean
  printf '#!/bin/bash\n%s\n' "$1" > "${D}/python"
  chmod 755 "${D}/python"
  sed "s|/usr/bin/python3 -I|${D}/python -I|; s|^PYTHON_TIMEOUT_S=.*|PYTHON_TIMEOUT_S=${2:-10}|" "${script}" > "${D}/opengrep.sh"
  check "Python is replaced in the copy (control)" grep -qF "${D}/python -I -B -c" "${D}/opengrep.sh"
  SCRIPT="${D}/opengrep.sh"
}
python_is 'exec sleep 60' 1
start=${SECONDS}
refuses "the check of a file hangs"
check "the check of a file hangs: it is stopped" test $((SECONDS - start)) -lt 20
python_is 'exec sleep 60'
start=${SECONDS}
run 2
is_not_ok "no time is left during the check" timeout
check "no time is left during the check: it is stopped, and the engine did not run" test $((SECONDS - start)) -lt 9 \
  -a ! -e "${RT}/verifix-engine/argv"
# after <text> <line>: in the copy, this line follows the only one with the text.
after() {
  check "the copy has one line with '$1' (control)" test "$(grep -cF -- "$1" "${SCRIPT}")" -eq 1
  awk -v text="$1" -v line="$2" '{ print } index($0, text) { print line }' "${SCRIPT}" > "${SCRIPT}.new" && mv "${SCRIPT}.new" "${SCRIPT}"
}
# Each file that is checked is written down: the argument before the last one.
note_file='echo "${@: -2:1}" >> "${0%/*}/checked"'
# The first file took all the time, or more. With 0 seconds left, a limit of 0
# would be none at all.
for seconds in 900 905; do
  python_is "${note_file}"
  after 'passed=$((passed + 1))' "SECONDS=${seconds}"
  run 900
  is_not_ok "$((900 - seconds)) seconds are left for the second file" timeout
  check "$((900 - seconds)) seconds are left for the second file: it is not checked" test "$(cat "${D}/checked")" == "${D}/src/pkg/b.py"
done
# The list of the files is not there, is empty, or is cut after the first name or
# in the second.
for change in "rm --" "truncate -s 0" "truncate -s 9" "truncate -s 12"; do
  python_is "${note_file}"
  after '< "${work}/targets.list")" || return 1' "${change} \"\${work}/python.list\""
  run
  is_not_ok "the list of the files after '${change}'" error
  check "the list of the files after '${change}': the engine did not run" test ! -e "${RT}/verifix-engine/argv"
done
# With no Python file covered, the count of 0 is right even if the list is gone.
python_is "${note_file}"
echo '["notes.txt"]' > "${D}/covered.json"
after '< "${work}/targets.list")" || return 1' 'rm -- "${work}/python.list"'
run
is_not_ok "the list of the files is not there, and no Python file is covered" error
check "the list of the files is not there, and no Python file is covered: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
# The same for the list of all covered names.
for change in "rm --" "truncate -s 0" "truncate -s 9" "truncate -s 12"; do
  python_is "${note_file}"
  after '> "${work}/covered.list" || return 1' "${change} \"\${work}/covered.list\""
  run
  is_not_ok "the list of the covered names after '${change}'" error
  check "the list of the covered names after '${change}': no file is checked, and the engine did not run" test ! -e "${D}/checked" \
    -a ! -e "${RT}/verifix-engine/argv"
done
# The list of targets cannot be made, is not there, or is cut: at the start, in the
# first entry, after the last file, or in the entry after that. It has 58 bytes.
for change in "false" "rm --" "truncate -s 0" "truncate -s 5" "truncate -s 54" "truncate -s 57"; do
  python_is "${note_file}"
  if [[ "${change}" == false ]]; then
    sed -i 's/^  list_targets "${target}" "${work}\/targets.list" exact/  false/' "${SCRIPT}"
    check "list_targets is replaced in the copy (control)" grep -qxF '  false || return 1' "${SCRIPT}"
  else
    after '>> "${work}/targets.list" || return 1' "${change} \"\${work}/targets.list\""
  fi
  run
  is_not_ok "the list of targets after '${change}'" error
  check "the list of targets after '${change}': no file is checked, and the engine did not run" test ! -e "${D}/checked" \
    -a ! -e "${RT}/verifix-engine/argv"
done
# A covered name with a NUL byte would be two names.
fresh clean
echo '["a.py","pkg/b.py\u0000a.py"]' > "${D}/covered.json"
run
is_not_ok "a covered name with a NUL byte" error
python_is "${note_file}"
printf '#!/usr/bin/env python3\nx = 1\n' > "${D}/src/tool"
chmod 755 "${D}/src/tool"
echo '["tool","notes.txt","a.py"]' > "${D}/covered.json"
run
check "a script and a .py file: both are checked, in the order of the list" test "$(cat "${D}/checked")" == "${D}/src/tool"$'\n'"${D}/src/a.py"
python_is "${note_file}"
accepts "the full list (control)"
check "the full list: both files are checked" test "$(cat "${D}/checked")" == "${D}/src/pkg/b.py"$'\n'"${D}/src/a.py"
python_is "${note_file}"
rm "${D}/python"
refuses "Python is not there"
python_is "${note_file}"
sed -i 's/^PYTHON_MEMORY_KIB=.*/PYTHON_MEMORY_KIB=none/' "${SCRIPT}"
refuses "the memory limit cannot be set"
check "the memory limit cannot be set: no file is checked" test ! -e "${D}/checked"
python_is 'kill -KILL $$'
refuses "the process of the check is killed"
python_is 'kill -SEGV $$'
refuses "the process of the check crashes"
python_is 'exec /usr/bin/python3 -c "x = bytes(2 * 1024 ** 3)"'
refuses "the check needs 2 GiB of memory"
python_is 'exec /usr/bin/python3 -c "x = bytes(256 * 1024 ** 2)"'
accepts "the check needs 256 MiB of memory"
python_is "echo VFXCANARY; echo VFXCANARY >&2; env > '${T}/check-env'; pwd > '${T}/check-pwd'; ls -A > '${T}/check-ls'; echo \"\$(ulimit -Sc) \$(ulimit -Hc)\" > '${T}/check-core'; printf '%s\n' \"\$@\" > '${T}/check-argv'"
accepts "what the check prints is not in the log"
check "the check gets nothing from the environment" test \
  "$(grep -vE '^(PWD|SHLVL|_|OLDPWD)=' "${T}/check-env" | LC_ALL=C sort | paste -sd ' ')" == "LANG=C.UTF-8 PATH=/usr/bin:/bin"
check "the check can leave no core file" test "$(cat "${T}/check-core")" == "0 0"
check "the check runs in an empty private directory" test "$(cat "${T}/check-ls"):$(cut -d / -f "$(($(tr -cd / <<< "${RT}/x" | wc -c) + 1))-" "${T}/check-pwd" | sed 's/[.].*[/]/.X\//')" \
  == ":verifix-opengrep.X/empty"
check "the limits of the check" test "$(grep -E '^PYTHON_[A-Z]+_[A-Z]+=' "${script}" | paste -sd ' ')" \
  == "PYTHON_MAX_BYTES=1000000 PYTHON_TIMEOUT_S=10 PYTHON_MEMORY_KIB=1048576"

echo "# At most 2,000 results in the covered files"
fresh "many 2000"
run
check "2,000 results: ok, and all are there" jq -e '.run_status == "ok" and ([.files[].results[]] | length) == 2000' "${D}/out.json"
fresh "many 2001"
run
is_not_ok "2,001 results" error
fresh "many-uncovered 2001"
run
is "2,001 results in a file that is not covered" \
  '[{path: "a.py", status: "scanned", results: []}, {path: "pkg/b.py", status: "scanned", results: []}]' \
  "2 covered files, 0 not scanned, 0 results"

for mode in flood flood-ignoring-signal; do
  fresh "${mode}"
  run
  is_not_ok "${mode}, 400 MB of output" error
  check "${mode}: the engine could write only 1 KiB more than is allowed" test "$(cat "${RT}/verifix-engine/size")" -eq $((268435456 + 1024))
done
fresh flood
export POSIXLY_CORRECT=1
run
unset POSIXLY_CORRECT
is_not_ok "flood with POSIXLY_CORRECT" error
check "flood with POSIXLY_CORRECT: the same limit" test "$(cat "${RT}/verifix-engine/size")" -eq $((268435456 + 1024))
# A hard limit below the one that the script sets, so "ulimit" fails.
fresh clean
(ulimit -f 1000; run; exit "${RC}")
RC=$?
is_not_ok "the limit cannot be set" error
check "the limit cannot be set: the engine did not run" test ! -e "${RT}/verifix-engine/argv"

echo "# The time that is left"
for mode in hang hang-ignoring-term; do
  fresh "${mode}"
  start=${SECONDS}
  run 2
  took=$((SECONDS - start))
  is_not_ok "${mode}, 2 seconds" timeout
  check "${mode}: the engine ran and was stopped" test -e "${RT}/verifix-engine/argv" -a "${took}" -lt 20
done
fresh clean
run 0
is_not_ok "0 seconds" timeout
check "0 seconds: the engine did not run" test ! -e "${RT}/verifix-engine/argv"
# timeout_of <seconds> [slow]: sets GOT to the limit that the engine gets, with a
# timeout command that records it. With "slow", the checks before it take 3 seconds.
timeout_of() {
  fresh clean
  mkdir "${D}/bin"
  sed "s|^      timeout --kill-after=10 |      ${D}/bin/timeout --kill-after=10 |
    s|^  status=\"\$(check_target_sizes |  ${2:+sleep 3; }&|" "${script}" > "${D}/opengrep.sh"
  printf '#!/bin/bash\necho "$*" > "%s/timeout.argv"\nexec /usr/bin/timeout "$@"\n' "${D}" > "${D}/bin/timeout"
  chmod 755 "${D}/bin/timeout"
  SCRIPT="${D}/opengrep.sh"
  run "$1"
  GOT="$(cut -d ' ' -f 2 "${D}/timeout.argv")"
}
timeout_of 5000
check "more seconds do not raise the limit of 900" test "${GOT}" -eq 900
timeout_of 600
check "fewer seconds lower it, less what the checks before took" test "${GOT}" -le 600 -a "${GOT}" -ge 590
timeout_of 600 slow
check "slow checks before the engine lower it by their time" test "${GOT}" -le 597 -a "${GOT}" -ge 587
check "the limit is 900 seconds" grep -qxF OPENGREP_TIMEOUT_S=900 "${T}/shared"

echo "# Refused: no document"
# refuse <name> <code> [arguments]: the log has only this code.
refuse() {
  local name="$1" code="$2"
  shift 2
  [[ $# -gt 0 ]] || set -- "${D}/src" "${D}/covered.json" "${D}/out.json" 900
  RUNNER_TEMP="${RT}" bash "${script}" "$@" > "${D}/log" 2>&1
  RC=$?
  check "${name}: ${code}, and nothing else in the log" test "${RC}:$(cat "${D}/log")" == "1:::error::verifix: ${code}"
  check "${name}: the engine did not run, and there is no new file" test ! -e "${RT}/verifix-engine/argv" -a ! -f "${D}/out.json" \
    -a "$(ls "${RT}" | paste -sd ' ')" == "verifix-engine verifix-rules"
}
fresh clean
refuse "three arguments" opengrep_usage "${D}/src" "${D}/covered.json" "${D}/out.json"
refuse "five arguments" opengrep_usage "${D}/src" "${D}/covered.json" "${D}/out.json" 9 9
for value in "" -1 01 1.5 x 100000 "1 " $'1\n'; do
  refuse "'${value//$'\n'/\\n}' seconds" opengrep_usage "${D}/src" "${D}/covered.json" "${D}/out.json" "${value}"
done
refuse "no target" opengrep_target_invalid "${D}/none" "${D}/covered.json" "${D}/out.json" 9
refuse "a file as the target" opengrep_target_invalid "${D}/src/a.py" "${D}/covered.json" "${D}/out.json" 9
refuse "RUNNER_TEMP inside the target" opengrep_target_invalid "${D}" "${D}/covered.json" "${D}/out.json" 9
for list in '[]' '{}' '"a.py"' '[1]' '[""]' '["a.py","a.py"]' '["a.py"' '["a.py"]["b.py"]' ''; do
  printf '%s' "${list}" > "${D}/covered.json"
  refuse "covered list '${list}'" opengrep_covered_list_invalid
done
refuse "no covered list" opengrep_covered_list_invalid "${D}/src" "${D}/none" "${D}/out.json" 9
fresh clean
ln -s nowhere "${D}/out.json"
refuse "the output is a dangling link" opengrep_output_exists
fresh clean
ln -s nowhere "${D}/out.json.part"
refuse "the .part file is a dangling link" opengrep_output_exists
fresh clean
refuse "no directory for the output" opengrep_result_failed "${D}/src" "${D}/covered.json" "${D}/none/out.json" 0
fresh clean
echo keep > "${D}/out.json"
run
expect_code "the output exists" opengrep_output_exists "${D}/log" "${RC}"
check "the output exists: it is not changed" test "$(cat "${D}/out.json")" == "keep"
fresh clean
RUNNER_TEMP="${D}/none" bash "${script}" "${D}/src" "${D}/covered.json" "${D}/out.json" 9 > "${D}/log" 2>&1
expect_code "no RUNNER_TEMP directory" opengrep_temp_invalid "${D}/log" $?
fresh clean
RUNNER_TEMP="${RT}" bash "${script}" "${D}/src" "${D}/covered.json" "${D}/out.json" 9 > /dev/full 2> /dev/null
RC=$?
check "a log that is full: fails, and leaves nothing" test "${RC}" -ne 0 -a -z "$(outputs)"
finish
