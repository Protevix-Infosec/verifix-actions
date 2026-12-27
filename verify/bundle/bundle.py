# Reads a fix bundle and makes the patched tree of a verify job (Verifix ADR-0030
# sections 3 and 6, ADR-0035 section 1). Not in use yet: no workflow calls it.
# verify/verify.sh runs it.
#
#   python3 -I -B bundle.py check <bundle.json> <commit> <state dir>
#       Checks everything that the bundle alone shows. Writes covered.json (a
#       sorted array of paths) and cross_engine ("bandit" or "none") there.
#   python3 -I -B bundle.py apply <bundle.json> <commit> <original> <patched>
#       The same check, then <patched>: a copy of <original> without its .git,
#       with the edits. <original> is only read. Neither <patched> nor
#       <patched>.partial may exist yet.
#
# The edit format is that of ADR-0036 section 6, which is accepted. Only this file,
# limits.json next to it and their tests know it. The refused names that no accepted
# ADR has, and the limits of the tree and of a source file, follow ADR-0041, which is
# proposed.
#
# Exit code, and one line in the log with a reason from a fixed list or counts:
#   0    done
#   10   bundle_rejected: the bundle breaks a rule, or a patched file is too big
#   11   apply_failed: the bundle does not fit the tree, a source file or the tree
#        is too big (reason tree), the copy failed, or apply cannot read
#        limits.json or the bundle (reason io)
#   1    a wrong call, or any other fault in check
#
# <patched> appears in one step, when it is complete. The tree is made in
# <patched>.partial, which is removed after an error. If this script is killed,
# or the tree has very many levels, some of it stays. Then <patched>.partial is
# removed by verify.sh if that is still running. Nothing reads it, and another apply
# refuses to run next to it.
#
# Nothing here prints a path, text of the bundle or of a file, or an exception.
import contextlib
import errno
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import unicodedata

LIMIT_NAMES = ("bundle_bytes", "source_files", "edits", "covered_files", "source_file_bytes", "patched_file_bytes",
               "tree_files", "tree_entries", "tree_bytes")
# A larger number in a bundle, or one below minus this, is bundle_rejected.
MAX_INTEGER = 2147483647
# What a fix may not change, in any case: the paths of ADR-0030 section 3 and of
# rule V6 of ADR-0033, and names that Python loads by itself, as a file or as a
# package. Only .py files may be changed at all, so the names of other manifests and
# lock files are not needed here. Verifix alone enforces the test folders of rule V5.
#
# Files, in any directory. One line, because release-check.yml will list it exactly:
REFUSED_NAMES = ("conftest.py", "noxfile.py", "setup.py", "sitecustomize.py", "usercustomize.py")
# The ADRs refuse these with any ending, so vitest.config.py too, for example.
REFUSED_PREFIXES = ("vitest.config.", "jest.config.", ".eslintrc", "eslint.config.", "dockerfile")
# Directories, at any depth, and directories at the top.
REFUSED_DIRECTORIES = (".git", "sitecustomize", "usercustomize")
REFUSED_TOP_DIRECTORIES = (".circleci", ".github")


class Rejected(Exception):
    """bundle_rejected, with a reason."""


class ApplyFailed(Exception):
    """apply_failed, with a reason."""


def allow(condition, reason):
    if not condition:
        raise Rejected(reason)


def need(condition, reason):
    if not condition:
        raise ApplyFailed(reason)


def read_limits():
    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "limits.json"), encoding="utf-8") as file:
        limits = json.load(file)
    if sorted(limits) != sorted(LIMIT_NAMES) or any(type(value) is not int or value < 1 for value in limits.values()):
        raise ValueError
    return limits


def has_keys(value, *keys):
    return type(value) is dict and sorted(value) == sorted(keys)


def good_path(path):
    """The rule of scan.yml and bandit.sh for a path that Verifix can express."""
    if type(path) is not str:
        return False
    try:
        size = len(path.encode("utf-8"))
    except UnicodeEncodeError:
        return False
    if size > 1024 or "\\" in path or re.match(r"[A-Za-z][A-Za-z0-9+.-]*:", path):
        return False
    if any(part in ("", ".", "..") for part in path.split("/")):
        return False
    for char in path:
        code = ord(char)
        if (code < 32 or 127 <= code <= 159 or 64976 <= code <= 65007 or code % 65536 >= 65534 or code == 65533
                or unicodedata.category(char) in ("Cf", "Zl", "Zp")):
            return False
    return True


def good_source_path(path):
    """A path that a fix may change."""
    if not good_path(path) or not path.endswith(".py"):
        return False
    *folders, name = path.casefold().split("/")
    return not (any(folder in REFUSED_DIRECTORIES for folder in folders)
                or folders[:1] and folders[0] in REFUSED_TOP_DIRECTORIES
                or name in REFUSED_NAMES or name.startswith(REFUSED_PREFIXES))


def in_order(paths):
    """Sorted by their UTF-8 bytes, without duplicates."""
    names = [path.encode("utf-8") for path in paths]
    return all(first < second for first, second in zip(names, names[1:]))


def is_text(value):
    """A string without a line ending, and without half of a surrogate pair."""
    if type(value) is not str or "\n" in value or "\r" in value:
        return False
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        return False
    return True


def parse(raw):
    """The JSON value. Stricter than the json module, which takes the last of two
    equal keys, NaN and any size of number."""
    def closed(pairs):
        found = dict(pairs)
        allow(len(found) == len(pairs), "json")
        return found

    def refuse(_):
        raise Rejected("json")

    def integer(digits):
        allow(re.fullmatch(r"-?[1-9][0-9]{0,9}|0", digits), "json")
        allow(abs(int(digits)) <= MAX_INTEGER, "json")
        return int(digits)

    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=closed, parse_int=integer, parse_float=refuse,
                          parse_constant=refuse)
    except (ValueError, RecursionError):
        raise Rejected("json") from None


def check_edits(edits):
    """Line numbers count in the original file, for every edit. end_line is
    included, and start_line - 1 means an insertion before start_line."""
    previous = None
    for edit in edits:
        allow(has_keys(edit, "start_line", "end_line", "new_lines"), "fields")
        start, end, lines = edit["start_line"], edit["end_line"], edit["new_lines"]
        # bool is a subclass of int, so isinstance would accept true.
        allow(type(start) is int and type(end) is int and type(lines) is list, "fields")
        allow(start >= 1 and end >= start - 1, "edits")
        # One unchanged line or more between two edits, so a patch has one form.
        allow(previous is None or start >= previous + 2, "edits")
        allow(end >= start or lines, "edits")
        allow(all(is_text(line) for line in lines), "edits")
        previous = end


def read_bundle(path, commit, limits):
    """The bundle, after every check that needs no source file."""
    # O_NONBLOCK: opening a FIFO must not wait for a writer.
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC), "rb") as file:
        allow(stat.S_ISREG(os.fstat(file.fileno()).st_mode), "size")
        raw = file.read(limits["bundle_bytes"] + 1)
    allow(len(raw) <= limits["bundle_bytes"], "size")
    bundle = parse(raw)
    allow(has_keys(bundle, "schema", "commit_sha", "source_files", "test_files", "covered_files", "cross_engine"),
          "fields")
    allow(type(bundle["schema"]) is int and bundle["schema"] == 1, "fields")
    allow(type(bundle["cross_engine"]) is str and bundle["cross_engine"] in ("bandit", "none"), "fields")
    allow(type(bundle["commit_sha"]) is str and bundle["commit_sha"] == commit, "commit")
    # Generated tests come later. Until then the field is there and empty.
    allow(type(bundle["test_files"]) is list and not bundle["test_files"], "tests")
    sources, covered = bundle["source_files"], bundle["covered_files"]
    allow(type(sources) is list and type(covered) is list, "fields")
    allow(1 <= len(sources) <= limits["source_files"] and 1 <= len(covered) <= limits["covered_files"], "caps")
    for source in sources:
        allow(has_keys(source, "path", "blob_sha", "edits") and type(source["edits"]) is list, "fields")
        allow(type(source["blob_sha"]) is str and re.fullmatch(r"[0-9a-f]{40}", source["blob_sha"]), "fields")
    paths = [source["path"] for source in sources]
    allow(all(good_source_path(path) for path in paths) and all(good_path(path) for path in covered), "path")
    allow(in_order(paths) and in_order(covered), "path")
    allow(set(paths) <= set(covered), "covered")
    allow(all(source["edits"] for source in sources), "edits")
    allow(sum(len(source["edits"]) for source in sources) <= limits["edits"], "caps")
    for source in sources:
        check_edits(source["edits"])
    return bundle


def patch(raw, edits):
    """The bytes of a file after its edits. A line ends at LF, and one CR before
    that LF belongs to the ending. Nothing else ends a line."""
    try:
        lines = raw.decode("utf-8").split("\n")
    except UnicodeDecodeError:
        raise ApplyFailed("encoding") from None
    need(raw, "empty")
    final = lines[-1] == ""
    if final:
        lines.pop()
    # The last line has no ending if the file does not end with LF.
    ended = lines if final else lines[:-1]
    crlf = sum(line.endswith("\r") for line in ended)
    # With both endings, or a CR alone at the end, joining would change lines that
    # no edit touches.
    need(crlf in (0, len(ended)) and (final or not lines[-1].endswith("\r")), "endings")
    ending = "\r\n" if crlf else "\n"
    if crlf:
        lines = [line[:-1] for line in ended] + lines[len(ended):]
    result, position = [], 0
    for edit in edits:
        need(edit["start_line"] <= len(lines) + 1 and edit["end_line"] <= len(lines), "range")
        result += lines[position:edit["start_line"] - 1] + edit["new_lines"]
        position = edit["end_line"]
    result += lines[position:]
    # No line at all, or only an empty one without an ending: no bytes.
    need(result, "empty")
    data = (ending.join(result) + (ending if final else "")).encode("utf-8")
    need(data, "empty")
    return data


def read_target(root, path, most):
    """The bytes of a regular file below root, reached through real directories
    only: neither the file nor a directory above it may be a symlink. A file with
    more than <most> bytes is refused, also if it grows while it is read."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    folder = os.open(root, flags | os.O_DIRECTORY)
    try:
        *parents, name = path.split("/")
        for parent in parents:
            inner = os.open(parent, flags | os.O_DIRECTORY, dir_fd=folder)
            os.close(folder)
            folder = inner
        with os.fdopen(os.open(name, flags, dir_fd=folder), "rb") as file:
            info = os.fstat(file.fileno())
            need(stat.S_ISREG(info.st_mode), "not_regular")
            need(info.st_size <= most, "tree")
            raw = file.read(most + 1)
            need(len(raw) <= most, "tree")
            return raw
    except FileNotFoundError:
        raise ApplyFailed("missing") from None
    except (NotADirectoryError, IsADirectoryError):
        raise ApplyFailed("not_regular") from None
    except OSError as error:
        # ELOOP is what O_NOFOLLOW gives for a symlink.
        raise ApplyFailed("not_regular" if error.errno == errno.ELOOP else "io") from None
    finally:
        os.close(folder)


def patched_files(original, sources, limits):
    """The new bytes of each source file. Everything is computed before anything
    is written."""
    result = {}
    for source in sources:
        # The scan does not accept a tree with a larger file that it would scan.
        raw = read_target(original, source["path"], limits["source_file_bytes"])
        # The bytes on disk, without git's filters. A checkout that changed line
        # endings gives another id.
        blob = hashlib.sha1(b"blob %d\0" % len(raw) + raw, usedforsecurity=False).hexdigest()
        need(blob == source["blob_sha"], "blob")
        result[source["path"].encode("utf-8")] = patch(raw, source["edits"])
    allow(all(len(data) <= limits["patched_file_bytes"] for data in result.values()), "size")
    return result


def copy_file(source, target, data, allowed):
    """A new file with the content of source, or with data, and source's mode.
    Returns its size. Never writes more than <allowed> bytes, whatever size the
    source had before."""
    size = 0
    old_fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(old_fd, "rb") as old:
        info = os.fstat(old_fd)
        need(stat.S_ISREG(info.st_mode), "not_regular")
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        with os.fdopen(fd, "wb") as new:
            for part in iter(lambda: old.read(1048576), b"") if data is None else (data,):
                size += len(part)
                need(size <= allowed, "tree")
                new.write(part)
            os.fchmod(fd, info.st_mode & 0o777)
    return size


def copy_tree(original, target, patched, limits):
    """Symlinks stay links and are never followed. Two names of one file become
    two files, so a change in one tree cannot reach the other. The size is
    checked before a file is copied. Directories count as entries, so they have a
    limit too. Names are bytes: they may not be UTF-8."""
    files = entries = size = 0
    os.mkdir(target)
    folders = [b""]
    while folders:
        folder = folders.pop()
        with os.scandir(os.path.join(original, folder)) as found:
            for entry in found:
                name = os.path.join(folder, entry.name)
                if name == b".git":
                    continue
                entries += 1
                need(entries <= limits["tree_entries"], "tree")
                new = os.path.join(target, name)
                info = entry.stat(follow_symlinks=False)
                mode = info.st_mode
                if stat.S_ISDIR(mode):
                    os.mkdir(new)
                    folders.append(name)
                    continue
                files += 1
                # The size in the copy: a patched file may be smaller than its source.
                data = patched.get(name)
                more = info.st_size if data is None else len(data)
                need(files <= limits["tree_files"] and size + more <= limits["tree_bytes"], "tree")
                if stat.S_ISLNK(mode):
                    os.symlink(os.readlink(entry.path), new)
                    size += info.st_size
                else:
                    # Git makes no FIFO, socket or device.
                    need(stat.S_ISREG(mode), "not_regular")
                    size += copy_file(entry.path, new, data, limits["tree_bytes"] - size)


def check(bundle, state):
    names = json.dumps(bundle["covered_files"], ensure_ascii=False, separators=(",", ":"))
    for name, text in (("covered.json", names), ("cross_engine", bundle["cross_engine"])):
        with open(os.path.join(state, name), "x", encoding="utf-8") as file:
            file.write(text + "\n")
    sources = bundle["source_files"]
    edits = sum(len(source["edits"]) for source in sources)
    return f"{edits} edits in {len(sources)} source files, {len(bundle['covered_files'])} covered files"


def apply(bundle, original, target, limits):
    partial = target + ".partial"
    need(not os.path.lexists(target) and not os.path.lexists(partial), "exists")
    patched = patched_files(original, bundle["source_files"], limits)
    try:
        copy_tree(os.fsencode(original), os.fsencode(partial), patched, limits)
        # Read back in the same way as the source, so what is there is checked.
        need(all(read_target(partial, name.decode("utf-8"), len(data)) == data for name, data in patched.items()), "io")
        os.rename(partial, target)
    except BaseException:
        # rmtree calls itself for each level, so a deep tree can be too much for
        # it. That must not replace the reason why apply failed.
        with contextlib.suppress(Exception):
            shutil.rmtree(partial, ignore_errors=True)
        raise
    return f"{len(patched)} files patched"


def main(args):
    """The exit code, and the line for the log."""
    stage = args[0] if args else ""
    if (stage, len(args)) not in (("check", 4), ("apply", 5)) or not re.fullmatch(r"[0-9a-f]{40}", args[2]):
        return 1, "::error::verifix: bundle_usage"
    try:
        limits = read_limits()
        bundle = read_bundle(args[1], args[2], limits)
        done = check(bundle, args[3]) if stage == "check" else apply(bundle, args[3], args[4], limits)
        return 0, f"verifix: bundle {stage} ok, {done}"
    except Rejected as reason:
        return 10, f"verifix: bundle rejected, reason {reason}"
    except ApplyFailed as reason:
        return 11, f"verifix: apply failed, reason {reason}"
    except Exception:
        if stage == "apply":
            return 11, "verifix: apply failed, reason io"
        return 1, "::error::verifix: bundle_internal_error"


if __name__ == "__main__":
    try:
        code, line = main(sys.argv[1:])
        print(line, flush=True)
    except BaseException:
        code = 1
    # Not sys.exit: a log that is full would give a second error at the end.
    os._exit(code)
