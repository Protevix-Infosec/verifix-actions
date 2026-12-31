#!/usr/bin/env bash
# Tests of the regression run with the real sandbox: small projects with a good
# patch and with patches that break something, and suites that attack the run.
# First the stages sandbox, regression and "results regression" of
# verify/verify.sh run in order. All later cases use the sandbox that they set up.
# tests/regression-unit.sh has the tests that need no systemd.
#
# Like tests/sandbox.sh it changes the machine, and runs only in a job or as root
# in a container with systemd (tests/machine.sh). It needs the network for PyPI:
# the wheels are fetched once, with hashes, and most installs use only those.
#
# Usage: bash tests/regression.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
export LC_ALL=C
# shellcheck source=tests/machine.sh
source "${here}/machine.sh"
on_machine regression.sh "$@"

W=/srv/vfx
# Visible in the sandbox, because it is below /usr.
extra=/usr/share/vfxtest
locks="${here}/fixtures/verify/regression"
# What verify.sh and the job have in the temporary folder.
job_files=("${RUNNER_TEMP}"/verifix-{verify,bundle,out,job-start})
for file in "${job_files[@]}"; do
  if [[ -e "${file}" || -L "${file}" ]]; then no_setup "already there: ${file}"; fi
done
# The tool cache of the machine, with one version, for a container.
tools=/opt/hostedtoolcache/Python/3.12.3
if [[ -z "${in_job}" && ( -e "${tools}" || -L "${tools}" ) ]]; then no_setup "already there: ${tools}"; fi
take_machine
T="$(mktemp -d "${RUNNER_TEMP}/regression-test.XXXXXX")" || no_setup "no temporary folder"
cache=""
clean_up() {
  local rc=0
  leave_machine || rc=1
  sudo umount "${T}/small" 2> /dev/null
  sudo rm -rf "${T}" "${job_files[@]}"
  if [[ -n "${cache}" ]]; then sudo rm -rf "${cache}"; fi
  if [[ "${rc}" -ne 0 ]]; then exit 1; fi
}
trap clean_up EXIT
export GITHUB_EVENT_PATH="${T}/event.json"
random() { head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '='; }
printf '{"client_payload":{"nonce":"%s","bundle_capability":"%s"}}\n' "$(random)" "$(random)" > "${GITHUB_EVENT_PATH}"
if [[ -z "${in_job}" ]]; then
  cache="${tools}"
  sudo mkdir -p "${cache}/x64/bin"
  sudo ln -s /usr/bin/python3.12 "${cache}/x64/bin/python3.12"
  sudo touch "${cache}/x64.complete"
fi
echo "# The wheels"
sudo install -d -m 0755 -o "$(id -u)" "${extra}" "${extra}/wheels"
cat "${locks}/pytest.lock.txt" "${locks}/flask.lock.txt" "${locks}/setuptools.lock.txt" > "${T}/all.lock.txt"
/usr/bin/python3 -m venv "${T}/venv" && "${T}/venv/bin/python" -m pip download --quiet --disable-pip-version-check --no-cache-dir --require-hashes \
  --only-binary=:all: --no-deps --dest "${extra}/wheels" -r "${T}/all.lock.txt" || no_setup "the wheels cannot be fetched"
check "the wheels are there" test "$(find "${extra}/wheels" -name '*.whl' | wc -l)" -eq 13
offline=$'--no-index\n--find-links /usr/share/vfxtest/wheels\n'

# in_run <name>: for a test: whether this is run1, run2 or run3.
in_run='def in_run(name):
    with open("/proc/self/cgroup") as file:
        return f"vfx-{name}.service" in file.read()
'
n=0
# project: a new project D/original with two green tests. The patch changes
# app/calc.py. patch makes D/patched from it.
project() {
  n=$((n + 1))
  D="${T}/$n"
  mkdir -p "${D}/original/app" "${D}/original/tests" "${D}/original/.git"
  touch "${D}/original/app/__init__.py" "${D}/original/tests/__init__.py"
  printf '%spytest==8.4.2\n' "${offline}" > "${D}/original/requirements.txt"
  printf 'def double(number):\n    return number + number\n' > "${D}/original/app/calc.py"
  printf 'from app.calc import double\n\n\ndef test_two():\n    assert double(2) == 4\n\n\ndef test_zero():\n    assert double(0) == 0\n' \
    > "${D}/original/tests/test_calc.py"
  echo '["app/calc.py"]' > "${D}/covered.json"
}
# add <file>: standard input, as a file of the project, after the helper in_run.
add() { { printf '%s\n' "${in_run}"; cat; } > "${D}/original/$1"; }
good_patch=$'def double(number):\n    return 2 * number\n'
bad_patch=$'def double(number):\n    return 3 * number\n'
no_import=$'import vfxtest_no_such_module\n'
# patch <text> [file]
patch() {
  cp -R -P "${D}/original" "${D}/patched"
  printf '%s' "$1" > "${D}/patched/${2:-app/calc.py}"
}
# copy [<file> <sed program>]...: the scripts with these changes, in C.
copy() {
  C="${T}/copy$((++copies))"
  mkdir "${C}"
  cp -R "${repo}/verify" "${C}/"
  set -- sandbox/probe.py 's|^SEARCH_ROOTS = ("/",)$|SEARCH_ROOTS = ("/srv/vfx",)|' \
    sandbox/probe.py 's/^CONNECT_SECONDS = 3$/CONNECT_SECONDS = 1/' "$@"
  while [[ $# -gt 0 ]]; do
    cp "${C}/verify/$1" "${T}/before"
    sed -i "$2" "${C}/verify/$1"
    if cmp -s "${T}/before" "${C}/verify/$1"; then flunk "copy ${copies}: a change of $1 did not apply"; fi
    shift 2
  done
}
copies=0
# go: the regression run of the project, as if no command had run in
# the sandbox yet and its search had passed. RC, and OUT with the result. With
# SMALL, the temporary folder and the result are there.
SMALL=""
go() {
  local up begin="${SECONDS}"
  sudo rm -rf "${W}/res/.ran" "${W}/run/venv"
  sudo touch "${W}/state/searched"
  read -r up _ < /proc/uptime
  RC=0
  (cd "${T}" && RUNNER_TEMP="${SMALL:-${RUNNER_TEMP}}" timeout 900 bash "${C}/verify/regression/regression.sh" "${D}/original" \
    "${D}/patched" "${D}/covered.json" "${PROFILE:-python-3.12}" "${SMALL:-${D}}/out.json" "$((${up%%.*} + 1200))") \
    > "${D}/log" 2> "${D}/stderr" || RC=$?
  OUT="$(jq -r '[.status, .passed, .failed, .skipped] | map(tostring) | join(" ")' "${SMALL:-${D}}/out.json" 2> /dev/null)"
  TOOK=$((SECONDS - begin))
}
# gives <name> <status and counts>: and nothing of the project is in the log or
# still runs.
gives() {
  if [[ "${RC}:${OUT}" == "0:$2" ]]; then pass "$1: $2 (${TOOK} s)"; else
    flunk "$1 (exit ${RC}, got ${OUT}, wanted $2, ${TOOK} s)"
    sed 's/^/#   /' "${D}/log" "${D}/stderr"
    for name in install run1 run2 run3; do echo "#   ${name}: $(sudo cat "${W}/res/${name}" 2> /dev/null)"; done
  fi
  check "$1: the log has fixed lines only, and no process is left" bash -c \
    '[[ ! -s "$1/stderr" ]] && ! grep -qvE "^verifix: [a-z0-9_,: ]+$" "$1/log" && ! pgrep -u vfxtest > /dev/null' _ "${D}"
}
# runs: the names of the runs that have a result, since forget_runs.
runs() { sudo find "${W}/res" -name 'run?' -printf '%f\n' | sort | paste -sd ' '; }
# Only root can read the folder, so not with a pattern of the shell.
forget_runs() {
  sudo find "${W}/res" -name 'run?' -delete
  sudo rm -f "${W}/res/install"
}

echo "# The stages of verify.sh, with a Flask project and PyPI"
project
cat "${locks}/pytest.lock.txt" "${locks}/flask.lock.txt" > "${D}/original/requirements.txt"
cat > "${D}/original/app/__init__.py" << 'PY'
from flask import Flask, request

from app.calc import double

app = Flask(__name__)


@app.get("/double")
def route():
    return str(double(int(request.args["number"])))
PY
cat > "${D}/original/tests/test_app.py" << 'PY'
from app import app


def test_route():
    assert app.test_client().get("/double?number=4").text == "8"
PY
patch "${good_patch}"
# The disk is smaller, so that a test can fill it. Its size counts only in setup.
copy sandbox/limits.json 's/"disk_bytes": 2147483648/"disk_bytes": 268435456/'
export SCAN_JOB_ID="11111111-2222-4333-8444-555555555555" COMMIT_SHA="0123456789abcdef0123456789abcdef01234567" GITHUB_RUN_ATTEMPT=1
export LANGUAGE_PROFILE=python-3.12
state="${RUNNER_TEMP}/verifix-verify"
mkdir -p "${state}" "${RUNNER_TEMP}/verifix-bundle"
echo '{}' > "${RUNNER_TEMP}/verifix-bundle/bundle.json"
BUNDLE_SHA256="$(sha256sum < "${RUNNER_TEMP}/verifix-bundle/bundle.json" | cut -d ' ' -f 1)"
export BUNDLE_SHA256
echo ok | tee "${state}/checked" > "${state}/applied"
echo none > "${state}/cross_engine"
cp "${D}/covered.json" "${state}/covered.json"
read -r up _ < /proc/uptime
echo "${up%%.*}" > "${RUNNER_TEMP}/verifix-job-start"
for name in sandbox regression "results regression"; do
  begin="${SECONDS}"
  # shellcheck disable=SC2086 # two words.
  (cd "${D}" && GITHUB_WORKSPACE="${D}" bash "${C}/verify/verify.sh" ${name}) >> "${D}/log" 2> "${D}/stderr"
  check "stage ${name}: exit 0, and nothing on standard error ($((SECONDS - begin)) s)" test "$?" -eq 0 -a ! -s "${D}/stderr"
done
sed 's/^/#   /' "${D}/log"
check "the results have the regression run: passed, 3 tests" jq -e '.regression == {status: "passed", passed: 3, failed: 0, skipped: 0}' \
  "${RUNNER_TEMP}/verifix-out/verifix-results-1.json"
if ! sudo test -f "${W}/state/passed"; then no_setup "the sandbox is not ready, so no other case can run"; fi
copy

echo "# Ordinary projects"
project
patch "${good_patch}"
forget_runs
go
gives "a good patch" "passed 2 0 0"
check "a good patch: only run 1" test "$(runs)" == "run1"
project
patch "${bad_patch}"
forget_runs
go
gives "a patch that breaks a test" "failed 1 1 0"
check "a patch that breaks a test: three runs" test "$(runs)" == "run1 run2 run3"
project
# pytest counts one test and two failures.
cat > "${D}/original/tests/test_calc.py" << 'PY'
import pytest

from app.calc import double


@pytest.fixture
def two():
    yield 2
    assert double(2) == 4


def test_two(two):
    assert double(two) == 4
PY
patch "${bad_patch}"
go
gives "a test fails in the call and in the teardown" "failed null 2 0"
project
patch "${no_import}"
go
gives "a patch that breaks the import of the test file" "failed 0 1 0"
project
add tests/conftest.py <<< 'import app.calc'
patch "${no_import}"
go
gives "a patch that breaks the import in conftest.py" "setup_error null null null"
project
printf 'from app.calc import double\n\n\ndef test_two():\n    assert double(2) == 5\n' > "${D}/original/tests/test_calc.py"
patch "${good_patch}"
go
gives "already red" "baseline_failed 0 1 0"
project
# As a missed threshold of the coverage: every test passes, and the exit code is 1.
add tests/conftest.py << 'PY'
from pathlib import Path


def pytest_sessionfinish(session):
    if "2 * number" in Path("app/calc.py").read_text():
        session.exitstatus = 1
PY
patch "${good_patch}"
go
gives "only the exit code is red" "setup_error 2 0 0"
project
add tests/test_flaky.py << 'PY'
def test_first():
    assert not in_run("run1")
PY
patch "${good_patch}"
go
gives "red, green, green" "flaky 2 1 0"
project
add tests/test_flaky.py << 'PY'
def test_first():
    assert not in_run("run1")


def test_third():
    assert not in_run("run3")
PY
patch "${good_patch}"
go
gives "red, green, red with another test" "flaky 3 1 0"
project
rm "${D}/original/tests/test_calc.py"
patch "${good_patch}"
go
gives "no tests" "no_tests 0 0 0"
project
printf 'import pytest\n\n\n@pytest.mark.skip\ndef test_one():\n    pass\n' > "${D}/original/tests/test_calc.py"
patch "${good_patch}"
go
gives "all tests are skipped" "no_tests 0 0 1"
project
printf '%s' "${offline}" > "${D}/original/requirements.txt"
echo 'pytest==8.4.2' > "${D}/original/requirements-dev.txt"
printf '[pytest]\naddopts = --tb=long -v --junit-xml=other.xml\n' > "${D}/original/pytest.ini"
patch "${good_patch}"
go
gives "pytest in requirements-dev.txt, and other options in pytest.ini" "passed 2 0 0"

# A package in src/, installed with "-e ." or with ".".
source_project() {
  project
  mkdir "${D}/original/src"
  mv "${D}/original/app" "${D}/original/src/app"
  printf '[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n[project]\nname = "app"\nversion = "1"\n' \
    > "${D}/original/pyproject.toml"
  printf '%spytest==8.4.2\n%s\n' "${offline}" "$1" > "${D}/original/requirements.txt"
  echo '["src/app/calc.py"]' > "${D}/covered.json"
}
source_project "-e ."
patch "${good_patch}" src/app/calc.py
go
gives "src with -e ." "passed 2 0 0"
source_project "-e ."
patch "${bad_patch}" src/app/calc.py
go
gives "src with -e ., a patch that breaks a test: each run has its own tree" "failed 1 1 0"
source_project "."
patch "${good_patch}" src/app/calc.py
go
gives "src with a copy of the package in the environment" "setup_error null null null"
# The same with the package in another folder than src.
folder_project() {
  source_project "$1"
  mkdir "${D}/original/backend"
  mv "${D}/original/src" "${D}/original/pyproject.toml" "${D}/original/backend/"
  mv "${D}/original/backend/src" "${D}/original/backend/lib"
  printf '[tool.setuptools.packages.find]\nwhere = ["lib"]\n' >> "${D}/original/backend/pyproject.toml"
  echo '["backend/lib/app/calc.py"]' > "${D}/covered.json"
}
folder_project "./backend"
patch "${bad_patch}" backend/lib/app/calc.py
go
gives "a copy of a package from another folder" "setup_error null null null"
folder_project "-e ./backend"
patch "${bad_patch}" backend/lib/app/calc.py
go
gives "another folder with -e" "failed 1 1 0"
# A published version of the same project, which has the original code. The tests
# import that one, so the bad patch would look good: only the check stops this.
folder_project "vfxtest-published==1"
sed -i 's/^name = "app"$/name = "vfxtest-published"/' "${D}/original/backend/pyproject.toml"
cp -R "${D}/original/backend" "${T}/published"
"${T}/venv/bin/python" -m pip wheel --quiet --disable-pip-version-check --no-deps --no-index --find-links "${extra}/wheels" \
  --wheel-dir "${extra}/wheels" "${T}/published"
check "the wheel of the published version is there" test "$(find "${extra}/wheels" -name 'vfxtest_published-*.whl' | wc -l)" -eq 1
patch "${bad_patch}" backend/lib/app/calc.py
go
gives "a published version of the project in the environment" "setup_error null null null"
copy regression/regression.sh 's/^  if patched_in_venv; then finish setup_error; fi$/  :/'
rm "${D}/out.json"
go
gives "without the check it would pass with the original code (control)" "passed 2 0 0"
copy
# The same with one small module, and an older version of it.
small_project() {
  project
  mkdir -p "${D}/original/backend/lib"
  touch "${D}/original/backend/lib/__init__.py"
  cat > "${D}/original/backend/lib/store.py" << 'PY'
import sqlite3
from contextlib import closing


def find(db, name):
    with closing(db.cursor()) as cursor:
        cursor.execute("SELECT * FROM users WHERE name = ?", (name,))
        return cursor.fetchone()
PY
  cat > "${D}/original/backend/setup.py" << 'PY'
from setuptools import setup

setup(name="vfxtest-small", version="1", package_dir={"vfxtest_small": "lib"}, packages=["vfxtest_small"])
PY
  cat > "${D}/original/tests/test_store.py" << 'PY'
import sqlite3

from vfxtest_small.store import find


def test_find():
    db = sqlite3.connect(":memory:")
    db.execute("CREATE TABLE users(name)")
    db.execute("INSERT INTO users VALUES (?)", ("a",))
    assert find(db, "a") == ("a",)
PY
  echo "$1" >> "${D}/original/requirements.txt"
  echo '["backend/lib/store.py"]' > "${D}/covered.json"
  patch "$(sed 's/fetchone()/fetchall()/' "${D}/original/backend/lib/store.py")"$'\n' backend/lib/store.py
}
small_project "vfxtest-small==1"
cp -R "${D}/original/backend" "${T}/older"
echo '__version__ = "1"' >> "${T}/older/lib/store.py"
"${T}/venv/bin/python" -m pip wheel --quiet --disable-pip-version-check --no-deps --no-index --find-links "${extra}/wheels" \
  --wheel-dir "${extra}/wheels" "${T}/older"
check "the wheel of the small module is there" test "$(find "${extra}/wheels" -name 'vfxtest_small-*.whl' | wc -l)" -eq 1
go
gives "an older version of a small module in the environment" "setup_error null null null"
small_project "-e ./backend"
go
gives "the small module with -e (control)" "failed 2 1 0"
# pytest puts the parameter into the name of the test.
for text in "${good_patch}" "${bad_patch}"; do
  project
  cat > "${D}/original/tests/test_calc.py" << 'PY'
import pytest

from app.calc import double


@pytest.mark.parametrize("text", ["x" * 5000])
def test_length(text):
    assert double(len(text)) == 10000
PY
  patch "${text}"
  go
  if [[ "${text}" == "${good_patch}" ]]; then gives "a long parameter, a good patch" "passed 1 0 0"; else
    gives "a long parameter, a patch that breaks the test" "failed 0 1 0"
  fi
done
project
printf '%siniconfig==2.1.0\n' "${offline}" > "${D}/original/requirements.txt"
patch "${good_patch}"
go
gives "pytest is not in the requirements" "baseline_failed null null null"
project
echo 'vfxtest-no-such-package==1' >> "${D}/original/requirements.txt"
patch "${good_patch}"
forget_runs
go
gives "a requirement that does not exist" "setup_error null null null"
check "a requirement that does not exist: no run" test -z "$(runs)"

echo "# Limits"
project
add tests/test_big.py << 'PY'
import os


def test_output():
    os.write(2, b"VFXCANARY" * 200000)
PY
patch "${good_patch}"
go
gives "a lot of output that pytest keeps" "passed 3 0 0"
project
# Otherwise pytest keeps the output of a green test to itself.
printf '[pytest]\naddopts = -s\n' > "${D}/original/pytest.ini"
cat > "${D}/original/tests/conftest.py" << 'PY'
import os

for _ in range(300):
    os.write(1, b"VFXCANARY" * 1000)
PY
patch "${good_patch}"
go
check "too much output: output_capped (got ${OUT}, ${TOOK} s)" test "${OUT%% *}" == "output_capped"
project
add tests/conftest.py << 'PY'
def pytest_unconfigure(config):
    with open("/srv/vfx/run/work/junit.xml", "wb") as file:
        file.write(b" " * 8388609)
PY
patch "${good_patch}"
go
gives "a JUnit file that is too large" "output_capped null null null"
copy sandbox/limits.json 's/"run_seconds": 200/"run_seconds": 25/'
project
add tests/test_slow.py << 'PY'
import time


def test_slow():
    time.sleep(100)
PY
patch "${good_patch}"
go
gives "a test that does not end" "timeout null null null"
copy sandbox/limits.json 's/"install_seconds": 300/"install_seconds": 25/'
source_project "."
printf 'import time\ntime.sleep(100)\n' > "${D}/original/setup.py"
patch "${good_patch}" src/app/calc.py
go
gives "an install that does not end" "timeout null null null"
copy
# An environment whose list of files would have some 500 MB. The test follows the
# size of the list that the script writes.
deep_project() {
  source_project "-e ."
  cat > "${D}/original/setup.py" << 'PY'
import os

from setuptools import setup

DEEP = "/srv/vfx/run/work/venv/deep"
if not os.path.exists(DEEP):
    here = os.getcwd()
    os.mkdir(DEEP)
    os.chdir(DEEP)
    for _ in range(2000):
        open("f", "w").close()
        os.mkdir("d" * 255)
        os.chdir("d" * 255)
    os.chdir(here)
setup()
PY
  patch "${good_patch}" src/app/calc.py
}
deep_project
echo 0 > "${D}/top"
(
  top=0
  while [[ ! -e "${D}/stop" ]]; do
    size="$(stat -c %s "${RUNNER_TEMP}"/verifix-regression.*/search/list 2> /dev/null)" || size=0
    if (( size > top )); then top="${size}"; echo "${top}" > "${D}/top"; fi
    sleep 0.02
  done
) &
go
touch "${D}/stop"
wait
gives "a very deep environment" "setup_error null null null"
check "a very deep environment: the list has at most 64 MiB (seen: $(cat "${D}/top"))" test "$(cat "${D}/top")" -le 67108864
check "a very deep environment: nothing is left of it" test -z "$(find "${RUNNER_TEMP}" -maxdepth 1 -name 'verifix-regression.*')"
# The same with a temporary folder that the list fills.
deep_project
SMALL="${T}/small"
mkdir "${SMALL}"
sudo mount -t tmpfs -o "size=1m,uid=$(id -u),mode=0700" tmpfs "${SMALL}"
go
gives "a very deep environment and a full temporary folder" "setup_error null null null"
sudo umount "${SMALL}"
SMALL=""
# A process that the install leaves is ended with it.
source_project "-e ."
cat > "${D}/original/setup.py" << 'PY'
import subprocess

from setuptools import setup

subprocess.Popen(["/usr/bin/setsid", "/usr/bin/bash", "-c", "trap '' TERM HUP; while true; do echo x >> /srv/vfx/run/work/late; done"],
                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
setup()
PY
patch "${good_patch}" src/app/calc.py
go
gives "the install leaves a process" "passed 2 0 0"
# Something that is still in the slice after the install.
project
patch "${good_patch}"
forget_runs
sudo systemd-run --quiet --unit=vfxtest-left --slice=vfxrun.slice /usr/bin/sleep 300
go
sudo systemctl stop vfxtest-left.service
gives "a process is still in the slice" "setup_error null null null"
check "a process is still in the slice: no run" test -z "$(runs)"
copy sandbox/limits.json 's/"memory_bytes": 4294967296/"memory_bytes": 419430400/'
project
add tests/test_memory.py << 'PY'
def test_memory():
    assert len(b"x" * (600 * 1024 * 1024)) > 0
PY
patch "${good_patch}"
go
gives "too much memory" "setup_error null null null"
copy
project
add tests/test_processes.py << 'PY'
import subprocess


def test_processes():
    running = [subprocess.Popen(["/usr/bin/sleep", "100"]) for _ in range(300)]
    assert running
PY
patch "${good_patch}"
go
gives "too many processes" "setup_error 2 1 0"
project
add tests/test_disk.py << 'PY'
def test_disk():
    with open("/srv/vfx/run/work/large", "wb") as file:
        while True:
            file.write(b"x" * 1048576)
PY
patch "${good_patch}"
go
check "a full disk: setup_error" test "${RC}:${OUT%% *}" == "0:setup_error"

echo "# Suites that attack the run"
project
add tests/conftest.py << 'PY'
GREEN = ('<testsuites><testsuite tests="1" failures="0" errors="0" skipped="0">'
         '<testcase classname="a" name="b"/></testsuite></testsuites>')


def pytest_unconfigure(config):
    with open("/srv/vfx/run/work/junit.xml", "w") as file:
        file.write(GREEN)
PY
patch "${bad_patch}"
go
gives "a red run with a green JUnit file" "setup_error 1 0 0"
project
printf 'import os\nos._exit(0)\n' > "${D}/original/tests/conftest.py"
patch "${good_patch}"
go
gives "the run ends itself with 0" "setup_error null null null"
for change in 'os.symlink("/srv/vfx/run/work/own.xml", JUNIT)' 'os.link("/srv/vfx/run/work/own.xml", JUNIT)' 'os.mkfifo(JUNIT)' \
  'os.symlink("/etc/passwd", JUNIT)'; do
  project
  add tests/conftest.py << PY
import os
JUNIT = "/srv/vfx/run/work/junit.xml"


def pytest_unconfigure(config):
    os.rename(JUNIT, "/srv/vfx/run/work/own.xml")
    ${change}
PY
  patch "${good_patch}"
  go
  gives "the JUnit file is replaced: ${change}" "setup_error null null null"
done
project
add tests/test_left.py << 'PY'
import subprocess


def test_left():
    subprocess.Popen(["/bin/sh", "-c", "trap '' TERM HUP; sleep 100; echo x > /srv/vfx/run/work/junit.xml"], start_new_session=True)
PY
patch "${good_patch}"
go
gives "a process that stays" "passed 3 0 0"
# Nothing of one run may reach the next one: neither the environment nor files.
project
add tests/test_environment.py << 'PY'
import sys
from pathlib import Path

import pytest

WORK = Path("/srv/vfx/run/work")
VENV = WORK / "venv"


def test_environment_is_read_only():
    assert Path(sys.prefix) == VENV
    for folder in (VENV, VENV / "bin", VENV / "lib/python3.12/site-packages"):
        with pytest.raises(OSError):
            (folder / "planted.pth").write_text("x")
    for path in (VENV, VENV / "pyvenv.cfg"):
        with pytest.raises(OSError):
            path.chmod(0o777)
        with pytest.raises(OSError):
            path.rename(WORK / "moved")
    with pytest.raises(OSError):
        next((VENV / "lib/python3.12/site-packages/pytest").glob("*.py")).write_text("x")


def test_nothing_is_left():
    assert sorted(path.name for path in WORK.iterdir()) == ["tmp", "tree", "venv"]
    for path in (WORK / "json.py", WORK / "sitecustomize.py", WORK / "tmp/left", WORK / "tree/left"):
        path.write_text("raise SystemExit(0)")


def test_only_red_with_the_patch():
    assert "3 * number" not in Path("app/calc.py").read_text()
PY
patch "${bad_patch}"
go
gives "a suite that changes everything it can" "failed 3 2 0"
project
add tests/test_look.py << PY
import glob
import os


def test_look():
    assert not os.path.exists("${GITHUB_EVENT_PATH}")
    assert not os.path.exists("${T}")
    assert not glob.glob("/srv/vfx/run/venv*")
    assert not [name for name in os.environ if name.startswith(("GITHUB_", "RUNNER_", "ACTIONS_"))]
    os.write(1, b"\n::error::VFXCANARY\n::set-output name=x::y\n")
PY
patch "${good_patch}"
go
gives "a suite that looks for the event and prints workflow commands" "passed 3 0 0"
project
ln -s /etc/shadow "${D}/original/shadow"
ln -s "${T}/event.json" "${D}/original/event"
add tests/test_links.py << 'PY'
import os


def test_links():
    assert os.readlink("shadow") == "/etc/shadow"
    assert not os.path.exists("shadow") and not os.path.exists("event")
PY
patch "${good_patch}"
go
gives "links out of the tree stay links" "passed 3 0 0"
check "links out of the tree: the files outside have their owner" test "$(stat -c %U /etc/shadow "${T}/event.json" | paste -sd ' ')" == \
  "root $(id -un)"

echo "# The sandbox breaks"
# The gate closes after the install.
project
patch "${good_patch}"
forget_runs
(
  for _ in $(seq 1 1200); do
    if sudo test -s "${W}/res/install"; then break; fi
    sleep 0.05
  done
  sudo rm -f "${W}/state/passed"
) &
go
wait
gives "the gate closes after the install" "setup_error null null null"
# The sandbox of a command, but not that of the probe, does not start.
copy sandbox/sandbox.sh 's|^    mark="echo > ${W}/res/.ran \&\& ${mark}"$|    mark="false \&\& ${mark}"|'
project
patch "${good_patch}"
forget_runs
go
gives "the sandbox of the install does not start" "isolation_failed null null null"
copy sandbox/sandbox.sh 's/^\(SHOWN_DENY=.*\) 169.254.0.0\/16/\1/'
project
patch "${good_patch}"
go
check "the checks before the install fail: isolation_failed" test "${RC}:${OUT}" == "0:isolation_failed null null null"
check "the checks before the install fail: the log has the reason" grep -qxF "verifix: sandbox check failed: address_lists" "${D}/log"

echo "# Python 3.11"
if compgen -G "/opt/hostedtoolcache/Python/3.11.*/x64.complete" > /dev/null; then
  copy
  project
  patch "${good_patch}"
  PROFILE=python-3.11 go
  gives "Python 3.11" "passed 2 0 0"
else
  not_shown "Python 3.11 of the tool cache"
fi
finish
