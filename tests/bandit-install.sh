#!/usr/bin/env bash
# Tests of "bandit.sh install" against the real PyPI: the committed lock in a
# hostile environment, and altered locks that must be refused. Needs pypi.org,
# the ubuntu-24.04 system python3 with venv, and jq.
#
# Usage: bash tests/bandit-install.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
unset GITHUB_WORKSPACE

# start <name> <bash program>: a copy of the script and the lock, changed by
# the program (run in the copy), then installed in the background.
start() {
  local d="${T}/$1"
  mkdir -p "${d}/rt" "${d}/repo"
  cp -a "${repo}/verify" "${repo}/requirements" "${d}/repo/"
  (cd "${d}/repo" && lock=requirements/bandit-1.9.4.lock.txt bash -c "$2") || { flunk "$1: setup failed"; return; }
  if diff -rq "${repo}/requirements" "${d}/repo/requirements" > /dev/null \
    && diff -rq "${repo}/verify" "${d}/repo/verify" > /dev/null; then
    flunk "$1: setup changed nothing"
    return
  fi
  (RUNNER_TEMP="${d}/rt" bash "${d}/repo/verify/bandit/bandit.sh" install > "${d}/log" 2>&1; echo $? > "${d}/rc") &
}
start wrong-hash "sed -i '/^mdurl==/s/sha256:84/sha256:85/' \"\${lock}\""
start missing-dependency "sed -i '/^mdurl==/d' \"\${lock}\""
start unhashed-line "sed -i '/^mdurl==/s/ --hash=.*//' \"\${lock}\""
start no-hashes-at-all "sed -i 's/ --hash=.*//' \"\${lock}\""
start no-such-version "sed -i 's/^mdurl==0.1.2/mdurl==99.1.2/' \"\${lock}\""
# mdurl 0.1.2's source distribution: a true hash, but not a wheel.
start source-distribution "sed -i '/^mdurl==/s/sha256:.*/sha256:bb413d29f5eea38f31dd4754dd7377d4465116fb207585f97bf925588687c1ba/' \"\${lock}\""
start other-bandit "sed -i 's/^bandit==1.9.4 .*/bandit==1.9.3 --hash=sha256:4745917c88d2246def79748bde5e08b9d5e9b92f877863d43fab70cd8814ce6a/' \"\${lock}\""
start index-unreachable "sed -i 's|PIP_CONFIG_FILE=/dev/null \"\\\$@\"|PIP_CONFIG_FILE=/dev/null https_proxy=http://127.0.0.1:9 \"\$@\"|' verify/bandit/bandit.sh"

echo "# The committed lock, from a hostile checkout and environment"
H="${T}/hostile"
RT="${T}/rt"
mkdir -p "${RT}" "${H}"
cp -a "${here}/fixtures/bandit/hostile/." "${H}/"
for m in json bandit yaml pip venv ensurepip site sitecustomize usercustomize platform; do cp "${H}/planted.py" "${H}/${m}.py"; done
mkdir -p "${H}/.config/pip" "${H}/.pip"
cp "${H}/pip.conf" "${H}/.config/pip/pip.conf"
cp "${H}/pip.conf" "${H}/.pip/pip.conf"
printf '[install]\nprefix=%s/planted\n' "${H}" > "${H}/.pydistutils.cfg"
(
  cd "${H}" || exit 1
  export RUNNER_TEMP="${RT}" GITHUB_WORKSPACE="${H}" HOME="${H}" PYTHONPATH="${H}" PYTHONSTARTUP="${H}/planted.py" \
    PIP_CONFIG_FILE="${H}/pip.conf" PIP_INDEX_URL=https://pypi.invalid/simple/ PIP_NO_INDEX=1 PIP_TARGET="${H}/planted" \
    PIP_REQUIRE_VIRTUALENV=1 VIRTUAL_ENV="${H}" XDG_CONFIG_HOME="${H}/.config" https_proxy=http://127.0.0.1:9
  bash "${repo}/verify/bandit/bandit.sh" install
) > "${T}/log" 2>&1
check "install succeeds" test $? -eq 0
check "one log line" test "$(cat "${T}/log")" == "verifix: bandit 1.9.4 installed from the hash-locked file"
check "no planted module ran and nothing was written to the checkout" test -z \
  "$(find "${H}" \( -name '*.ran' -o -name 'planted' -o -name __pycache__ \) -print)"
venv="${RT}/verifix-bandit"
check "the environment holds exactly the locked versions, and pip" test \
  "$("${venv}/bin/python" -I -m pip list --isolated --format=json --disable-pip-version-check \
    | jq -r '.[] | select(.name != "pip") | "\(.name | ascii_downcase | gsub("[-_.]+"; "-"))==\(.version)"' | LC_ALL=C sort)" \
  == "$(sed -n 's/^\([a-z0-9-]*==[^ ]*\) .*/\1/p' "${repo}/requirements/bandit-1.9.4.lock.txt" | LC_ALL=C sort)"
check "system packages are not visible in it" grep -qx 'include-system-site-packages = false' "${venv}/pyvenv.cfg"
check "only the environment is left behind" test "$(ls "${RT}")" == "verifix-bandit"

echo "# AC-1: each pin is the wheel PyPI publishes, and nothing is yanked"
# published <name> <version> <wheel> <sha256>
published() {
  curl --silent --fail --proto '=https' --max-time 60 "https://pypi.org/pypi/$1/$2/json" \
    | jq -e --arg wheel "$3" --arg sha "$4" '.info.yanked == false
      and ([.urls[] | select(.filename == $wheel)] | length == 1 and .[0].digests.sha256 == $sha
        and .[0].yanked == false and .[0].packagetype == "bdist_wheel")'
}
wheel=""
pins=0
while read -r first second _; do
  if [[ "${first}" == "#" && "${second}" == *.whl, ]]; then
    wheel="${second%,}"
  elif [[ "${first}" == *==* ]]; then
    pins=$((pins + 1))
    check "PyPI publishes ${wheel} with the pinned hash" published "${first%%==*}" "${first##*==}" "${wheel}" \
      "${second#--hash=sha256:}"
  fi
done < "${repo}/requirements/bandit-1.9.4.lock.txt"
check "all seven pins were compared" test "${pins}" -eq 7

echo "# Refused installs"
wait
while read -r name code; do
  [[ -f "${T}/${name}/rc" ]] || { flunk "${name}: did not run"; continue; }
  expect_code "${name} is ${code}" "${code}" "${T}/${name}/log" "$(cat "${T}/${name}/rc")"
  check "${name}: the log is one line and nothing is left behind" test \
    "$(wc -l < "${T}/${name}/log"):$(ls "${T}/${name}/rt")" == "1:"
done << 'CASES'
wrong-hash bandit_install_failed
missing-dependency bandit_lock_incomplete
unhashed-line bandit_install_failed
no-hashes-at-all bandit_install_failed
no-such-version bandit_install_failed
source-distribution bandit_install_failed
other-bandit bandit_version
index-unreachable bandit_install_failed
CASES
finish
