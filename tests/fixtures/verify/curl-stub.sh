#!/bin/bash
# Stands in for curl in tests/job.sh. The URL is the last argument. What it
# answers comes from files in VFX_NET, where it also records each call:
#   bundle               the fix bundle; without this file the answer is 403
#   files/<name>         a file of a github.com release. Without it the download
#                        fails, or is made for real if VFX_REAL is "yes"
#   token.plan           line N is the OIDC token of request N, or "fail" or
#                        "text:<whole answer>"; a good token without a line
#   callback.plan        line N answers callback N: <status> <Retry-After or ->
#                        <body>; 202 without a line. Status 000 is no answer
here="${VFX_NET}"
url="${!#}"
printf '%s\0' "$@" >> "${here}/argv"
/usr/bin/env -0 >> "${here}/env"
out="" data="" headers=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --output | -o) out="${args[i + 1]}" ;;
    --data-binary) data="${args[i + 1]#@}" ;;
    -D) headers="${args[i + 1]}" ;;
  esac
done
# turn <name>: the number of this call of its kind.
turn() { echo x >> "${here}/$1.calls"; /usr/bin/wc -l < "${here}/$1.calls"; }
case "${url}" in
  https://github.com/*)
    file="${here}/files/${url##*/}"
    if [[ -f "${file}" ]]; then exec /usr/bin/cp "${file}" "${out}"; fi
    if [[ "${VFX_REAL}" == "yes" ]]; then exec /usr/bin/curl "$@"; fi
    exit 22 ;;
  https://verifix-cb.protevixinfosec.com/v1/actions/bundle)
    /usr/bin/cat > "${here}/bundle.stdin"
    if [[ ! -f "${here}/bundle" ]]; then printf 403; exit 22; fi
    /usr/bin/cp "${here}/bundle" "${out}"
    printf 200 ;;
  *'&audience='*)
    n="$(turn token)"
    /usr/bin/cat > "${here}/token.stdin.${n}"
    answer="$(/usr/bin/sed -n "${n}p" "${here}/token.plan" 2> /dev/null)"
    case "${answer}" in
      fail) exit 22 ;;
      text:*) printf '%s' "${answer#text:}" ;;
      *) printf '{"value":"%s"}' "${answer:-header.payload.signature-${n}}" ;;
    esac ;;
  https://verifix-cb.protevixinfosec.com/v1/actions/callback)
    n="$(turn callback)"
    /usr/bin/cat > "${here}/callback.stdin.${n}"
    /usr/bin/cp "${data}" "${here}/callback.body.${n}"
    status=202 after=- body='{"status":"accepted"}'
    if [[ -f "${here}/callback.plan" ]]; then
      read -r status after body < <(/usr/bin/sed -n "${n}p" "${here}/callback.plan") || status=202
    fi
    if [[ "${status}" == "000" ]]; then printf 000; exit 7; fi
    printf 'HTTP/2 %s\r\n' "${status}" > "${headers}"
    if [[ "${after}" != "-" ]]; then printf 'Retry-After: %s\r\n' "${after}" >> "${headers}"; fi
    printf '%s' "${body}" > "${out}"
    printf '%s' "${status}"
    if (( status >= 400 )); then exit 22; fi ;;
  *) exit 3 ;;
esac
