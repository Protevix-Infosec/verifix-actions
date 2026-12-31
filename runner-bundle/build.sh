#!/usr/bin/env bash
# Builds the runner bundle: the files of this repository that a verify job
# needs, in one plain tar. A reusable workflow does not bring its repository's
# other files along. verify.yml fetches the published bundle by its SHA-256. A
# changed file needs a new release (docs/RELEASING.md).
#
#   build.sh <out.tar>
#       <out.tar> must not exist yet. Needs bash, coreutils and GNU tar; no
#       network.
#
# The same files give the same bytes on every machine: fixed list, order,
# format, owner, mode and time. SHA256, next to this script, holds the hash the
# tar must have; tests/runner-bundle.sh compares the two.
#
# On any error there is no output, and the log has one fixed code. If the log
# itself cannot be written, that is an error too, without a code.
set -euo pipefail
fail() { echo "::error::verifix: $1"; exit 1; }

# Every file, in the order of the tar. The layout matters: the scripts find each
# other, their limits.json and requirements/ from their own directories.
FILES=(
  requirements/bandit-1.9.4.lock.txt
  verify/bandit/bandit.ini
  verify/bandit/bandit.sh
  verify/body/results.py
  verify/bundle/bundle.py
  verify/bundle/limits.json
  verify/limits.json
  verify/opengrep/opengrep.sh
  verify/regression/junit.py
  verify/regression/regression.sh
  verify/sandbox/limits.json
  verify/sandbox/probe.py
  verify/sandbox/sandbox.sh
  verify/verify.sh
)

[[ $# -eq 1 && -n "$1" ]] || fail "bundle_usage"
out="$1"
unset CDPATH
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)" || fail "bundle_file_invalid"

# Regular files only, reached without a symlink: realpath gives another path if
# the file or a directory above it is one.
for file in "${FILES[@]}"; do
  [[ -f "${repo}/${file}" && "$(realpath -e -- "${repo}/${file}" 2> /dev/null)" == "${repo}/${file}" ]] \
    || fail "bundle_file_invalid"
done

[[ ! -e "${out}" && ! -L "${out}" ]] || fail "bundle_output_exists"
# noclobber: creating the file fails if something made it since the check.
set -C
{ true > "${out}"; } 2> /dev/null || fail "bundle_output_failed"
set +C
trap 'rm -f -- "${out}"' EXIT
# env -i: tar also reads options from TAR_OPTIONS. --hard-dereference: two names
# of one file are two regular files, not a file and a link. --format=gnu: tar
# 1.34 and 1.35 give the same bytes in this format, but not in ustar.
env -i PATH=/usr/bin:/bin LC_ALL=C TZ=UTC tar --create --file=- --format=gnu --blocking-factor=20 \
  --no-recursion --hard-dereference --owner=0 --group=0 --numeric-owner --mode=0644 --mtime=@0 \
  --directory="${repo}" -- "${FILES[@]}" 2> /dev/null > "${out}" || fail "bundle_build_failed"
echo "verifix: runner bundle built, ${#FILES[@]} files"
trap - EXIT
