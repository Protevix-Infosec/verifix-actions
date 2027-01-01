#!/usr/bin/env bash
# End-to-end: verify/bandit/bandit.sh with the real Bandit 1.9.4 from the lock.
# Needs pypi.org, the ubuntu-24.04 system python3 with venv, and jq.
#
# Usage: bash tests/bandit-e2e.sh   (from the repository root)
# Optional: VERIFIX_DEMO_FLASK=<path to verifix fixtures/demo-flask> also
# checks the Verifix demo app.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
script="${repo}/verify/bandit/bandit.sh"
fx="${here}/fixtures/bandit"
T="$(mktemp -d)"
trap 'chmod -R u+w "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
unset GITHUB_WORKSPACE
export RUNNER_TEMP="${T}/rt"
mkdir "${RUNNER_TEMP}"
bash "${script}" install || { echo "not ok - install"; exit 1; }
venv="${RUNNER_TEMP}/verifix-bandit"

n=0
# scan <target> <covered path...>: sets RC, OUT and LOG.
scan() {
  n=$((n + 1))
  local target="$1"
  shift
  OUT="${T}/out${n}.json"
  LOG="${T}/log${n}"
  jq -n '$ARGS.positional' --args "$@" > "${T}/covered.json"
  bash "${script}" run "${target}" "${T}/covered.json" "${OUT}" > "${LOG}" 2>&1
  RC=$?
}
# engine_on <dir>: Bandit alone, with the script's arguments and none of its
# checks. Sets ENGINE to "<exit code> <errors> <scanned files> <results>".
engine_on() {
  local rc
  (cd "${RUNNER_TEMP}" && env -i PATH=/usr/bin:/bin HOME="${RUNNER_TEMP}" LANG=C.UTF-8 "${venv}/bin/python" -I "${venv}/bin/bandit" \
    -r -f json -q --ignore-nosec --ini "${repo}/verify/bandit/bandit.ini" "$1") > "${T}/raw.json" 2> /dev/null
  rc=$?
  ENGINE="${rc} $(jq -r '"\(.errors | length) \(.metrics | length - 1) \(.results | length)"' "${T}/raw.json")"
}
# error_doc <code>: OUT has this code, and does not say what was skipped.
error_doc() {
  jq -e --arg code "$1" '.run_status == "error" and .error_code == $code and has("skipped_count") and .skipped_count == null' "${OUT}"
}
# log_is <covered files> <results> [escaped name...]: LOG holds one line for
# each name and the counts, byte for byte, and OUT has the number of names.
log_is() {
  local counts="$1 covered files, $2 results"
  shift 2
  {
    [[ $# -eq 0 ]] || printf 'verifix: bandit skipped: %s\n' "$@"
    echo "verifix: bandit 1.9.4: ${counts}, $# skipped files"
  } | cmp - "${LOG}" && jq -e --argjson count $# '.run_status == "ok" and .skipped_count == $count' "${OUT}"
}
mapped='[.files[] | .path as $p | .results[] | select(.check_id | IN("B602", "B605", "B608")) | [$p, .line, .check_id, .cwe]]'

echo "# AC-7: vulnerable and patched samples"
scan "${fx}/vulnerable" sql.py pkg/shell.py
check "vulnerable: the run is ok" test "${RC}" -eq 0
check "vulnerable: B608, B602 and B605 at the expected lines, despite nosec" jq -e "${mapped} == [
  [\"pkg/shell.py\", 8, \"B602\", 78], [\"pkg/shell.py\", 12, \"B605\", 78],
  [\"sql.py\", 9, \"B608\", 89], [\"sql.py\", 14, \"B608\", 89]]" "${OUT}"
check "vulnerable: closed fields only" jq -e 'keys == ["engine", "engine_version", "error_code", "files", "run_status", "skipped_count"]
  and .error_code == null and .skipped_count == 0
  and all(.files[]; keys == ["path", "results", "status"] and all(.results[]; keys == ["check_id", "cwe", "line"]))' "${OUT}"
check "no source, file name or path in the document or the log" bash -c \
  '! grep -qE "VFXCANARY|SELECT|nslookup" "$1" && ! grep -qE "VFXCANARY|sql|shell|/" "$2"' _ "${OUT}" "${LOG}"
scan "${fx}/patched" sql.py pkg/shell.py
check "patched: the run is ok" test "${RC}" -eq 0
check "patched: none of the three fires" jq -e "(.files | length == 2 and all(.[]; .status == \"scanned\")) and ${mapped} == []" "${OUT}"
if [[ -n "${VERIFIX_DEMO_FLASK:-}" ]]; then
  scan "${VERIFIX_DEMO_FLASK}" app.py
  check "demo-flask: the run is ok" test "${RC}" -eq 0
  check "demo-flask: B608 and B602 fire" jq -e "[${mapped}[] | .[2]] | unique == [\"B602\", \"B608\"]" "${OUT}"
else
  echo "# VERIFIX_DEMO_FLASK not set: the demo app is not checked"
fi

echo "# AC-6: a hostile repository"
H="${T}/hostile"
cp -a "${fx}/hostile" "${H}"
for m in json bandit yaml stevedore rich ast logging site sitecustomize usercustomize; do cp "${H}/planted.py" "${H}/${m}.py"; done
mkdir "${H}/sub"
cp "${H}/.bandit" "${H}/sub/.bandit"
cp "${H}/bandit.yaml" "${H}/.bandit.yml"
cp "${H}/setup.cfg" "${H}/tox.ini"
(
  cd "${H}" || exit 1
  echo '["app.py"]' > "${T}/covered.json"
  HOME="${H}" PYTHONPATH="${H}" PYTHONSTARTUP="${H}/planted.py" PYTHONWARNINGS=error XDG_CONFIG_HOME="${H}" \
    bash "${script}" run . "${T}/covered.json" "${T}/hostile.json"
) > "${T}/hostile.log" 2>&1
check "the run is ok" test $? -eq 0
check "no config, nosec comment or planted module hides a result" jq -e \
  "${mapped} == [[\"app.py\", 6, \"B608\", 89], [\"app.py\", 7, \"B602\", 78], [\"app.py\", 8, \"B605\", 78]]" "${T}/hostile.json"
check "no planted module ran" test -z "$(find "${H}" \( -name '*.ran' -o -name __pycache__ \) -print)"

echo "# What the engine alone would miss, and what the script makes of it"
sink='import os\ndef f(a):\n    os.system("ls " + a)\n'
# fresh: an empty target in SRC.
fresh() { SRC="${T}/src$((++n))"; mkdir "${SRC}"; }
fresh
# Bandit raises inside its B608 check on a long concatenation.
{ printf 'def f(c, a):\n    c.execute("SELECT x FROM t WHERE "'; printf ' + a%.0s' $(seq 700); echo ')'; } > "${SRC}/a.py"
engine_on "${SRC}"
check "a check that raises: the engine alone reports a clean scan" test "${ENGINE}" == "0 0 1 0"
scan "${SRC}" a.py
expect_code "a check that raises is an error" bandit_internal_error "${LOG}" "${RC}"
check "and its document has no results" jq -e '.run_status == "error" and .files == [{path: "a.py", status: "error", results: []}]' "${OUT}"

fresh
printf 'def f(:\n' > "${SRC}/b.py"
engine_on "${SRC}"
check "an unparseable file: listed in metrics, exit 0" test "${ENGINE}" == "0 1 1 0"
printf '%b' "${sink}" > "${SRC}/a.py"
scan "${SRC}" a.py
expect_code "an unparseable file elsewhere is an error (ADR-0020)" bandit_file_skipped "${LOG}" "${RC}"

mkdir -p "${T}/user.github.io"
printf '%b' "${sink}" > "${T}/user.github.io/a.py"
engine_on "${T}/user.github.io"
check "a checkout path with .git in it: the engine alone scans nothing" test "${ENGINE}" == "0 0 0 0"
scan "${T}/user.github.io" a.py
check "the script scans it" jq -e "${mapped} == [[\"a.py\", 3, \"B605\", 78]]" "${OUT}"
fresh
for d in .github .gitlab __pycache__ .tox .hg .svn .bzr .eggs CVS my.github.io; do
  mkdir "${SRC}/${d}"
  printf '%b' "${sink}" > "${SRC}/${d}/a.py"
  scan "${SRC}" "${d}/a.py"
  expect_code "a covered file under ${d} is not scanned, which is an error" bandit_file_not_scanned "${LOG}" "${RC}"
  check "and its document has the code and does not say what was skipped" error_doc bandit_file_not_scanned
done
printf '%b' "${sink}" > "${SRC}/a.py"
for f in w.pyw $'\xff.py' $'x\n::error::y.py' '##[error]%0A.py' $'\x1b[2J.py' $'\xe2\x80\xae.py' $'caf\xc3\xa9 .py'; do
  printf '%b' "${sink}" > "${SRC}/.github/${f}"
done
# Git's own files, which Bandit does not list either.
mkdir -p "${SRC}/.git/refs/heads"
printf '%b' "${sink}" | tee "${SRC}/.git/x.py" > "${SRC}/.git/refs/heads/fix.py"
scan "${SRC}" a.py
check "uncovered files there are skipped: the log names each, but none below .git" log_is 1 1 .bzr/a.py .eggs/a.py \
  '.github/\x1b\x5b2J.py' '.github/\x23\x23\x5berror\x5d\x250A.py' .github/a.py '.github/caf\xc3\xa9\x20.py' .github/w.pyw \
  '.github/x\x0a\x3a\x3aerror\x3a\x3ay.py' '.github/\xe2\x80\xae.py' '.github/\xff.py' .gitlab/a.py .hg/a.py .svn/a.py .tox/a.py \
  CVS/a.py __pycache__/a.py my.github.io/a.py
check "and the document names only the covered file" jq -e '[.files[].path] == ["a.py"]
  and ([.. | strings | select(contains("/"))] == [])' "${OUT}"
scan "${SRC}" .git/x.py
expect_code "a covered file under .git is not scanned, which is an error" bandit_file_not_scanned "${LOG}" "${RC}"
for d in node_modules venv .venv build .hidden x.egg "a b" $'caf\xc3\xa9'; do
  mkdir "${SRC}/${d}"
  printf '%b' "${sink}" > "${SRC}/${d}/a.py"
  scan "${SRC}" "${d}/a.py"
  check "a covered file under ${d} is scanned" jq -e '[.files[].results[] | select(.check_id == "B605")] | length == 1' "${OUT}"
done
fresh
printf '%b' "${sink}" > "${SRC}/a.py"
mkdir "${SRC}/.github"
(cd "${SRC}/.github" && seq -f '%04g.py' 1000 | xargs touch)
scan "${SRC}" a.py
mapfile -t want < <(seq -f '.github/%04g.py' 1000)
check "1000 skipped files, the limit, are all named" log_is 1 1 "${want[@]}"
touch "${SRC}/.github/1001.py"
scan "${SRC}" a.py
check "one more is an error, and nothing else is in the log" test "${RC}:$(cat "${LOG}")" == "1:::error::verifix: bandit_skipped_limit"
check "and its document has the code and does not say what was skipped" error_doc bandit_skipped_limit
# 256 lines of 1024 bytes: 25 of fixed text, a name of 998 and a line feed.
fresh
printf '%b' "${sink}" > "${SRC}/a.py"
part="$(printf 'd%.0s' $(seq 200))"
long=".github/${part}/${part}/${part}/${part}"
mkdir -p "${SRC}/${long}"
mapfile -t want < <(seq -f "${long}/%03g${part::180}.py" 256)
(cd "${SRC}" && printf '%s\n' "${want[@]}" | xargs touch)
scan "${SRC}" a.py
check "printed lines of 262144 bytes, the limit, are all there" log_is 1 1 "${want[@]}"
check "and that is their size" test "$(grep '^verifix: bandit skipped: ' "${LOG}" | wc -c)" -eq 262144
mv "${SRC}/${want[255]}" "${SRC}/${want[255]}w"
scan "${SRC}" a.py
check "one byte more is an error, and nothing else is in the log" test "${RC}:$(cat "${LOG}")" == "1:::error::verifix: bandit_skipped_limit"

echo "# File contents: the sink is reported, or the run is an error"
# content <name> <wanted: line of the B605 result, "none" or a code> <printf format>
content() {
  fresh
  # shellcheck disable=SC2059
  printf "$3" > "${SRC}/a.py"
  scan "${SRC}" a.py
  case "$2" in
    bandit_*) expect_code "$1: $2" "$2" "${LOG}" "${RC}" ;;
    none) check "$1: ok without results" jq -e '.run_status == "ok" and .files[0].results == []' "${OUT}" ;;
    *) check "$1: B605 at line $2" jq -e --argjson line "$2" "${mapped} == [[\"a.py\", \$line, \"B605\", 78]]" "${OUT}" ;;
  esac
}
content "empty file" none ''
content "byte order mark" 3 "\357\273\277${sink}"
content "CRLF" 3 "${sink//\\n/\\r\\n}"
content "CR only" 3 "${sink//\\n/\\r}"
content "code after a CR that ends a comment" 4 "# x\r${sink}"
content "Latin-1 with a coding cookie" 5 "# coding: latin-1\n# \351\n${sink}"
content "code hidden in a comment by a UTF-7 cookie" 4 '# coding: utf-7\n# +AAo-import os+AAo-os.system(b)\n'
content "odd literals, which only give warnings" 6 "x = '\\\\d'\ny = '\\\\400'\nz = 1if x else 2\n${sink}"
content "Latin-1 without a cookie, in a string" bandit_file_skipped "x = '\351'\n${sink}"
# Python's parser accepts these bytes in a comment; Bandit's B613 check raises.
content "Latin-1 without a cookie, in a comment" bandit_internal_error "# \351\n${sink}"
content "Latin-1 without a cookie, in a late comment" bandit_internal_error "${sink}# \351"
content "a byte order mark and another cookie" bandit_file_skipped "\357\273\277# coding: latin-1\n${sink}"
content "unknown coding cookie" bandit_file_skipped "# coding: nosuch\n${sink}"
content "UTF-16" bandit_file_skipped '\377\376x\0=\0001\0'
content "NUL in a comment" bandit_file_skipped "# \0\n${sink}"
content "NUL as the last byte" bandit_file_skipped "${sink}\0"
content "Python 2 syntax" bandit_file_skipped "print 'x'\n${sink}"
content "Python 3.14 syntax" bandit_file_skipped "x = t'{1}'\n${sink}"

# Deep nesting never gives a clean result without the sink.
for depth in 90 199 201 400 900 1000 5000 100000; do
  for shape in list not elif attr; do
    fresh
    "${venv}/bin/python" -I - "${shape}" "${depth}" > "${SRC}/a.py" << 'PY'
import sys
shape, n = sys.argv[1], int(sys.argv[2])
sink = 'os.system("ls " + a)'
print("import os\ndef f(a):")
if shape == "list": print("    " + "[" * n + sink + "]" * n)
if shape == "not": print("    " + "not " * n + sink)
if shape == "attr": print("    " + sink + ".b" * n)
if shape == "elif": print("    if a: pass\n" + "    elif a: pass\n" * n + "    else: " + sink)
PY
    scan "${SRC}" a.py
    if [[ "${RC}" -eq 0 ]]; then verdict="$(jq -r '[.files[].results[] | select(.check_id == "B605")] | length' "${OUT}")"
    else verdict="$(jq -r .run_status "${OUT}")"; fi
    check "${shape} nested ${depth} deep: ${verdict}" test "${verdict}" == 1 -o "${verdict}" == error
  done
done

echo "# Links and special files that are not covered"
fresh
printf '%b' "${sink}" > "${SRC}/a.py"
ln -s a.py "${SRC}/link.py"
mkdir "${T}/outside"
printf '%b' "${sink}" > "${T}/outside/o.py"
ln -s "${T}/outside" "${SRC}/outside"
ln -s "${T}/outside" "${SRC}/outside.py"
ln -s "${T}/outside/o.py" "${SRC}/o.txt"
ln -s "${SRC}/a.py" "${SRC}/absolute.py"
ln -s link.py "${SRC}/chain.py"
mkdir "${SRC}/.github"
ln -s "${T}/outside/o.py" "${SRC}/.github/o.py"
engine_on "${SRC}"
check "links to files are listed under their own names, and linked directories are not entered" test "${ENGINE}" == "1 0 4 4"
scan "${SRC}" a.py
check "links to files and directories do not disturb the run or its document" jq -e \
  "(.files | length) == 1 and ${mapped} == [[\"a.py\", 3, \"B605\", 78]]" "${OUT}"
check "and the log names the excluded link" log_is 1 1 .github/o.py
rm "${SRC}/absolute.py" "${SRC}/chain.py" "${SRC}/link.py"
# outside_link <name> <file to link to>
outside_link() {
  ln -s "$2" "${SRC}/$1"
  engine_on "${SRC}"
  check "$1: a link is listed under its own name" test "${ENGINE}" == "1 0 2 2"
  scan "${SRC}" a.py
  expect_code "$1: a link must lead to a file of the repository" bandit_file_skipped "${LOG}" "${RC}"
  check "$1: its document has the code and does not say what was skipped" error_doc bandit_file_skipped
  rm "${SRC}/$1"
}
outside_link o.py "${T}/outside/o.py"
outside_link o.pyw ../outside/o.py
outside_link chain.py o.txt
outside_link through.py outside/o.py
ln -s nowhere "${SRC}/dangling.py"
engine_on "${SRC}"
check "a dangling link is in the engine's list of errors" test "${ENGINE%% *}:$(jq '.errors | length' "${T}/raw.json")" == "1:1"
scan "${SRC}" a.py
expect_code "a dangling link named .py is an error" bandit_file_skipped "${LOG}" "${RC}"
fresh
printf '%b' "${sink}" > "${SRC}/a.py"
ln -s /dev/zero "${SRC}/zero.py"
scan "${SRC}" a.py
expect_code "a link to an endless device named .py is an error" bandit_special_file "${LOG}" "${RC}"
check "and its document says error, with no results" jq -e '.run_status == "error" and .files[0].results == []' "${OUT}"
rm "${SRC}/zero.py"
truncate -s 20G "${SRC}/huge.py"
scan "${SRC}" a.py
expect_code "a file larger than the memory limit is an error" bandit_internal_error "${LOG}" "${RC}"
rm "${SRC}/huge.py"
mkdir -p "${SRC}/.github/scripts"
printf '%b' "${sink}" > "${SRC}/.github/scripts/tool.py"
scan "${SRC}" a.py
check "an uncovered Python file under .github does not fail the run" test "${RC}" -eq 0
for f in w.pyw .py .hidden.py; do printf '%b' "${sink}" > "${SRC}/${f}"; done
engine_on "${SRC}"
check "the engine lists uncovered .pyw, .py and hidden .py files" test "${ENGINE}" == "1 0 4 4"
scan "${SRC}" a.py
check "so the run is ok, and reports only the covered file" jq -e \
  '.run_status == "ok" and [.files[].path] == ["a.py"]' "${OUT}"
check "and its exit code is 0" test "${RC}" -eq 0
rm "${SRC}/w.pyw" "${SRC}/.py" "${SRC}/.hidden.py"
# Bandit gives up on a path over 4096 bytes without saying so.
(
  cd "${SRC}" || exit 1
  name="$(printf 'd%.0s' $(seq 200))"
  for _ in $(seq 25); do mkdir "${name}" && cd "${name}" || exit 1; done
  printf '%b' "${sink}" > deep.py
)
engine_on "${SRC}"
check "a file below a path that is too long: the engine alone does not mention it" test "${ENGINE}" == "1 0 1 1"
scan "${SRC}" a.py
expect_code "the script makes it an error" bandit_file_not_scanned "${LOG}" "${RC}"

echo "# Hostile file names"
fresh
mkdir "${SRC}/--help"
names=('-rf.py' '--help/-v.py' 'a*?[1].py' ' sp .py' '$(id).py')
for f in "${names[@]}"; do printf '%b' "${sink}" > "${SRC}/${f}"; done
# Not covered, and names that the covered list cannot express.
printf '%b' "${sink}" > "${SRC}/"$'\xff.py'
printf '%b' "${sink}" > "${SRC}/"$'x\ny.py'
jq -n '$ARGS.positional' --args -- "${names[@]}" > "${T}/names.json"
OUT="${T}/names-out.json"
bash "${script}" run "${SRC}" "${T}/names.json" "${OUT}" > "${T}/names.log" 2>&1
check "leading dashes, globs and spaces are scanned as names" jq -e --slurpfile want "${T}/names.json" \
  '[.files[].path] == ($want[0] | sort) and all(.files[]; [.results[].check_id] == ["B605"])' "${OUT}"
check "and the log holds counts only" test "$(cat "${T}/names.log")" \
  == "verifix: bandit 1.9.4: 5 covered files, 5 results, 0 skipped files"
check "only the environment is left in RUNNER_TEMP" test "$(ls -A "${RUNNER_TEMP}")" == "verifix-bandit"
finish
