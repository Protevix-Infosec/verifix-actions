# Reads the JUnit file that pytest writes in the sandbox, and compares the files
# of three runs (Verifix ADR-0036 sections 1 and 5). The file is untrusted: code
# of the repository can write or replace it. verify/regression/regression.sh runs
# this, always with the Python of the system.
#
#   python3 -I -B junit.py take <file> <largest size>
#       As root: writes the bytes of the file to standard output. It must be a
#       regular file with one name, and is not opened through a link. Exit 3 if it
#       is larger, and 4 if it is missing or anything else. Nothing is parsed.
#   python3 -I -B junit.py read <file>
#       Without rights: prints one line, "<passed> <failed> <skipped> <verdict>".
#       A count that is not readable, below 0 or above 1,000,000 is null. The
#       verdict is
#         green     no failure and no error, and at least one test passed
#         failures  at least one failure or error
#         empty     no failure and no error, and no test passed
#         invalid   no such file, not a JUnit file, a count is null (with failures,
#                   passed can be null), a class name has over 4,096 characters,
#                   or the counts and the tests contradict each other
#   python3 -I -B junit.py compare <run 1> <run 2> <run 3>
#       Without rights, after a red, a green and a red run: prints one word.
#         failed       the same test failed in runs 1 and 3 and passed in run 2
#         setup_error  run 1 or run 3 has no valid file or shows no failure, or
#                      the file of run 2 is not green
#         flaky        anything else
#
# Only the counts and, for compare, the class name, the name and the result of
# each test are read. No text of the file is ever printed or stored. A document
# type or an entity is refused, so nothing can be expanded or loaded.
import os
import re
import stat
import sys
from xml.parsers import expat

MAX_COUNT = 1000000
# Characters in the class name of a test. The name has no limit of its own, because
# pytest puts the parameters of a test into it.
MAX_CLASS_NAME = 4096
COUNTS = ("tests", "failures", "errors", "skipped")
TOO_LARGE = 3
NOT_USABLE = 4


class Invalid(Exception):
    """The file is not a JUnit file that can be used."""


def need(condition):
    if not condition:
        raise Invalid


def take(path, most):
    try:
        # O_NONBLOCK: opening a FIFO must not wait for a writer.
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return NOT_USABLE
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        return NOT_USABLE
    if info.st_size > most:
        return TOO_LARGE
    with os.fdopen(fd, "rb") as file:
        size = 0
        while part := file.read(1048576):
            size += len(part)
            if size > most:
                return TOO_LARGE
            sys.stdout.buffer.write(part)
        sys.stdout.buffer.flush()
    return 0


class Report:
    """What one file says. sums has the four counts, or None for one that cannot
    be read. tests has the results of each pair of class name and name."""

    def __init__(self, path):
        self.sums = dict.fromkeys(COUNTS, 0)
        self.tests = {}
        self.above = []
        self.test = None
        self.result = ""
        # pytest writes UTF-8. The encoding that the first line names does not count.
        parser = expat.ParserCreate("utf-8")
        parser.StartElementHandler = self.start
        parser.EndElementHandler = self.end
        parser.StartDoctypeDeclHandler = parser.EntityDeclHandler = self.refuse
        with open(path, "rb") as file:
            parser.ParseFile(file)

    @staticmethod
    def refuse(*_):
        raise Invalid

    def start(self, name, attributes):
        above = self.above[-1] if self.above else None
        # A suite is the root, or directly below a root that holds suites. A test
        # is directly below a suite. Anywhere else they have no meaning.
        if above is None:
            need(name in ("testsuites", "testsuite"))
        if name == "testsuites":
            need(above is None)
        elif name == "testsuite":
            need(above in (None, "testsuites"))
            self.add(attributes)
        elif name == "testcase":
            need(above == "testsuite" and "classname" in attributes and "name" in attributes)
            self.test, self.result = (attributes["classname"], attributes["name"]), "passed"
            need(len(attributes["classname"]) <= MAX_CLASS_NAME)
        elif above == "testcase":
            if name in ("failure", "error"):
                self.result = "failed"
            elif name == "skipped" and self.result == "passed":
                self.result = "skipped"
        self.above.append(name)

    def end(self, name):
        self.above.pop()
        if name == "testcase":
            self.tests.setdefault(self.test, set()).add(self.result)

    def add(self, attributes):
        for name in COUNTS:
            text = attributes.get(name, "")
            if self.sums[name] is None or not re.fullmatch(r"[0-9]{1,9}", text):
                self.sums[name] = None
            else:
                self.sums[name] += int(text)

    def counts(self):
        """Passed, failed and skipped."""
        tests, failures, errors, skipped = (self.sums[name] for name in COUNTS)
        failed = None if None in (failures, errors) else failures + errors
        passed = None if None in (tests, failed, skipped) else tests - failed - skipped
        return [None if count is None or not 0 <= count <= MAX_COUNT else count for count in (passed, failed, skipped)]

    def verdict(self):
        passed, failed, skipped = self.counts()
        results = set().union(*self.tests.values())
        if None in (failed, skipped) or (failed > 0) != ("failed" in results):
            return "invalid"
        # A test that fails and then fails again in its teardown counts once in tests
        # and twice in the failures. So passed can be null here.
        if failed:
            return "failures"
        if passed is None or (passed > 0) != ("passed" in results):
            return "invalid"
        return "green" if passed else "empty"

    def named(self, result):
        """The tests with this result. If a pair of names occurs more than once, one
        failure is enough, but it has passed only if all of them passed."""
        if result == "failed":
            return {test for test, results in self.tests.items() if "failed" in results}
        return {test for test, results in self.tests.items() if results == {result}}


def load(path):
    """The report, or None if the file is missing or is not a JUnit file."""
    try:
        return Report(path)
    except (OSError, ValueError, Invalid, expat.ExpatError):
        return None


def same_test_failed(first, second, third):
    """Red, green, red: whether one test, or the import of one test file, failed,
    passed and failed."""
    failed = first.named("failed") & third.named("failed")
    passed = second.named("passed")
    if failed & passed:
        return True
    # For a test file that cannot be imported, pytest writes one error without a
    # class name. Its name is the class name that the tests of the file have, or
    # the start of it if they are in a class. None of these tests is in runs 1 and
    # 3. One that is there belongs to another file.
    files = {name for class_name, name in failed if class_name == "" and name != ""}
    lengths = set(map(len, files))
    for class_name, _ in passed - first.tests.keys() - third.tests.keys():
        ends = [end for end, sign in enumerate(class_name + ".") if sign == "." and end in lengths]
        if any(class_name[:end] in files for end in ends):
            return True
    return False


def compare(paths):
    first, second, third = (load(path) for path in paths)
    if any(report is None or report.verdict() != "failures" for report in (first, third)):
        return "setup_error"
    # Run 2 was green, so its file must say that too.
    if second is None or second.verdict() != "green":
        return "setup_error"
    return "failed" if same_test_failed(first, second, third) else "flaky"


def read(path):
    report = load(path)
    if report is None:
        return "null null null invalid"
    counts = ("null" if count is None else str(count) for count in report.counts())
    return " ".join((*counts, report.verdict()))


def main(args):
    if len(args) == 3 and args[0] == "take" and re.fullmatch(r"[1-9][0-9]{0,11}", args[2]):
        return take(args[1], int(args[2]))
    if len(args) == 2 and args[0] == "read":
        print(read(args[1]), flush=True)
        return 0
    if len(args) == 4 and args[0] == "compare":
        print(compare(args[1:]), flush=True)
        return 0
    return 1


if __name__ == "__main__":
    try:
        code = main(sys.argv[1:])
    except BaseException:
        code = 1
    # Not sys.exit: a full output would give a second error at the end.
    os._exit(code)
