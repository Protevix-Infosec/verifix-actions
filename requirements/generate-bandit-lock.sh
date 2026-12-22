#!/usr/bin/env bash
# Writes the Bandit lock file to standard output, from a real pip resolve of
# requirements/bandit.in. Never edit the lock by hand.
#
# Run it where pip picks the same wheels as the ubuntu-24.04 runner: x86_64,
# the system CPython 3.12 and its pip. From the repository root:
#
#   docker run --rm --platform linux/amd64 -v "$PWD/requirements:/req:ro" ubuntu:24.04 bash -c '
#     apt-get update -qq && apt-get install -y -qq --no-install-recommends \
#       python3 python3-venv jq curl ca-certificates > /dev/null &&
#     bash /req/generate-bandit-lock.sh' > lock.txt
#
# For every wheel pip selects, this checks PyPI's JSON API: the SHA-256 must be
# the published one, and neither the file nor the release may be yanked. Only
# the hash of that one wheel is pinned, so any other file fails to install.
#
# A dependency uploaded in the last 7 days is held back: that version is
# excluded and pip resolves again. Each one is named in the lock's header.
# Bandit itself is a fixed version, so a recent upload of it is an error.
#
# To take a recent upload anyway, because it fixes a vulnerability, name the
# exact version: add -e ALLOW_RECENT="name==version" to the docker command
# (several are separated by spaces). Say in the pull request which advisory it
# fixes and what you checked. The lock's header records it. A name that pip did
# not select, or that is not recent, is an error, so an old exception cannot
# stay in use unnoticed.
set -euo pipefail
fail() { echo "generate-bandit-lock: $1" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
MIN_AGE_DAYS=7
[[ "$(uname -s) $(uname -m)" == "Linux x86_64" ]] || fail "needs Linux x86_64"
[[ "$(/usr/bin/python3 -I -c 'import sys; print("%d.%d" % sys.version_info[:2])')" == "3.12" ]] || fail "needs the system Python 3.12"

mkdir "${work}/home"
clean=(env -i PATH=/usr/bin:/bin "HOME=${work}/home" LANG=C.UTF-8 PIP_CONFIG_FILE=/dev/null)
"${clean[@]}" /usr/bin/python3 -I -m venv "${work}/venv"
: > "${work}/held"
[[ "${ALLOW_RECENT:-}" != *$'\n'* ]] || fail "ALLOW_RECENT: must be one line"
read -r -a allow_recent <<< "${ALLOW_RECENT:-}"
for entry in "${allow_recent[@]}"; do
  [[ "${entry}" =~ ^[a-z0-9]+(-[a-z0-9]+)*==[0-9][0-9a-z.]*$ ]] || fail "ALLOW_RECENT: '${entry}' is not name==version"
done
now="$(date -u +%s)"

# resolve: writes report.json, and pins with a comment line each. Returns 2 if
# it added a version to held.
resolve() {
  local name version wheel sha uploaded again=0
  "${clean[@]}" "${work}/venv/bin/python" -I -m pip install --isolated --disable-pip-version-check \
    --dry-run --ignore-installed --only-binary=:all: --index-url https://pypi.org/simple/ \
    --report "${work}/report.json" -r "${here}/bandit.in" -c "${work}/held" >&2 || fail "pip could not resolve"
  jq -r '.install[] | [(.metadata.name | ascii_downcase | gsub("[-_.]+"; "-")), .metadata.version,
    (.download_info.url | split("/") | last), .download_info.archive_info.hashes.sha256] | @tsv' \
    "${work}/report.json" | LC_ALL=C sort > "${work}/wheels" || fail "unexpected pip report"
  [[ -s "${work}/wheels" ]] || fail "empty resolve"
  : > "${work}/pins"
  : > "${work}/accepted"
  while IFS=$'\t' read -r name version wheel sha; do
    [[ "${wheel}" == *.whl && "${sha}" =~ ^[0-9a-f]{64}$ ]] || fail "${name}: not a hashed wheel"
    curl --silent --show-error --fail --proto '=https' --max-time 60 \
      -o "${work}/pypi.json" "https://pypi.org/pypi/${name}/${version}/json" || fail "${name}: PyPI JSON API failed"
    uploaded="$(jq -er --arg wheel "${wheel}" --arg sha "${sha}" '
      if .info.yanked then error("yanked") else . end
      | [.urls[] | select(.filename == $wheel)]
      | if length == 1 and .[0].digests.sha256 == $sha and .[0].yanked == false and .[0].packagetype == "bdist_wheel"
        then .[0].upload_time_iso_8601 else error("mismatch") end' "${work}/pypi.json")" \
      || fail "${name}: PyPI does not publish this wheel with this hash, or it is yanked"
    if (( now - $(date -u -d "${uploaded}" +%s) < MIN_AGE_DAYS * 86400 )); then
      if [[ " ${allow_recent[*]} " == *" ${name}==${version} "* ]]; then
        echo "${name}==${version}  # uploaded ${uploaded%%T*}" >> "${work}/accepted"
      else
        [[ "${name}" != "bandit" ]] || fail "bandit ${version} was uploaded in the last ${MIN_AGE_DAYS} days"
        echo "${name}!=${version}  # uploaded ${uploaded%%T*}" >> "${work}/held"
        again=2
      fi
    fi
    printf '\n# %s, uploaded %s\n%s==%s --hash=sha256:%s\n' "${wheel}" "${uploaded%%T*}" "${name}" "${version}" "${sha}" \
      >> "${work}/pins"
  done < "${work}/wheels"
  return "${again}"
}

for (( round = 1; ; round++ )); do
  (( round <= 10 )) || fail "no resolve without recent uploads"
  rc=0
  resolve || rc=$?
  case "${rc}" in
    0) break ;;
    2) continue ;;
    *) fail "resolve failed" ;;
  esac
done

for entry in "${allow_recent[@]}"; do
  grep -q -- "^${entry//./\\.}  # " "${work}/accepted" || fail "ALLOW_RECENT: ${entry} was not selected, or is not recent"
done

jq -r '.environment | "\(.platform_system) \(.platform_machine), \(.platform_python_implementation) \(.python_full_version)"' \
  "${work}/report.json" > "${work}/environment"
echo "# Generated by requirements/generate-bandit-lock.sh. Do not edit."
echo "# Resolved from requirements/bandit.in on $(cat "${work}/environment"),"
echo "# $(ldd --version | head -n 1), pip $(jq -r .pip_version "${work}/report.json"), wheels only."
if [[ -s "${work}/held" ]]; then
  echo "# Held back, less than ${MIN_AGE_DAYS} days old when resolved:"
  sed 's/^/#   /' "${work}/held"
fi
if [[ -s "${work}/accepted" ]]; then
  echo "# Accepted with ALLOW_RECENT, less than ${MIN_AGE_DAYS} days old when resolved:"
  sed 's/^/#   /' "${work}/accepted"
fi
cat "${work}/pins"
