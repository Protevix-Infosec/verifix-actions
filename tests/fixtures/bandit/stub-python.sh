#!/bin/bash
# Stands in for <venv>/bin/python in tests/bandit-unit.sh. The environment is
# empty by design, so the behaviour comes from a "mode" file next to it. It
# records its arguments and environment there too. Called as
#   python -I <venv>/bin/bandit --version | <scan arguments> <target>
here="$(dirname "$0")"
mode="$(cat "${here}/mode")"
if [[ "${3:-}" == "--version" ]]; then
  case "${mode}" in
    old-bandit) printf 'bandit 1.9.3\n  python version = 3.12.3 (main)\n' ;;
    longer-version) printf 'bandit 1.9.40\n  python version = 3.12.3 (main)\n' ;;
    old-python) printf 'bandit 1.9.4\n  python version = 3.11.9 (main)\n' ;;
    next-python) printf 'bandit 1.9.4\n  python version = 3.120.0 (main)\n' ;;
    version-fails) exit 1 ;;
    *) printf 'bandit 1.9.4\n  python version = 3.12.3 (main)\n' ;;
  esac
  exit
fi
printf '%s\n' "$@" > "${here}/argv"
env > "${here}/env"
{ pwd; ls -A; } > "${here}/cwd"
t="${*: -1}"
# stdin, whether the target is a link, and the mode of the private directory.
{ readlink /proc/$$/fd/0; [[ -L "${t}" ]] && echo link; stat -c %a "$(dirname "${t}")"; } > "${here}/facts"

# doc <errors> <results> [metrics]: one Bandit JSON document.
covered="\"_totals\":{},\"${t}/a.py\":{\"loc\":1},\"${t}/pkg/b.py\":{\"loc\":1}"
metrics="{${covered},\"${t}/VFXCANARY.py\":{\"loc\":1}}"
doc() { printf '{"errors":%s,"results":%s,"metrics":%s,"generated_at":"x"}' "$1" "$2" "${3:-${metrics}}"; }
# hit <file> <check id> <line> [cwe object]
hit() {
  printf '{"filename":"%s","test_id":"%s","line_number":%s,"issue_cwe":%s,"code":"VFXCANARY","issue_text":"VFXCANARY"}' \
    "$1" "$2" "$3" "${4:-{\"id\":89,\"link\":\"x\"\}}"
}
one="$(hit "${t}/a.py" B608 3)"
case "${mode}" in
  clean) doc '[]' '[]' ;;
  lists-excluded) doc '[]' '[]' "${metrics%\}},\"${t}/.github/listed.py\":{\"loc\":1}}" ;;
  findings)
    doc '[]' "[${one},${one},$(hit "${t}/pkg/b.py" B602 9 '{"id":78}'),$(hit "${t}/a.py" B101 1 '{}')]"
    exit 1 ;;
  uncovered-finding) doc '[]' "[$(hit "${t}/pkg/b.py" B602 9)]"; exit 1 ;;
  exit-2) doc '[]' '[]'; exit 2 ;;
  traceback) echo "Traceback VFXCANARY" >&2; exit 1 ;;
  killed) kill -KILL $$ ;;
  segfault) doc '[]' '[]'; kill -SEGV $$ ;;
  hang) doc '[]' '[]'; exec sleep 30 ;;
  empty) ;;
  garbage) echo "not json VFXCANARY" ;;
  truncated) doc '[]' '[]' | head -c 60 ;;
  two-documents) doc '[]' '[]'; doc '[]' '[]' ;;
  not-object) echo '[]' ;;
  no-results) echo '{"errors":[],"metrics":{}}' ;;
  no-errors) echo '{"results":[],"metrics":{}}' ;;
  no-metrics) echo '{"results":[],"errors":[]}' ;;
  results-object) doc '[]' '{}' ;;
  line-fraction) doc '[]' "[$(hit "${t}/a.py" B608 1.5)]"; exit 1 ;;
  line-huge) doc '[]' "[$(hit "${t}/a.py" B608 3000000000)]"; exit 1 ;;
  hang-ignoring-term) trap '' TERM; exec sleep 30 ;;
  hang-with-child) sleep 30 & echo $! > "${here}/child"; wait ;;
  skipped) doc "[{\"filename\":\"${t}/zz.py\",\"reason\":\"syntax error while parsing AST from file\"}]" '[]' ;;
  skipped-with-findings)
    doc "[{\"filename\":\"${t}/a.py\",\"reason\":\"exception while scanning file\"}]" "[${one}]"
    exit 1 ;;
  not-scanned) doc '[]' '[]' "{\"_totals\":{},\"${t}/a.py\":{}}" ;;
  uncovered-not-scanned) doc '[]' '[]' "{${covered}}" ;;
  limits) echo "$(ulimit -v) $(ulimit -f)" > "${here}/limits"; doc '[]' '[]' ;;
  # Like Python, these ignore the signal for a file over the size limit.
  flood-stdout) trap '' XFSZ; yes VFXCANARY | head -c 3000000; exit 0 ;;
  flood-stderr)
    trap '' XFSZ
    doc '[]' '[]'
    { yes $'[warnings]\tWARNING\tinvalid decimal literal' | head -c 3000000; printf '[tester]\tERROR\tx\n'; } >&2
    exit 0 ;;
  nothing-scanned) doc '[]' '[]' '{"_totals":{}}' ;;
  findings-exit-0) doc '[]' "[${one}]" ;;
  clean-exit-1) doc '[]' '[]'; exit 1 ;;
  outside-path) doc '[]' "[$(hit /etc/x.py B608 3)]" "${metrics%\}},\"/etc/x.py\":{}}"; exit 1 ;;
  unlisted-path) doc '[]' "[$(hit "${t}/c.py" B608 3)]"; exit 1 ;;
  bad-check-id) doc '[]' "[$(hit "${t}/a.py" 'B608 VFXCANARY' 3)]"; exit 1 ;;
  line-0) doc '[]' "[$(hit "${t}/a.py" B608 0)]"; exit 1 ;;
  line-text) doc '[]' "[$(hit "${t}/a.py" B608 '"3"')]"; exit 1 ;;
  bad-cwe) doc '[]' "[$(hit "${t}/a.py" B608 3 '{"id":"VFXCANARY"}')]"; exit 1 ;;
  internal-error)
    doc '[]' '[]'
    printf '[tester]\tERROR\tBandit internal error running: hardcoded_sql_expressions on file %s/a.py at line 2: xTraceback:\n' "${t}" >&2 ;;
  internal-error-after-warnings)
    doc '[]' '[]'
    printf "[warnings]\tWARNING\tinvalid escape sequence '\\\\d'\n\n[tester]\tERROR\tx\n" >&2 ;;
  internal-error-with-findings)
    doc '[]' "[${one}]"
    printf '[tester]\tERROR\tx\n' >&2
    exit 1 ;;
  other-warning) doc '[]' '[]'; printf '[node_visitor]\tWARNING\tUnable to find qualified name\n' >&2 ;;
  other-python-warning) doc '[]' '[]'; printf '[warnings]\tWARNING\tsomething else\n\n' >&2 ;;
  literal-warnings)
    doc '[]' '[]'
    printf "[warnings]\tWARNING\tinvalid escape sequence '\\\\d'\n\n" >&2
    printf "[warnings]\tWARNING\tinvalid octal escape sequence '\\\\400'\n\n[warnings]\tWARNING\tinvalid decimal literal\n\n" >&2 ;;
  *) exit 99 ;;
esac
