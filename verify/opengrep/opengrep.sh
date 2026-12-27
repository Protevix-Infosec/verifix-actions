#!/usr/bin/env bash
# Opengrep 1.33.1 on the patched tree of a verify job: the re-scan of Verifix
# ADR-0035 section 4.3. Not in use yet: no workflow calls it.
#
#   opengrep.sh <target dir> <covered.json> <out.json> <seconds>
#       Scans the whole target with the pinned engine and rules, which must
#       already be in $RUNNER_TEMP/verifix-engine and $RUNNER_TEMP/verifix-rules,
#       fetched and checked as in scan.yml. <covered.json> is a JSON array of
#       repository-relative paths; the caller has checked them, and here they
#       are compared, and the Python files among them are read. <out.json> and
#       <out.json>.part must not exist yet. <seconds> is the time left for the
#       engine and the checks before it, 0 or more. It can only lower the
#       engine's own limit. With 0 the engine does not run.
#
# Exit 0 means that <out.json> was written, not that the scan is ok. On any
# other exit there is no usable result. <out.json> is a local, interim format,
# not the callback contract:
#   {engine, engine_version, run_status: "ok" | "error" | "timeout" | "incomplete",
#    files: [{path, status: "scanned" | "not_scanned",
#             results: [{rule_id, start_line, end_line}]}]}
# It has exactly the covered files. A file is "scanned" only if Opengrep lists
# it among the files it scanned: no result is not proof of a scan. Unless
# run_status is "ok", every file is "not_scanned" and has no results. Clean or
# not clean is decided elsewhere.
#
# Every covered file that Opengrep scans as Python must be UTF-8 and parse with the
# Python 3 of the runner, /usr/bin/python3. These are the names that end in .py or
# .pyi, and the executable files that Opengrep selects as Python by their first
# line. An executable file that it does not select is not a Python file here. A
# script for Python 2 that does not parse with Python 3 does not pass. Unless
# every one of them passes, the engine does not run, and run_status is
#   "timeout"     if no time is left before, during or right after a check,
#   "incomplete"  if there is time left and a file does not pass, its check crashes
#                 or reaches its own limit of time or memory, or the check cannot
#                 run: Python is not there, or a limit cannot be set,
#   "error"       after a fault of this script itself, such as a list of the files
#                 that is cut short.
# No file of the target is ever executed.
#
# Logs carry fixed codes and counts only. Opengrep's output holds source text
# and file names, so it stays in a private directory that is removed at the end.
#
# The part between the two "shared with scan.yml" lines is a byte copy of the
# start of the "Scan (Opengrep)" step in .github/workflows/scan.yml, so that
# both scans treat a file in the same way. Change the two together:
# tests/verify-opengrep.sh fails when they differ. The step cannot load this
# file, because a scan job must not use anything of a verify job.
#
# ---- begin: shared with scan.yml ----
set -euo pipefail
fail() { echo "::error::verifix: $1"; exit 1; }
OPENGREP_VERSION="1.33.1"
OPENGREP_TIMEOUT_S=900
OPENGREP_MAX_OUTPUT_BYTES=268435456
MAX_FINDINGS=50000
# Opengrep 1.33.1 silently skips a target file larger than its
# default --max-target-bytes (cli/src/semgrep/constants.py; a file
# of exactly this size is scanned). The two lists are how it selects
# files for the bundle's languages: python, javascript, typescript
# and java (filter_by_language in target_manager.py, with lang.json
# of semgrep-interfaces 5e705660). Suffixes are case-sensitive.
# Re-check all three on an engine or rules bump (docs/RELEASING.md).
# Reporting skipped files by name is verifix #221.
OPENGREP_MAX_TARGET_BYTES=1000000
# Each entry is <suffix or word>:<language>. JavaScript and TypeScript
# are separate: each file is scanned with its own language's rules.
OPENGREP_TARGET_SUFFIXES='py:python pyi:python js:js jsx:js cjs:js mjs:js ts:ts tsx:ts java:java'
OPENGREP_SHEBANGS='python:python python2:python python3:python node:js nodejs:js js:js ts-node:ts'
target_suffix_test=()
for entry in ${OPENGREP_TARGET_SUFFIXES}; do
  target_suffix_test+=(-o -name "*.${entry%%:*}")
done
target_suffix_test=("${target_suffix_test[@]:1}")
# Perl: text(<bytes>) is the decoded text, or undef unless the bytes
# are strictly valid UTF-8 (no overlong form, surrogate or code
# point over 10FFFF; the built-in decoder allows the last two).
# shellcheck disable=SC2016
PERL_TEXT='
  sub text {
    my ($text) = @_;
    return undef unless utf8::decode($text);
    return undef if $text =~ /[^\x{0}-\x{D7FF}\x{E000}-\x{10FFFF}]/;
    return $text;
  }'

# list_targets <target> <out> <exact|wide> [find test...]: writes the
# regular files Opengrep would select and that pass the find tests,
# as NUL-terminated <languages>:./<path> entries. Like Opengrep, it
# ignores .git and does not follow symlinks. Fails if any part of the
# tree or a file cannot be read. LC_ALL=C makes names plain bytes.
# Opengrep also selects an executable file, whatever its name, when
# its first line ends with a shebang word. It reads the line as
# Python text: strict UTF-8 over the first 8192 bytes, lines ending
# at CR or LF, 255 characters at most, trailing space dropped.
#   exact  that rule, so a compiled binary is not a target. Opengrep
#          skips a script whose start is not UTF-8 without an error,
#          so a file that starts with #! is then listed if the word
#          is anywhere in its first line.
#   wide   the word anywhere in the first 1020 bytes of the line (255
#          characters of at most 4 bytes): when in doubt, a target.
# The language "any" means that a word was found but Opengrep may not
# use it. It is no real language, so it satisfies no link and is not
# exempt from the UTF-8 check as Java is.
list_targets() {
  local target="$1" out="$2" match="$3" work
  shift 3
  local -a executable=(-perm -0500)
  if [[ "${match}" == "wide" ]]; then executable=(-perm /111); fi
  work="$(mktemp "${RUNNER_TEMP}/verifix-candidates.XXXXXXXX")" || return 1
  (cd "${target}" && LC_ALL=C find . -name .git -prune -o -type f "$@" \
    \( "${target_suffix_test[@]}" -o "${executable[@]}" \) -print0) > "${work}" 2> /dev/null || return 1
  (cd "${target}" && LC_ALL=C perl -e "${PERL_TEXT}"'
    use strict; use warnings;
    my ($match, $suffixes, $shebangs) = @ARGV;
    my %by_suffix = map { split /:/ } split / /, $suffixes;
    my %by_word = map { split /:/ } split / /, $shebangs;
    $/ = "\0";
    while (defined(my $name = <STDIN>)) {
      chomp $name;
      my %languages;
      $languages{$by_suffix{$1}} = 1 if $name =~ /\.([a-z]+)\z/ && $by_suffix{$1};
      # An executable x.java with a Python shebang is scanned as both.
      if (!%languages || $match eq "exact" && ((stat($name))[2] & 0500) == 0500) {
        open(my $fh, "<:raw", $name) or die "open";
        defined(read($fh, my $head, 8192)) or die "read";
        close($fh);
        if ($match eq "wide") {
          my ($line) = substr($head, 0, 1020) =~ /\A([^\n]*)/;
          $languages{any} = 1 if grep { index($line, $_) >= 0 } keys %by_word;
        } else {
          # The block may end inside a character.
          (my $cut = $head) =~ s/(?:[\xC2-\xDF]|[\xE0-\xEF][\x80-\xBF]?|[\xF0-\xF4][\x80-\xBF]{0,2})\z//;
          my $whole = text($head);
          if (defined(my $text = $whole // text($cut))) {
            my ($line) = $text =~ /\A([^\r\n]{0,255})/;
            $line =~ s/[\t\x0B\x0C\x1C-\x20\x{85}\x{A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}]+\z//;
            $line =~ /\Q$_\E\z/ and $languages{$by_word{$_}} = 1 for keys %by_word;
          }
          if (!defined($whole) && $head =~ /\A(?:\xEF\xBB\xBF)?#!([^\r\n]*)/) {
            my $line = $1;
            $languages{any} = 1 if grep { index($line, $_) >= 0 } keys %by_word;
          }
        }
      }
      next unless %languages;
      print join(",", sort keys %languages), ":$name\0" or die "write";
    }
    close(STDOUT) or die "write";
  ' "${match}" "${OPENGREP_TARGET_SUFFIXES}" "${OPENGREP_SHEBANGS}") \
    < "${work}" > "${out}" 2> /dev/null || return 1
  rm -f "${work}"
}

# list_oversized_targets <target> <out>: targets over the size limit.
list_oversized_targets() {
  list_targets "$1" "$2" wide -size "+${OPENGREP_MAX_TARGET_BYTES}c"
}

# check_target_sizes <target>: prints ok, or incomplete when a file
# Opengrep would select is over its limit. Fails if it cannot tell.
# No file name is printed.
check_target_sizes() {
  local list
  list="$(mktemp "${RUNNER_TEMP}/verifix-oversized.XXXXXXXX")" || return 1
  list_oversized_targets "$1" "${list}" || return 1
  if [[ -s "${list}" ]]; then echo incomplete; else echo ok; fi
  rm -f "${list}"
}

# check_target_contents <target>: prints ok, or incomplete when the
# tree has something Opengrep 1.33.1 would miss without an error:
#   - a target file with a NUL byte;
#   - a Python, JavaScript or TypeScript target that is not valid
#     UTF-8. Opengrep then loses findings of some rules that use
#     regular expressions. Java is exempt because a test shows that
#     the bundled Java rules lose nothing (e2e, on every Java fixture
#     in the bundle), not because of how Opengrep works;
#   - a Python target that declares an encoding other than UTF-8 in
#     its first two lines, as Python 3 reads them. Opengrep reads
#     every file as UTF-8. Of the names Python has for UTF-8, only
#     the usual ones pass;
#   - a target with a line break Opengrep does not see, so that a
#     comment hides the code after it: a CR without an LF in any
#     language, or U+2028 or U+2029 in JavaScript or TypeScript;
#   - a target file whose path is not valid UTF-8;
#   - a symlink named like a target, unless it resolves to a target
#     file of the same language, or to a directory, inside the
#     checkout and outside .git.
# Fails if it cannot tell. A link is resolved but never opened, and
# no file name is printed.
check_target_contents() {
  local target="$1" list links verdict
  list="$(mktemp "${RUNNER_TEMP}/verifix-targets.XXXXXXXX")" || return 1
  links="$(mktemp "${RUNNER_TEMP}/verifix-links.XXXXXXXX")" || return 1
  list_targets "${target}" "${list}" exact || return 1
  (cd "${target}" && LC_ALL=C find . -name .git -prune -o -type l \
    \( "${target_suffix_test[@]}" \) -print0) > "${links}" 2> /dev/null || return 1
  verdict="$(cd "${target}" && LC_ALL=C perl -e "${PERL_TEXT}"'
    use strict; use warnings; use Cwd (); use Errno ();
    my ($list, $links, $suffixes) = @ARGV;
    my %by_suffix = map { split /:/ } split / /, $suffixes;
    sub incomplete { print "incomplete"; exit 0 }
    $/ = "\0";
    my %languages;
    open(my $names, "<:raw", $list) or die "list";
    while (defined(my $entry = <$names>)) {
      chomp $entry;
      my ($language, $name) = split /:/, $entry, 2;
      $languages{$name} = $language;
      incomplete() unless defined(text($name));
      open(my $fh, "<:raw", $name) or die "open";
      my ($data, $n) = ("");
      1 while $n = sysread($fh, $data, 1048576, length($data));
      defined($n) or die "read";
      close($fh);
      incomplete() if index($data, "\0") >= 0;
      incomplete() unless $language eq "java" || defined(text($data));
      incomplete() if $data =~ /\r(?!\n)/;
      incomplete() if $language =~ /\b[jt]s\b/ && $data =~ /\xE2\x80[\xA8\xA9]/;
      next unless $language =~ /\bpython\b/;
      # The second line counts only if the first has no code.
      my ($first, $second) = $data =~ /\A(?:\xEF\xBB\xBF)?([^\n]*)(?:\n([^\n]*))?/;
      for my $line ($first, $second // "") {
        if ($line =~ /\A[ \t\f]*#.*?coding[:=][ \t]*([A-Za-z0-9._-]+)/) {
          (my $encoding = lc $1) =~ tr/_/-/;
          incomplete() unless $encoding =~ /\A(?:u8|utf-?8-*|utf-8-.*)\z/;
          last;
        }
        last unless $line =~ /\A[ \t\f]*(?:#|\r?\z)/;
      }
    }
    my $root = Cwd::realpath(".");
    defined($root) or die "root";
    open($names, "<:raw", $links) or die "links";
    while (defined(my $link = <$names>)) {
      chomp $link;
      my $to = Cwd::realpath($link);
      if (!defined($to) || !lstat($to)) {
        incomplete() if $!{ENOENT} || $!{ELOOP} || $!{ENOTDIR} || $!{ENAMETOOLONG};
        die "resolve";
      }
      next if $to eq $root;
      incomplete() unless index($to, "$root/") == 0;
      my $path = "." . substr($to, length($root));
      incomplete() if $path =~ m{/\.git(?:/|\z)};
      next if -d _;
      my ($suffix) = $link =~ /\.([a-z]+)\z/;
      incomplete() unless grep { $_ eq $by_suffix{$suffix} } split /,/, $languages{$path} // "";
    }
    print "ok";
  ' "${list}" "${links}" "${OPENGREP_TARGET_SUFFIXES}" 2> /dev/null)" || return 1
  rm -f "${list}" "${links}"
  echo "${verdict}"
}

# run_opengrep <bin> <rules_dir> <target> <out>: prints ok, error or
# timeout. Runs in an empty working directory with an empty HOME and
# a minimal environment. The engine's stderr is discarded unread.
run_opengrep() {
  local bin="$1" rules="$2" target="$3" out="$4"
  local work rc
  work="$(mktemp -d "${RUNNER_TEMP}/verifix-run.XXXXXXXX")"
  mkdir -p "${work}/cwd" "${work}/home/.config" "${work}/home/.cache" "${work}/home/.local/share"
  set +e
  (
    cd "${work}/cwd" || exit 125
    exec env -i PATH=/usr/bin:/bin LANG=C.UTF-8 HOME="${work}/home" \
      XDG_CONFIG_HOME="${work}/home/.config" XDG_CACHE_HOME="${work}/home/.cache" \
      XDG_DATA_HOME="${work}/home/.local/share" \
      timeout --kill-after=10 "${OPENGREP_TIMEOUT_S}" "${bin}" scan --json --quiet \
      --disable-version-check --disable-nosem --no-git-ignore \
      --x-ignore-semgrepignore-files --config "${rules}" "${target}"
  ) > "${out}" 2> /dev/null
  rc=$?
  set -e
  case "${rc}" in
    0 | 1) echo ok ;;
    124 | 137) echo timeout ;;
    *) echo error ;;
  esac
}

# check_output <raw>: prints ok or incomplete, or fails (non-zero)
# on anything unexpected. A fatal engine error is not incomplete.
check_output() {
  local raw="$1" size
  size="$(stat -c %s "${raw}")"
  (( size > 0 && size <= OPENGREP_MAX_OUTPUT_BYTES )) || return 1
  jq -r --arg v "${OPENGREP_VERSION}" --argjson max "${MAX_FINDINGS}" '
    if type != "object" then error("shape") else . end
    | if (.results | type) != "array" or (.errors | type) != "array" then error("shape") else . end
    | if has("version") and .version != $v then error("version") else . end
    | if (.results | length) > $max then error("cap") else . end
    | if (.paths // {} | type) != "object" then error("shape") else . end
    | if ((.paths // {}).skipped // [] | type) != "array" then error("shape") else . end
    | if any(.errors[]; type != "object" or ((.level // "error") == "error")) then error("fatal")
      elif (.errors | length) > 0 or (((.paths // {}).skipped // []) | length) > 0 then "incomplete"
      else "ok" end
  ' "${raw}" 2> /dev/null
}

# project_findings <raw> <target> <rule_index> <out>: the ADR-0032
# closed items. rule_id and match_sha256 follow Verifix
# packages/scanners readOpengrepResult exactly: the last dotted
# segment of check_id, and the SHA-256 of extra.lines with every
# JavaScript \s run collapsed to one space and trimmed (null when
# absent, not a string, empty or "requires login"). Extra check: the
# id must be in the bundle's rule index. Fails on any surprise.
project_findings() {
  local raw="$1" target="$2" index="$3" out="$4"
  local work b64 h
  work="$(mktemp -d "${RUNNER_TEMP}/verifix-proj.XXXXXXXX")"
  jq -c --arg root "${target}" --slurpfile index "${index}" '
    def ws: "[\t\n\u000b\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]+";
    def field: if type == "string" and length > 0 and length <= 1024 then . else error("field") end;
    def obj: if type == "object" then . else error("object") end;
    def line: if type == "number" and . == floor and . >= 1 and . <= 2147483647 then . else error("line") end;
    def bad_char:
      (explode | any(. < 32 or (. >= 127 and . <= 159) or (. >= 64976 and . <= 65007)
        or (. % 65536) >= 65534 or . == 65533))
      or test("\\p{Cf}|\\p{Zl}|\\p{Zp}");
    def wire_path:
      if type == "string" and length > 0 and utf8bytelength <= 1024
        and (bad_char | not) and (contains("\\") | not) and (startswith("/") | not)
        and (test("^[A-Za-z][A-Za-z0-9+.-]*:") | not)
        and (split("/") | all(. != "" and . != "." and . != ".."))
      then . else error("path") end;
    ($index[0].rules | map({key: .id, value: true}) | from_entries) as $known
    | ($root + "/") as $prefix
    | .results
    | map(
        obj
        | (.check_id | field | split(".") | last) as $rid
        | if $known[$rid] == true then . else error("rule_unknown") end
        | (.start | obj | .line | line) as $start
        | ((if .extra == null then {} else .extra end) | obj) as $extra
        | (.path | field) as $p
        | if ($p | startswith($prefix)) then . else error("path") end
        | ($p | ltrimstr($prefix) | wire_path) as $path
        | (.end | obj | .line | line) as $end
        | if $end < $start then error("line") else . end
        | ($extra.lines
            | if type == "string" then gsub(ws; " ") | ltrimstr(" ") | rtrimstr(" ") else null end
            | if . == null or . == "" or . == "requires login" then null else @base64 end) as $text
        | {rule_id: $rid, path: $path, start_line: $start, end_line: $end, text: $text}
      )
  ' "${raw}" > "${work}/items.json" 2> /dev/null || return 1
  # Hash each matched text on the runner. The text never leaves it.
  : > "${work}/hashes"
  while IFS= read -r b64; do
    if [[ "${b64}" == "-" ]]; then
      echo null >> "${work}/hashes"
    else
      h="$(printf '%s' "${b64}" | base64 -d | sha256sum | cut -d ' ' -f 1)" || return 1
      echo "\"${h}\"" >> "${work}/hashes"
    fi
  done < <(jq -r '.[] | .text // "-"' "${work}/items.json")
  # Identical items carry nothing extra: one is kept. Sorted by
  # path, start line, end line, rule id and hash.
  jq -c --slurpfile hashes "${work}/hashes" '
    if length != ($hashes | length) then error("count") else . end
    | [range(0; length) as $i | .[$i] as $it
        | {engine: "opengrep", rule_id: $it.rule_id, path: $it.path,
           start_line: $it.start_line, end_line: $it.end_line,
           match_sha256: $hashes[$i]}]
    | unique_by([.path, .start_line, .end_line, .rule_id, (.match_sha256 // "")])
  ' "${work}/items.json" > "${out}" 2> /dev/null || return 1
  rm -rf "${work}"
}

# ---- end: shared with scan.yml ----

# At most this many results in the covered files (ADR-0035 section 4.3). One
# more is an error, never a cut list.
MAX_COVERED_RESULTS=2000
# The check of one covered Python file: its size, seconds, and KiB of memory.
PYTHON_MAX_BYTES=1000000
PYTHON_TIMEOUT_S=10
PYTHON_MEMORY_KIB=1048576
# Perl: which of the covered files are checked. Reads the output of list_targets
# with the entry "end" after it, so that a list that is cut short is noticed, and
# <covered>, NUL-terminated names that must be as many as <total>. Writes the names
# to <out>, NUL-terminated too, and prints how many there are. A .py or .pyi name is
# one of them even if list_targets does not have it: it may be a link, for example.
PYTHON_FILES='
  use strict; use warnings;
  my ($total, $covered, $out) = @ARGV;
  $/ = "\0";
  my (%python, $end);
  while (defined(my $entry = <STDIN>)) {
    die "after the end" if $end;
    if ($entry eq "end\0") { $end = 1; next; }
    my ($languages, $name) = $entry =~ m{\A([a-z,]+):\./(.+)\0\z}s or die "entry";
    $python{$name} = 1 if grep { $_ eq "python" } split /,/, $languages;
  }
  die "cut short" unless $end;
  open(my $in, "<:raw", $covered) or die "open";
  open(my $list, ">:raw", $out) or die "open";
  my ($read, $count) = (0, 0);
  while (defined(my $name = <$in>)) {
    chomp($name) or die "name";
    $read++;
    next unless $name =~ /\.pyi?\z/ || $python{$name};
    print $list "$name\0" or die "write";
    $count++;
  }
  close($list) or die "write";
  die "names" unless $read == $total;
  print $count or die "write";
  close(STDOUT) or die "write";
'
# Ends with 0 only if the file is UTF-8 and parses. compile() makes code from the
# text but does not run it. It does not check the bytes of a comment, so decode()
# does. Python also ends a line at a CR, and detect_encoding does not, so it gets
# the lines as Python sees them. Python has several names for UTF-8, such as utf8,
# so the codec is compared.
# shellcheck disable=SC2016
PYTHON_CHECK='
import codecs, io, os, stat, sys, tokenize
path, most = sys.argv[1], int(sys.argv[2])
if os.path.realpath(path) != path:
    sys.exit(1)
with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC), "rb") as file:
    if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
        sys.exit(1)
    source = file.read(most + 1)
if len(source) > most:
    sys.exit(1)
lines = source.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
encoding = tokenize.detect_encoding(io.BytesIO(lines).readline)[0]
if encoding != "utf-8-sig" and codecs.lookup(encoding).name != "utf-8":
    sys.exit(1)
source.decode("utf-8")
compile(source, "x", "exec", dont_inherit=True)
'

# covered_results <raw> <target> <covered.json> <findings> <out>: the entry of
# each covered file. <findings> are the items of project_findings, which has
# checked every result, also those in other files; only the ones in covered
# files are kept. Fails if Opengrep does not say which files it scanned, or has
# a result in a covered file that it does not list as scanned.
covered_results() {
  jq -n -c --arg root "$2/" --argjson max "${MAX_COVERED_RESULTS}" --slurpfile raw "$1" \
    --slurpfile covered "$3" --slurpfile findings "$4" '
    $raw[0].paths.scanned as $scanned
    | if ($scanned | type) != "array" or any($scanned[]; type != "string") then error("scanned") else . end
    | ($scanned | map({key: ., value: true}) | from_entries) as $listed
    | ($findings[0] | group_by(.path) | map({key: .[0].path, value: (map({rule_id, start_line, end_line})
        | unique_by([.start_line, .end_line, .rule_id]))}) | from_entries) as $by_path
    | $covered[0] | sort
    | map({path: ., status: (if $listed[$root + .] == true then "scanned" else "not_scanned" end),
           results: ($by_path[.] // [])})
    | if any(.[]; .status != "scanned" and .results != []) then error("unlisted") else . end
    | if (map(.results | length) | add) > $max then error("cap") else . end
  ' > "$5" 2> /dev/null
}

# check_covered_python <target> <covered.json> <work> <seconds>: prints ok if every
# covered file that Opengrep scans as Python is UTF-8 and parses with the Python 3
# of the runner, timeout if no time is left, and incomplete if a file did not pass.
# Each file gets a process of its own, with nothing from the environment and an
# empty working directory. One that crashes, reaches a limit or cannot start did not
# pass. It may leave no core file, which would hold the text of the file. Fails after
# a fault of its own, also if not as many files passed as PYTHON_FILES counted.
check_covered_python() {
  local target="$1" work="$3" seconds="$4" file left total count passed=0
  mkdir -- "${work}/empty" || return 1
  total="$(jq length "$2")" || return 1
  jq -j '.[] + "\u0000"' "$2" > "${work}/covered.list" || return 1
  list_targets "${target}" "${work}/targets.list" exact || return 1
  printf 'end\0' >> "${work}/targets.list" || return 1
  count="$(LC_ALL=C perl -e "${PYTHON_FILES}" "${total}" "${work}/covered.list" "${work}/python.list" \
    < "${work}/targets.list")" || return 1
  while IFS= read -r -d '' file; do
    left=$((seconds - SECONDS))
    (( left > 0 )) || { echo timeout; return; }
    if (( left > PYTHON_TIMEOUT_S )); then left="${PYTHON_TIMEOUT_S}"; fi
    if ! (cd "${work}/empty" && ulimit -c 0 && ulimit -v "${PYTHON_MEMORY_KIB}" && env -i PATH=/usr/bin:/bin LANG=C.UTF-8 \
      timeout -s KILL "${left}" /usr/bin/python3 -I -B -c "${PYTHON_CHECK}" "${target}/${file}" "${PYTHON_MAX_BYTES}") \
      < /dev/null > /dev/null 2>&1; then
      if (( SECONDS < seconds )); then echo incomplete; else echo timeout; fi
      return
    fi
    passed=$((passed + 1))
  done < "${work}/python.list" || return 1
  [[ "${passed}" == "${count}" ]] || return 1
  echo ok
}

# scan_status <engine> <rules> <target> <covered.json> <work> <seconds>: prints
# ok, error, timeout or incomplete. Only with ok is <work>/files.json complete.
# SECONDS counts from the start of this script.
scan_status() {
  local engine="$1" rules="$2" target="$3" covered="$4" work="$5" seconds="$6" status left
  (( SECONDS < seconds )) || { echo timeout; return; }
  # As in scan.yml, before the engine runs: a file it would silently skip or
  # misread must not end up in an ok scan.
  status="$(check_target_sizes "${target}")" || status="error"
  if [[ "${status}" == "ok" ]]; then
    status="$(check_target_contents "${target}")" || status="error"
  fi
  if [[ "${status}" == "ok" ]]; then
    status="$(check_covered_python "${target}" "${covered}" "${work}" "${seconds}")" || status="error"
  fi
  if [[ "${status}" == "ok" ]]; then
    left=$((seconds - SECONDS))
    # timeout reads 0 as "no limit".
    (( left > 0 )) || { echo timeout; return; }
    if (( left < OPENGREP_TIMEOUT_S )); then OPENGREP_TIMEOUT_S="${left}"; fi
    # No file of the engine can get bigger than this, so one output file cannot
    # fill the disk. One KiB over the size that check_output allows: output cut
    # off here is always too big, and so an error.
    status="$(ulimit -f "$((OPENGREP_MAX_OUTPUT_BYTES / 1024 + 1))" || exit 1
      run_opengrep "${engine}" "${rules}/rules" "${target}" "${work}/raw.json")" || status="error"
  fi
  if [[ "${status}" == "ok" ]]; then
    status="$(check_output "${work}/raw.json")" || status="error"
  fi
  if [[ "${status}" == "ok" ]]; then
    { project_findings "${work}/raw.json" "${target}" "${rules}/meta/rule-index.json" "${work}/findings.json" \
      && covered_results "${work}/raw.json" "${target}" "${covered}" "${work}/findings.json" "${work}/files.json"; } \
      || status="error"
  fi
  # Two JSON documents in the engine's output give two lines here, for example.
  case "${status}" in
    ok | timeout | incomplete) echo "${status}" ;;
    *) echo error ;;
  esac
}

# ---- verifix: main ----
# With this set, bash would count the limit of "ulimit -f" in units of 512 bytes.
unset POSIXLY_CORRECT
[[ $# -eq 4 && "$4" =~ ^(0|[1-9][0-9]{0,4})$ ]] || fail "opengrep_usage"
covered="$2"
out="$3"
temp="$(realpath -e -- "${RUNNER_TEMP:-}" 2> /dev/null)" || fail "opengrep_temp_invalid"
target="$(realpath -e -- "$1" 2> /dev/null)" || fail "opengrep_target_invalid"
[[ -d "${target}" && "${temp}/" != "${target%/}/"* ]] || fail "opengrep_target_invalid"
[[ ! -e "${out}" && ! -L "${out}" && ! -e "${out}.part" && ! -L "${out}.part" ]] || fail "opengrep_output_exists"
work="$(mktemp -d "${temp}/verifix-opengrep.XXXXXXXX" 2> /dev/null)" || fail "opengrep_temp_invalid"
staged=""
trap '{ rm -rf -- "${work}" || true; [[ -z "${staged}" ]] || rm -f -- "${staged}" || true; } 2> /dev/null' EXIT
jq -c -s 'if length == 1 and (.[0] | type == "array" and length > 0 and all(.[]; type == "string" and . != "")
    and length == (unique | length)) then .[0] else error("covered") end
  ' 2> /dev/null < "${covered}" > "${work}/covered.json" || fail "opengrep_covered_list_invalid"
# The shared functions put their files in RUNNER_TEMP. Here that is the private
# directory, so nothing with source text is left behind.
RUNNER_TEMP="${work}"
status="$(scan_status "${temp}/verifix-engine/opengrep" "${temp}/verifix-rules" "${target}" \
  "${work}/covered.json" "${work}" "$4" 2> /dev/null)" || status="error"
if [[ "${status}" != "ok" ]]; then
  jq -c 'sort | map({path: ., status: "not_scanned", results: []})' "${work}/covered.json" > "${work}/files.json" \
    || fail "opengrep_result_failed"
fi
# Written next to <out.json>, so on the same file system: the rename is one step.
jq -n -c --arg version "${OPENGREP_VERSION}" --arg status "${status}" --slurpfile files "${work}/files.json" \
  '{engine: "opengrep", engine_version: $version, run_status: $status, files: $files[0]}' \
  2> /dev/null > "${work}/result.json" || fail "opengrep_result_failed"
summary="$(jq -r '"\(.files | length) covered files, \([.files[] | select(.status != "scanned")] | length) not scanned, \([.files[].results[]] | length) results"' \
  "${work}/result.json" 2> /dev/null)" || fail "opengrep_result_failed"
staged="${out}.part"
cp -- "${work}/result.json" "${staged}" 2> /dev/null || fail "opengrep_result_failed"
if [[ "${status}" == "ok" ]]; then
  echo "verifix: opengrep ok, ${summary}"
else
  echo "::warning::verifix: opengrep ${status}, reported without results"
fi
mv -T -- "${staged}" "${out}" 2> /dev/null || fail "opengrep_result_failed"
staged=""
