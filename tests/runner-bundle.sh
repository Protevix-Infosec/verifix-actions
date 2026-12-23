#!/usr/bin/env bash
# Builds the runner bundle twice and compares it with the committed SHA-256 in
# runner-bundle/SHA256. Needs bash, coreutils and GNU tar; no network.
#
# Usage: bash tests/runner-bundle.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
pin="${repo}/runner-bundle/SHA256"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT

for i in 1 2; do
  if ! bash "${repo}/runner-bundle/build.sh" "${T}/${i}.tar"; then
    flunk "build ${i}"
    finish
    exit 1
  fi
  pass "build ${i}"
done
check "the bundle is not empty" test -s "${T}/1.tar"
check "both builds have the same bytes" cmp "${T}/1.tar" "${T}/2.tar"

# The pin is one line: 64 lowercase hexadecimal digits and a line feed.
want="$(cat "${pin}" 2> /dev/null)"
check "runner-bundle/SHA256 is a regular file with one SHA-256" bash -c \
  '[[ -f "$1" && ! -L "$1" && "$(stat -c %s "$1")" -eq 65 && "$2" =~ ^[0-9a-f]{64}$ ]]' _ "${pin}" "${want}"
actual="$(sha256sum < "${T}/1.tar")"
actual="${actual%% *}"
if [[ "${actual}" =~ ^[0-9a-f]{64}$ && "${actual}" == "${want}" ]]; then
  pass "the bundle has the committed SHA-256"
else
  flunk "the bundle has the committed SHA-256"
  echo "#   actual: ${actual}"
  echo "#   If a bundled file was meant to change, put this hash in runner-bundle/SHA256 in the same pull request, after reviewing why it changed."
fi
finish
