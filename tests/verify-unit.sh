#!/usr/bin/env bash
# Tests of the runner bundle: what runner-bundle/build.sh refuses, exactly what
# is in the tar, that nothing around the build changes its bytes, and that
# bandit.sh works from the extracted bundle, with a stub in place of Bandit.
# tests/bandit-unit.sh tests bandit.sh itself. The other scripts in the bundle
# have their own files, which this one runs at the end: verify-opengrep.sh,
# verify-results.sh, verify-bundle.sh, verify-driver.sh, and sandbox-unit.sh for
# verify/sandbox/, which is not in the bundle yet. Needs bash, git, jq, perl, yq v4,
# coreutils, GNU tar and /usr/bin/python3, and a user other than root; no network.
#
# Usage: bash tests/verify-unit.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT
unset GITHUB_WORKSPACE
# A locale that is not installed makes every bash print a warning.
export LC_ALL=C

# Written out here, not read from build.sh: the bundle must hold these files.
files=(
  requirements/bandit-1.9.4.lock.txt
  verify/bandit/bandit.ini
  verify/bandit/bandit.sh
  verify/body/results.py
  verify/bundle/bundle.py
  verify/bundle/limits.json
  verify/limits.json
  verify/opengrep/opengrep.sh
  verify/verify.sh
)

n=0
# tree: a new copy D/tree of the files a build needs. The output is D/out.tar.
tree() {
  local file
  n=$((n + 1))
  D="${T}/$n"
  for file in "${files[@]}" runner-bundle/build.sh runner-bundle/SHA256 tests/lib.sh tests/runner-bundle.sh; do
    mkdir -p "${D}/tree/$(dirname "${file}")"
    cp "${repo}/${file}" "${D}/tree/${file}" || exit 1
  done
}
# build <arguments>: runs the copy's builder.
build() {
  timeout 30 bash "${D}/tree/runner-bundle/build.sh" "$@" > "${D}/log" 2>&1
  RC=$?
}

echo "# The contents"
tree
build "${D}/out.tar"
check "a build succeeds" test "${RC}" -eq 0
check "it logs one line" test "$(cat "${D}/log")" == "verifix: runner bundle built, ${#files[@]} files"
ref="${D}/out.tar"
bash "${repo}/runner-bundle/build.sh" "${T}/repo.tar" > /dev/null
check "a copy of the repository gives the same bytes as the repository" cmp "${T}/repo.tar" "${ref}"
# One line per entry: format, type, mode, owner, time and name.
/usr/bin/python3 -I -c '
import sys, tarfile
with tarfile.open(sys.argv[1], "r:") as tar, open(sys.argv[1], "rb") as raw:
    for m in tar:
        raw.seek(m.offset + 257)
        print(raw.read(8), m.type, oct(m.mode), m.uid, m.gid, [m.uname, m.gname], m.mtime, [m.linkname], m.name)
' "${ref}" > "${T}/entries"
for file in "${files[@]}"; do
  echo "b'ustar  \\x00' b'0' 0o644 0 0 ['', ''] 0 [''] ${file}"
done > "${T}/expected"
check "exactly the listed files, in order: regular, mode 0644, owner 0/0, time 0, GNU format" cmp "${T}/entries" "${T}/expected"
B="${T}/bundle"
mkdir "${B}"
check "the tar extracts" tar -xf "${ref}" -C "${B}"
for file in "${files[@]}"; do
  check "${file} is byte-identical to the repository's" cmp "${repo}/${file}" "${B}/${file}"
done
# Nothing calls the sandbox yet, so its files are not in the bundle.
not_bundled=(verify/sandbox/limits.json verify/sandbox/probe.py verify/sandbox/sandbox.sh)
check "every file under verify/ is in the bundle, except the three of the sandbox" \
  test "$(cd "${repo}" && find verify ! -type d | LC_ALL=C sort)" \
  == "$({ cd "${B}" && find verify ! -type d; printf '%s\n' "${not_bundled[@]}"; } | LC_ALL=C sort)"

echo "# The same bytes, whatever is around the build"
# same <name>: the last build succeeded and gave the reference bytes.
same() {
  check "$1" test "${RC}" -eq 0
  check "$1: the same bytes" cmp "${ref}" "${D}/out.tar"
}
for mask in 000 077; do
  tree
  (umask "${mask}"; build "${D}/out.tar"; exit "${RC}")
  RC=$?
  same "umask ${mask}"
done
for var in LC_ALL=C.UTF-8 LC_ALL=C TZ=Pacific/Kiritimati TZ=America/St_Johns POSIXLY_CORRECT=1 \
  TAPE=/nonexistent/tape "TAR_OPTIONS=--format=pax --mtime=@1 --owner=7 --mode=0777 --gzip" TAR_OPTIONS=--exclude=bandit.ini; do
  tree
  (export "${var?}"; build "${D}/out.tar"; exit "${RC}")
  RC=$?
  same "${var}"
done
# The setting above does change a tar made without the builder's protection.
TAR_OPTIONS=--exclude=bandit.ini tar -C "${repo}" -cf "${T}/plain.tar" "${files[@]}"
check "TAR_OPTIONS matters to a plain tar" test "$(tar -tf "${T}/plain.tar" | wc -l)" -eq "$((${#files[@]} - 1))"
for mode in 0600 0755 0777 4755; do
  tree
  (cd "${D}/tree" && chmod "${mode}" "${files[@]}" && touch -d "2001-02-03 04:05:06" "${files[@]}")
  build "${D}/out.tar"
  same "files of mode ${mode}, with another time"
done
tree
chmod -R u=rwx,go= "${D}/tree"
build "${D}/out.tar"
same "private directories"
tree
echo x | tee "${D}/tree/verify/new.sh" "${D}/tree/verify/bandit/.hidden" > "${D}/tree/requirements/bandit.in"
build "${D}/out.tar"
same "other files next to the bundled ones"
tree
mkdir -p "${D}/other/runner-bundle"
(cd "${D}/tree" && CDPATH="${D}/other" timeout 30 bash runner-bundle/build.sh ../out.tar) > "${D}/log" 2>&1
RC=$?
same "relative paths, with CDPATH set"
# A link above the checkout is no reason to refuse it.
tree
ln -s . "${D}/up"
timeout 30 bash "${D}/up/tree/runner-bundle/build.sh" "${D}/out.tar" > "${D}/log" 2>&1
RC=$?
same "a checkout below a linked directory"
# Two names of one file must be two files in the tar, not a file and a link.
tree
ln -f "${D}/tree/verify/limits.json" "${D}/tree/verify/bandit/bandit.ini"
build "${D}/out.tar"
check "hard links become regular files" test "${RC}:$(tar -tvf "${D}/out.tar" | cut -c 1 | sort | uniq -c | tr -d ' ')" == "0:${#files[@]}-"

echo "# Refused"
# refused <name> <code>: the last build failed with this error line and left no
# D/out.tar. Where the output is another path, expect_code is used alone.
refused() {
  expect_code "$1" "$2" "${D}/log" "${RC}"
  check "$1: no output" test ! -e "${D}/out.tar"
}
tree
build
refused "no argument" bundle_usage
build ""
refused "an empty argument" bundle_usage
build "${D}/out.tar" x
refused "two arguments" bundle_usage
build "${D}/none/out.tar"
expect_code "an output directory that does not exist" bundle_output_failed "${D}/log" "${RC}"
echo keep > "${D}/kept"
build "${D}/kept"
expect_code "an output that exists" bundle_output_exists "${D}/log" "${RC}"
check "an output that exists is not changed" test "$(cat "${D}/kept")" == "keep"
ln -s out.tar "${D}/link"
build "${D}/link"
refused "an output that is a dangling link" bundle_output_exists
build "${D}/tree"
expect_code "an output that is a directory" bundle_output_exists "${D}/log" "${RC}"
(ulimit -f 1; build "${D}/out.tar"; exit "${RC}")
RC=$?
refused "a tar that cannot be written in full" bundle_build_failed
bash "${D}/tree/runner-bundle/build.sh" "${D}/out.tar" > /dev/full 2> /dev/null
check "a log that is full: fails" test $? -ne 0
check "a log that is full: no output" test ! -e "${D}/out.tar"
bash "${D}/tree/runner-bundle/build.sh" "${D}/out.tar" >&- 2> /dev/null
check "a closed log: fails" test $? -ne 0
check "a closed log: no output" test ! -e "${D}/out.tar"

for file in "${files[@]}"; do
  tree
  rm "${D}/tree/${file}"
  build "${D}/out.tar"
  refused "${file} missing" bundle_file_invalid
  ln -s "${repo}/${file}" "${D}/tree/${file}"
  build "${D}/out.tar"
  refused "${file} a link to the real file" bundle_file_invalid
  rm "${D}/tree/${file}"
  mkdir "${D}/tree/${file}"
  build "${D}/out.tar"
  refused "${file} a directory" bundle_file_invalid
  rmdir "${D}/tree/${file}"
  mkfifo "${D}/tree/${file}"
  build "${D}/out.tar"
  refused "${file} a FIFO" bundle_file_invalid
done
for dir in requirements verify verify/bandit verify/body verify/bundle verify/opengrep; do
  tree
  mv "${D}/tree/${dir}" "${D}/moved"
  ln -s "${D}/moved" "${D}/tree/${dir}"
  build "${D}/out.tar"
  refused "${dir}/ a link to a directory" bundle_file_invalid
done

echo "# The hash check of tests/runner-bundle.sh fails when it should"
# pin_check: runs the copy's hash check.
pin_check() {
  bash "${D}/tree/tests/runner-bundle.sh" > "${D}/log" 2>&1
  RC=$?
}
# mismatch <name>: it failed on the hash, and printed the actual one.
mismatch() {
  build "${D}/out.tar"
  local actual
  actual="$(sha256sum < "${D}/out.tar")"
  pin_check
  check "$1: fails" test "${RC}" -ne 0
  check "$1: the log has the actual hash and the hint" bash -c \
    'grep -qxF "not ok - the bundle has the committed SHA-256" "$1" && grep -qxF "#   actual: $2" "$1" &&
      grep -qF "put this hash in runner-bundle/SHA256 in the same pull request, after reviewing why it changed" "$1"' _ "${D}/log" "${actual%% *}"
}
tree
echo >> "${D}/tree/verify/bandit/bandit.sh"
mismatch "a changed file"
tree
printf '%064d\n' 0 > "${D}/tree/runner-bundle/SHA256"
mismatch "another pin"
tree
: > "${D}/tree/runner-bundle/SHA256"
mismatch "an empty pin"
tree
rm "${D}/tree/runner-bundle/SHA256"
mismatch "no pin"
tree
echo "# more" >> "${D}/tree/runner-bundle/SHA256"
mismatch "a second line in the pin"
tree
rm "${D}/tree/verify/limits.json"
pin_check
check "a build that fails: fails" test "${RC}" -ne 0

echo "# bandit.sh from the extracted bundle"
# The lock is used only by install, which needs the network, so this checks
# that the path in the script leads to a file.
lock="$(sed -n 's|.*"${here}/\(../../requirements/[^"]*\)".*|\1|p' "${B}/verify/bandit/bandit.sh")"
check "the script names one lock file" test "$(grep -c . <<< "${lock}")" -eq 1
lock_file="requirements/${lock##*/}"
check "the lock file is one of the listed files" grep -qxF -- "${lock_file}" <(printf '%s\n' "${files[@]}")
check "the lock file is where the script looks for it" cmp "${B}/verify/bandit/${lock}" "${repo}/${lock_file}"

RT="${T}/rt"
src="${T}/src"
mkdir -p "${RT}/verifix-bandit/bin" "${src}/pkg" "${src}/.github"
cp "${here}/fixtures/bandit/stub-python.sh" "${RT}/verifix-bandit/bin/python"
chmod 755 "${RT}/verifix-bandit/bin/python"
echo 'x = 1' | tee "${src}/a.py" "${src}/pkg/b.py" "${src}/VFXCANARY.py" "${src}/.github/one.py" > "${src}/.github/two.py"
echo '["a.py","pkg/b.py"]' > "${T}/covered.json"
# run_bundled <mode> <bundle>: the bundle's script, as a workflow would call it.
run_bundled() {
  echo "$1" > "${RT}/verifix-bandit/bin/mode"
  rm -f "${T}/out.json" "${RT}/verifix-bandit/bin/argv"
  (cd "${T}" && RUNNER_TEMP="${RT}" bash "$2/verify/bandit/bandit.sh" run "${src}" "${T}/covered.json" "${T}/out.json") \
    > "${T}/log" 2>&1
  RC=$?
}
run_bundled clean "${B}"
check "a clean run: exit 0" test "${RC}" -eq 0
check "a clean run: the document" jq -e '.run_status == "ok" and [.files[].status] == ["scanned", "scanned"]
  and .error_code == null and .skipped_count == 2' "${T}/out.json"
check "a clean run: the log names the skipped files" test "$(cat "${T}/log")" == "$(printf '%s\n' \
  "verifix: bandit skipped: .github/one.py" "verifix: bandit skipped: .github/two.py" \
  "verifix: bandit 1.9.4: 2 covered files, 0 results, 2 skipped files")"
check "the engine gets the bundle's bandit.ini" grep -qxF "${B}/verify/bandit/bandit.ini" "${RT}/verifix-bandit/bin/argv"
run_bundled findings "${B}"
check "a run with results: exit 0" test "${RC}" -eq 0
check "a run with results: the document has them" jq -e '[.files[].results[].check_id] == ["B101", "B608", "B602"]' "${T}/out.json"

# The same run with one limit changed in a copy of the bundle: two skipped files
# are over a limit of one. So the script reads the bundle's own limits.json.
cp -R "${B}" "${T}/altered"
jq '.skipped_files = 1' "${B}/verify/limits.json" > "${T}/altered/verify/limits.json"
run_bundled clean "${T}/altered"
expect_code "a lower limit in the bundle's limits.json applies" bandit_skipped_limit "${T}/log" "${RC}"
rm "${T}/altered/verify/limits.json"
run_bundled clean "${T}/altered"
expect_code "without limits.json in the bundle, the run is refused" bandit_limits_invalid "${T}/log" "${RC}"
check "and no document is written" test ! -e "${T}/out.json"

# The tests of the other scripts, all at the same time. One that cannot start, or
# that ends early, has no "failed 0" as its last line, so it fails here.
suites=(verify-opengrep verify-results verify-bundle verify-driver sandbox-unit)
for suite in "${suites[@]}"; do
  bash "${here}/${suite}.sh" > "${T}/${suite}.log" 2>&1 &
  pids["$!"]="${suite}"
done
for pid in "${!pids[@]}"; do
  suite="${pids[${pid}]}"
  wait "${pid}"
  rc=$?
  echo "# tests/${suite}.sh"
  cat "${T}/${suite}.log"
  check "tests/${suite}.sh passes" test "${rc}" -eq 0 -a -n "$(tail -n 1 "${T}/${suite}.log" | grep -xE '# passed [1-9][0-9]*, failed 0')"
done
finish
