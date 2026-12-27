#!/usr/bin/env bash
# Tests of verify/bundle/bundle.py: what it refuses, with which reason, and the
# exact bytes and tree it makes. tests/verify-driver.sh tests it below verify.sh.
# Needs bash, git, jq, coreutils and /usr/bin/python3; no network.
# tests/verify-unit.sh runs this file.
#
# Usage: bash tests/verify-bundle.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
script="${repo}/verify/bundle/bundle.py"
vector="${here}/fixtures/verify/vector"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+rwx "${T}" 2> /dev/null; rm -rf "${T}"' EXIT
commit="0123456789abcdef0123456789abcdef01234567"
export commit

n=0
# fresh: an empty case directory with the source tree D/original.
fresh() {
  n=$((n + 1))
  D="${T}/$n"
  mkdir -p "${D}/original/pkg" "${D}/state" "${D}/cwd"
  printf 'one\ntwo\nthree\nVFXCANARY\n' > "${D}/original/pkg/a.py"
  echo 'x = 1' > "${D}/original/b.py"
}
# bundle [jq program]: a bundle that changes line 2 of pkg/a.py, changed by the
# program.
bundle() {
  jq -n -c --arg blob "$(git hash-object --no-filters -- "${D}/original/pkg/a.py" 2> /dev/null || printf '%040d' 0)" '{schema: 1, commit_sha: env.commit,
    source_files: [{path: "pkg/a.py", blob_sha: $blob, edits: [{start_line: 2, end_line: 2, new_lines: ["new"]}]}],
    test_files: [], covered_files: ["pkg/a.py"], cross_engine: "bandit"}' | jq -c "${1:-.}" > "${D}/bundle.json"
}
# run <script> <arguments...>: as verify.sh does. RC is the exit code.
run() {
  (cd "${D}/cwd" && env -i PATH=/usr/bin:/bin LANG=C.UTF-8 timeout 60 /usr/bin/python3 -I -B "$@") > "${D}/log" 2> "${D}/stderr" < /dev/null
  RC=$?
}
check_it() { run "${script}" check "${D}/bundle.json" "${commit}" "${D}/state"; }
apply_it() { run "${script}" apply "${D}/bundle.json" "${commit}" "${D}/original" "${D}/patched"; }
# says <name> <exit code> <log line>: exactly this, and nothing on standard error.
says() { check "$1" test "${RC}:$(cat "${D}/log" "${D}/stderr")" == "$2:$3"; }
# rejected <name> <reason>: check and apply both refuse the bundle and write nothing.
rejected() {
  check_it
  says "$1: check: $2" 10 "verifix: bundle rejected, reason $2"
  check "$1: no state is written" test -z "$(ls "${D}/state")"
  apply_it
  says "$1: apply: $2" 10 "verifix: bundle rejected, reason $2"
  check "$1: no tree" test ! -e "${D}/patched" -a ! -e "${D}/patched.partial"
}
# accepted <name>: check accepts the bundle.
accepted() {
  check_it
  check "$1: accepted" test "${RC}" -eq 0 -a -s "${D}/state/covered.json"
}
# failed <name> <reason>: check accepts the bundle, apply does not.
failed() {
  accepted "$1"
  apply_it
  says "$1: apply failed, $2" 11 "verifix: apply failed, reason $2"
  check "$1: no tree" test ! -e "${D}/patched" -a ! -e "${D}/patched.partial"
}
# bad <reason> <jq program>, good <jq program>: a changed bundle.
bad() { fresh; bundle "$2"; rejected "$2" "$1"; }
good() { fresh; bundle "$1"; accepted "$1"; }

echo "# The shared example"
check "its three files have the agreed hashes" bash -c 'cd "$1" && sha256sum --check --quiet --strict' _ "${vector}" << 'HASHES'
adcece3ce8d8b5c580cf8f9b277c5974f6662caf4f5cc9e55292bc92294d99fb  source
be2339f4eb92135d541149f1a3a8a2989c593be0b60bb6706b4189fc23716f6c  bundle.json
1f3b76f27e22ccc7b53a3f1b0b4110512af5defcc1e2fb39fd3fe74ee0de71cb  patched
HASHES
fresh
mkdir "${D}/original/app"
cp "${vector}/source" "${D}/original/app/é.py"
cp "${vector}/bundle.json" "${D}/bundle.json"
(commit="$(printf 'a%.0s' {1..40})"; check_it; exit "${RC}")
RC=$?
says "check" 0 "verifix: bundle check ok, 2 edits in 1 source files, 1 covered files"
check "check: covered.json" test "$(cat "${D}/state/covered.json")" == '["app/é.py"]'
check "check: cross_engine" test "$(cat "${D}/state/cross_engine")" == "bandit"
(commit="$(printf 'a%.0s' {1..40})"; apply_it; exit "${RC}")
RC=$?
says "apply" 0 "verifix: bundle apply ok, 1 files patched"
check "apply: the exact bytes" cmp "${D}/patched/app/é.py" "${vector}/patched"
check "apply: the original is not changed" cmp "${D}/original/app/é.py" "${vector}/source"

echo "# JSON"
raw_bad() { fresh; bundle; cat > "${D}/bundle.json"; rejected "$1" json; }
fresh
bundle
base="$(cat "${D}/bundle.json")"
raw_bad "an empty file" < /dev/null
raw_bad "cut off" <<< "${base%?}"
raw_bad "two documents" <<< "${base}${base}"
raw_bad "a byte order mark" <<< $'\xef\xbb\xbf'"${base}"
raw_bad "not UTF-8" <<< "${base/new/$'\xff'}"
raw_bad "UTF-16" < <(printf '%s' "${base}" | iconv -t UTF-16)
raw_bad "a comma at the end" <<< "${base%\}},}"
raw_bad "a duplicate key" <<< "${base%\}},\"schema\":1}"
raw_bad "a duplicate key in an edit" <<< "${base/\"start_line\":2/\"start_line\":1,\"start_line\":2}"
raw_bad "a duplicate key, escaped" <<< "${base%\}},\"\\u0073chema\":1}"
for number in 1.0 1e0 -0 01 +1 NaN Infinity -Infinity 2147483648 -2147483648 99999999999999999999 0x1; do
  raw_bad "the number ${number}" <<< "${base/\"schema\":1/\"schema\":${number}}"
done
raw_bad "a number of 100,000 digits" <<< "${base/\"schema\":1/\"schema\":$(printf '%0100000d' 0 | tr 0 1)}"
raw_bad "a raw control character in a string" <<< "${base/new/$'\t'}"
raw_bad "deep nesting" < <(head -c 500000 /dev/zero | tr '\0' '[')
fresh
{ printf ' \n\t'; jq --sort-keys '.' <<< "${base}"; printf '\n\n'; } > "${D}/bundle.json"
accepted "extra whitespace"
fresh
jq -c 'to_entries | reverse | from_entries' <<< "${base}" > "${D}/bundle.json"
check "the keys are in another order (control)" test "$(cat "${D}/bundle.json")" != "${base}"
accepted "unsorted keys"

echo "# Fields"
bad fields '[.]'
bad fields '1'
bad fields 'null'
for key in schema commit_sha source_files test_files covered_files cross_engine; do
  bad fields "del(.${key})"
done
for key in path blob_sha edits; do bad fields "del(.source_files[0].${key})"; done
for key in start_line end_line new_lines; do bad fields "del(.source_files[0].edits[0].${key})"; done
bad fields '.verification_job_id = "11111111-2222-4333-8444-555555555555"'
bad fields '.source_files[0].mode = "100755"'
bad fields '.source_files[0].edits[0].old_lines = []'
for value in 0 2 true '"1"' null '[1]'; do bad fields ".schema = ${value}"; done
for value in '"semgrep"' '"Bandit"' '""' null true '["bandit"]'; do bad fields ".cross_engine = ${value}"; done
for value in '"f" * 40' '.commit_sha + "0"' '.commit_sha[:39]' '(.commit_sha | ascii_upcase)' null 1; do bad commit ".commit_sha |= (. as \$c | {commit_sha: \$c} | ${value})"; done
for value in '[{path: "verifix_tests/test_a.py", content: ""}]' '[null]' null '{}' '""' false; do bad tests ".test_files = ${value}"; done
for value in '{}' null '"x"' true; do
  bad fields ".source_files = ${value}"
  bad fields ".covered_files = ${value}"
  bad fields ".source_files[0].edits = ${value}"
  bad fields ".source_files[0].edits[0].new_lines = ${value}"
done
for value in null 1 '[]'; do bad fields ".source_files[0] = ${value}"; bad fields ".source_files[0].edits[0] = ${value}"; done
for value in '.[:39]' '. + "0"' 'ascii_upcase + "" | gsub("[0-9]"; "A")' '"g" * 40' 'null' '1' '. + "\n"'; do bad fields ".source_files[0].blob_sha |= (${value})"; done
for key in start_line end_line; do
  for value in true '"2"' null '[2]'; do bad fields ".source_files[0].edits[0].${key} = ${value}"; done
done
good '.cross_engine = "none"'
check "cross_engine none is passed on" test "$(cat "${D}/state/cross_engine")" == "none"

echo "# Limits: exactly at the limit, and one over"
check "the bundle limit is the one of verify.yml" test "$(jq .bundle_bytes "${repo}/verify/bundle/limits.json")" \
  == "$(sed -n 's/^ *BUNDLE_MAX_BYTES=//p' "${repo}/.github/workflows/verify.yml")"
check "a patched file at the limit is one that Opengrep scans" test "$(jq .patched_file_bytes "${repo}/verify/bundle/limits.json")" \
  -le "$(sed -n 's/^ *OPENGREP_MAX_TARGET_BYTES=//p' "${repo}/.github/workflows/scan.yml")"
check "the largest source file is the largest one that Opengrep scans" test "$(jq .source_file_bytes "${repo}/verify/bundle/limits.json")" \
  -eq "$(sed -n 's/^ *OPENGREP_MAX_TARGET_BYTES=//p' "${repo}/.github/workflows/scan.yml")"
check "the tree limits are those of scan.yml" test "$(jq -r '"\(.tree_files) \(.tree_bytes)"' "${repo}/verify/bundle/limits.json")" \
  == "$(sed -n 's/^ *max_files=\([0-9]*\)$/\1/p; /^ *max_bytes=[0-9]*$/{s/.*=//p; q}' "${repo}/.github/workflows/scan.yml" | paste -sd ' ')"
fresh
bundle
size="$(stat -c %s "${D}/bundle.json")"
head -c "$((1048576 - size))" /dev/zero | tr '\0' ' ' >> "${D}/bundle.json"
accepted "a bundle of 1,048,576 bytes"
fresh
bundle
head -c "$((1048577 - size))" /dev/zero | tr '\0' ' ' >> "${D}/bundle.json"
rejected "a bundle of 1,048,577 bytes" size
many='.source_files = [range(COUNT) as $i | {path: "f\($i).py", blob_sha: ("0" * 40), edits: [{start_line: 1, end_line: 1, new_lines: []}]}] | .covered_files = [.source_files[].path]'
good "${many/COUNT/3}"
bad caps "${many/COUNT/4}"
bad caps '.source_files = []'
good '.covered_files = ["a", "b", "c", "pkg/a.py"]'
check "covered.json has every covered file, not only the changed ones" test "$(cat "${D}/state/covered.json")" == '["a","b","c","pkg/a.py"]'
bad caps '.covered_files = ["a", "b", "c", "d", "pkg/a.py"]'
bad caps '.covered_files = []'
edits='.source_files[0].edits = [range(COUNT) | {start_line: (. * 2 + 1), end_line: (. * 2 + 1), new_lines: []}]'
good "${edits/COUNT/20}"
bad caps "${edits/COUNT/21}"
two='.source_files += [.source_files[0] | .path = "pkg/b.py"] | .covered_files += ["pkg/b.py"] | .source_files[1].edits = [range(COUNT) | {start_line: (. * 2 + 1), end_line: (. * 2 + 1), new_lines: []}]'
good "${two/COUNT/19}"
bad caps "${two/COUNT/20}"
# The file is "one\n", <new>, "three\nVFXCANARY\n": 20 bytes and the new line.
fresh
bundle '.source_files[0].edits[0].new_lines = ["x" * 999979]'
accepted "a patched file of 1,000,000 bytes"
apply_it
check "a patched file of 1,000,000 bytes is made" test "${RC}:$(stat -c %s "${D}/patched/pkg/a.py")" == "0:1000000"
fresh
bundle '.source_files[0].edits[0].new_lines = ["x" * 999980]'
accepted "a patched file of 1,000,001 bytes: check cannot know"
apply_it
says "a patched file of 1,000,001 bytes" 10 "verifix: bundle rejected, reason size"
check "a patched file of 1,000,001 bytes: no tree" test ! -e "${D}/patched" -a ! -e "${D}/patched.partial"
fresh
bundle '.source_files[0].edits[0].new_lines = ["é" * 500000]'
apply_it
says "the limit counts bytes, not characters" 10 "verifix: bundle rejected, reason size"
# source_of <bytes>: pkg/a.py has 24 bytes, and gets this size.
source_of() {
  fresh
  head -c "$(($1 - 24))" /dev/zero | tr '\0' x >> "${D}/original/pkg/a.py"
  check "a source file of $1 bytes (control)" test "$(stat -c %s "${D}/original/pkg/a.py")" -eq "$1"
}
source_of 1000000
bundle
accepted "a source file of 1,000,000 bytes"
apply_it
says "a source file of 1,000,000 bytes" 0 "verifix: bundle apply ok, 1 files patched"
source_of 1000001
bundle
failed "a source file of 1,000,001 bytes" tree
# The patched file would be small, so this is the limit of the source file.
source_of 1000001
bundle '.source_files[0].edits = [{start_line: 4, end_line: 5, new_lines: []}]'
failed "a source file of 1,000,001 bytes that the edit makes small" tree
source_of 1000001
bundle '.source_files[0].blob_sha = "0" * 40'
failed "a source file of 1,000,001 bytes, and another version" tree
source_of 1000000
bundle '.source_files[0].edits[0].new_lines = ["longer"] | .source_files += [{path: "pkg/z.py", blob_sha: ("0" * 40), edits: .source_files[0].edits}] | .covered_files += ["pkg/z.py"]'
failed "a patched file that is too big, and one that is missing" missing

echo "# Paths"
path='.source_files[0].path = PATH | .covered_files = [PATH]'
for value in '""' '"/a.py"' '"../a.py"' '"a/../b.py"' '"./a.py"' '"a//b.py"' '"a/"' '"a\\b.py"' '"C:a.py"' '"c:/a.py"' '"a\u0000.py"' \
  '"a\n.py"' '"a\u007f.py"' '"a\u0085.py"' '"a\u202e.py"' '"a\u200b.py"' '"a\u2028.py"' '"a\ufffd.py"' '"a\ufffe.py"' '("é" * 511 + ".py")' null 1 '["a.py"]'; do
  bad path "${path//PATH/${value}}"
  bad path ".covered_files = [${value}, \"pkg/a.py\"]"
done
good "${path//PATH/(\"é\" * 510 + \"a.py\")}"
for value in a.txt a.pyi a.pyw a.PY a package.json pyproject.toml requirements.txt pytest.ini .github/a.py .GitHub/x/a.py .git/a.py x/.git/a.py \
  x/.GIT/a.py setup.py x/setup.py Setup.py conftest.py x/ConfTest.py noxfile.py x/NoxFile.py sitecustomize.py x/sitecustomize.py \
  usercustomize.py x/UserCustomize.py vitest.config.py x/JEST.config.py .eslintrc.py eslint.config.py \
  sitecustomize/a.py SiteCustomize/__init__.py x/sitecustomize/y/a.py x/y/SITECUSTOMIZE/a.py ſitecustomize/a.py \
  usercustomize/__init__.py UserCustomize/a.py x/usercustomize/a.py x/USERCUSTOMIZE/y/a.py uſercuſtomize/a.py \
  .circleci/a.py .CircleCI/x/a.py Dockerfile.py dockerfile.py x/DOCKERFILE.dev.py Dockerfile_x.py x/dockerfile-a.py; do
  bad path "${path//PATH/\"${value}\"}"
done
for value in x/.github/a.py .gitignore/a.py .githubx/a.py my_setup.py setup/a.py conftest2.py noxfile2.py my_sitecustomize.py config.py 'a b.py' "a'\$(x).py" -a.py é.py \
  sitecustomize2/a.py my_sitecustomize/a.py sitecustomize.d/a.py x/usercustomize_/a.py usercustomise/a.py x/.circleci/a.py .circlecix/a.py \
  circleci/a.py circleci.py my_dockerfile.py docker.py x.dockerfile.py dockerfiles/a.py Dockerfile/a.py; do
  good "${path//PATH/\"${value}\"}"
done
good '.covered_files = [".github/x.py", "conftest.py", "pkg/a.py", "setup.cfg"]'
good '.covered_files = [".circleci/x.py", "Dockerfile.py", "pkg/a.py", "sitecustomize/a.py"]'
bad covered '.covered_files = ["pkg/b.py"]'
bad covered '.covered_files = ["pkg/A.py"]'
bad path '.covered_files = ["pkg/a.py", "pkg/a.py"]'
bad path '.covered_files = ["pkg/a.py", "a.py"]'
bad path '.source_files += .source_files'
bad path '.source_files = [.source_files[0], (.source_files[0] | .path = "a.py")] | .covered_files = ["a.py", "pkg/a.py"]'
# U+10000 is after U+FF5E in UTF-8, but before it in JavaScript's order.
good '.covered_files = ["pkg/a.py", "～.py", "𐀀.py"]'
bad path '.covered_files = ["pkg/a.py", "𐀀.py", "～.py"]'
fresh
bundle
jq -c '.covered_files = ["LONE", "pkg/a.py"]' "${D}/bundle.json" | sed 's/LONE/\\ud800/' > "${D}/lone" && mv "${D}/lone" "${D}/bundle.json"
rejected "a lone surrogate in a path" path
check "good_path is the same function as in results.py" /usr/bin/python3 -I -B - "${script}" "${repo}/verify/body/results.py" << 'PY'
import ast, sys
found = []
for name in sys.argv[1:]:
    text = open(name, encoding="utf-8").read()
    found += [ast.get_source_segment(text, node) for node in ast.parse(text).body if getattr(node, "name", "") == "good_path"]
assert len(found) == 2 and found[0] == found[1]
PY

echo "# Edits that the bundle alone shows to be wrong"
edit() { printf '.source_files[0].edits = [%s]' "$(sed -E 's/([0-9-]+),([0-9-]+),(\[[^]]*\])/{start_line: \1, end_line: \2, new_lines: \3}/g' <<< "$1")"; }
bad edits "$(edit '')"
bad edits "$(edit '0,0,["x"]')"
bad edits "$(edit '0,-1,["x"]')"
bad edits "$(edit '-1,1,["x"]')"
bad edits "$(edit '3,1,["x"]')"
bad edits "$(edit '2,1,[]')"
bad edits "$(edit '1,1,["x"], 1,1,["y"]')"
bad edits "$(edit '3,3,["x"], 1,1,["y"]')"
bad edits "$(edit '1,1,["x"], 2,2,["y"]')"
bad edits "$(edit '1,0,["x"], 1,1,["y"]')"
good "$(edit '1,0,["x"], 2,2,["y"]')"
good "$(edit '1,1,["x"], 3,3,["y"]')"
good "$(edit '1,2147483647,["x"]')"
for value in '"a\n"' '"\r"' '"a\r\nb"' null 1 '["x"]'; do bad edits ".source_files[0].edits[0].new_lines = [\"ok\", ${value}]"; done
fresh
bundle
sed -i 's/"new"/"a\\udc00"/' "${D}/bundle.json"
rejected "a lone surrogate in a line" edits
bad edits '.source_files += [.source_files[0] | .path = "pkg/b.py" | .edits = []] | .covered_files += ["pkg/b.py"]'

echo "# The result of edits"
# gives <name> <source> <edits> <result>: with printf escapes.
gives() {
  fresh
  # shellcheck disable=SC2059
  printf "$2" > "${D}/original/pkg/a.py"
  # shellcheck disable=SC2059
  printf "$4" > "${D}/want"
  bundle "$(edit "$3")"
  accepted "$1"
  apply_it
  says "$1: applied" 0 "verifix: bundle apply ok, 1 files patched"
  check "$1: the exact bytes" cmp "${D}/patched/pkg/a.py" "${D}/want"
}
# cannot <name> <reason> <source> <edits>
cannot() {
  fresh
  # shellcheck disable=SC2059
  printf "$3" > "${D}/original/pkg/a.py"
  bundle "$(edit "$4")"
  failed "$1" "$2"
}
gives "insert before line 1" 'a\nb\n' '1,0,["x"]' 'x\na\nb\n'
gives "insert at the end" 'a\nb\n' '3,2,["x"]' 'a\nb\nx\n'
gives "insert at the end, no final line ending" 'a\nb' '3,2,["x"]' 'a\nb\nx'
gives "replace the last line, no final line ending" 'a\nb' '2,2,["x", "y"]' 'a\nx\ny'
gives "delete" 'a\nb\nc\n' '2,2,[]' 'a\nc\n'
gives "delete the last line, no final line ending" 'a\nb' '2,2,[]' 'a'
gives "line numbers are those of the original file" 'a\nb\nc\nd\ne\n' '1,0,["x", "y"], 2,3,[], 5,5,["z"]' 'x\ny\na\nd\nz\n'
gives "an empty line" 'a\n' '1,1,[""]' '\n'
gives "a file that is one line ending" '\n' '2,1,["x"]' '\nx\n'
gives "CRLF" 'a\r\nb\r\n' '2,2,["x", "y"]' 'a\r\nx\r\ny\r\n'
gives "CRLF, no final line ending" 'a\r\nb' '3,2,["x"]' 'a\r\nb\r\nx'
gives "one line without an ending" 'a' '2,1,["x"]' 'a\nx'
gives "a CR inside a line stays" 'a\rb\nc\n' '2,2,["x"]' 'a\rb\nx\n'
gives "two CR before LF: one belongs to the line" 'a\r\r\nb\r\n' '2,2,["x"]' 'a\r\r\nx\r\n'
gives "form feed, U+0085 and U+2028 end no line" 'a\fb\xc2\x85c\xe2\x80\xa8d\ne\n' '2,2,["x"]' 'a\fb\xc2\x85c\xe2\x80\xa8d\nx\n'
gives "a byte order mark stays with line 1" '\xef\xbb\xbfa\nb\n' '2,2,["x"]' '\xef\xbb\xbfa\nx\n'
gives "a byte order mark goes with line 1" '\xef\xbb\xbfa\nb\n' '1,1,["x"]' 'x\nb\n'
gives "NUL and characters outside the BMP" 'a\0\nb\n' '2,2,["𝒳"]' 'a\0\n\xf0\x9d\x92\xb3\n'
cannot "mixed endings" endings 'a\r\nb\n' '1,1,["x"]'
cannot "mixed endings, LF first" endings 'a\nb\r\n' '1,1,["x"]'
cannot "a CR at the end" endings 'a\nb\r' '1,1,["x"]'
cannot "only a CR" endings '\r' '1,1,["x"]'
cannot "a CR at the end of a CRLF file" endings 'a\r\nb\r' '1,1,["x"]'
cannot "an empty file" empty '' '1,0,["x"]'
cannot "no line left" empty 'a\nb\n' '1,2,[]'
cannot "only an empty line without an ending is left: no bytes" empty 'a' '1,1,[""]'
cannot "a start line above the end" range 'a\nb\n' '4,3,["x"]'
cannot "an end line above the end" range 'a\nb\n' '2,3,["x"]'
cannot "a second edit above the end" range 'a\nb\n' '1,1,["x"], 3,3,["x"]'
cannot "Latin-1" encoding 'a\xe9\n' '1,1,["x"]'
cannot "an encoded surrogate" encoding 'a\xed\xa0\x80\n' '1,1,["x"]'

echo "# The source file"
fresh; bundle; echo >> "${D}/original/pkg/a.py"; failed "another version of the file" blob
fresh; bundle; sed -i 's/$/\r/' "${D}/original/pkg/a.py"; failed "a checkout that changed the line endings" blob
fresh; bundle; rm "${D}/original/pkg/a.py"; failed "missing" missing
fresh; bundle; rm -r "${D}/original/pkg"; failed "its directory is missing" missing
fresh; bundle; mv "${D}/original/pkg/a.py" "${D}/original/pkg/c.py"; ln -s c.py "${D}/original/pkg/a.py"; failed "a link to the right file" not_regular
fresh; bundle; mv "${D}/original/pkg/a.py" "${D}/outside.py"; ln -s "${D}/outside.py" "${D}/original/pkg/a.py"; failed "a link to outside" not_regular
fresh; bundle; rm "${D}/original/pkg/a.py"; ln -s none "${D}/original/pkg/a.py"; failed "a dangling link" not_regular
fresh; bundle; mv "${D}/original/pkg" "${D}/original/real"; ln -s real "${D}/original/pkg"; failed "a linked directory" not_regular
fresh; bundle; mv "${D}/original/pkg" "${D}/outside"; ln -s "${D}/outside" "${D}/original/pkg"; failed "a linked directory outside" not_regular
fresh; bundle; mv "${D}/original" "${D}/real"; ln -s real "${D}/original"; failed "the checkout itself is a link" io
fresh; bundle; rm "${D}/original/pkg/a.py"; mkdir "${D}/original/pkg/a.py"; failed "a directory" not_regular
fresh; bundle; rm "${D}/original/pkg/a.py"; mkfifo "${D}/original/pkg/a.py"; failed "a FIFO" not_regular
fresh; bundle; rm -r "${D}/original/pkg"; echo x > "${D}/original/pkg"; failed "its directory is a file" not_regular
make_socket() { /usr/bin/python3 -c 'import os, socket, sys; os.chdir(sys.argv[1]); socket.socket(socket.AF_UNIX).bind("s.py")' "$1"; }
fresh; bundle; make_socket "${D}/original/pkg"; mv "${D}/original/pkg/s.py" "${D}/original/pkg/a.py"; failed "a socket" io
if [[ "$(id -u)" -ne 0 ]]; then
  fresh; bundle; chmod 000 "${D}/original/pkg/a.py"; failed "unreadable" io
  fresh; bundle; chmod 000 "${D}/original/b.py"; failed "another file is unreadable" io
  fresh; bundle; mkdir "${D}/original/x"; chmod 000 "${D}/original/x"; failed "another directory is unreadable" io
fi

echo "# The patched tree"
fresh
(cd "${D}/original" && mkdir -p .git/objects sub/.git empty .github && echo secret > .git/config && echo x > sub/.git/x && echo x > .github/a.py \
  && ln -s b.py link && ln -s none dangling && ln -s /etc outside && ln -s pkg dirlink && ln pkg/a.py hard.py && ln b.py hard-b.py \
  && printf x > $'bad\xff\nname' && printf x > "sp ace" && chmod 755 pkg/a.py && chmod 600 b.py)
bundle
before="$(cd "${D}/original" && find . -printf '%P %y %m %i %n %T@ %l\n' | sort; find "${D}/original" -type f -exec sha256sum {} +)"
apply_it
says "a tree with links and odd names" 0 "verifix: bundle apply ok, 1 files patched"
check "the original tree is not changed" test "${before}" == \
  "$(cd "${D}/original" && find . -printf '%P %y %m %i %n %T@ %l\n' | sort; find "${D}/original" -type f -exec sha256sum {} +)"
list() { (cd "$1" && find . -path ./.git -prune -o ! -type d -printf '%P %y %m %l\0' | sort -z | sha256sum); }
check "the same names, kinds, modes and link targets, without .git" test "$(list "${D}/original")" == "$(list "${D}/patched")"
check "no .git at the top" test ! -e "${D}/patched/.git"
check "a directory without files is copied too" test -d "${D}/patched/empty"
check "only the source file differs" test "$(diff -r --no-dereference --brief --exclude=.git "${D}/original" "${D}/patched")" \
  == "Files ${D}/original/pkg/a.py and ${D}/patched/pkg/a.py differ"
check "another name of the source file keeps the old text" cmp "${D}/patched/hard.py" "${D}/original/pkg/a.py"
check "the edited file is executable, as before" test -x "${D}/patched/pkg/a.py"
check "no file is shared between the trees" test -z "$(find "${D}/patched" -type f -links +1)"
fresh
bundle
# Empty, because a write would clear these bits.
: > "${D}/original/empty.py"
chmod 6755 "${D}/original/empty.py"
apply_it
check "a setuid or setgid bit is not copied" test "${RC} $(stat -c %a "${D}/patched/empty.py")" == "0 755"
fresh
bundle
echo "gitdir: ../elsewhere" > "${D}/original/.git"
apply_it
check "a .git that is a file is left out too" test "${RC}" -eq 0 -a ! -e "${D}/patched/.git"
fresh
bundle '.source_files += [.source_files[0] | .path = "pkg/z.py" | .edits[0].new_lines = ["other"]] | .covered_files += ["pkg/z.py"]'
cp "${D}/original/pkg/a.py" "${D}/original/pkg/z.py"
apply_it
says "two source files" 0 "verifix: bundle apply ok, 2 files patched"
check "two source files: each has its own edit" test "$(sed -n 2p "${D}/patched/pkg/a.py") $(sed -n 2p "${D}/patched/pkg/z.py")" == "new other"
fresh; bundle; mkfifo "${D}/original/fifo"; failed "a FIFO in the tree" not_regular
fresh; bundle; make_socket "${D}/original"; failed "a socket in the tree" not_regular
if mknod "${T}/device" c 1 5 2> /dev/null; then
  fresh; bundle; cp -a "${T}/device" "${D}/original/device"; failed "a device in the tree" not_regular
fi
# pkg/a.py and b.py are 2 files with 24 + 6 bytes.
fresh; bundle; (cd "${D}/original" && mkdir many && cd many && seq 1 9998 | xargs touch)
apply_it
says "10,000 files" 0 "verifix: bundle apply ok, 1 files patched"
rm -r "${D}/patched"
ln -s none "${D}/original/one-more"
failed "10,001 files, one of them a link" tree
fresh; bundle; truncate -s 199999970 "${D}/original/big"
apply_it
says "200,000,000 bytes" 0 "verifix: bundle apply ok, 1 files patched"
rm -r "${D}/patched"
echo -n x > "${D}/original/one-more"
failed "200,000,001 bytes" tree
# Entries are files, links and directories. This tree has 3, and "many" is one.
fresh; bundle; (cd "${D}/original" && mkdir many && cd many && seq 1 29996 | xargs mkdir)
apply_it
says "30,000 entries" 0 "verifix: bundle apply ok, 1 files patched"
rm -r "${D}/patched"
mkdir "${D}/original/one-more"
failed "30,001 entries, most of them directories" tree
levels() { printf 'd/%.0s' $(seq "$1"); }
fresh; bundle; mkdir -p "${D}/original/$(levels 1500)"
apply_it
says "1,500 levels of directories" 0 "verifix: bundle apply ok, 1 files patched"
check "1,500 levels of directories: all are there" test "$(find "${D}/patched/d" | wc -l)" -eq 1500
# The path in the copy is longer than the one in the original, and too long.
fresh; bundle; mkdir -p "${D}/original/$(levels $(((4094 - ${#D} - 9) / 2)))"
apply_it
says "more levels than a path can have in the copy" 11 "verifix: apply failed, reason io"
# The clean-up of a deep tree may leave some of it, but the reason stays.
fresh; bundle; mkdir -p "${D}/original/$(levels 1500)"; mkfifo "${D}/original/$(levels 1500)fifo"
apply_it
says "a FIFO below 1,500 levels" 11 "verifix: apply failed, reason not_regular"
check "a FIFO below 1,500 levels: no patched tree" test ! -e "${D}/patched"
fresh; bundle; truncate -s 5T "${D}/original/pkg/a.py"
start=${SECONDS}
failed "a source file of 5 TiB" tree
check "a source file of 5 TiB: it is not read" test $((SECONDS - start)) -lt 10
# The functions alone, for a file that is not what the look at it before said. A
# file in /proc has the size 0 and more bytes than that.
fresh
mkfifo "${D}/fifo"
ln -s original/b.py "${D}/link"
ln -s b.py "${D}/original/link"
truncate -s 5T "${D}/huge"
cat > "${D}/functions.py" << 'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import bundle
os.chdir(sys.argv[2])
def result(call, *args):
    try:
        return call(*args)
    except (bundle.ApplyFailed, OSError) as error:
        return "io" if isinstance(error, OSError) else str(error)
def copied(source, data, allowed):
    done = result(bundle.copy_file, source, "copy", data, allowed)
    size = os.path.getsize("copy") if os.path.exists("copy") else None
    if size is not None:
        os.unlink("copy")
    return done, size
print(result(bundle.read_target, "original", "b.py", 6), result(bundle.read_target, "original", "b.py", 5),
      result(bundle.read_target, f"/proc/{os.getpid()}", "status", 20))
print(copied("original/b.py", None, 6), copied("original/b.py", None, 5), copied("original/b.py", b"12345", 5),
      copied("original/b.py", b"123456", 5), copied("/proc/self/status", None, 20))
print(copied("link", None, 100), copied("fifo", None, 100))
# More than <most>, so it is refused before the memory for it is asked for.
print(result(bundle.read_target, ".", "huge", 10**12))
# Which files copy_tree copies, and how much each of them may still have. The top
# directory, with b.py and a link of 4 bytes, comes before pkg.
calls = {}
copy = bundle.copy_file
def record(source, target, data, allowed):
    calls[os.fsdecode(source)] = allowed
    return copy(source, target, data, allowed)
bundle.copy_file = record
limits = bundle.read_limits()
bundle.copy_tree(b"original", b"tree", {}, limits)
print(limits["tree_bytes"] - calls["original/pkg/a.py"])
os.rename("huge", "original/pkg/huge")
calls.clear()
print(result(bundle.copy_tree, b"original", b"tree2", {}, limits), "original/pkg/huge" in calls)
# An edit makes a file of 1,804 bytes one of 3. The other file has 200. The result
# is the same in both orders: 203 bytes are allowed, and 202 are not.
os.mkdir("order")
for name, size in (("a.py", 1804), ("z", 200)):
    with open(f"order/{name}", "wb") as file:
        file.write(b"x" * size)
class Listed(list):
    def __enter__(self):
        return self
    def __exit__(self, *_):
        pass
scandir = os.scandir
for backwards in (False, True):
    os.scandir = lambda path: Listed(sorted(scandir(path), key=lambda entry: entry.name, reverse=backwards))
    print(*(result(bundle.copy_tree, b"order", b"order-%d-%d" % (backwards, most), {b"a.py": b"a\n\n"},
                   {**limits, "tree_bytes": most}) for most in (203, 202)))
PY
run "${D}/functions.py" "${repo}/verify/bundle" "${D}"
says "read_target and copy_file stop at their limit, and take only regular files" 0 "b'x = 1\\n' tree tree
(6, 6) ('tree', 0) (5, 5) ('tree', 0) ('tree', 0)
('io', None) ('not_regular', None)
tree
10
tree False
None tree
None tree"
fresh; bundle; truncate -s 5T "${D}/original/huge"
start=${SECONDS}
failed "a file of 5 TiB" tree
check "a file of 5 TiB: none of it is copied" test $((SECONDS - start)) -lt 10
for kind in "mkdir" "touch" "ln -s none"; do
  for name in patched patched.partial; do
    fresh
    bundle
    ${kind} "${D}/${name}"
    apply_it
    says "${name} is there already (${kind})" 11 "verifix: apply failed, reason exists"
    check "${name} is there already (${kind}): it is left alone" test "$(find "${D}" -maxdepth 1 -name 'patched*' -printf '%f')" == "${name}"
  done
done
fresh
bundle
head -c 5000 /dev/zero > "${D}/original/more"
(ulimit -f 1; trap '' XFSZ; apply_it; exit "${RC}")
RC=$?
says "a copy that cannot be written" 11 "verifix: apply failed, reason io"
check "a copy that cannot be written: no tree" test ! -e "${D}/patched" -a ! -e "${D}/patched.partial"

fresh
bundle
# The copy goes wrong without an error: the file has other bytes than intended.
cat > "${D}/miswrite.py" << 'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import bundle
copy = bundle.copy_file
bundle.copy_file = lambda source, target, data, allowed: copy(source, target, data and data[:-1] + b"x", allowed)
with open(sys.argv[2], encoding="utf-8") as file:
    document = json.load(file)
try:
    bundle.apply(document, sys.argv[3], sys.argv[4], bundle.read_limits())
except bundle.ApplyFailed as reason:
    print(reason)
PY
run "${D}/miswrite.py" "${repo}/verify/bundle" "${D}/bundle.json" "${D}/original" "${D}/patched"
says "a patched file that is not what was written: apply fails" 0 io
check "a patched file that is not what was written: no tree" test ! -e "${D}/patched" -a ! -e "${D}/patched.partial"

echo "# Usage and faults"
fresh
bundle
for args in "" "check" "apply" "check ${D}/bundle.json ${commit}" "check ${D}/bundle.json ${commit} ${D}/state x" "scan ${D}/bundle.json ${commit} ${D}/state" \
  "check ${D}/bundle.json ${commit}0 ${D}/state" "check ${D}/bundle.json ${commit^^} ${D}/state" "apply ${D}/bundle.json ${commit} ${D}/original"; do
  # shellcheck disable=SC2086
  run "${script}" ${args}
  says "usage: '${args//${D}\//}'" 1 "::error::verifix: bundle_usage"
done
fresh; bundle; touch "${D}/state/covered.json"; check_it
says "state that is there already" 1 "::error::verifix: bundle_internal_error"
fresh; check_it
says "no bundle" 1 "::error::verifix: bundle_internal_error"
fresh; bundle; mv "${D}/bundle.json" "${D}/x"; ln -s x "${D}/bundle.json"; check_it
says "a bundle that is a link" 1 "::error::verifix: bundle_internal_error"
fresh; mkfifo "${D}/bundle.json"; check_it
says "a bundle that is a FIFO" 10 "verifix: bundle rejected, reason size"
# apply reports the same faults, so that the results can say so.
fresh; apply_it
says "apply, no bundle" 11 "verifix: apply failed, reason io"
fresh; bundle; mkdir "${D}/tool"; cp "${script}" "${D}/tool/"
run "${D}/tool/bundle.py" apply "${D}/bundle.json" "${commit}" "${D}/original" "${D}/patched"
says "apply, no limits.json" 11 "verifix: apply failed, reason io"
for change in 'del(.edits)' '.more = 1' '.edits = 0' '.edits = true' '.edits = "20"' '[]'; do
  fresh
  bundle
  mkdir "${D}/tool"
  cp "${script}" "${D}/tool/"
  jq "${change}" "${repo}/verify/bundle/limits.json" > "${D}/tool/limits.json"
  run "${D}/tool/bundle.py" check "${D}/bundle.json" "${commit}" "${D}/state"
  says "limits.json: ${change}" 1 "::error::verifix: bundle_internal_error"
done
fresh
bundle
(cd "${D}/cwd" && /usr/bin/python3 -I -B "${script}" check "${D}/bundle.json" "${commit}" "${D}/state" > /dev/full 2> "${D}/stderr")
check "a log that is full: exit 1, and nothing on standard error" test "$?:$(cat "${D}/stderr")" == "1:"
check "no log has a path or text of a file" bash -c '! grep -rqE "VFXCANARY|pkg|/tmp" "$1"/*/log "$1"/*/stderr' _ "${T}"
finish
