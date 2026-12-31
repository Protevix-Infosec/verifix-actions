# Builds the results file of a verify job: the callback body of Verifix ADR-0035
# section 4 without `nonce` and `artifact_digest`, which only the report job can
# add. Not in use yet: no workflow calls it. verify/verify.sh runs it.
#
#   python3 -I -B results.py <job id> <commit> <dispatched sha256> <state dir> <bundle> <out> [regression]
#       With the last word, the body has the result of the regression run. Without
#       it, `regression` is null, as if there were no such run.
#
#   python3 -I -B results.py covered <state dir>
#       Exit 0 if <state dir>/covered.json is a list that a body can hold. No
#       file is written. verify.sh asks this before it accepts a bundle.
#
# <state dir> is written by verify.sh, whose header lists the files. <out> must
# not exist yet, and neither must <out>.part. Exit 0 means that <out> is there
# and complete. Otherwise there is no <out>, the exit code is 1 and the log has
# one of: verify_usage, verify_state_invalid, verify_results_failed.
#
# The rule for everything that is missing, partial, contradictory or not exactly
# as expected: it is an error in the body, never a pass and never a result
# without findings. Whether a result is clean is decided by Verifix, not here.
#
#   no bundle, or not the dispatched one   failed, bundle_fetch_failed, hash null
#   a failure marker                       failed, with its code
#   applied                                ok, with one status for each engine
#   anything else                          verify_state_invalid, no body
#
# Nothing here prints a path, an engine's text or an exception.
import hashlib
import json
import os
import re
import stat
import sys
import unicodedata

OPENGREP_VERSION = "1.33.1"
BANDIT_VERSION = "1.9.4"
# The whole callback body has at most 2 MiB. 256 bytes are kept free for the two
# fields that the report job adds.
MAX_OUTPUT_BYTES = 2097152 - 256
MAX_RESULTS = 2000
MAX_COVERED = 4
# Far above the largest valid engine document, and small enough to read at once.
MAX_DOCUMENT_BYTES = 16777216
MAX_INTEGER = 2147483647
MAX_TESTS = 1000000
REGRESSION_STATUS = {
    "passed", "failed", "baseline_failed", "flaky", "isolation_failed", "setup_error", "timeout", "output_capped",
    "no_tests",
}

FAILURE_CODES = {"bundle_fetch_failed", "bundle_rejected", "apply_failed"}
# The codes that verify.sh may record when there was no run of bandit.sh: those
# of "bandit.sh install", and bandit_timeout when no time was left.
NO_RUN_CODES = {
    "bandit_temp_invalid", "bandit_python_version", "bandit_venv_exists", "bandit_venv_failed",
    "bandit_install_failed", "bandit_lock_incomplete", "bandit_version", "bandit_timeout",
}
# The codes of a document of "bandit.sh run", from the header of bandit.sh.
RUN_CODES = {
    "bandit_special_file", "bandit_timeout", "bandit_killed", "bandit_crashed", "bandit_internal_error",
    "bandit_output_invalid", "bandit_file_skipped", "bandit_exit_mismatch", "bandit_file_not_scanned",
    "bandit_skipped_limit",
}
NO_RESULT = "bandit_no_result"
# Every other code is the status "error" (ADR-0035 section 4.6).
BANDIT_STATUS = {
    "bandit_timeout": "timeout",
    "bandit_file_skipped": "incomplete",
    "bandit_file_not_scanned": "incomplete",
}


class Fault(Exception):
    """Ends the script with a fixed code."""


class Invalid(Exception):
    """A document that is not used."""


def need(condition):
    if not condition:
        raise Invalid


def open_regular(path):
    # O_NONBLOCK: opening a FIFO must not wait for a writer.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    file = os.fdopen(fd, "rb")
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        file.close()
        raise Invalid
    return file


def read_text(path, limit):
    with open_regular(path) as file:
        raw = file.read(limit + 1)
    need(len(raw) <= limit)
    return raw.decode("utf-8")


def read_json(path):
    def closed(pairs):
        found = dict(pairs)
        need(len(found) == len(pairs))
        return found

    def refuse(_):
        raise Invalid

    text = read_text(path, MAX_DOCUMENT_BYTES)
    return json.loads(text, object_pairs_hook=closed, parse_float=refuse, parse_constant=refuse)


def marker(state, name):
    """The one line of a marker file, or None if there is no such file."""
    try:
        text = read_text(os.path.join(state, name), 100)
    except FileNotFoundError:
        return None
    need(text.endswith("\n") and "\n" not in text[:-1])
    return text[:-1]


def has_keys(value, *keys):
    return type(value) is dict and sorted(value) == sorted(keys)


def whole(value, low, high=MAX_INTEGER):
    # bool is a subclass of int, so isinstance would accept true.
    return type(value) is int and low <= value <= high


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


def read_covered(state):
    covered = read_json(os.path.join(state, "covered.json"))
    need(type(covered) is list and 1 <= len(covered) <= MAX_COVERED)
    need(all(good_path(path) for path in covered) and len(set(covered)) == len(covered))
    return sorted(covered, key=lambda path: path.encode("utf-8"))


def check_files(files, covered, statuses, good_result):
    """Exactly the covered files, in order, with closed entries and results."""
    need(type(files) is list and all(has_keys(file, "path", "status", "results") for file in files))
    need([file["path"] for file in files] == covered)
    need(all(file["status"] in statuses and type(file["results"]) is list for file in files))
    results = [result for file in files for result in file["results"]]
    need(len(results) <= MAX_RESULTS and all(good_result(result) for result in results))


def good_opengrep_result(result):
    return (has_keys(result, "rule_id", "start_line", "end_line") and type(result["rule_id"]) is str
            and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,255}", result["rule_id"]) is not None
            and whole(result["start_line"], 1) and whole(result["end_line"], result["start_line"]))


def good_bandit_result(result):
    return (has_keys(result, "check_id", "cwe", "line") and type(result["check_id"]) is str
            and re.fullmatch(r"B[0-9]{3}", result["check_id"]) is not None
            and (result["cwe"] is None or whole(result["cwe"], 1, 99999)) and whole(result["line"], 1))


def read_opengrep(state, covered):
    """The status, and the `rescan` section."""
    try:
        need(marker(state, "engines/opengrep.exit") == "0")
        document = read_json(os.path.join(state, "engines/opengrep.json"))
        need(has_keys(document, "engine", "engine_version", "run_status", "files"))
        need(document["engine"] == "opengrep" and document["engine_version"] == OPENGREP_VERSION)
        status, files = document["run_status"], document["files"]
        need(type(status) is str and status in {"ok", "error", "timeout", "incomplete"})
        check_files(files, covered, ("scanned", "not_scanned"), good_opengrep_result)
        need(all(file["results"] == [] for file in files if file["status"] != "scanned"))
        need(status == "ok" or all(file["status"] == "not_scanned" for file in files))
        return status, {"files": files}
    except Exception:
        return "error", {"files": [{"path": path, "status": "not_scanned", "results": []} for path in covered]}


def skipped_limit():
    """The limit that bandit.sh had: the same file, from the same bundle."""
    here = os.path.dirname(os.path.abspath(__file__))
    limit = read_json(os.path.join(here, "..", "limits.json"))["skipped_files"]
    need(whole(limit, 1))
    return limit


def bandit_document(state, covered):
    """The error code, or None for a run that is ok, then files and count."""
    code = marker(state, "engines/bandit.code")
    if code is not None:
        need(code in NO_RUN_CODES)
        return code, None, None
    # bandit.sh ends with 0 after a run that is ok and with 1 after an error that
    # it reports. If it was killed, the names of skipped files may not be in the
    # log, so a document alone is not enough.
    ended = marker(state, "engines/bandit.exit")
    need(ended in ("0", "1"))
    document = read_json(os.path.join(state, "engines/bandit.json"))
    need(has_keys(document, "engine", "engine_version", "run_status", "error_code", "files", "skipped_count"))
    need(document["engine"] == "bandit" and document["engine_version"] == BANDIT_VERSION)
    code, files, count = document["error_code"], document["files"], document["skipped_count"]
    if document["run_status"] == "ok":
        need(ended == "0" and code is None)
        check_files(files, covered, ("scanned",), good_bandit_result)
        need(whole(count, 0, skipped_limit()))
        return None, files, count
    need(document["run_status"] == "error" and ended == "1" and type(code) is str and code in RUN_CODES)
    check_files(files, covered, ("error",), good_bandit_result)
    need(count is None and all(file["results"] == [] for file in files))
    return code, None, None


def read_bandit(state, covered):
    """The status, and the `cross_engine` section."""
    try:
        code, files, count = bandit_document(state, covered)
    except Exception:
        code, files, count = NO_RESULT, None, None
    if code is None:
        status = "ok"
    else:
        status = BANDIT_STATUS.get(code, "error")
        files = [{"path": path, "status": "error", "results": []} for path in covered]
    return status, {"error_code": code, "files": files, "skipped_count": count}


def read_regression(state):
    """The `regression` section (ADR-0036 section 2). Everything that is not a valid
    result, or that Verifix would refuse, is a setup_error."""
    try:
        need(marker(state, "regression/exit") == "0")
        document = read_json(os.path.join(state, "regression/result.json"))
        need(has_keys(document, "status", "passed", "failed", "skipped"))
        status, counts = document["status"], [document[name] for name in ("passed", "failed", "skipped")]
        need(type(status) is str and status in REGRESSION_STATUS)
        need(all(count is None or whole(count, 0, MAX_TESTS) for count in counts))
        need(status != "isolation_failed" or counts == [None, None, None])
        need(status != "passed" or (counts[1] == 0 and whole(counts[0], 1)))
        need(status != "failed" or whole(counts[1], 1))
        return {"status": status, **dict(zip(("passed", "failed", "skipped"), counts))}
    except Exception:
        return {"status": "setup_error", "passed": None, "failed": None, "skipped": None}


def bundle_hash(path):
    """The SHA-256 of the bundle, or None if there is no file to read."""
    digest = hashlib.sha256()
    try:
        with open_regular(path) as file:
            while chunk := file.read(1048576):
                digest.update(chunk)
    except (OSError, Invalid):
        return None
    return digest.hexdigest()


def build(job, commit, dispatched, state, bundle, with_regression):
    """The body, and one line of fixed words for the log."""
    failure, sha256 = "bundle_fetch_failed", bundle_hash(bundle)
    if sha256 == dispatched:
        failure = marker(state, "failure")
        need(failure is None or failure in FAILURE_CODES)
    if failure == "bundle_fetch_failed":
        sha256 = None
    opengrep = bandit = "not_run"
    rescan = cross_engine = regression = None
    if failure is None:
        need(marker(state, "applied") == "ok")
        covered = read_covered(state)
        wanted = marker(state, "cross_engine")
        need(wanted in ("bandit", "none"))
        opengrep, rescan = read_opengrep(state, covered)
        if wanted == "bandit":
            bandit, cross_engine = read_bandit(state, covered)
        if with_regression:
            regression = read_regression(state)
    body = {
        "version": 2,
        "kind": "verify",
        "scan_job_id": job,
        "commit_sha": commit,
        "bundle_sha256": sha256,
        "verify_status": "ok" if failure is None else "failed",
        "failure_code": failure,
        "engines": [
            {"engine": "opengrep", "version": OPENGREP_VERSION, "status": opengrep},
            {"engine": "bandit", "version": BANDIT_VERSION, "status": bandit},
        ],
        "rescan": rescan,
        "cross_engine": cross_engine,
        # No such step exists yet. null is never a pass.
        "differential": None,
        "regression": regression,
    }
    if failure is not None:
        return body, f"verify failed, {failure}"
    line = f"verify ok, opengrep {opengrep}, bandit {bandit}"
    return body, line if regression is None else f"{line}, regression {regression['status']}"


def write(path, data, line):
    """The log line comes first, so that nothing is left to do after the rename."""
    if os.path.lexists(path):
        raise FileExistsError
    part = path + ".part"
    fd = os.open(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, "wb") as file:
            file.write(data)
        print(f"verifix: {line}", flush=True)
        os.rename(part, path)
    except BaseException:
        os.unlink(part)
        raise


def main(args):
    if len(args) == 2 and args[0] == "covered":
        try:
            read_covered(args[1])
        except Exception:
            raise Fault("verify_state_invalid") from None
        return
    if not (len(args) == 6 or args[6:] == ["regression"]) or not all(
        re.fullmatch(pattern, value) for pattern, value in zip(
            (r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", r"[0-9a-f]{40}", r"[0-9a-f]{64}"), args)
    ):
        raise Fault("verify_usage")
    try:
        body, line = build(*args[:5], len(args) == 7)
    except Exception:
        raise Fault("verify_state_invalid") from None
    data = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"
    if len(data) > MAX_OUTPUT_BYTES:
        raise Fault("verify_results_failed")
    write(args[5], data, line)


try:
    main(sys.argv[1:])
except Fault as fault:
    print(f"::error::verifix: {fault}")
    sys.exit(1)
except BaseException:
    print("::error::verifix: verify_results_failed")
    sys.exit(1)
