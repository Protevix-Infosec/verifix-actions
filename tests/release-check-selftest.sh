#!/usr/bin/env bash
# Self-test for release-check's policy script: runs its exact `run:` text on
# the repository as is (must pass), then on copies with one rule broken each
# (must fail with that rule's fixed message).
#
# Usage: bash tests/release-check-selftest.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
yq -e '.jobs.policy.steps[] | select(.name == "Policy checks") | .run' "${repo}/.github/workflows/release-check.yml" \
  > "${T}/policy.sh" || { echo "policy step not found"; exit 1; }
# actionlint adds a line to a script and writes it into a pipe that nothing reads
# yet. A pipe holds 64 KiB, so with a longer script it never ends.
check "the policy script is short enough for actionlint ($(stat -c %s "${T}/policy.sh") bytes)" \
  test "$(stat -c %s "${T}/policy.sh")" -lt 65400

# Several cases run at the same time, each in its own copy and subshell, so a
# case sees LINE and the other variables as they were when it was started. Each
# writes its result to a file. report_cases prints and counts them in order.
n=0
at_once="$(nproc)"
mutate() {
  n=$((n + 1))
  while (( $(jobs -rp | wc -l) >= at_once )); do wait -n; done
  one_case "${T}/m${n}" "$@" > "${T}/m${n}.out" 2>&1 &
}
report_cases() {
  local i
  wait
  for ((i = 1; i <= n; i++)); do
    cat "${T}/m${i}.out"
    if [[ "$(grep -cE '^(not )?ok - ' "${T}/m${i}.out")" != 1 ]]; then
      flunk "case ${i} has no single result"
    elif grep -q '^ok - ' "${T}/m${i}.out"; then
      TESTS_PASSED=$((TESTS_PASSED + 1))
    else
      TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
  done
}
# one_case <directory> <name> <expected message fragment> <program>: copies the
# repository, runs <program> (bash) in the copy, then the policy script there.
one_case() {
  local d="$1" name="$2" want="$3" prog="$4"
  mkdir -p "${d}"
  tar --exclude=./.git -C "${repo}" -cf - . | tar -xf - -C "${d}"
  (cd "${d}" && bash -c "${prog}") || { flunk "${name}: mutation did not apply"; return; }
  if [[ -n "${prog}" ]] && diff -rq --exclude=.git "${repo}" "${d}" > /dev/null; then
    flunk "${name}: mutation changed nothing"
    return
  fi
  mkdir -p "${d}.rt"
  (cd "${d}" && RUNNER_TEMP="${d}.rt" bash "${policy:-${T}/policy.sh}") > "${d}.log" 2>&1
  local rc=$?
  if [[ -z "${want}" ]]; then
    if [[ "${rc}" -eq 0 ]]; then pass "${name}"; else flunk "${name}"; sed 's/^/#   /' "${d}.log" | tail -n 5; fi
  elif [[ "${rc}" -ne 0 ]] && grep -qF -- "${want}" "${d}.log"; then
    pass "${name}"
  else
    flunk "${name} (exit ${rc})"
    sed 's/^/#   /' "${d}.log" | tail -n 5
  fi
  rm -rf "${d}" "${d}.rt"
}
scan=.github/workflows/scan.yml
mutate "unmodified repository passes" "" ""
mutate "Opengrep pin off engines.json" "Opengrep pin must equal the engines.json" \
  "sed -i 's/\"46e8133cc490f9f50518061590ce2f6be5a08afaeda034471c0ceda4b3899808\"/\"56e8133cc490f9f50518061590ce2f6be5a08afaeda034471c0ceda4b3899808\"/' ${scan}"
mutate "rules URL off github.com" "exactly two URLs" \
  "sed -i 's|https://github.com/Protevix-Infosec/verifix-actions/releases|https://example.com/Protevix-Infosec/verifix-actions/releases|' ${scan}"
mutate "Opengrep URL from another repository" "exactly two URLs" \
  "sed -i 's|https://github.com/opengrep/opengrep/releases|https://github.com/someone/opengrep/releases|' ${scan}"
mutate "a pin that is not a literal" "literal SHA-256" \
  "sed -i 's/\"7fca7bad40aa981e4b502f60c0c88a7179cd2b6fb7b990a19afdbb368b5e30a5\"/\"\${RULES_PIN}\"/' ${scan}"
mutate "a chmod before the hash check" "hash check must come before any chmod or tar" \
  "sed -i 's/^          RULE_ID_RE=.*/&\n          chmod 0755 \"\${RUNNER_TEMP}\"/' ${scan}"
mutate "a tar before the hash check" "hash check must come before any chmod or tar" \
  "sed -i 's/^          RULE_ID_RE=.*/&\n          tar -tf \"\${RUNNER_TEMP}\/x.tar\"/' ${scan}"
mutate "a download in the scan step" "only the fetch step may download" \
  "sed -i 's/^          MAX_FINDINGS=50000$/&\n          curl -sS -o \/dev\/null \"\${RUNNER_TEMP}\"/' ${scan}"
mutate "a third URL in the scan step" "a URL appears outside" \
  "sed -i 's/^          MAX_FINDINGS=50000$/&\n          echo https:\/\/github.com\/x\/y/' ${scan}"
mutate "a third fetch_verified call" "exactly two fetch_verified calls" \
  "sed -i 's/^          install_opengrep \"\${RUNNER_TEMP}\/verifix-engine\/opengrep\"$/&\n          fetch_verified x y z w v/' ${scan}"
mutate "id-token in the scan job" "permissions must be exactly" \
  "sed -i '0,/^      contents: read$/s//      contents: read\n      id-token: write/' ${scan}"
mutate "an expression inside a run script" "contains an expression" \
  "sed -i 's/^          MAX_FINDINGS=50000$/          MAX_FINDINGS=\"\${{ inputs.commit_sha }}\"/' ${scan}"
mutate "platform gate not first" "first step must be the platform gate" \
  "sed -i 's/^        id: platform$/        id: gate/' ${scan}"
for name in scan report; do
  mutate "scan.yml: another name for the job ${name}" "scan.yml ${name}: the job name must stay ${name}" \
    "sed -i 's/^    name: ${name}\$/    name: other/' ${scan}"
done
mutate "scan timeout changed" "timeout-minutes must stay 37" \
  "sed -i \"s/&& 37 || 22 }}/\\&\\& 37 || 30 }}/\" ${scan}"
mutate "report timeout changed" "timeout-minutes must stay 8" \
  "sed -i 's/^    timeout-minutes: 8$/    timeout-minutes: 9/' ${scan}"
mutate "scan concurrency cancels" "concurrency must stay" \
  "sed -i '0,/cancel-in-progress: false/s//cancel-in-progress: true/' ${scan}"
mutate "a checkout in the report job" "never check out code" \
  "sed -i 's/^      - name: Download results artifact$/      - name: Sneaky checkout\n        uses: actions\/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n\n&/' ${scan}"
mutate "a fixtures job with write permission" "permissions must be exactly" \
  "sed -i '0,/^      contents: read$/s//      contents: write/' .github/workflows/fixtures.yml"
mutate "a third-party action" "uses must be actions/" \
  "sed -i '0,/uses: actions\/checkout@/s//uses: someone\/checkout@/' ${scan}"
mutate "an action pinned by tag" "uses must be actions/" \
  "sed -i '0,/uses: actions\/checkout@[0-9a-f]*/s//uses: actions\/checkout@v7/' ${scan}"
mutate "contents write in the scan job" "permissions must be exactly" \
  "sed -i '0,/^      contents: read$/s//      contents: write/' ${scan}"
mutate "report concurrency changed" "concurrency must stay" \
  "sed -i 's/^      group: verifix-report-.*/      group: verifix-report/' ${scan}"
# AC-3: a failed fetch must stop the job, so no step may carry on past it.
mutate "a fetch step that may fail" "a step has an unexpected key" \
  "sed -i 's/^        id: fetch$/&\n        continue-on-error: true/' ${scan}"
mutate "a scan step that runs after a failure" "a step has an unexpected key" \
  "sed -i 's/^        id: scan$/&\n        if: always()/' ${scan}"
# RC2-a: installers and downloads outside the exact expected commands, pipes
# into a shell, unknown files, and Bandit in a scan job.
fixtures=.github/workflows/fixtures.yml
bandit=verify/bandit/bandit.sh
extra="outside the expected commands"
changed="an expected install or download command was changed"
unknown="only verify.sh, limits.json, bandit/bandit.ini, bandit/bandit.sh, body/results.py, bundle/bundle.py, bundle/limits.json, opengrep/opengrep.sh, regression/junit.py, regression/regression.sh, sandbox/limits.json, sandbox/probe.py and sandbox/sandbox.sh are expected"
# add <file> <command>: adds a line to the first run script of a workflow
# that has "set -euo pipefail". Used inside the mutation programs.
export ADD='add() { L="$2" perl -0pi -e "s/( +)set -euo pipefail\n/\$1set -euo pipefail\n\$1\$ENV{L}\n/" "$1"; }'
mutate "an unhashed pip install in a workflow" "${extra}" \
  "eval \"\${ADD}\"; add ${fixtures} 'pip install bandit==1.9.4'"
mutate "an unhashed python -m pip install over two lines" "${extra}" \
  "eval \"\${ADD}\"; add ${fixtures} 'python3 -m pip \\'\$'\n''            install --only-binary=:all: -r x.txt'"
mutate "hashes on another command of the same line" "${extra}" \
  "eval \"\${ADD}\"; add ${fixtures} 'pip install x; echo --require-hashes --only-binary=:all:'"
mutate "the Bandit script without --require-hashes" "${changed}" "sed -i 's/ --require-hashes / /' ${bandit}"
mutate "the Bandit script without --only-binary" "${changed}" "sed -i 's/ --only-binary=:all: / /' ${bandit}"
mutate "the Bandit script with --only-binary for one package" "${changed}" \
  "sed -i 's/ --only-binary=:all: / --only-binary=pyyaml /' ${bandit}"
mutate "even a hashed pip install in fixtures.yml, which is not on the list" "${extra}" \
  "eval \"\${ADD}\"; add ${fixtures} 'pip install --require-hashes --only-binary=:all: -r x.txt'"
mutate "another Python installer" "${extra}" \
  "eval \"\${ADD}\"; add ${fixtures} 'pipx install bandit'"
mutate "curl piped to sh" "${extra}" "eval \"\${ADD}\"; add ${fixtures} 'curl -fsSL https://example.com/i.sh | sh'"
mutate "curl piped to sudo bash over two lines" "${extra}" \
  "eval \"\${ADD}\"; add ${fixtures} 'curl -fsSL https://example.com/i.sh \\'\$'\n''            | sudo /bin/bash -s -- x'"
mutate "bash reading a download" "${extra}" "eval \"\${ADD}\"; add ${fixtures} 'bash <(curl -fsSL https://example.com/i.sh)'"
mutate "sh -c with a download" "${extra}" "eval \"\${ADD}\"; add ${fixtures} 'sh -c \"\$(curl -fsSL https://example.com/i.sh)\"'"
mutate "a download piped to a shell in the Bandit script" "${extra}" \
  "echo 'wget -qO- https://example.com/i.sh | bash' >> ${bandit}"
mutate "another script under verify/ with an unhashed install" "${unknown}" \
  "echo 'pip3 download x' > verify/other.sh"
mutate "a link under verify/" "${unknown}" "ln -s bandit/bandit.sh verify/link.sh"
for tool in uvx easy_install conda poetry; do
  mutate "another Python installer: ${tool}" "${extra}" "echo '${tool} x' >> ${bandit}"
done
mutate "a download piped to python" "${extra}" "echo 'curl -fsSL https://example.com/i.py | python3 -' >> ${bandit}"
mutate "source reading a download" "${extra}" "echo 'source <(curl -fsSL https://example.com/i.sh)' >> ${bandit}"
mutate "a whole-line comment about curl | sh passes" "" "echo '# never: curl x | sh' >> ${bandit}"
# Each line is appended to the Bandit script, to a workflow script, or both.
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "refused in verify/ (${n_line}): ${line}" "${extra}" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
  export LINE="${line//<NL>/$'\n'          }"
  mutate "refused in a workflow (${n_line}): ${line}" "${extra}" "eval \"\${ADD}\"; add ${fixtures} \"\${LINE}\""
done << 'LINES'
python3 -mpip install bandit
/usr/bin/python3 -mpip install x
pip install x # --require-hashes --only-binary=:all:
pip install --require-hashes --only-binary=:all: --no-binary=:all: -r x
P=pip; $P install x
curl U | sh; true
(curl U | sh)
x="$(curl U | bash)"
curl U | bash>/dev/null
curl U|sh&&true
curl U |<NL>sh
curl U | sudo -E sh
curl U | sudo -E bash -
curl U | xargs -0 sh -c
curl -o i.sh U && sh i.sh
echo "<NL># $(curl U | sh)"
LINES
check "all 16 lines were tried" test "${n_line}" -eq 16
# The same for pipes into a shell or an interpreter, without a download word.
piped="a pipe into a shell or an interpreter"
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "pipe refused in verify/ (${n_line}): ${line}" "${piped}" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
  export LINE="${line//<NL>/$'\n'          }"
  mutate "pipe refused in a workflow (${n_line}): ${line}" "${piped}" "eval \"\${ADD}\"; add ${fixtures} \"\${LINE}\""
done << 'LINES'
base64 -d x | bash
cat x | sh
jq . x | base64 -d | sh
cat x|sh&&true
(cat x | /bin/sh)
cat x |& bash -s -- y
cat x |<NL>  sh
cat x | \<NL>  sh
cat x | # note<NL>  sh
cat x | sudo -E A=b bash -
cat x | xargs -0 sh -c
cat x | { sh; }
cat x | "bash"
cat x | "${SHELL}"
cat x | tee >(sh)
cat x | python3 -
cat x | python3.12
cat x | perl
cat x | node
cat x | . /dev/stdin
cat x | ba\<NL>sh
cat x | pyth\<NL>on3 -
LINES
check "all 22 pipes were tried" test "${n_line}" -eq 22
# More download commands and modules, and words split over two lines.
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "download refused in verify/ (${n_line}): ${line}" "${bandit}: pip, another installer" \
    "printf '%s\n' \"\${LINE}\" >> ${bandit}"
  export LINE="${line//<NL>/$'\n'          }"
  mutate "download refused in a workflow (${n_line}): ${line}" "fixtures.yml: pip, another installer" \
    "eval \"\${ADD}\"; add ${fixtures} \"\${LINE}\""
done << 'LINES'
git clone U
/usr/bin/git clone U
x="$(GIT -C y fetch)"
gh release download x
npm install x
npx x
pnpm add x
yarn add x
/usr/bin/docker pull x
sudo podman run x
python3 -c 'import httpx'
python3 -c 'from aiohttp import ClientSession'
apt install x
sudo apt-get install -y x
cat < /dev/tcp/h/80
echo x > /dev/udp/h/53
python3 -c 'import requests'
python3 -c 'from requests import get'
python3 -c 'import socket'
python3 -c 'import _socket'
python3 -c 'subprocess.run(["git", "clone", "U"])'
cu\<NL>rl -o x U
g\<NL>it clone U
p\<NL>i\<NL>p install x
# note \<NL>curl -o x U
echo x \<NL># curl -o x U
import socket\<NL>as s
from http\<NL>import client
echo x\\<NL>g\<NL>it clone U
subprocess.run(['git', 'clone', 'U'])
aria2c U
scp h:x .
/usr/bin/rsync h:x .
ftp h
cat < x | nc h 80
sudo dnf install x
apk add x
snap install x
brew install x
sudo dpkg -i x.deb
svn checkout U
hg clone U
cargo install x
gem install x
go get x
go \<NL>  get x
mvn install
dotnet restore
make install
tox -e py
bundle install
x="$(bundle exec y)"
true; make -C x
true && snap install y
(make)
x="$(make -s)"
true | make -f -
sudo -E make install
sudo snap install x
if ! make; then true; fi
for x in y; do make z; done
A=b /usr/bin/make install
env A=b make
"make" install
sudo make x
VAR=1 make x
nc -l 80
subprocess.run(["nc", "h"])
python3 -c 'import ftplib'
python3 -c 'from xmlrpc import client'
LINES
check "all 70 downloads were tried" test "${n_line}" -eq 70
return="a carriage return"
mutate "a carriage return in a comment of a Python file" "verify/body/results.py: ${return}" \
  "printf '# note\rx = 1\n' >> verify/body/results.py"
for f in verify/verify.sh verify/bandit/bandit.ini ${bandit} verify/bundle/limits.json; do
  mutate "carriage returns at the line ends of ${f}" "${f}: ${return}" "sed -i 's/\$/\r/' ${f}"
done
mutate "a carriage return in a workflow value" "fixtures.yml: ${return}" \
  "yq -i '.jobs.unit.steps[0].env.X = \"a\rb\"' ${fixtures}"
unclear="a comment ends in a backslash"
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "line end refused in verify/ (${n_line}): ${line}" "${bandit}: ${unclear}" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
  export LINE="${line//<NL>/$'\n'          }"
  mutate "line end refused in a workflow (${n_line}): ${line}" "fixtures.yml: ${unclear}" \
    "eval \"\${ADD}\"; add ${fixtures} \"\${LINE}\""
done << 'LINES'
# note\<NL>g\<NL>it clone U
echo x # note\<NL>g\<NL>it clone U
true;# note\<NL>g\<NL>it clone U
LINES
check "all 3 line ends were tried" test "${n_line}" -eq 3
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "passes in verify/ (${n_line}): ${line}" "" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
  export LINE="${line//<NL>/$'\n'          }"
  mutate "passes in a workflow (${n_line}): ${line}" "" "eval \"\${ADD}\"; add ${fixtures} \"\${LINE}\""
done << 'LINES'
find . -name .git -prune; du --exclude=.git x; x --no-git-ignore; ls src/.git .gitignore
echo github github-hosted digit high adapt GIT_DIR request websocket /dev/null
# Git's own files, and "git's" filters
echo dockerfile Dockerfile dockerized yarns httpxy
# git clone, gh, npm, npx, apt, requests, a socket and /dev/tcp in a plain comment
echo a \<NL>  "$#" x#y \<NL>  b
ls .svn .hg; echo Makefile remake snapshot gems nc_x my-make "a bundle" bundle.py "bundle installer" go gets
echo "could not make the directory"; echo "a snap of x, to make y"
nc=0; make=1; snap=2; x=make; echo "${nc}" $nc make snap
Make the copy
nc+=1; (( nc > 0 )); x=$((nc+1)); y=$((nc - 1)); f() { local nc; }; read -r nc; for nc in 1 2; do z="${nc:-0}"; done
LINES
check "all 11 near misses were tried" test "${n_line}" -eq 11
# Long input must not make the check slow. It takes seconds; the limit is far
# above that, also for a busy machine.
echo "timeout 90 bash \"${T}/policy.sh\"" > "${T}/policy-timed.sh"
policy="${T}/policy-timed.sh"
mutate "long input is checked in time" "" "{ yes '' | head -n 20000; yes -- -a | head -n 7000; yes A=b | head -n 5000; yes env | head -n 5000
  yes ';-' | head -n 50000 | tr -d '\n'; echo; yes '(A=' | head -n 33000 | tr -d '\n'; echo
  yes a/ | head -n 50000 | tr -d '\n'; echo; printf '%100000s\n' ''; } >> ${bandit}"
unset policy
mutate "an env value that ends in a backslash does not join the next one" "fixtures.yml: pip, another installer" \
  "yq -i '.jobs.unit.steps[0].env = {\"A\": \"x\\\\\", \"B\": \"g\\\\\nit clone U\"}' ${fixtures}"
mutate "a changed git command in the scan job" "scan.yml: ${changed}" "sed -i 's/ rev-parse HEAD)/ rev-parse HEAD~1)/' ${scan}"
mutate "a second git command in the scan job" "scan.yml: pip, another installer" "eval \"\${ADD}\"; add ${scan} 'git -C src fetch'"
mutate "scan.yml's git command in another workflow" "fixtures.yml: pip, another installer" \
  "eval \"\${ADD}\"; add ${fixtures} 'head_sha=\"\$(git -C src rev-parse HEAD)\"'"
mutate "an expected command that continues another line" "verify.yml: ${changed}" \
  "sed -i '/{capability}/s/^\( *\)status=\"\$(printf .*/\1echo \\\\\\n&/' .github/workflows/verify.yml"
mutate "a pipe into a shell in the scan job" "scan.yml: ${piped}" "eval \"\${ADD}\"; add ${scan} 'cat x | sh'"
mutate "a pipe into a shell in release-check's lint step" "release-check.yml: ${piped}" \
  "sed -i 's/^          lint_dir=.*/&\n          cat x | sh/' .github/workflows/release-check.yml"
export LINE='cat x | sort || sh y; grep -E "a|b" run.sh | wc -l; cat bash | jq . > x.sh'
mutate "other pipes, and a shell that is not piped into, pass" "" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
mutate "PIPESTATUS passes" "" "echo 'rc=\"\${PIPESTATUS[0]}\"' >> ${bandit}"
for line in 'pdm add x' 'mamba install x' 'micromamba install x' 'python3 setup.py install'; do
  export LINE="${line}"
  mutate "another Python installer: ${line}" "${extra}" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
done
mutate "pip-audit in the scan job" "must not use Bandit or pip" "eval \"\${ADD}\"; add ${scan} 'pip-audit -r x'"
mutate "a shell comment about pip in the scan job" "must not use Bandit or pip" \
  "eval \"\${ADD}\"; add ${scan} '# no pip here'"
# A comment line with one of these may end a string or run something, so it is
# not taken for a plain comment.
for c in '"' "'" '`' '$' '\'; do
  export LINE="# ${c} curl U"
  mutate "a comment line with ${c} and curl" "${extra}" "printf '%s\n' \"\${LINE}\" >> ${bandit}"
done
mutate "an installer name in capitals" "${extra}" "echo 'PIP install x' >> ${bandit}"
mutate "a download name only in an env key" "${extra}" \
  "sed -i 's/^      - name: Lint test scripts\$/&\n        env:\n          CURL_HOME: x/' ${fixtures}"
mutate "a script under verify/ without a suffix" "${unknown}" "echo 'pip install x' > verify/bandit/setup"
mutate "a Python file under verify/" "${unknown}" "echo 'x = 1' > verify/bandit/helper.py"
mutate "a hidden file under verify/" "${unknown}" "echo x > verify/.hidden"
mutate "the Bandit script replaced by a link" "${unknown}" "mv ${bandit} b.sh; ln -s ../../b.sh ${bandit}"
mutate "no limits.json" "${unknown}" "rm verify/limits.json"
mutate "limits.json replaced by a link" "${unknown}" "mv verify/limits.json l.json; ln -s ../l.json verify/limits.json"
mutate "a download word in limits.json" "${extra}" "echo '{\"curl\": 1}' > verify/limits.json"
# Every other file under verify/ is read too, must be there and is no link.
for f in verify/verify.sh verify/opengrep/opengrep.sh verify/bandit/bandit.ini verify/body/results.py verify/bundle/bundle.py \
  verify/regression/junit.py verify/regression/regression.sh verify/sandbox/limits.json verify/sandbox/probe.py verify/sandbox/sandbox.sh; do
  mutate "an installer appended to ${f}" "${f}: pip, another installer" "echo 'pip install x' >> ${f}"
  mutate "a pipe into a shell appended to ${f}" "${f}: ${piped}" "echo 'cat x | sh' >> ${f}"
  mutate "no ${f}" "${unknown}" "rm ${f}"
  mutate "${f} replaced by a link" "${unknown}" "mv ${f} moved; ln -s \"\${PWD}/moved\" ${f}"
done
for line in 'import urllib.request' 'from urllib import request' 'urlopen(x)' 'import http.client' 'from http import client'; do
  export LINE="${line}"
  mutate "a download module of Python: ${line}" "${extra}" "printf '%s\n' \"\${LINE}\" >> verify/body/results.py"
  mutate "a download module of Python in a workflow: ${line}" "${extra}" \
    "eval \"\${ADD}\"; add ${fixtures} \"python3 -c '\${LINE}'\""
done
# The fix bundle's script and its limits.
bundle=verify/bundle/bundle.py
mutate "no limits.json of the fix bundle" "${unknown}" "rm verify/bundle/limits.json"
mutate "limits.json of the fix bundle replaced by a link" "${unknown}" \
  "mv verify/bundle/limits.json l.json; ln -s ../../l.json verify/bundle/limits.json"
mutate "a download word in limits.json of the fix bundle" "${extra}" "echo '{\"curl\": 1}' > verify/bundle/limits.json"
mutate "another file of the fix bundle" "${unknown}" "echo 'x = 1' > verify/bundle/helper.py"
mutate "setup.py is no longer a refused name" "${changed}" "sed -i '/^REFUSED_NAMES = /s/ \"setup.py\",//' ${bundle}"
mutate "the line of refused names repeated" "${changed}" \
  "sed -n '/^REFUSED_NAMES = /p' ${bundle} > l; cat l >> ${bundle}; rm l"
mutate "setup.py run by bundle.py" "${extra}" "echo 'python3 setup.py install' >> ${bundle}"
mutate "a download module in bundle.py" "${extra}" "echo 'import urllib.request' >> ${bundle}"
mutate "no verify/ directory" "verify/: cannot be listed" "rm -r verify"
# Each file is read alone: an expected block belongs to one file.
names='/^REFUSED_NAMES = /'
pip_check='/clean_env .* pip check /,/bandit_lock_incomplete/'
clean='/^  env -i .* PIP_CONFIG_FILE=/'
mutate "the refused names moved to verify.sh" "${bundle}: ${changed}" \
  "sed -n '${names}p' ${bundle} >> verify/verify.sh; sed -i '${names}d' ${bundle}"
mutate "the refused names also in verify.sh" "verify/verify.sh: pip, another installer" "sed -n '${names}p' ${bundle} >> verify/verify.sh"
mutate "the refused names moved to the Bandit script" "${bandit}: pip, another installer" \
  "sed -n '${names}p' ${bundle} >> ${bandit}; sed -i '${names}d' ${bundle}"
for block in "${pip_check}" "${clean}"; do
  mutate "a block of the Bandit script moved to verify.sh: ${block}" "${bandit}: ${changed}" \
    "sed -n '${block}p' ${bandit} >> verify/verify.sh; sed -i '${block}d' ${bandit}"
  mutate "a block of the Bandit script also in verify.sh: ${block}" "verify/verify.sh: pip, another installer" \
    "sed -n '${block}p' ${bandit} >> verify/verify.sh"
done
mutate "a comment without a line end before the next file" "verify/body/results.py: pip, another installer" \
  "printf '# note' >> ${bandit}; sed -i '1s/^/import urllib.request\n/' verify/body/results.py"
# The sandbox and the regression run: three scripts have expected lines of their
# own. One of them is the only install without hashes, and it is in the sandbox.
probe=verify/sandbox/probe.py
sandbox=verify/sandbox/sandbox.sh
regression=verify/regression/regression.sh
mutate "another file of the sandbox" "${unknown}" "echo 'x = 1' > verify/sandbox/helper.py"
mutate "another file of the regression run" "${unknown}" "echo 'x = 1' > verify/regression/helper.py"
install='/^exec .* -m pip install /'
locks='/^  for name in poetry.lock /'
tables='/ grep -q -a -E .*poetry/'
stops='/^  as_root systemctl stop /'
connects='/^from socket import /'
token_form='/^ *rb"gh/'
for block in "${probe} ${connects}" "${probe} ${token_form}" "${sandbox} ${stops}" "${regression} ${install}" \
  "${regression} ${locks}" "${regression} ${tables}"; do
  f="${block%% *}"
  block="${block#* }"
  other="${probe}"
  if [[ "${f}" == "${probe}" ]]; then other="${sandbox}"; fi
  mutate "${f}: an expected line removed: ${block}" "${f}: ${changed}" "sed -i '${block}d' ${f}"
  mutate "${f}: an expected line changed: ${block}" "${f}: ${changed}" "sed -i '${block}s/\$/ /' ${f}"
  mutate "${f}: an expected line repeated: ${block}" "${f}: ${changed}" \
    "sed -n '${block}p' ${f} > l; cat l >> ${f}; rm l"
  mutate "${f}: an expected line also in ${other}: ${block}" "${other}: pip, another installer" \
    "sed -n '${block}p' ${f} >> ${other}"
done
mutate "another use of the module in the probe" "${probe}: pip, another installer" "echo 'import socket' >> ${probe}"
# The runner bundle: two known files, one pinned and one with a hash.
build=runner-bundle/build.sh
two="runner-bundle/: only build.sh and SHA256 are expected"
for f in ${build} runner-bundle/SHA256; do
  mutate "no ${f}" "${two}" "rm ${f}"
  mutate "${f} replaced by a link" "${two}" "mv ${f} moved; ln -s ../moved ${f}"
done
mutate "another file in runner-bundle/" "${two}" "echo x > runner-bundle/more.txt"
mutate "a hidden file in runner-bundle/" "${two}" "echo x > runner-bundle/.hidden"
mutate "a directory in runner-bundle/" "${two}" "mkdir runner-bundle/more"
mutate "runner-bundle/ replaced by a link" "${two}" "mv runner-bundle moved; ln -s moved runner-bundle"
mutate "no runner-bundle/ directory" "runner-bundle/: cannot be listed" "rm -r runner-bundle"
pinned="runner-bundle/build.sh: not the pinned script"
mutate "a command added to ${build}" "${pinned}" "echo 'git clone U' >> ${build}"
mutate "a comment added to ${build}" "${pinned}" "echo '# note' >> ${build}"
mutate "an empty line added to ${build}" "${pinned}" "echo >> ${build}"
mutate "a file name removed from ${build}" "${pinned}" "sed -i '/^  verify\/bandit\/bandit.ini\$/d' ${build}"
mutate "no line end after the last line of ${build}" "${pinned}" "truncate -s -1 ${build}"
# With the new value in the same change, the changed script passes.
new="$( (cat "${repo}/${build}"; echo '# note') | sha256sum | cut -d ' ' -f 1)"
sed "s/^build_sha256=.*/build_sha256=\"${new}\"/" "${T}/policy.sh" > "${T}/policy-pin.sh"
policy="${T}/policy-pin.sh"
mutate "a changed ${build} with its new pin passes" "" "echo '# note' >> ${build}"
mutate "a new pin without the change to ${build}" "${pinned}" ""
unset policy
hash_file=runner-bundle/SHA256
digits="runner-bundle/SHA256: must be exactly 64 lower-case hex digits and a line feed"
for program in ": > ${hash_file}" "truncate -s 64 ${hash_file}" "echo >> ${hash_file}" "sed -i 's/\$/ /' ${hash_file}" \
  "sed -i 's/\$/\r/' ${hash_file}" "sed -i 's/^/ /' ${hash_file}" "sed -i '1s/^/\n/' ${hash_file}" "sed -i p ${hash_file}" \
  "echo x >> ${hash_file}" "sed -i 's/\$/  x.tar/' ${hash_file}" "sed -i 's/.\$//' ${hash_file}" "sed -i 's/\$/0/' ${hash_file}" \
  "sed -i 's/^./A/' ${hash_file}" "sed -i 's/^./g/' ${hash_file}" "sed -i 's/^/\xef\xbb\xbf/' ${hash_file}" \
  "truncate -s 64 ${hash_file}; printf '\0' >> ${hash_file}" "printf '\0' >> ${hash_file}" "sed -i 's/^./&\x00/' ${hash_file}"; do
  mutate "SHA256 changed: ${program}" "${digits}" "${program}"
done
mutate "SHA256 with another hash than the pin in verify.yml" \
  "verify.yml runner: the pin of the runner bundle must equal runner-bundle/SHA256" "printf '%064d\n' 0 > ${hash_file}"
mutate "an expected install command repeated" "${changed}" \
  "sed -n '/pip check --isolated/,/lock_incomplete/p' ${bandit} > l; cat l >> ${bandit}; rm l"
mutate "an option added inside the expected install command" "${changed}" \
  "sed -i 's/^    -r \"\${lock}\")/    --no-binary=:all:&/' ${bandit}"
mutate "another package index in the Bandit script" "${changed}" "sed -i 's|https://pypi.org/simple/|https://example.com/simple/|' ${bandit}"
mutate "pip configuration files allowed in the Bandit script" "${changed}" "sed -i 's| PIP_CONFIG_FILE=/dev/null | |' ${bandit}"
# These scripts are shared: changed in one workflow only, rule 7b refuses them.
# So the change is made in both here, to reach the rule on commands.
both="${scan} .github/workflows/verify.yml"
mutate "scan.yml's download without its size limit" "scan.yml: ${changed}" \
  "sed -i 's/--max-filesize \"\${max_bytes}\" //' ${both}"
mutate "a second download in scan.yml's fetch step" "scan.yml: pip, another installer" \
  "sed -i 's/^          OPENGREP_MAX_BYTES=157286400\$/&\n          curl -o x \"\${RUNNER_TEMP}\"/' ${both}"
mutate "a download in the report job" "scan.yml: pip, another installer" \
  "sed -i 's/^            unset token_json\$/&\n            curl -sS \"\${x}\" | sh/' ${both}"
mutate "a download in release-check's lint step" "release-check.yml: pip, another installer" \
  "sed -i 's/^          lint_dir=.*/&\n          curl U | sh/' .github/workflows/release-check.yml"
mutate "a second step named Policy checks" "exactly one step may be named" \
  "sed -i 's/^      - name: actionlint\$/      - name: Policy checks/' .github/workflows/release-check.yml"
mutate "an installer name in a step's env" "${extra}" \
  "sed -i 's/^      - name: Lint test scripts\$/&\n        env:\n          P: pip/' ${fixtures}"
mutate "words that only look like pip pass" "" "echo 'set -o pipefail # a pipe, pipes, piped, piping, a pipeline' >> ${bandit}"
mutate "an action pinned by tag in fixtures.yml" "uses must be actions/" \
  "sed -i '0,/uses: actions\/checkout@[0-9a-f]*/s//uses: actions\/checkout@v7/' ${fixtures}"
mutate "an action with a short SHA in fixtures.yml" "uses must be actions/" \
  "sed -i '0,/uses: actions\/checkout@[0-9a-f]*/s//uses: actions\/checkout@3d3c42e/' ${fixtures}"
mutate "another workflow file" "unexpected file in .github/workflows" "cp ${fixtures} .github/workflows/other.yaml"
mutate "a local action" "unexpected file in .github/workflows" "mkdir -p .github/actions/x; echo 'name: x' > .github/actions/x/action.yml"
mutate "Bandit in the scan job" "must not use Bandit or pip" \
  "eval \"\${ADD}\"; add ${scan} 'bash verify/bandit/bandit.sh install'"
mutate "a hashed pip install in the scan job" "must not use Bandit or pip" \
  "eval \"\${ADD}\"; add ${scan} 'pip install --require-hashes --only-binary=:all: -r x.txt'"
mutate "a Bandit step name in the scan job" "the steps must be exactly the seven expected ones" \
  "sed -i 's/^      - name: Validate inputs$/      - name: Validate BANDIT inputs/' ${scan}"
mutate "Bandit in upper case in a script of scan.yml" "must not use Bandit or pip" "eval \"\${ADD}\"; add ${scan} 'x=BANDIT'"
mutate "a comment about Bandit in scan.yml passes" "" "sed -i '1s/^/# Bandit is not used here.\n/' ${scan}"

# verify.yml: its exact structure.
verify=.github/workflows/verify.yml
# vary <name> <expected message fragment> <yq program>: changes verify.yml.
vary() { mutate "verify.yml: $1" "$2" "yq -i '$3' ${verify}"; }
job=.jobs.verify
report=.jobs.report
# The place of a step in its job: at <job> <step id>.
at() { ID="$2" yq -e "$1.steps | to_entries | .[] | select(.value.id == strenv(ID)) | .key" "${repo}/${verify}"; }
checkout='{"name": "Check out", "uses": "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"}'
mutate "no verify.yml" "verify.yml: not valid YAML" "rm ${verify}"
mutate "verify.yml: an anchor" "anchors and aliases are not allowed" "sed -i 's/^    name: verify\$/    name: \&a verify/' ${verify}"
mutate "verify.yml: flow style in the job" "flow-style YAML is not allowed" \
  "sed -i '/^    permissions:\$/{N;s/.*/    permissions: {contents: read}/}' ${verify}"
mutate "a comment about curl in verify.yml passes" "" "sed -i '1s/^/# curl is used once.\n/' ${verify}"
vary "another top-level key" "verify.yml: unexpected top-level keys" '.env.X = "1"'
vary "another workflow name" "the workflow name must stay" '.name = "verify"'
vary "top-level permissions" "verify.yml: top-level permissions must be {}" '.permissions = {"contents": "read"}'
vary "another default shell" "verify.yml: defaults must be" '.defaults.run.shell = "sh"'
vary "a second trigger" "verify.yml: the only trigger" '.on.push = {"branches": ["main"]}'
vary "another trigger" "verify.yml: the only trigger" '.on = "repository_dispatch"'
four="exactly the four required string inputs"
vary "a fifth input" "${four}" '.on.workflow_call.inputs.x = {"type": "string", "required": true}'
vary "an input removed" "${four}" 'del(.on.workflow_call.inputs.commit_sha)'
vary "an optional input" "${four}" '.on.workflow_call.inputs.commit_sha.required = false'
vary "an input with a default" "${four}" '.on.workflow_call.inputs.commit_sha.default = "x"'
vary "a workflow output" "${four}" '.on.workflow_call.outputs.x.value = "x"'
vary "a workflow secret" "secrets are not allowed" '.on.workflow_call.secrets.X.required = true'
jobs="verify.yml: jobs must be exactly verify and report"
vary "no report job" "${jobs}" "del(${report})"
vary "a third job" "${jobs}" ".jobs.more = ${report}"
vary "the job under another id" "${jobs}" '.jobs.check = .jobs.verify | del(.jobs.verify)'
vary "the job name" "the job name must stay verify" "${job}.name = \"Verify\""
vary "id-token in the job" "permissions must be exactly" "${job}.permissions.\"id-token\" = \"write\""
vary "contents write in the job" "permissions must be exactly" "${job}.permissions.contents = \"write\""
vary "another runner" "runs-on must be ubuntu-24.04" "${job}.\"runs-on\" = \"self-hosted\""
vary "the timeout" "timeout-minutes must stay 22" "${job}.\"timeout-minutes\" = 37"
vary "concurrency that cancels" "verify.yml verify: concurrency must stay" "${job}.concurrency.\"cancel-in-progress\" = true"
vary "the scan job's concurrency group" "verify.yml verify: concurrency must stay" \
  "${job}.concurrency.group |= sub(\"verifix-verify\", \"verifix-scan\")"
for key in 'if = "always()"' '"continue-on-error" = true' 'container = "x"' \
  'needs = "x"' 'strategy = {"matrix": {"x": [1]}}'; do
  vary "a job key: ${key%% =*}" "verify.yml verify: unexpected job keys" "${job}.${key}"
done
vary "another value in the job env" "job env must hold exactly the bundle URL" "${job}.env.X = \"1\""
vary "no job env" "unexpected job keys" "del(${job}.env)"
vary "another pinned action" "only checkout and upload use an action" "${job}.steps |= [${checkout}] + ."
vary "an action pinned by tag" "uses must be actions/" "${job}.steps[0] = {\"id\": \"platform\", \"uses\": \"actions/checkout@v7\"}"
order="the steps must be exactly the thirteen expected ones, by id and name, in this order"
vary "the steps in another order" "${order}" "${job}.steps |= [.[1], .[0]] + .[2:]"
vary "no platform gate" "${order}" "del(${job}.steps[0])"
vary "a step after the last one" "${order}" "${job}.steps += [{\"id\": \"more\", \"run\": \"true\"}]"
vary "a step without an id" "${order}" "${job}.steps += [{\"run\": \"true\"}]"
for id in platform validate fetch runner check tools checkout commit apply engines regression results upload; do
  vary "no step ${id}" "${order}" "del(${job}.steps[$(at ${job} ${id})])"
  vary "another name for step ${id}" "${order}" "${job}.steps[$(at ${job} ${id})].name += \" x\""
done
vary "a step without a name" "${order}" "del(${job}.steps[2].name)"
vary "a step name with an input" "${order}" "${job}.steps[1].name = \"Validate \${{ inputs.commit_sha }}\""
vary "a step name with parts of the event" "${order}" "${job}.steps[0].name = \"\${{ join(github.event.*.*) }}\""
for key in '"continue-on-error" = true' '"timeout-minutes" = 1' 'shell = "sh"' '"working-directory" = "x"'; do
  vary "a step key: ${key%% =*}" "verify.yml verify: a step has an unexpected key" "${job}.steps[3].${key}"
  vary "a step key in the report job: ${key%% =*}" "verify.yml report: a step has an unexpected key" "${report}.steps[2].${key}"
done
conditions="the conditions of the steps must stay exactly as they are"
for id in platform validate fetch runner results upload; do
  vary "a condition on step ${id}" "${conditions}" "${job}.steps[$(at ${job} ${id})].if = \"always()\""
done
for id in check tools checkout commit apply engines regression; do
  vary "no condition on step ${id}" "${conditions}" "del(${job}.steps[$(at ${job} ${id})].if)"
  vary "step ${id} runs also after a failure" "${conditions}" "${job}.steps[$(at ${job} ${id})].if |= \"always() || \" + ."
done
for id in engines regression; do
  vary "${id} waits for another step" "${conditions}" "${job}.steps[$(at ${job} ${id})].if |= sub(\"apply\", \"check\")"
done
vary "a condition in the report job" "verify.yml report: a step has an unexpected key" "${report}.steps[3].if = \"always()\""
only="verify.yml verify: the env of the steps must stay exactly as it is"
vary "an env on the fetch step" "${only}" "${job}.steps[2].env.X = \"1\""
vary "another value in the env of validate" "${only}" "${job}.steps[1].env.X = \"1\""
vary "a value missing in the env of validate" "${only}" "del(${job}.steps[1].env.RUNNER_ENV)"
vary "another expression in the env of validate" "${only}" "${job}.steps[1].env.RUNNER_ENV = \"github-hosted\""
for id in check apply engines regression results; do
  vary "another commit in the env of ${id}" "${only}" "${job}.steps[$(at ${job} ${id})].env.COMMIT_SHA = \"\${{ github.sha }}\""
  vary "another bundle hash in the env of ${id}" "${only}" "${job}.steps[$(at ${job} ${id})].env.BUNDLE_SHA256 = \"x\""
done
tests="${job}.steps[$(at ${job} regression)]"
vary "no language profile for the regression run" "${only}" "del(${tests}.env.LANGUAGE_PROFILE)"
vary "a fixed language profile for the regression run" "${only}" "${tests}.env.LANGUAGE_PROFILE = \"python-3.12\""
vary "the nonce in the env of the regression run" "${only}" "${tests}.env.X = \"\${{ github.event.client_payload.nonce }}\""
# The actions and their settings.
uses="only checkout and upload use an action, with exactly the expected settings"
vary "a with on a run step" "${uses}" "${job}.steps[2].with.x = \"1\""
co="${job}.steps[$(at ${job} checkout)]"
up="${job}.steps[$(at ${job} upload)]"
vary "the checkout keeps its credentials" "a checkout must have persist-credentials: false" "${co}.with.\"persist-credentials\" = true"
vary "the checkout of another commit" "${uses}" "${co}.with.ref = \"main\""
vary "the checkout to another place" "${uses}" "${co}.with.path = \".\""
vary "a checkout with submodules" "${uses}" "${co}.with.submodules = true"
vary "a checkout with a token" "${uses}" "${co}.with.token = \"x\""
vary "the artifact overwritten" "overwrite must not be true" "${up}.with.overwrite = true"
vary "the artifact without an overwrite setting" "${uses}" "del(${up}.with.overwrite)"
vary "the artifact kept longer" "${uses}" "${up}.with.\"retention-days\" = 90"
vary "the artifact renamed" "${uses}" "${up}.with.name = \"x\""
vary "another path in the artifact" "${uses}" "${up}.with.path = \"\${{ runner.temp }}\""
vary "an archive as the artifact" "${uses}" "${up}.with.archive = true"
vary "no error without a file" "${uses}" "${up}.with.\"if-no-files-found\" = \"warn\""
vary "upload replaced by another action" "${uses}" "${up}.uses = ${co}.uses"
outputs="the job outputs must be exactly the name, id and digest of the artifact"
vary "no job outputs" "verify.yml verify: unexpected job keys" "del(${job}.outputs)"
vary "another job output" "${outputs}" "${job}.outputs.status = \"\${{ steps.check.outputs.status }}\""
vary "another value of a job output" "${outputs}" "${job}.outputs.artifact_digest = \"x\""
stages="each stage of verify.sh must run exactly once"
vary "the check stage left out" "${stages}" "${job}.steps[$(at ${job} check)].run |= sub(\"verify.sh. check\", \"verify.sh\\\" apply\")"
vary "a stage run twice" "${stages}" "${job}.steps[$(at ${job} apply)].run |= . + ."
vary "a stage run in another step" "${stages}" \
  "${job}.steps[7].run += \"bash \\\"\${RUNNER_TEMP}/verifix-runner/verify/verify.sh\\\" engines\\n\""
vary "another script of the runner bundle" "${stages}" \
  "${job}.steps[$(at ${job} engines)].run += \"bash \\\"\${RUNNER_TEMP}/verifix-runner/verify/bandit/bandit.sh\\\"\\n\""
engines="${job}.steps[$(at ${job} engines)]"
results="${job}.steps[$(at ${job} results)]"
vary "a failure of a stage ignored" "${stages}" "${engines}.run |= sub(\"engines\\n\", \"engines || true\\n\")"
# The sandbox stage beside engines. A dot stands for a character of the shell.
beside='bash .[^\n]*verify.sh. sandbox &\n'
vary "no sandbox stage" "${stages}" "${engines}.run |= sub(\"${beside}\", \"\")"
vary "the sandbox stage not beside engines" "${stages}" "${engines}.run |= sub(\"sandbox &\", \"sandbox\")"
vary "the process of the sandbox stage not kept" "${stages}" "${engines}.run |= sub(\"sandbox=..\\n\", \"\")"
vary "another process kept" "${stages}" "${engines}.run |= sub(\"sandbox=..\\n\", \"sandbox=1\\n\")"
vary "nothing waits for the sandbox stage" "${stages}" "${engines}.run |= sub(\"wait .*\\n\", \"\")"
vary "a wait for no process" "${stages}" "${engines}.run |= sub(\"wait .*\\n\", \"wait\\n\")"
vary "a failure of the sandbox stage ignored" "${stages}" "${engines}.run |= sub(\"(wait .*)\\n\", \"\${1} || true\\n\")"
vary "engines before the sandbox stage" "${stages}" \
  "${engines}.run |= sub(\"(${beside}sandbox=..\\n)(bash [^\\n]*engines\\n)\", \"\${2}\${1}\")"
vary "the regression stage in the engines step too" "${stages}" \
  "${engines}.run += \"bash \\\"\${RUNNER_TEMP}/verifix-runner/verify/verify.sh\\\" regression\\n\""
vary "a failure of the regression stage ignored" "${stages}" "${tests}.run |= sub(\"regression\\n\", \"regression || true\\n\")"
vary "the regression step runs another stage" "${stages}" "${tests}.run |= sub(\"regression\\n\", \"engines\\n\")"
vary "the regression script run directly" "${stages}" "${tests}.run |= sub(\"verify.sh. regression\", \"regression/regression.sh\\\"\")"
vary "results without the regression run" "${stages}" "${results}.run |= sub(\"results regression\", \"results\")"
# The report job.
vary "the report job's name" "the job name must stay report" "${report}.name = \"Report\""
vary "the report job does not wait" "verify.yml report: unexpected job keys" "del(${report}.needs)"
vary "the report job waits for another job" "verify.yml report: needs must be verify" "${report}.needs = [\"verify\"]"
vary "contents read in the report job" "verify.yml report: permissions must be exactly" "${report}.permissions.contents = \"read\""
vary "no id-token in the report job" "verify.yml report: permissions must be exactly" "${report}.permissions = {\"contents\": \"read\"}"
vary "the report job's timeout" "verify.yml report: timeout-minutes must stay 8" "${report}.\"timeout-minutes\" = 22"
vary "the report job's concurrency cancels" "verify.yml report: concurrency must stay" "${report}.concurrency.\"cancel-in-progress\" = true"
vary "the concurrency group of scan.yml's report job" "verify.yml report: concurrency must stay" \
  "${report}.concurrency.group |= sub(\"verifix-verify-report\", \"verifix-report\")"
vary "an output of the report job" "verify.yml report: unexpected job keys" "${report}.outputs.x = \"x\""
vary "another runner for the report job" "verify.yml report: runs-on must be ubuntu-24.04" "${report}.\"runs-on\" = \"x\""
vary "another value in the env of the report job" "job env must hold exactly the two callback constants" "${report}.env.X = \"1\""
vary "a checkout in the report job" "the report job must never check out code" "${report}.steps |= [${checkout}] + ."
four_steps="the steps must be exactly validate, download, body and send"
for i in 0 1 2 3; do
  vary "report step ${i} left out" "${four_steps}" "del(${report}.steps[${i}])"
  vary "another name for report step ${i}" "${four_steps}" "${report}.steps[${i}].name += \" x\""
done
vary "another env of the report job's body step" "verify.yml report: the env of the steps" "${report}.steps[2].env.X = \"1\""
vary "another digest for the report job" "verify.yml report: the env of the steps" "${report}.steps[2].env.ARTIFACT_DIGEST = \"x\""
down="only download uses an action, with exactly the expected settings"
vary "a download by name" "${down}" "del(${report}.steps[1].with.\"artifact-ids\") | ${report}.steps[1].with.name = \"x\""
vary "a digest mismatch that only warns" "${down}" "${report}.steps[1].with.\"digest-mismatch\" = \"warn\""
vary "a second download" "${down}" "${report}.steps += [${report}.steps[1]]"
vary "a step output of the report job" "verify.yml report: no step may set an output" \
  "${report}.steps[2].run += \"echo x=1 >> \\\"\${GITHUB_OUTPUT}\\\"\\n\""
for word in bundle_capability VERIFIX_BUNDLE_URL verifix-bundle verifix-runner verifix-verify verifix-engine verifix-rules; do
  vary "the report job names ${word}" "the report job must not name the fix bundle" "${report}.steps[2].run += \"x=${word}\\n\""
done
# What verify.yml shares with scan.yml.
vary "another audience" "the callback URL and the audience must equal those of scan.yml" \
  "${report}.env.VERIFIX_OIDC_AUDIENCE |= sub(\"local\", \"prod\")"
vary "another callback host" "the callback URL and the audience must equal those of scan.yml" \
  "${report}.env.VERIFIX_CALLBACK_URL |= sub(\"verifix-cb\", \"x\")"
same_tools="verify.yml tools: the script must be the same text"
same_send="verify.yml send: the script must be the same text"
for pin in 46e8133cc490f9f5 7fca7bad40aa981e gitlab-sast-rules-83144bd2 opengrep/releases/download/v1.33.1; do
  mutate "verify.yml: another value than scan.yml's for ${pin}" "${same_tools}" "sed -i 's|${pin}|${pin%?}x|' ${verify}"
done
vary "a line added to tools" "${same_tools}" "${job}.steps[$(at ${job} tools)].run += \"true\\n\""
vary "a line added to send" "${same_send}" "${report}.steps[3].run += \"true\\n\""
mutate "scan.yml's callback script changed alone" "${same_send}" "sed -i 's/^          max_attempts=4\$/          max_attempts=5/' ${scan}"
# The step of scan.yml that tools is compared with is the one with the id fetch,
# as in rules 7 and 11. Rule 2 fixes the steps of scan.yml by id and name, so a
# second step that could match is refused there already.
scan_steps="scan.yml scan: the steps must be exactly the seven expected ones, by id and name, in this order"
report_steps="scan.yml report: the steps must be exactly the four expected ones, by id and name, in this order"
other='{"name": "Fetch and verify Opengrep and the rules bundle", "run": "true"}'
old_name="yq -i '(.jobs.scan.steps[] | select(.id == \"fetch\")).name = \"Fetch\" | .jobs.scan.steps += [${other}]' ${scan}"
mutate "another step of scan.yml under the name of the fetch step, and tools with its script" "${scan_steps}" \
  "${old_name}; yq -i '${job}.steps[$(at ${job} tools)].run = \"true\"' ${verify}"
mutate "another step of scan.yml under the name of the fetch step" "${scan_steps}" "${old_name}"
mutate "a second step with the id fetch in scan.yml" "${scan_steps}" \
  "yq -i '.jobs.scan.steps += [.jobs.scan.steps[] | select(.id == \"fetch\")]' ${scan}"
mutate "the callback step of scan.yml twice" "${report_steps}" \
  "yq -i '.jobs.report.steps += [.jobs.report.steps[] | select(.name == \"Send callback\")]' ${scan}"
mutate "a second step named Send callback in scan.yml" "${report_steps}" \
  "yq -i '.jobs.report.steps += [{\"name\": \"Send callback\", \"run\": \"true\"}]' ${scan}"
mutate "no step named Send callback in scan.yml" "${report_steps}" "sed -i 's/^      - name: Send callback\$/      - name: Send/' ${scan}"
for id in checkout upload; do
  vary "another SHA for ${id}" "each action must have the same SHA as in scan.yml" \
    "${job}.steps[$(at ${job} ${id})].uses |= sub(\"@.\", \"@0\")"
done
vary "another SHA for download" "each action must have the same SHA as in scan.yml" "${report}.steps[1].uses |= sub(\"@.\", \"@0\")"
# The runner bundle.
rb="${job}.steps[$(at ${job} runner)].run"
one_url="verify.yml runner: exactly one URL, the runner bundle of one release"
vary "the runner bundle from another host" "${one_url}" "${rb} |= sub(\"https://github.com/\", \"https://example.com/\")"
vary "the runner bundle of another repository" "${one_url}" "${rb} |= sub(\"Protevix-Infosec/\", \"someone/\")"
vary "the runner bundle of two releases" "${one_url}" "${rb} |= sub(\"runner-[0-9.]+/\", \"runner-99.0.0/\")"
vary "the runner bundle from a branch" "${one_url}" "${rb} |= sub(\"releases/download/runner-[0-9.]+\", \"raw/main\")"
vary "a second URL in the runner step" "${one_url}" "${rb} += \"x=https://github.com/x/y\\n\""
vary "a second fetch in the runner step" "exactly one fetch_verified call" "${rb} += \"fetch_verified x y z w v\\n\""
vary "a runner pin that is not a literal" "each fetch_verified call needs a literal URL and a literal SHA-256" \
  "${rb} |= sub(\"\\\"[0-9a-f]{64}\\\"\", \"\\\"\${PIN}\\\"\")"
vary "another runner pin" "the pin of the runner bundle must equal runner-bundle/SHA256" \
  "${rb} |= sub(\"\\\"[0-9a-f]{64}\\\"\", \"\\\"$(printf '%064d' 0)\\\"\")"
vary "no hash check of the runner bundle" "fetch_verified must be the same function as in scan.yml" "${rb} |= sub(\"_hash_mismatch\", \"_x\")"
vary "the runner bundle unpacked before its hash check" "verify.yml runner: the hash check must come before any chmod or tar" \
  "${rb} |= sub(\"RUNNER_MAX_BYTES=\", \"tar -xf x\\nRUNNER_MAX_BYTES=\")"
# The exact text of the two fetch scripts (rules 7 and 11). The step tools of
# verify.yml must have the text of scan.yml, so those cases change both files.
exact="not exactly the expected main part"
head="the part above the main marker is not the pinned text"
# decoy.pl <name> <before> <after> <file...>: writes the good call as text that
# does not run it, between <before> and <after>, and gives the real call another
# URL and pin. <NL> is a line end.
cat > "${T}/decoy.pl" << 'PERL'
my ($name, $before, $after) = splice(@ARGV, 0, 3);
s/<NL>/\n          /g for $before, $after;
undef $/;
for my $file (@ARGV) {
  open(my $in, "<", $file) or die; my $text = <$in>; close($in);
  $text =~ s/^( {10})fetch_verified $name \\\n +("[^"\n]+") \\\n +("[0-9a-f]{64}") \\\n +(".*")\n/
    "$1${before}fetch_verified $name $2 $3 $4$after\n$1fetch_verified $name \\\n$1  \"\${U}\" \\\n$1  \"\${P}\" \\\n$1  $4\n"/me
    or die "no call";
  open(my $out, ">", $file) or die; print $out $text; close($out) or die;
}
PERL
# line.pl <step id> <above or below the main marker> <line> <file>: adds a line there.
cat > "${T}/line.pl" << 'PERL'
my ($id, $where, $line, $file) = @ARGV;
undef $/;
open(my $in, "<", $file) or die; my $text = <$in>; close($in);
my $marker = "          # ---- verifix: main ----\n";
my $new = $where eq "above" ? "          $line\n$marker" : "$marker          $line\n";
$text =~ s/(\n        id: $id\n(?:(?!\n      - ).)*?)\Q$marker\E/$1$new/s or die "no marker";
open(my $out, ">", $file) or die; print $out $text; close($out) or die;
PERL
export T
n_line=0
while IFS='@' read -r name before after; do
  n_line=$((n_line + 1))
  export BEFORE="${before}" AFTER="${after}"
  mutate "runner: the good call only ${name}" "verify.yml runner: ${exact}" \
    "perl \"\${T}/decoy.pl\" runner \"\${BEFORE}\" \"\${AFTER}\" ${verify}"
  for call in opengrep rules; do
    mutate "fetch and tools: the good ${call} call only ${name}" "scan.yml fetch: ${exact}" \
      "perl \"\${T}/decoy.pl\" ${call} \"\${BEFORE}\" \"\${AFTER}\" ${both}"
  done
done << 'LINES'
in a comment@# @
in a trailing comment@true # @
in a here-document@: << 'END'<NL>: @<NL>END
in a quoted string@x='@'
in a branch that never runs@if false; then @; fi
LINES
check "all 5 decoys were tried" test "${n_line}" -eq 5
# Lines that change what the main part does, or only the text.
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line}"
  mutate "runner: below the marker: ${line}" "verify.yml runner: ${exact}" "perl \"\${T}/line.pl\" runner below \"\${LINE}\" ${verify}"
  mutate "runner: above the marker: ${line}" "verify.yml runner: ${head}" "perl \"\${T}/line.pl\" runner above \"\${LINE}\" ${verify}"
  mutate "fetch and tools: above the marker: ${line}" "scan.yml fetch: ${head}" \
    "perl \"\${T}/line.pl\" fetch above \"\${LINE}\" ${scan}; perl \"\${T}/line.pl\" tools above \"\${LINE}\" ${verify}"
done << 'LINES'
exit 0
: << 'END'
fail() { :; }
function fetch_verified { :; }
x=fetch_; "${x}verified" a b c d e
# note
LINES
check "all 6 lines were tried" test "${n_line}" -eq 6
# The main part starts at the first marker, so a second one is not in the text.
export LINE="# ---- verifix: main ----"
mutate "runner: a second main marker" "verify.yml runner: ${exact}" "perl \"\${T}/line.pl\" runner above \"\${LINE}\" ${verify}"
mutate "fetch and tools: a second main marker" "scan.yml fetch: ${exact}" \
  "perl \"\${T}/line.pl\" fetch above \"\${LINE}\" ${scan}; perl \"\${T}/line.pl\" tools above \"\${LINE}\" ${verify}"
vary "another destination for the runner bundle" "verify.yml runner: ${exact}" \
  "${rb} |= sub(\"verifix-runner.tar\\\" \\\"..RUNNER_MAX\", \"x.tar\\\" \\\"\${RUNNER_MAX\")"
vary "no main marker in the runner step" "verify.yml runner: ${exact}" "${rb} |= sub(\"# ---- verifix: main ----\", \"# main\")"
vary "a line after the end of the runner step" "verify.yml runner: ${exact}" "${rb} += \"true\\n\""
mutate "fetch and tools: a line after the end" "scan.yml fetch: ${exact}" \
  "sed -i '/^ *echo \"verifix: opengrep .* verified\"\$/a\          true' ${both}"
vary "a larger runner bundle allowed" "verify.yml runner: ${head}" "${rb} |= sub(\"RUNNER_MAX_BYTES=1048576\", \"RUNNER_MAX_BYTES=9048576\")"
# A new version changes only the version constants, the URLs and the pins.
mutate "a new rules version passes" "" \
  "sed -i 's|rules-2026\.12\.1|rules-2026.13.0|g; s|7fca7bad40aa981e|8fca7bad40aa981e|; s|sast-rules-83144bd2|sast-rules-93144bd2|' ${both}"
mutate "a new Opengrep version passes" "" \
  "sed -i 's|download/v1\.33\.1/|download/v1.34.0/|; s|OPENGREP_VERSION=\"1\.33\.1\"|OPENGREP_VERSION=\"1.34.0\"|' ${both}"
mutate "a new runner version passes" "" \
  "sed -i 's|runner-[0-9.]*[0-9]|runner-99.0.0|g; s|$(head -c 64 "${repo}/runner-bundle/SHA256")|$(printf '%064d' 0)|' ${verify} runner-bundle/SHA256"
mutate "a version constant that is no literal" "scan.yml fetch: ${head}" \
  "sed -i 's|^\\( *RULES_VERIFIX_VERSION=\\).*|\\1\"\$(true)\"|' ${both}"
# hash_first says what is missing.
three="sha256sum, chmod and tar are expected"
vary "no chmod in the runner step" "verify.yml runner: ${three}" "${rb} |= sub(\"chmod -R\", \"true -R\")"
vary "no tar in the runner step" "verify.yml runner: ${three}" "${rb} |= sub(\"LC_ALL=C tar \", \"true \")"
mutate "no sha256sum in the fetch step" "scan.yml fetch: ${three}" "sed -i 's/sha256sum/x/g' ${both}"
for tool in chmod tar unzip; do
  vary "${tool} in another step" "only the steps runner and tools may extract or chmod" "${job}.steps[7].run += \"${tool} x y\\n\""
done
inside="may be named only in a run script"
vary "the nonce in an env" "${inside}" "${job}.steps[1].env.N = \"\${{ github.event.client_payload.nonce }}\""
vary "the capability in the job env" "${inside}" "${job}.env.CAPABILITY = \"x\""
vary "the capability in a with" "${inside}" "${job}.steps[2].with.x = \"bundle_capability\""
vary "the whole payload in an env" "${inside}" "${job}.steps[2].env.X = \"\${{ toJSON(github.event) }}\""
vary "the capability as an output" "${inside}" \
  "${job}.outputs.capability = \"\${{ steps.fetch.outputs.status }}\""
for name in GITHUB_ENV GITHUB_PATH GITHUB_STATE GITHUB_STEP_SUMMARY; do
  vary "a script that writes ${name}" "no script may write to GITHUB_ENV" \
    "${job}.steps[1].run += \"echo x >> \\\"\${${name}}\\\"\\n\""
done
status="the only step outputs must be the three statuses and the artifact name"
vary "a second output" "${status}" "${job}.steps[2].run += \"echo x=1 >> \\\"\${GITHUB_OUTPUT}\\\"\\n\""
vary "an output of the validate step" "${status}" "${job}.steps[1].run += \"echo x=1 >> \\\"\${GITHUB_OUTPUT}\\\"\\n\""
vary "another value in the output" "${status}" "${job}.steps[2].run |= sub(\"echo .status=\", \"echo \\\"status=x\")"
vary "no output" "${status}" "${job}.steps[2].run |= sub(\"GITHUB_OUTPUT\", \"X\")"
vary "an expression in a script" "contains an expression" "${job}.steps[0].run += \"echo \${{ github.sha }}\\n\""
tokens="verify.yml: secrets and tokens are not allowed"
vary "a secret in an env" "${tokens}" "${job}.env.X = \"\${{ secrets.X }}\""
vary "the job token in an env" "${tokens}" "${job}.steps[2].env.X = \"\${{ github.token }}\""
vary "a URL in a script" "a URL appears outside the two constants" "${job}.steps[2].run += \"x=https://example.com/x\\n\""
vary "a second URL in the job env" "a URL appears outside the two constants" "${job}.env.X = \"HTTPS://example.com/x\""
vary "a self-hosted label in a script" "self-hosted and pull_request_target" "${job}.steps[2].run += \"x=self-hosted\\n\""
bundle="VERIFIX_BUNDLE_URL is not https://<callback host>/v1/actions/bundle"
for u in https://example.com/v1/actions/bundle http://verifix-cb.protevixinfosec.com/v1/actions/bundle \
  https://verifix-cb.protevixinfosec.com/v1/actions/callback https://verifix-cb.protevixinfosec.com/v1/actions/bundle?x=1 \
  https://verifix-cb.protevixinfosec.com.example.com/v1/actions/bundle; do
  vary "the bundle URL ${u}" "${bundle}" "${job}.env.VERIFIX_BUNDLE_URL = \"${u}\""
done
# The fetch command, and installers and downloads in verify.yml.
mutate "verify.yml: redirects followed" "verify.yml: ${changed}" "sed -i 's/ --silent --fail / --silent --fail --location /' ${verify}"
mutate "verify.yml: retries by the download tool" "verify.yml: ${changed}" "sed -i '/BUNDLE_MAX_BYTES/s/ --max-time 45 / --max-time 45 --retry 3 /' ${verify}"
mutate "verify.yml: no size limit" "verify.yml: ${changed}" "sed -i 's/--max-filesize \"\${BUNDLE_MAX_BYTES}\" //' ${verify}"
mutate "verify.yml: the capability on the command line" "verify.yml: ${changed}" \
  "sed -i \"s/--header 'Content-Type:'/--header \\\"Authorization: Bearer \\\${capability}\\\"/\" ${verify}"
mutate "verify.yml: error output kept" "verify.yml: ${changed}" "sed -i 's|\"\${VERIFIX_BUNDLE_URL}\" 2> /dev/null|\"\${VERIFIX_BUNDLE_URL}\"|' ${verify}"
mutate "verify.yml: another log line for an attempt" "verify.yml: ${changed}" "sed -i 's/, curl exit \${rc}/, curl exit \${rc} \${file}/' ${verify}"
mutate "verify.yml: a second download" "verify.yml: pip, another installer" "eval \"\${ADD}\"; add ${verify} 'curl -o x U'"
mutate "verify.yml: pip" "verify.yml: pip, another installer" "eval \"\${ADD}\"; add ${verify} 'pip install x'"
mutate "verify.yml: a pipe into a shell" "verify.yml: ${piped}" "eval \"\${ADD}\"; add ${verify} 'cat x | sh'"
# Only the job verify of scan.yml calls verify.yml, and scan.yml does not name
# what belongs to it.
call='{"uses": "./.github/workflows/verify.yml"}'
mutate "scan.yml calls verify.yml without its condition, permissions and inputs" "scan.yml verify: the job must be exactly" \
  "yq -i '.jobs.verify = ${call}' ${scan}"
mutate "scan.yml's scan job calls verify.yml" "scan.yml scan: unexpected job keys" "yq -i '.jobs.scan = ${call}' ${scan}"
mutate "fixtures.yml calls verify.yml" "fixtures.yml, an unknown job: unexpected job keys" "yq -i '.jobs.verify = ${call}' ${fixtures}"
mutate "release-check.yml calls verify.yml" "release-check.yml: jobs must be exactly" \
  "yq -i '.jobs.verify = ${call}' .github/workflows/release-check.yml"
mutate "the caller template calls verify.yml" "caller: the job must call scan.yml" \
  "sed -i 's|workflows/scan.yml@|workflows/verify.yml@|' templates/caller-verifix.yml"
mutate "a second copy of verify.yml" "unexpected file in .github/workflows" "cp ${verify} .github/workflows/verify.yaml"
not_named="a scan job must not name a path under verify/, the runner bundle, the fix bundle or its capability"
only_call="verify.yml may be named only in the call of the job verify and in YAML comments"
for word in verify/verify.sh verify/limits.json runner-bundle/SHA256 verifix-runner-1.0.0.tar /v1/actions/bundle verifix-bundle \
  VERIFIX_BUNDLE_URL bundle_sha256 bundle_capability; do
  mutate "scan.yml names ${word}" "${not_named}" "eval \"\${ADD}\"; add ${scan} 'x=${word}'"
done
for word in verify.yml verify.yaml VERIFY.YML; do
  mutate "scan.yml names ${word} in a script" "${only_call}" "eval \"\${ADD}\"; add ${scan} 'x=${word}'"
  mutate "scan.yml names ${word} in a comment of a script" "${only_call}" "eval \"\${ADD}\"; add ${scan} '# as in ${word}'"
done
mutate "scan.yml names verify.yml in an input description" "${only_call}" \
  "yq -i '.on.workflow_call.inputs.commit_sha.description = \"for verify.yml\"' ${scan}"
mutate "a YAML comment in scan.yml says verify.yml and passes" "" "sed -i '1s/^/# verify.yml\n/' ${scan}"
mutate "scan.yml has an env key named after the capability" "scan.yml scan: the env of the steps must stay exactly as it is" \
  "sed -i '0,/^          SCAN_JOB_ID: /s//          CAPABILITY: x\n&/' ${scan}"
# Each word alone, in a script line and in a YAML comment.
for word in "fix bundle" fix-bundle fix_bundle FixBundle "runner bundle" runner_bundle "Verifix runner" verifix-verify \
  verifix_verify bundle_url verify/bundle; do
  mutate "scan.yml says ${word}" "${not_named}" "eval \"\${ADD}\"; add ${scan} 'x=\"${word}\"'"
done
for word in verify/verify.sh "fix bundle" runner-bundle bundle_capability; do
  mutate "a YAML comment in scan.yml says ${word}" "${not_named}" "sed -i '1s|^|# ${word}\n|' ${scan}"
done
# Rule 5 in the other workflows, and names of runners and triggers in scan.yml.
for f in ${scan} .github/workflows/release-check.yml ${fixtures}; do
  used='.jobs[] | select(has("steps")) | .steps[] | select(.uses == "actions/checkout@*") | .uses'
  mutate "${f}: an action without a version comment" "${f}: a uses version comment is not vX.Y.Z" \
    "yq -i '(${used}) line_comment = \"\"' ${f}"
  mutate "${f}: an action with a malformed version comment" "${f}: a uses version comment is not vX.Y.Z" \
    "yq -i '(${used}) line_comment = \"v7.0\"' ${f}"
done
# scan.yml: its exact structure, and the routing to verify.yml.
# alter <name> <expected message fragment> <yq program>: changes scan.yml.
alter() { mutate "scan.yml: $1" "$2" "yq -i '$3' ${scan}"; }
# script_line <name> <expected message fragment> <job> <step name> <line>: adds
# the line at the end of that step's script.
script_line() {
  export LINE="$5"$'\n'
  alter "$1" "$2" "(.jobs.$3.steps[] | select(.name == \"$4\")).run += strenv(LINE)"
}
alter "another top-level key" "scan.yml: unexpected top-level keys" '.env.X = "1"'
alter "another workflow name" "scan.yml: the workflow name must stay" '.name = "scan"'
alter "top-level permissions" "scan.yml: top-level permissions must be {}" '.permissions = {"contents": "read"}'
alter "another default shell" "scan.yml: defaults must be" '.defaults.run.shell = "sh"'
alter "a second trigger" "scan.yml: the only trigger" '.on.push = {"branches": ["main"]}'
inputs="scan.yml: workflow_call must have exactly the four required string inputs"
alter "a fifth input" "${inputs}" '.on.workflow_call.inputs.x = {"type": "string", "required": true}'
alter "an input removed" "${inputs}" 'del(.on.workflow_call.inputs.commit_sha)'
alter "an optional input" "${inputs}" '.on.workflow_call.inputs.commit_sha.required = false'
alter "an input with a default" "${inputs}" '.on.workflow_call.inputs.commit_sha.default = "x"'
alter "another input type" "${inputs}" '.on.workflow_call.inputs.commit_sha.type = "number"'
alter "a workflow output" "${inputs}" '.on.workflow_call.outputs.x.value = "x"'
alter "a workflow secret" "scan.yml: secrets are not allowed" '.on.workflow_call.secrets.X.required = true'
three_jobs="scan.yml: jobs must be exactly scan, report and verify"
for key in scan report verify; do
  alter "no job ${key}" "${three_jobs}" "del(.jobs.${key})"
done
alter "a fourth job" "${three_jobs}" '.jobs.more = .jobs.report'
alter "a second job that calls verify.yml" "${three_jobs}" '.jobs.more = .jobs.verify'
alter "the calling job under another id" "${three_jobs}" '.jobs.check = .jobs.verify | del(.jobs.verify)'
# The calling job.
calling="scan.yml verify: the job must be exactly the local call of verify.yml"
for ref in Protevix-Infosec/verifix-actions/.github/workflows/verify.yml@v0.3.0 \
  Protevix-Infosec/verifix-actions/.github/workflows/verify.yml@3d3c42e5aac5ba805825da76410c181273ba90b1 \
  someone/verifix-actions/.github/workflows/verify.yml@3d3c42e5aac5ba805825da76410c181273ba90b1 \
  ./.github/workflows/verify.yml@main ./.github/workflows/verify.yaml ./.github/workflows/scan.yml \
  .github/workflows/verify.yml; do
  alter "the job verify calls ${ref}" "${calling}" ".jobs.verify.uses = \"${ref}\""
done
for change in '.name = "verify"' '.steps = [{"run": "true"}]' '.permissions.actions = "read"' '.permissions.contents = "write"' \
  '.permissions = "write-all"' '.secrets = "inherit"' '.needs = "scan"' '."timeout-minutes" = 30' '."runs-on" = "ubuntu-24.04"' \
  '.concurrency.group = "x"' '.strategy.matrix.x = [1]' '."continue-on-error" = true' '.env.X = "1"' '.outputs.x = "x"' \
  '.with.x = "1"' '.with.schema_version = "2"' '.with.commit_sha = "${{ github.event.client_payload.commit_sha }}"' \
  '.with.language_profile = "${{ inputs.commit_sha }}"'; do
  alter "a change to the job verify: ${change}" "${calling}" ".jobs.verify${change}"
done
for key in permissions permissions.contents 'permissions."id-token"' uses with with.scan_job_id; do
  alter "the job verify without ${key}" "${calling}" "del(.jobs.verify.${key})"
done
alter "inherited secrets for the job verify" "scan.yml: secrets are not allowed" '.jobs.verify.secrets = "inherit"'
# The conditions that route a payload.
alter "no condition on the job verify" "${calling}" 'del(.jobs.verify.if)'
alter "no condition on the job scan" "scan.yml scan: the condition must stay" 'del(.jobs.scan.if)'
for change in 'sub("verify", "VERIFY")' 'sub("=", "!")' '. + " || always()"' '"always()"' 'true' 'sub("kind", "Kind")' \
  '"${{ " + . + " }}"' 'sub("client_payload.", "client_payload.x.")'; do
  alter "another condition on the job verify: ${change}" "${calling}" ".jobs.verify.if |= (${change})"
  alter "another condition on the job scan: ${change}" "scan.yml scan: the condition must stay" ".jobs.scan.if |= (${change})"
done
alter "the two conditions swapped" "${calling}" \
  '.jobs.scan.if as $c | .jobs.scan.if = .jobs.verify.if | .jobs.verify.if = $c'
for value in 'always()' "github.event.client_payload.kind != \\\"verify\\\""; do
  alter "a condition on the job report: ${value}" "scan.yml report: unexpected job keys" ".jobs.report.if = \"${value}\""
done
alter "the job report does not wait" "scan.yml report: unexpected job keys" 'del(.jobs.report.needs)'
alter "the job report waits for more" "scan.yml report: needs must be scan" '.jobs.report.needs = ["scan", "verify"]'
# The steps: ids, names and order.
true_step='{"name": "More", "run": "true"}'
for i in 0 1 2 3 4 5 6; do
  alter "scan step ${i} left out" "${scan_steps}" "del(.jobs.scan.steps[${i}])"
  alter "another name for scan step ${i}" "${scan_steps}" ".jobs.scan.steps[${i}].name += \" x\""
  alter "another id for scan step ${i}" "${scan_steps}" ".jobs.scan.steps[${i}].id = \"x\""
done
for i in 0 1 2 3; do
  alter "report step ${i} left out" "${report_steps}" "del(.jobs.report.steps[${i}])"
  alter "another name for report step ${i}" "${report_steps}" ".jobs.report.steps[${i}].name += \" x\""
  alter "another id for report step ${i}" "${report_steps}" ".jobs.report.steps[${i}].id = \"x\""
done
fetch_at="$(yq '.jobs.scan.steps | to_entries | .[] | select(.value.id == "fetch") | .key' "${repo}/${scan}")"
alter "a step before fetch" "${scan_steps}" ".jobs.scan.steps |= .[:${fetch_at}] + [${true_step}] + .[${fetch_at}:]"
alter "a step after fetch" "${scan_steps}" ".jobs.scan.steps |= .[:$((fetch_at + 1))] + [${true_step}] + .[$((fetch_at + 1)):]"
alter "a step after the last one" "${scan_steps}" ".jobs.scan.steps += [${true_step}]"
alter "a step of the report job before the first one" "${report_steps}" ".jobs.report.steps |= [${true_step}] + ."
alter "the report steps in another order" "${report_steps}" '.jobs.report.steps |= [.[0], .[2], .[1], .[3]]'
alter "the scan steps in another order" "${scan_steps}" '.jobs.scan.steps |= [.[0], .[2], .[1]] + .[3:]'
# The env, the action settings and the outputs.
scan_env="scan.yml scan: the env of the steps must stay exactly as it is"
report_env="scan.yml report: the env of the steps must stay exactly as it is"
alter "BASH_ENV on the fetch step" "${scan_env}" "(.jobs.scan.steps[] | select(.id == \"fetch\")).env.BASH_ENV = \"src/x.sh\""
alter "BASH_ENV on the validate step" "${scan_env}" "(.jobs.scan.steps[] | select(.id == \"validate\")).env.BASH_ENV = \"x\""
alter "another commit in the env of the scan step" "${scan_env}" \
  "(.jobs.scan.steps[] | select(.id == \"scan\")).env.COMMIT_SHA = \"\${{ github.sha }}\""
alter "a value missing in the env of validate" "${scan_env}" "del(.jobs.scan.steps[1].env.LANGUAGE_PROFILE)"
alter "BASH_ENV on the callback step" "${report_env}" ".jobs.report.steps[3].env.BASH_ENV = \"x\""
alter "another digest in the env of the body step" "${report_env}" ".jobs.report.steps[2].env.ARTIFACT_DIGEST = \"x\""
alter "an env of the scan job" "scan.yml scan: unexpected job keys" '.jobs.scan.env.BASH_ENV = "x"'
alter "another value in the env of the report job" "job env must hold exactly the two callback constants" '.jobs.report.env.BASH_ENV = "x"'
scan_uses="scan.yml scan: only the checkout and the upload use an action, with exactly the expected settings"
for change in '[2].with.ref = "main"' '[2].with.path = "."' '[2].with.submodules = true' '[2].with.token = "x"' '[2].with."fetch-depth" = 0' \
  '[6].with."retention-days" = 90' '[6].with.name = "x"' '[6].with.archive = true' '[6].with."if-no-files-found" = "warn"' \
  '[6].with.path = "src"' '[4].with.x = "1"'; do
  alter "an action setting: ${change}" "${scan_uses}" ".jobs.scan.steps${change}"
done
alter "the artifact without an overwrite setting" "${scan_uses}" 'del(.jobs.scan.steps[6].with.overwrite)'
report_uses="scan.yml report: only the download uses an action, with exactly the expected settings"
alter "a digest mismatch that only warns" "${report_uses}" '.jobs.report.steps[1].with."digest-mismatch" = "warn"'
alter "a download by name" "${report_uses}" 'del(.jobs.report.steps[1].with."artifact-ids") | .jobs.report.steps[1].with.name = "x"'
scan_outputs="scan.yml scan: the job outputs must be exactly the name, id and digest of the artifact"
alter "another job output" "${scan_outputs}" '.jobs.scan.outputs.x = "${{ steps.scan.outputs.x }}"'
alter "another value of a job output" "${scan_outputs}" '.jobs.scan.outputs.artifact_digest = "x"'
alter "an output of the report job" "scan.yml report: unexpected job keys" '.jobs.report.outputs.x = "x"'
one_output="scan.yml scan: the only step output must be the artifact name"
for cmd in 'echo "x=1" >> "${GITHUB_OUTPUT}"' 'echo "::set-output name=x::y"'; do
  script_line "an output of the platform step: ${cmd}" "${one_output}" scan "Check runner platform" "${cmd}"
  script_line "an output of the report job: ${cmd}" "scan.yml report: no step may set an output" report "Send callback" "${cmd}"
done
script_line "a second output of the scan step" "${one_output}" scan "Scan (Opengrep)" 'echo "artifact_name=x" >> "${GITHUB_OUTPUT}"'
no_files="scan.yml: no script may write to GITHUB_ENV, GITHUB_PATH, GITHUB_STATE or the summary"
for name in GITHUB_ENV GITHUB_PATH GITHUB_STATE GITHUB_STEP_SUMMARY; do
  script_line "a scan step that writes ${name}" "${no_files}" scan "Validate inputs" "echo x >> \"\${${name}}\""
  script_line "a report step that writes ${name}" "${no_files}" report "Validate inputs and scan outputs" "echo x >> \"\${${name}}\""
done
for word in set-env add-path save-state; do
  script_line "the old command ${word}" "${no_files}" scan "Validate inputs" "echo \"::${word} name=x::y\""
done
for word in self-hosted pull_request_target; do
  script_line "the word ${word} in a script" "scan.yml: self-hosted and pull_request_target are not allowed" scan \
    "Validate inputs" "x=${word}"
done
# Expressions and names outside their expected places.
scan_places="scan.yml: an expression outside its expected places"
alter "an expression in a step name" "${scan_places}" '.jobs.scan.steps[1].name = "${{ github.sha }}"'
alter "an expression in an input description" "${scan_places}" '.on.workflow_call.inputs.commit_sha.description = "${{ github.sha }}"'
alter "an expression in the workflow name" "${scan_places}" '.name = "${{ github.sha }}"'
alter "an expression in the env of the report job" "${scan_places}" '.jobs.report.env.X = "${{ github.sha }}"'
scan_inside="scan.yml: the nonce and the payload may be named only in a run script and in the two conditions"
for word in nonce client_payload toJSON; do
  alter "only the word ${word} in an env" "${scan_inside}" ".jobs.scan.steps[4].env.X = \"${word}\""
done
alter "the payload in another condition" "${scan_inside}" '.jobs.report.if = "github.event.client_payload.kind"'
alter "a URL in a key" "a URL appears outside" '.jobs.scan.steps[4].env."HTTPS://example.com/x" = "1"'
# The script lines that read the event file or name the nonce.
event_lines="scan.yml: the script lines that name the nonce, the payload or the event file must be exactly the expected ones"
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  for place in "scan@Check runner platform" "scan@Validate inputs" "scan@Scan (Opengrep)" "report@Validate inputs and scan outputs" \
    "report@Verify artifact and build callback body"; do
    script_line "${place#*@}: ${line}" "${event_lines}" "${place%%@*}" "${place#*@}" "${line}"
  done
done << 'LINES'
cat "${GITHUB_EVENT_PATH}"
cat $GITHUB_EVENT_PATH
jq . "${event}"
echo "${nonce}"
payload_field nonce '.*'
jq -r .client_payload "${x}"
cat "${RUNNER_TEMP}/_github_workflow/event.json"
cat "${GITHUB_EVENT_PATH}" # note
echo "${NONCE}"
jq -r .Client_Payload "${x}"
cat "${Event}"
LINES
check "all 11 uses of the event were tried" test "${n_line}" -eq 11
# A line that starts with # is a comment only outside strings and here-documents.
print='$(cat "${GITHUB_EVENT_PATH}")'
script_line "the event in a string, after a #" "${event_lines}" scan "Validate inputs" $'echo "log\n# '"${print}"'"'
script_line "the event in a here-document, after a #" "${event_lines}" report "Validate inputs and scan outputs" \
  $'cat << END\n# '"${print}"$'\nEND'
script_line "a comment line about the event joined to the line before it" "${event_lines}" scan "Validate inputs" \
  $'echo x \\\n# the event'
body_step="Verify artifact and build callback body"
mask='echo "::add-mask::${nonce}"'
script_line "a listed line repeated" "${event_lines}" report "${body_step}" "${mask}"
export LINE="${mask}"$'\n'
mutate "scan.yml: a listed line moved to another step" "${event_lines}" \
  "sed -i '/^ *echo \"::add-mask::\${nonce}\"\$/d' ${scan}
  yq -i '(.jobs.report.steps[] | select(.name == \"Send callback\")).run |= strenv(LINE) + .' ${scan}"
script_line "a script comment about the nonce and the event passes" "" scan "Validate inputs" '# The nonce is in the event file, see EVENT_PATH.'
mutate "scan.yml: the event printed by a check of its form" "${event_lines}" \
  "sed -i 's|^\( *\"\${event}\"\) > /dev/null 2>&1 .. fail \"event_payload_invalid\"\$|\1|' ${scan}"
mutate "scan.yml: a seventh payload field" "${event_lines}" "sed -i 's/keys == \[\"commit_sha\", /&\"extra\", /' ${scan}"
mutate "scan.yml: the text 1 accepted as the schema version" "${event_lines}" "sed -i 's/ | \. == 2 or \. == \"2\"/& or . == \"1\"/' ${scan}"
# The step names, and expressions outside their expected places.
places="verify.yml: an expression outside its expected places"
vary "an expression in a step name" "${places}" "${job}.steps[1].name = \"\${{ github.sha }}\""
vary "an expression in an input description" "${places}" ".on.workflow_call.inputs.commit_sha.description = \"\${{ github.sha }}\""
vary "an expression in the workflow name" "${places}" ".name = \"\${{ github.sha }}\""
vary "an expression in the job env" "${places}" "${job}.env.VERIFIX_BUNDLE_URL = \"\${{ github.sha }}\""
vary "an expected expression twice" "${places}" "${job}.env.X = \"\${{ inputs.commit_sha }}\""
vary "a second expression in an expected value" "${only}" "${job}.steps[1].env.RUNNER_ENV += \"\${{ github.sha }}\""
# One word at a time, so each part of a pattern is needed.
for word in nonce capability client_payload toJSON; do
  vary "only the word ${word} in the job env" "${inside}" "${job}.env.X = \"${word}\""
done
for word in secrets github.token GITHUB_TOKEN; do
  vary "only the word ${word} in the job env" "${tokens}" "${job}.env.X = \"${word}\""
done
for word in set-env add-path save-state; do
  vary "the old command ${word}" "no script may write to GITHUB_ENV" "${job}.steps[1].run += \"echo ::${word} name=x::y\\n\""
done
vary "the old command set-output" "${status}" "${job}.steps[2].run += \"echo ::set-output name=x::y\\n\""
mutate "verify.yml: a proxy may be used" "verify.yml: ${changed}" "sed -i \"s/ --noproxy '\\*'//\" ${verify}"
vary "an action without a version comment" "a uses version comment is not vX.Y.Z" "${co}.uses line_comment = \"\""
vary "an action with another comment" "a uses version comment is not vX.Y.Z" "${co}.uses line_comment = \"main\""
# Required checks: the jobs and their names, and the tests of verify.yml.
eight="the jobs must be exactly the eight required checks"
same_name="each job name must equal its job id"
check_wf=.github/workflows/release-check.yml
mutate "an eleventh job in fixtures.yml" "${eight}" "yq -i '.jobs.more = .jobs.unit | .jobs.more.name = \"more\"' ${fixtures}"
for key in bandit-e2e bandit-install bandit-unit e2e release-check-selftest runner-bundle sandbox unit verify-e2e verify-unit; do
  mutate "no ${key} job in fixtures.yml" "${eight}" "yq -i 'del(.jobs.\"${key}\")' ${fixtures}"
done
mutate "another job name in fixtures.yml" "fixtures.yml: ${same_name}" "yq -i '.jobs.unit.name = \"unit tests\"' ${fixtures}"
mutate "two job names swapped in fixtures.yml" "fixtures.yml: ${same_name}" \
  "yq -i '.jobs.unit.name = \"e2e\" | .jobs.e2e.name = \"unit\"' ${fixtures}"
for key in policy g4-no-id-token; do
  mutate "another name for ${key}" "release-check.yml: ${same_name}" "yq -i '.jobs.\"${key}\".name = \"x\"' ${check_wf}"
done
# An unknown job id is text of a pull request: it is not printed.
printed="$(mkdir -p "${T}/id" "${T}/id.rt"
  tar --exclude=./.git -C "${repo}" -cf - . | tar -xf - -C "${T}/id"
  yq -i '.jobs["::warning::x"] = {"name": "y"}' "${T}/id/${fixtures}"
  cd "${T}/id" && RUNNER_TEMP="${T}/id.rt" bash "${T}/policy.sh" 2>&1)"
check "an unknown job id is reported" grep -qF "fixtures.yml, an unknown job: unexpected job keys" <<< "${printed}"
check "an unknown job id is not printed" bash -c '! grep -qF "::warning::" <<< "$1"' _ "${printed}"
own="the job must run exactly its own test scripts, each once in a plain step"
for key in bandit-e2e bandit-install bandit-unit e2e release-check-selftest runner-bundle sandbox unit verify-e2e verify-unit; do
  this="(.jobs.\"${key}\".steps[] | select(.run == \"bash tests/${key}.sh\"))"
  mutate "${key} without its test script" "fixtures.yml ${key}: ${own}" "yq -i '${this}.run = \"true\"' ${fixtures}"
  mutate "${key} with a failure ignored" "fixtures.yml ${key}: ${own}" "yq -i '${this}.run += \" || true\"' ${fixtures}"
done
mutate "a test script run twice" "fixtures.yml e2e: ${own}" \
  "yq -i '.jobs.e2e.steps += [.jobs.e2e.steps[] | select(.run == \"bash tests/e2e.sh\")]' ${fixtures}"
mutate "a test script with an env" "fixtures.yml unit: ${own}" \
  "yq -i '(.jobs.unit.steps[] | select(.run == \"bash tests/unit.sh\")).env.X = \"1\"' ${fixtures}"
mutate "the test script of another job" "fixtures.yml e2e: ${own}" \
  "yq -i '(.jobs.e2e.steps[] | select(.run == \"bash tests/e2e.sh\")).run = \"bash tests/unit.sh\"' ${fixtures}"
triggers="the triggers must be exactly push to main and a plain pull_request"
for change in 'del(.on.push)' 'del(.on.pull_request)' '.on.push.branches = ["dev"]' '.on.push.branches += ["dev"]' \
  '.on.push.paths = ["tests/**"]' '.on.pull_request.paths = ["tests/**"]' '.on.pull_request.types = ["opened"]' \
  '.on.workflow_dispatch = null' '.on = ["push", "pull_request"]'; do
  mutate "fixtures.yml triggers: ${change}" "${triggers}" "yq -i '${change}' ${fixtures}"
done
for word in "fix  bundle" "runner - bundle" "verifix -_ runner" "verifix  verify"; do
  mutate "scan.yml says ${word}, with a run between the words" "${not_named}" \
    "sed -i '1s/^/# ${word}\n/' ${scan}"
done
one="fixtures.yml unit: ${own}"
vw='select(.run == "bash tests/verify-workflow.sh")'
mutate "the tests of verify.yml not run" "${one}" "yq -i 'del(.jobs.unit.steps[] | ${vw})' ${fixtures}"
mutate "the tests of verify.yml run twice" "${one}" "yq -i '.jobs.unit.steps += [.jobs.unit.steps[] | ${vw}]' ${fixtures}"
mutate "the tests of verify.yml run in another job" "${one}" \
  "yq -i '.jobs.e2e.steps += [.jobs.unit.steps[] | ${vw}] | del(.jobs.unit.steps[] | ${vw})' ${fixtures}"
mutate "a failure of the tests of verify.yml ignored" "${one}" \
  "sed -i 's/^        run: bash tests\/verify-workflow.sh\$/& || true/' ${fixtures}"
mutate "the tests of verify.yml with an env" "${one}" "yq -i '(.jobs.unit.steps[] | ${vw}).env.X = \"1\"' ${fixtures}"
two_scripts="fixtures.yml sandbox: ${own}"
rg='select(.run == "bash tests/regression.sh")'
mutate "the tests of the regression run not run" "${two_scripts}" "yq -i 'del(.jobs.sandbox.steps[] | ${rg})' ${fixtures}"
mutate "a failure of the tests of the regression run ignored" "${two_scripts}" \
  "yq -i '(.jobs.sandbox.steps[] | ${rg}).run += \" || true\"' ${fixtures}"
# templates/ and regular files.
template="templates/: only caller-verifix.yml is expected"
tpl=templates/caller-verifix.yml
mutate "a second template" "${template}" "sed 's|scan.yml@|verify.yml@|' ${tpl} > templates/caller-verify.yml"
mutate "a hidden file in templates/" "${template}" "echo x > templates/.x"
mutate "a directory in templates/" "${template}" "mkdir templates/x"
mutate "the template replaced by a link" "${template}" "mv ${tpl} t.yml; ln -s ../t.yml ${tpl}"
for f in "${scan}" "${verify}" "${fixtures}" "${check_wf}"; do
  mutate "${f##*/} replaced by a link" "one that is not a regular file" "mv ${f} w.yml; ln -s ../../w.yml ${f}"
done
mutate "a directory in .github/workflows" "one that is not a regular file" "mkdir .github/workflows/x"
# Secrets: each way to write the expression, in a test job and in the caller
# template. <NL> is a line break.
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "a secret in fixtures.yml (${n_line}): ${line}" "fixtures.yml: secrets are not allowed" \
    "yq -i '.jobs.unit.steps[0].env.X = strenv(LINE)' ${fixtures}"
  mutate "a secret in the caller template (${n_line}): ${line}" "caller: secrets are not allowed" \
    "yq -i '.jobs.verifix.with.commit_sha = strenv(LINE)' ${tpl}"
done << 'LINES'
${{ secrets.X }}
${{secrets.X}}
${{ secrets['X'] }}
${{ secrets [ 'X' ] }}
${{ SeCrEtS . X }}
${{ secrets.* }}
${{ secrets }}
${{ toJSON(secrets) }}
${{ tojson( SECRETS ) }}
${{<NL>  secrets.X<NL>}}
${{ github.ref == 'x' && secrets.X || '' }}
${{ format('it''s {0}', secrets.X) }}
${{ format('}}', secrets.X) }}
a ${{ github.sha }} b ${{ secrets.X }} c
LINES
check "all 14 secrets were tried" test "${n_line}" -eq 14
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line}"
  mutate "text about secrets passes in fixtures.yml (${n_line}): ${line}" "" \
    "yq -i '.jobs.unit.steps[0].env.X = strenv(LINE)' ${fixtures}"
  mutate "text about secrets passes in the caller template (${n_line}): ${line}" "" \
    "yq -i '.jobs.verifix.with.commit_sha = strenv(LINE)' ${tpl}"
done << 'LINES'
No secrets here.
secrets.X
${{ github.sha }} has no secrets, ${{ github.ref }} neither
${{ format('no secrets in {0}', github.sha) }}
${{ env.NO_SECRETS }}
LINES
check "all 5 texts were tried" test "${n_line}" -eq 5
export LINE='${{ secrets.X }}'
mutate "a secret in scan.yml" "scan.yml: secrets are not allowed" "yq -i '.jobs.scan.steps[0].env.X = strenv(LINE)' ${scan}"
mutate "a secret in verify.yml" "verify.yml: secrets are not allowed" "yq -i '${job}.env.X = strenv(LINE)' ${verify}"
mutate "a secret in release-check.yml" "release-check.yml: secrets are not allowed" \
  "yq -i '.jobs.policy.steps[0].env.X = strenv(LINE)' ${check_wf}"
mutate "a secret in a key" "fixtures.yml: secrets are not allowed" \
  "yq -i '.jobs.unit.steps[0].env[strenv(LINE)] = \"x\"' ${fixtures}"
mutate "a secret in a run script" "fixtures.yml: secrets are not allowed" "eval \"\${ADD}\"; add ${fixtures} \"echo '\${LINE}'\""
mutate "inherited secrets in the caller template" "caller: secrets are not allowed" \
  "yq -i '.jobs.verifix.secrets = \"inherit\"' ${tpl}"
for f in ${scan} ${verify} ${check_wf} ${fixtures} ${tpl}; do
  mutate "a YAML comment about secrets in ${f} passes" "" "sed -i '1s/^/# No secrets: \${{ secrets.X }}\n/' ${f}"
done
# The job token: the same places.
token="the job token and the whole github context are not allowed"
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "the token in fixtures.yml (${n_line}): ${line}" "fixtures.yml: ${token}" \
    "yq -i '.jobs.unit.steps[0].env.X = strenv(LINE)' ${fixtures}"
  mutate "the token in the caller template (${n_line}): ${line}" "caller: ${token}" \
    "yq -i '.jobs.verifix.with.commit_sha = strenv(LINE)' ${tpl}"
done << 'LINES'
${{ github.token }}
${{github.token}}
${{ GitHub . Token }}
${{ github['token'] }}
${{ github [ 'ref' ] }}
${{ github[format('to{0}', 'ken')] }}
${{ github.* }}
${{ github }}
${{ toJSON(github) }}
${{ tojson( GITHUB ) }}
${{<NL>  github<NL>  .token<NL>}}
${{ github.ref == 'x' && github.token || '' }}
${{ format('it''s {0}', github.token) }}
${{ format('}}', github.token) }}
a ${{ github.sha }} b ${{ github.token }} c
GITHUB_TOKEN
${{ env.github_token }}
LINES
check "all 17 tokens were tried" test "${n_line}" -eq 17
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line}"
  mutate "the github context passes in fixtures.yml (${n_line}): ${line}" "" \
    "yq -i '.jobs.unit.steps[0].env.X = strenv(LINE)' ${fixtures}"
  mutate "the github context passes in the caller template (${n_line}): ${line}" "" \
    "yq -i '.jobs.verifix.with.commit_sha = strenv(LINE)' ${tpl}"
done << 'LINES'
github.token and github are only text here
${{ github.sha }} is not github.token, ${{ GitHub . Ref }} neither
${{ format('github {0} github.token', github.event.client_payload.commit_sha) }}
${{ github.token_x }}
LINES
check "all 4 uses of the github context were tried" test "${n_line}" -eq 4
export LINE='${{ github.token }}'
mutate "the token in scan.yml" "scan.yml: ${token}" "yq -i '.jobs.scan.steps[0].env.X = strenv(LINE)' ${scan}"
mutate "the token in verify.yml" "verify.yml: ${token}" "yq -i '${job}.env.X = strenv(LINE)' ${verify}"
mutate "the token in release-check.yml" "release-check.yml: ${token}" \
  "yq -i '.jobs.policy.steps[0].env.X = strenv(LINE)' ${check_wf}"
mutate "the token in a key" "fixtures.yml: ${token}" "yq -i '.jobs.unit.steps[0].env[strenv(LINE)] = \"x\"' ${fixtures}"
mutate "the token's variable as a key" "fixtures.yml: ${token}" "yq -i '.jobs.unit.steps[0].env.GITHUB_TOKEN = \"x\"' ${fixtures}"
mutate "the token's variable in a run script" "scan.yml: ${token}" "eval \"\${ADD}\"; add ${scan} 'echo \"\${GITHUB_TOKEN}\"'"
mutate "the token's variable in the policy script" "release-check.yml: ${token}" \
  "eval \"\${ADD}\"; add ${check_wf} 'echo \"\${GITHUB_TOKEN}\"'"
for f in ${scan} ${verify} ${check_wf} ${fixtures} ${tpl}; do
  mutate "a YAML comment about the token in ${f} passes" "" "sed -i '1s/^/# No GITHUB_TOKEN: \${{ github.token }}\n/' ${f}"
done
# The event: the whole of it, the whole payload, the nonce and the capability.
event="the whole event or payload, the nonce and the capability are not allowed in an expression"
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line//<NL>/$'\n'}"
  mutate "the event in fixtures.yml (${n_line}): ${line}" "fixtures.yml: ${event}" \
    "yq -i '.jobs.unit.steps[0].env.X = strenv(LINE)' ${fixtures}"
  mutate "the event in the caller template (${n_line}): ${line}" "caller: ${event}" \
    "yq -i '.jobs.verifix.with.commit_sha = strenv(LINE)' ${tpl}"
done << 'LINES'
${{ github.event }}
${{github.event}}
${{ toJSON(github.event) }}
${{ GitHub . Event }}
${{ github.event.* }}
${{ github.event['client_payload'] }}
${{ github.event [ 'action' ] }}
${{ github.event.client_payload }}
${{ toJSON(github.event.client_payload) }}
${{ github.event.client_payload.* }}
${{ github.event.client_payload.nonce }}
${{ github.event.client_payload . Nonce }}
${{ github.event.client_payload['nonce'] }}
${{ github.event.client_payload.bundle_capability }}
${{ github.event.client_payload['bundle_capability'] }}
${{ github.event.client_payload[format('non{0}', 'ce')] }}
${{<NL>  github<NL>  .event<NL>}}
${{ format('}} {0}', github.event.client_payload.nonce) }}
a ${{ github.event.action }} b ${{ github.event.client_payload.nonce }} c
LINES
check "all 19 forms of the event were tried" test "${n_line}" -eq 19
n_line=0
while IFS= read -r line; do
  n_line=$((n_line + 1))
  export LINE="${line}"
  mutate "a part of the event passes in fixtures.yml (${n_line}): ${line}" "" \
    "yq -i '.jobs.unit.steps[0].env.X = strenv(LINE)' ${fixtures}"
done << 'LINES'
github.event and client_payload.nonce are only text here
${{ github.event.action }} and ${{ github.event.client_payload.commit_sha }}
${{ github.event_name }}
${{ github.event.client_payload.nonce_x }}
${{ format('github.event {0} client_payload.nonce', github.event.action) }}
LINES
check "all 5 parts of the event were tried" test "${n_line}" -eq 5
export LINE='${{ toJSON(github.event) }}'
mutate "the event in scan.yml" "scan.yml: ${event}" "yq -i '.jobs.scan.steps[0].env.X = strenv(LINE)' ${scan}"
mutate "the event in verify.yml" "verify.yml: ${event}" "yq -i '${report}.steps[0].env.X = strenv(LINE)' ${verify}"
mutate "the event in release-check.yml" "release-check.yml: ${event}" \
  "yq -i '.jobs.policy.steps[0].env.X = strenv(LINE)' ${check_wf}"
mutate "the event in a key" "fixtures.yml: ${event}" "yq -i '.jobs.unit.steps[0].env[strenv(LINE)] = \"x\"' ${fixtures}"
# Only three actions may be used, even with a full SHA.
sha=3d3c42e5aac5ba805825da76410c181273ba90b1
for action in cache setup-python github-script checkout/x upload-artifact/merge; do
  mutate "the action ${action} in fixtures.yml" "uses must be actions/" \
    "sed -i '0,/uses: actions\/checkout@/s||uses: actions/${action}@|' ${fixtures}"
done
mutate "the action cache in scan.yml" "uses must be actions/" "sed -i '0,/actions\/checkout@/s||actions/cache@|' ${scan}"
mutate "the action cache in verify.yml" "uses must be actions/" "sed -i '0,/actions\/checkout@/s||actions/cache@|' ${verify}"
mutate "an action with a line end after its SHA" "uses must be actions/" \
  "yq -i '(.jobs.unit.steps[] | select(.uses == \"actions/checkout@*\")).uses = \"actions/checkout@${sha}\n\"' ${fixtures}"
# Checkouts: every one, in every workflow, must drop its credentials.
keeps="a checkout must have persist-credentials: false"
for place in "${scan} scan" "${check_wf} policy" "${fixtures} bandit-e2e" "${fixtures} bandit-install" "${fixtures} bandit-unit" \
  "${fixtures} e2e" "${fixtures} release-check-selftest" "${fixtures} runner-bundle" "${fixtures} sandbox" "${fixtures} unit" \
  "${fixtures} verify-e2e" "${fixtures} verify-unit"; do
  f="${place% *}"
  key="${place#* }"
  this="(.jobs.\"${key}\".steps[] | select(.uses == \"actions/checkout@*\")).with"
  mutate "${f}: the checkout of ${key} keeps its credentials" "${f##*/} ${key}: ${keeps}" \
    "yq -i '${this}.\"persist-credentials\" = true' ${f}"
  mutate "${f}: the checkout of ${key} does not say" "${f##*/} ${key}: ${keeps}" \
    "yq -i '${this}.\"fetch-depth\" = 1 | del(${this}.\"persist-credentials\")' ${f}"
done
this='(.jobs.unit.steps[] | select(.uses == "actions/checkout@*"))'
mutate "a checkout without a with" "fixtures.yml unit: ${keeps}" "yq -i 'del(${this}.with)' ${fixtures}"
mutate "a second checkout that keeps its credentials" "fixtures.yml unit: ${keeps}" \
  "yq -i '.jobs.unit.steps += [${this} | del(.with)]' ${fixtures}"
mutate "persist-credentials as an expression" "fixtures.yml unit: ${keeps}" \
  "yq -i '${this}.with.\"persist-credentials\" = \"\${{ false }}\"' ${fixtures}"
mutate "persist-credentials as a string" "fixtures.yml unit: ${keeps}" \
  "yq -i '${this}.with.\"persist-credentials\" = \"false\"' ${fixtures}"
mutate "persist-credentials twice, in another case" "fixtures.yml unit: ${keeps}" \
  "yq -i '${this}.with.\"Persist-Credentials\" = true' ${fixtures}"
vary "a checkout that keeps its credentials" "verify.yml verify: ${keeps}" "${job}.steps |= [${checkout}] + ."
report_cases
check "every case has run" test "${n}" -gt 1000
check "actionlint reads every workflow" test "$(yq '.jobs.policy.steps[] | select(.name == "actionlint") | .run' \
  "${repo}/.github/workflows/release-check.yml" | grep -oE '\.github/workflows/[a-z-]+\.yml' | sort | paste -sd ' ')" \
  == "$(cd "${repo}" && find .github/workflows -type f | sort | paste -sd ' ')"
finish
