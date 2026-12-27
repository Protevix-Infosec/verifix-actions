#!/bin/bash
# Stands in for the Opengrep binary in tests/verify-opengrep.sh and
# tests/verify-driver.sh. The environment is empty by design, so the behaviour
# comes from a "mode" file next to it, where it records its arguments too. The
# last argument is the target, which holds a.py, pkg/b.py and VFXCANARY.py.
here="$(dirname "$0")"
read -r mode number < "${here}/mode"
printf '%s\n' "$@" > "${here}/argv"
env > "${here}/env"
echo VFXCANARY >&2
case "${mode}" in
  hang) sleep 600 ;;
  hang-ignoring-term) trap '' TERM; sleep 600 & wait; sleep 600 ;;
  crash) exit 2 ;;
  killed) kill -KILL $$ ;;
  empty) exit 0 ;;
  # Far more output than is allowed. The size it got to is recorded. The second
  # one, like Python, gets an error for the write instead of a signal.
  flood) head -c 400000000 /dev/zero; rc=$?; stat -L -c %s "/proc/$$/fd/1" > "${here}/size"; exit "${rc}" ;;
  flood-ignoring-signal) trap '' XFSZ; head -c 400000000 /dev/zero; stat -L -c %s "/proc/$$/fd/1" > "${here}/size"; exit 0 ;;
  # Ends normally, but leaves a process in a group of its own.
  leaves-child) timeout 600 tail -f "${here}/mode" > /dev/null 2>&1 & mode=clean ;;
esac
jq -n -c --arg t "${!#}" --arg mode "${mode}" --argjson number "${number:-0}" '
  def hit($file; $line; $text): {check_id: "x.rules.verifix-python-sql-format", path: "\($t)/\($file)",
    start: {line: $line}, end: {line: ($line + 1)}, extra: {lines: $text, message: "VFXCANARY"}};
  {version: "1.33.1", results: [], errors: [], paths: {scanned: ["\($t)/a.py", "\($t)/pkg/b.py", "\($t)/VFXCANARY.py"]}}
  | if $mode == "clean" then .
    elif $mode == "findings" then
      # The same place twice with another text, and the same item twice.
      .results = [hit("pkg/b.py"; 9; "VFXCANARY 1"), hit("pkg/b.py"; 9; "VFXCANARY 2"), hit("a.py"; 3; "x"), hit("a.py"; 3; "x"),
        (hit("a.py"; 3; "x") | .check_id = "python_exec_rule-subprocess-popen-shell-true"), hit("VFXCANARY.py"; 1; "x")]
    elif $mode == "uncovered-findings" then .results = [hit("VFXCANARY.py"; 1; "x"), hit("VFXCANARY.py"; 5; "x")]
    elif $mode == "not-scanned" then del(.paths.scanned[1])
    elif $mode == "nothing-scanned" then .paths.scanned = []
    elif $mode == "relative-names" then .paths.scanned = ["a.py", "pkg/b.py"]
    elif $mode == "result-not-scanned" then del(.paths.scanned[0]) | .results = [hit("a.py"; 3; "x")]
    elif $mode == "uncovered-result-not-scanned" then del(.paths.scanned[2]) | .results = [hit("VFXCANARY.py"; 3; "x")]
    elif $mode == "no-paths" then del(.paths)
    elif $mode == "paths-null" then .paths = null
    elif $mode == "no-scanned" then .paths = {}
    elif $mode == "scanned-null" then .paths.scanned = null
    elif $mode == "scanned-text" then .paths.scanned = "\($t)/a.py \($t)/pkg/b.py"
    elif $mode == "scanned-object" then .paths.scanned = {"\($t)/a.py": true, "\($t)/pkg/b.py": true}
    elif $mode == "scanned-number" then .paths.scanned += [1]
    elif $mode == "many" then .results = [range(1; $number + 1) as $i | hit(if $i <= 1000 then "a.py" else "pkg/b.py" end; $i; "x")]
    elif $mode == "many-uncovered" then .results = [range(1; $number + 1) as $i | hit("VFXCANARY.py"; $i; "x")]
    elif $mode == "bad-uncovered" then .results = [hit("VFXCANARY.py"; 0; "x")]
    elif $mode == "unknown-rule-uncovered" then .results = [hit("VFXCANARY.py"; 1; "x") | .check_id = "VFXCANARY"]
    elif $mode == "outside" then .results = [hit("a.py"; 1; "x") | .path = "/etc/a.py"]
    elif $mode == "skipped" then .paths.skipped = [{path: "\($t)/a.py", reason: "too_big"}]
    elif $mode == "warning" then .errors = [{level: "warn", message: "VFXCANARY"}]
    elif $mode == "fatal" then .errors = [{level: "error", message: "VFXCANARY"}]
    elif $mode == "other-version" then .version = "1.33.2"
    elif $mode == "two-documents" then ., .
    else error("mode") end'
