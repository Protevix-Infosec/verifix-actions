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

n=0
# mutate <name> <expected message fragment> <program>: copies the repository,
# runs <program> (bash) in the copy, then the policy script there.
mutate() {
  local name="$1" want="$2" prog="$3"
  n=$((n + 1))
  local d="${T}/m${n}"
  mkdir -p "${d}"
  tar --exclude=./.git -C "${repo}" -cf - . | tar -xf - -C "${d}"
  (cd "${d}" && bash -c "${prog}") || { flunk "${name}: mutation did not apply"; return; }
  if [[ -n "${prog}" ]] && diff -rq --exclude=.git "${repo}" "${d}" > /dev/null; then
    flunk "${name}: mutation changed nothing"
    return
  fi
  mkdir -p "${d}.rt"
  (cd "${d}" && RUNNER_TEMP="${d}.rt" bash "${T}/policy.sh") > "${d}.log" 2>&1
  local rc=$?
  if [[ -z "${want}" ]]; then
    if [[ "${rc}" -eq 0 ]]; then pass "${name}"; else flunk "${name}"; sed 's/^/#   /' "${d}.log" | tail -n 5; fi
  elif [[ "${rc}" -ne 0 ]] && grep -qF -- "${want}" "${d}.log"; then
    pass "${name}"
  else
    flunk "${name} (exit ${rc})"
    sed 's/^/#   /' "${d}.log" | tail -n 5
  fi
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
finish
