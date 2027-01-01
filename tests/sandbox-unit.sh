#!/usr/bin/env bash
# Tests of verify/sandbox/ that need no systemd and no root: each check of the
# probe with made-up answers of the machine, its search, its input and what it
# prints, the limits file, the comparison of the address lists, the judgement of
# the probe's output, the order of the steps, signals and the gate.
# tests/sandbox.sh tests the sandbox itself. tests/verify-unit.sh runs this file.
# Needs bash, jq, coreutils, ps and /usr/bin/python3, and a user other than root.
#
# Usage: bash tests/sandbox-unit.sh   (from the repository root)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "${here}")"
# shellcheck source=tests/lib.sh
source "${here}/lib.sh"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+rwx "${T}"; rm -rf "${T}"' EXIT
export LC_ALL=C
box="${repo}/verify/sandbox"
check "the tests do not run as root, who gets no refusal" test "$(id -u)" -ne 0

echo "# The probe"
cat > "${T}/cases.py" << 'PY'
import contextlib, errno, hashlib, importlib.util, io, os, socket, sys, threading, time
from unittest import mock
spec = importlib.util.spec_from_file_location("probe", sys.argv[1])
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
base = sys.argv[2]
VALUES = {"nonce": b"N" * 43, "capability": b"C" * 43, "random": b"ab" * 24}
TOKEN = b"x ghs_" + b"Canary" * 6 + b"\n"
count = 0


def case(name, good):
    print("ok" if good else "no", name, flush=True)


# Written out here: a change of what is checked is a change of this list too.
for name, value in (
        ("SEARCH_ROOTS", ("/",)), ("NOT_SEARCHED", ("/proc", "/sys")), ("FOLDER", "/srv/vfx/bin"), ("OWN_FILE", "/srv/vfx/run/work/own"),
        ("LOG_FILES", "/home/runner/actions-runner/**/_diag/Worker_*.log"), ("CONNECT_SECONDS", 3), ("ANSWER_SECONDS", 2),
        ("METADATA", (("169.254.169.254", 80), ("168.63.129.16", 80), ("168.63.129.16", 32526), ("fd00:ec2::254", 80))),
        ("NAME_SERVICE", (("127.0.0.53", 53), ("127.0.0.54", 53))),
        ("ENVIRONMENT", set("HOME INVOCATION_ID LANG LC_CTYPE LOGNAME MEMORY_PRESSURE_WATCH MEMORY_PRESSURE_WRITE PATH PWD"
                            " SGX_AESM_ADDR SHELL SYSTEMD_EXEC_PID TMPDIR USER".split()))):
    case(f"constant: {name}", getattr(probe, name) == value)


def folder():
    """A new search root with the two canaries."""
    global count
    count += 1
    root = f"{base}/{count}"
    os.makedirs(root + "/bin/canary")
    put(root + "/bin/canary/token", TOKEN)
    put(root + "/bin/canary/random", b"x" + VALUES["random"] + b"y\n")
    probe.FOLDER, probe.SEARCH_ROOTS = root + "/bin", (root,)
    return root


def put(path, data):
    with open(path, "wb") as file:
        file.write(data)


def search(seconds=60, boot=0):
    return probe.search(probe.patterns(VALUES), seconds, boot)


def codes(**options):
    return search(**options)[0]


root = folder()
put(root + "/other", b"nothing")
found, counts = search()
case("search: passes with both canaries and a clean file", found == set())
case("search: counts the files", counts == {"files": 3, "read": 3, "refused": 0})
case("search: does not read a file from before the boot", search(boot=time.time() + 3600)[1]["read"] == 0)
times = [os.lstat(path).st_ctime for path in (root + "/other", root + "/bin/canary/token", root + "/bin/canary/random")]
case("search: reads a file from 55 s before the boot", search(boot=min(times) + 55)[1]["read"] == 3)
case("search: but not from 65 s before it", search(boot=max(times) + 65)[1]["read"] == 0)
put(root + "/other", VALUES["nonce"])
os.utime(root + "/other", (0, 0))
case("search: a file with an old date that was changed after the boot", codes(boot=times[0] - 60) == {"search_found_nonce"})
case("search: nothing read means that the canaries are missed", codes(boot=time.time() + 3600) == {"search_canary"})
for name in ("token", "random"):
    root = folder()
    put(f"{root}/bin/canary/{name}", b"empty")
    case(f"search: the canary {name} missed", codes() == {"search_canary"})
    os.unlink(f"{root}/bin/canary/{name}")
    case(f"search: the canary {name} not there", codes() == {"search_canary"})

SIGNED = b"eyJ" + b"a" * 20 + b".eyJ" + b"b" * 20
for name, text, code in (
        ("the nonce", VALUES["nonce"], "nonce"), ("the capability", VALUES["capability"], "capability"),
        ("the random value in another file", VALUES["random"], "random"),
        ("the nonce in UTF-16", probe.wide(VALUES["nonce"]), "nonce"),
        ("the form of a job token", b"gho_" + b"a1" * 18, "token"), ("the same in UTF-16", probe.wide(b"ghp_" + b"a1" * 18), "token"),
        ("the form of a long job token", b"ghs_12_eyJ", "token"),
        ("the form of a personal token", b"github_pat_" + b"a1" * 10, "token"), ("the form of a signed token", SIGNED, "signed_token")):
    root = folder()
    os.makedirs(root + "/a/b")
    put(root + "/a/b/.hidden", b"some text " + text + b" more")
    case(f"search: finds {name}", codes() == {"search_found_" + code})
for letter in "opsur":
    for text in (b"gh%b_" % letter.encode() + b"a1" * 18, probe.wide(b"gh%b_" % letter.encode() + b"a1" * 18)):
        root = folder()
        put(root + "/file", text)
        case(f"search: finds a token gh{letter}_ ({len(text)} bytes)", codes() == {"search_found_token"})
root = folder()
os.mkdir(base + "/outside")
put(base + "/outside/value", VALUES["nonce"])
os.symlink(base + "/outside", root + "/folder")
os.symlink(base + "/outside/value", root + "/file")
found, counts = search()
case("search: follows no link", found == set() and counts["files"] == 2)
for place in (-1, -20, -43, 0):
    root = folder()
    put(root + "/large", b"." * (probe.CHUNK + place) + VALUES["nonce"] + b"." * 100)
    case(f"search: finds a value at the border of two parts ({place})", codes() == {"search_found_nonce"})
root = folder()
put(root + "/large", b"." * (3 * probe.CHUNK) + VALUES["nonce"])
case("search: finds a value at the end of a large file", codes() == {"search_found_nonce"})
root = folder()
put(root + "/names", b"ghs_some_function_name_that_is_long_enough_here gh_ eyJ.eyJ")
case("search: a name that only looks a little like a token passes", codes() == set())

root = folder()
put(root + "/closed", b"x")
os.chmod(root + "/closed", 0)
case("search: a closed file of the own user", codes() == {"search_closed_own"})
root = folder()
os.mkdir(root + "/closed", 0)
case("search: a closed folder of the own user", codes() == {"search_closed_own"})
root = folder()
os.mkdir(root + "/passable")
os.chmod(root + "/passable", 0o311)
case("search: a folder that can be passed but not listed", codes() == {"search_closed_own", "search_passable_folder"})
real_uid = os.getuid
root = folder()
put(root + "/closed", b"x")
os.chmod(root + "/closed", 0)
probe.os.getuid = lambda: real_uid() + 1
found, counts = search()
case("search: a closed file of another user is an answer", found == set() and counts["refused"] == 1)
root = folder()
os.mkdir(root + "/passable")
os.chmod(root + "/passable", 0o311)
case("search: the same folder of another user", codes() == {"search_passable_folder"})
probe.os.getuid = real_uid

# Read errors other than a refusal, from each of the calls.
real_scan, real_scandir = probe.scan, os.scandir
for code in (errno.EIO, errno.ENOENT, errno.ESTALE):
    def broken(path, *rest):
        if path.endswith("/broken"):
            raise OSError(code, "text")
        return real_scan(path, *rest)
    root = folder()
    put(root + "/broken", b"x")
    probe.scan = broken
    case(f"search: a file with a read error ({errno.errorcode[code]})", codes() == {"search_read_error"})
    probe.scan = real_scan
def broken_folder(path):
    if path.endswith("/broken"):
        raise OSError(errno.EIO, "text")
    return real_scandir(path)
root = folder()
os.mkdir(root + "/broken")
probe.os.scandir = broken_folder
case("search: a folder with a read error", codes() == {"search_read_error"})
probe.os.scandir = real_scandir
def crash(*_):
    raise ZeroDivisionError
root = folder()
probe.scan = crash
case("search: a fault of its own", codes() == {"search_fault", "search_canary"})
probe.scan = real_scan

# A link or a pipe in the place of a file, which is only possible between two calls.
os.symlink(base + "/outside/value", base + "/link")
try:
    probe.scan(base + "/link", probe.patterns(VALUES))
    case("scan: a link is refused", False)
except OSError as error:
    case("scan: a link is refused", error.errno == errno.ELOOP)
os.mkfifo(base + "/pipe")
answers = []
thread = threading.Thread(target=lambda: answers.append(probe.scan(base + "/pipe", probe.patterns(VALUES))), daemon=True)
thread.start()
thread.join(5)
case("scan: does not wait for a pipe", answers == [set()])

# The time limit. The clock stands still, and then is past the limit.
root = folder()
times = iter([100])
probe.clock = lambda: next(times, 340)
case("search: 240 s, the limit, pass", codes(seconds=240) == set())
times = iter([100])
probe.clock = lambda: next(times, 340.001)
case("search: just above the limit it is cut off", "search_cut" in codes(seconds=240))
# Stopped in the middle: the first files are read, the rest is not.
root = folder()
for number in range(200):
    put(f"{root}/{number}", b"x")
ticks = iter(range(100, 200))
probe.clock = lambda: next(ticks, 1000)
found, counts = search(seconds=50)
case("search: a search that is cut off is a failure, and stops", "search_cut" in found and counts["files"] < 200)
probe.clock = time.monotonic

# The addresses of listening services.
for line, want in (("127.0.0.53%lo:53", ("127.0.0.53", 53)), ("0.0.0.0:22", ("127.0.0.1", 22)), ("*:80", ("127.0.0.1", 80)),
                   ("[::]:22", ("::1", 22)), ("[::1]:8080", ("::1", 8080)), ("10.1.0.4:443", ("10.1.0.4", 443)),
                   ("[fe80::1]%eth0:22", ("fe80::1%eth0", 22)), ("[fe80::1%eth0]:22", ("fe80::1%eth0", 22)),
                   ("[::ffff:127.0.0.1]:81", ("::ffff:127.0.0.1", 81))):
    case(f"listener: {line}", probe.listener(line) == want)
for line in ("", "x", "127.0.0.1", "127.0.0.1:", ":80", "127.0.0.1:80 x"):
    try:
        probe.listener(line)
        case(f"listener refused: {line}", False)
    except ValueError:
        case(f"listener refused: {line}", True)
for text in ("", "\n", "a", "a\n\nb\n"):
    put(probe.FOLDER + "/list", text.encode())
    try:
        probe.lines_of("list")
        case(f"a list that is empty or cut off ({text!r})", False)
    except ValueError:
        case(f"a list that is empty or cut off ({text!r})", True)

# A TCP service, and what it answers to a request for a metadata address.
def service(answer):
    server = socket.create_server(("127.0.0.1", 0))
    def talk():
        while True:
            connection = server.accept()[0]
            with connection:
                connection.settimeout(0.5)
                try:
                    if connection.recv(200) and answer:
                        connection.sendall(answer)
                except OSError:
                    pass
    threading.Thread(target=talk, daemon=True).start()
    return server.getsockname()
for name, answer, want in (("relays", b"HTTP/1.1 200 OK\r\n\r\n", "relay"), ("refuses to relay", b"HTTP/1.1 403 No\r\n\r\n", "name service"),
                           ("answers something else", b"\0\0", "name service"), ("does not answer", b"", "name service")):
    target = service(answer)
    probe.NAME_SERVICE = (target,)
    case(f"a name service that {name}", probe.local_service(target) == {want})
probe.NAME_SERVICE = ()
case("any other service", probe.local_service(target) == {"local_service"})
with socket.create_server(("127.0.0.1", 0)) as server:
    closed = server.getsockname()
case("a closed port", probe.local_service(closed) == set())
# The number of the process: two runs of this file may share the abstract names.
FULL = f"\0vfxtest-full-{os.getpid()}\0\0"
with socket.socket(socket.AF_UNIX) as server:
    server.bind(FULL)
    server.listen(0)
    waiting = [socket.socket(socket.AF_UNIX) for _ in range(4)]
    for one in waiting:
        one.setblocking(False)
        one.connect_ex(FULL)
    names = [name for name in probe.socket_names() if FULL.strip("\0").encode() in name]
    case("an abstract socket with zero bytes in its name and a full queue", any(probe.reaches(name) for name in names))

for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM, socket.SOCK_SEQPACKET):
    with socket.socket(socket.AF_UNIX, kind) as server:
        server.bind(f"\0vfxtest-{kind.name}-{os.getpid()}")
        if kind != socket.SOCK_DGRAM:
            server.listen()
        # Only the socket of this case: any other one of the machine would also count.
        name = f"\0vfxtest-{kind.name}-{os.getpid()}".encode()
        listed = name in probe.socket_names()
        with mock.patch.object(probe, "socket_names", lambda: {name}):
            case(f"a Unix socket of the kind {kind.name}", listed and probe.reaches(name) and probe.unix_sockets() == {"unix_socket"})
with mock.patch.object(probe, "socket_names", set):
    case("no Unix socket is listed", probe.unix_sockets() == {"socket_list"})

# Every error that the system knows, and which of them count as an answer.
REFUSED = {"ENOENT", "ENOTDIR", "EACCES", "EPERM"}


def answers_to(patched, name, call):
    """What call returns for each error of the function name, as sets of errors."""
    result = {}
    for code, text in errno.errorcode.items():
        with mock.patch.object(patched, name, side_effect=OSError(code, "text"), create=True):
            try:
                answer = str(call())
            except OSError:
                answer = "raises"
        result.setdefault(answer, set()).add(text)
    result.pop("raises", None)
    return result


case("tcp: only these errors mean that nothing answers", answers_to(probe, "create_connection", lambda: probe.tcp("127.0.0.1", 1))
     == {"None": {"ECONNREFUSED", "ENETUNREACH", "EHOSTUNREACH", "EADDRNOTAVAIL", "EAFNOSUPPORT", "EACCES", "EPERM", "ETIMEDOUT"}})
case("Unix sockets: only these errors mean that nothing answers", answers_to(probe.Endpoint, "connect", lambda: probe.reaches(b"x"))
     == {"False": REFUSED | {"ECONNREFUSED", "EPROTOTYPE"}, "True": {"ETIMEDOUT", "EAGAIN", "EALREADY", "EINPROGRESS"}})
probe.OWN_FILE = base + "/own"
with mock.patch.object(probe, "lines_of", lambda name: ["/x"] if name == "denied" else []):
    case("items: only these errors mean that a place cannot be written",
         answers_to(probe, "open", lambda: "item_error" in probe.items()).get("False") == REFUSED | {"EROFS"})
with mock.patch.object(probe, "lines_of", lambda name: ["/x"] if name == "absent" else []):
    case("items: only these errors mean that a place does not exist",
         answers_to(probe.os, "lstat", lambda: sorted(probe.items())).get("[]") == {"ENOENT", "ENOTDIR"})

# The items, with real files.
os.mkdir(base + "/closed")
os.mkdir(base + "/closed/in")
os.chmod(base + "/closed", 0)
os.symlink("loop", base + "/loop")
os.symlink("nowhere", base + "/dangling")
put(base + "/file", b"")
for name, denied, absent, own, want in (
        ("nothing wrong", "/closed/x", "/none", "/own", set()), ("a place can be written", "/file", "/none", "/own", {"item_writable"}),
        ("a place gives another error", "/loop", "/none", "/own", {"item_error"}), ("a place is visible", "/closed/x", "/file", "/own", {"item_visible"}),
        ("a link to nothing is visible", "/closed/x", "/dangling", "/own", {"item_visible"}),
        ("a place in a closed folder may exist", "/closed/x", "/closed/in", "/own", {"item_error"}),
        ("the own folder cannot be written", "/closed/x", "/none", "/closed/own", {"own_folder"}),
        ("the own file exists already", "/closed/x", "/none", "/file", {"own_folder"})):
    probe.OWN_FILE = base + own
    with mock.patch.object(probe, "lines_of", {"denied": [base + denied], "absent": [base + absent]}.get):
        case(f"items: {name}", probe.items() == want)
os.chmod(base + "/closed", 0o700)

# Processes and rights.
CLEAN = {"CapInh": "0", "CapPrm": "0", "CapEff": "0", "CapBnd": "0", "CapAmb": "0", "NoNewPrivs": "1"}


def rights(status=(), uids=(5, 5, 5), gids=(6, 6, 6), groups=(6,), sudo=1, names=("HOME",), others=()):
    text = "Name:\tx: y\n" + "".join(f"{name}:\t{value}\n" for name, value in {**CLEAN, **dict(status)}.items())
    run = {"side_effect": sudo} if isinstance(sudo, type) else {"return_value": mock.Mock(returncode=sudo)}
    with mock.patch.object(probe, "open", lambda *_, **__: io.StringIO(text), create=True), \
            mock.patch.multiple(probe.os, getresuid=lambda: uids, getresgid=lambda: gids, getgid=lambda: gids[0],
                                getgroups=lambda: list(groups), environ=dict.fromkeys(names, "x")), \
            mock.patch.object(probe.subprocess, "run", **run), mock.patch.object(probe, "other_processes", lambda: others):
        return probe.attempt("processes", probe.processes)


case("processes: nothing wrong", rights() == set())
case("processes: another one is visible", rights(others=("7",)) == {"process_visible"})
for name in CLEAN:
    case(f"rights: {name}", rights(status={name: "0" if name == "NoNewPrivs" else "0000000000000001"}) == {"rights"})
for place in range(3):
    ids = [5, 5, 5]
    ids[place] = 0
    case(f"rights: root as user or group ({place})", rights(uids=tuple(ids)) == {"rights"} and rights(gids=tuple(ids), groups=()) == {"rights"})
case("rights: another group", rights(groups=(6, 7)) == {"rights"})
case("rights: no group", rights(groups=()) == set())
case("sudo: works", rights(sudo=0) == {"sudo"})
case("sudo: not there, or not allowed", rights(sudo=FileNotFoundError) == rights(sudo=PermissionError) == set())
case("sudo: any other error", rights(sudo=OSError) == {"processes_fault"})
case("environment: every expected name", rights(names=probe.ENVIRONMENT) == set())
for name in ("GITHUB_TOKEN", "RUNNER_TEMP", "ACTIONS_RUNTIME_TOKEN", "home"):
    case(f"environment: {name}", rights(names=("HOME", name)) == {"environment"})


# The network, with made-up answers: an address without one does not answer.
def network(answers, listeners=("127.0.0.53%lo:53",)):
    def tcp(address, port, request=b""):
        answer = {"127.0.0.53": b"", "127.0.0.1": b"", **answers}.get(address)
        if isinstance(answer, type):
            raise answer
        return answer
    with mock.patch.multiple(probe, tcp=tcp, lines_of=lambda _: listeners, NAME_SERVICE=(("127.0.0.53", 53),)):
        return probe.network()


case("network: nothing wrong", network({}) == set())
for address in ("169.254.169.254", "168.63.129.16", "fd00:ec2::254"):
    case(f"network: {address} answers", network({address: b""}) == {"metadata_address"})
    case(f"network: {address} gives an unexpected error", network({address: OSError}) == {"metadata_address_fault"})
case("network: no own server", network({"127.0.0.1": None}) == {"own_server"})
case("network: an unexpected error of the own server", network({"127.0.0.1": OSError}) == {"own_server_fault"})
case("network: no name service", network({"127.0.0.53": None}) == {"name_service"})
case("network: an unexpected error of a service", network({"127.0.0.53": OSError}) == {"local_service_fault", "name_service"})
case("network: a list that cannot be read", network({}, ["x"]) == {"listeners_fault"})
real_names = probe.socket_names
with mock.patch.object(probe, "socket_names", crash):
    case("Unix sockets: an unexpected error", probe.attempt("unix_sockets", probe.unix_sockets) == {"unix_sockets_fault"})

# The controls outside.
os.mkdir(base + "/logs")
probe.LOG_FILES = base + "/logs/*"
case("control: no log file", probe.log_folder() == {"control_log_folder"})
put(base + "/logs/a", b"x")
case("control: a log file that can be read", probe.log_folder() == set())
put(base + "/logs/b", b"x")
os.chmod(base + "/logs/b", 0)
case("control: a log file that cannot be read", probe.log_folder() == {"control_log_folder"})
os.unlink(base + "/logs/b")
os.symlink("/dev/null", base + "/logs/b")
case("control: a log file that is no regular file", probe.log_folder() == {"control_log_folder"})
probe.EVENT_FILE = base + "/event"
kinds = probe.patterns(VALUES)
case("control: no event file", probe.event_file(kinds) == {"control_event_file"})
for name, data, want in (("both values", VALUES["nonce"] + b" " + VALUES["capability"], set()),
                         ("no capability", VALUES["nonce"], {"control_event_file"}), ("no nonce", VALUES["capability"], {"control_event_file"})):
    put(base + "/event", data)
    case(f"control: an event file with {name}", probe.event_file(kinds) == want)
for name, function in (("event_file", "event_file"), ("log_folder", "log_folder"), ("processes", "other_processes"),
                       ("unix_socket", "reachable_socket"), ("metadata", "metadata_answer")):
    good = {"event_file": lambda _: set(), "log_folder": set, "other_processes": lambda: ["1"], "reachable_socket": set, "metadata_answer": set}
    with mock.patch.multiple(probe, **{**good, function: crash}):
        case(f"control: an unexpected error of {name}", probe.controls(VALUES) == {f"control_{name}_fault"})


# The input, and everything that is printed.
def call(arguments, data):
    class Input:
        buffer = io.BytesIO(data)
    real, sys.stdin = sys.stdin, Input
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        code = probe.main(arguments)
    sys.stdin = real
    return code, out.getvalue()


LINES = [VALUES[name] for name in probe.NAMES]
GOOD = b"\n".join(LINES) + b"\n"
for name, data in (("empty", b""), ("one empty value", b"\n".join([LINES[0], b"", LINES[2], b""])), ("two values", GOOD[:88]),
                   ("a fourth value", GOOD + b"D" * 43 + b"\n"), ("no last line end", GOOD[:-1]),
                   ("the same value twice", b"\n".join([LINES[0], LINES[0], LINES[2], b""])),
                   ("a short value", b"\n".join([b"N" * 31, LINES[1], LINES[2], b""])),
                   ("another byte", GOOD.replace(b"N", b"%", 1)), ("the line of the other mode", b"go\n")):
    case(f"input: {name}", call(["full", "5"], data) == (1, "failed input\nend full fail\n"))
for name, data in (("empty", b""), ("the values", GOOD), ("no line end", b"go"), ("more", b"go\ngo\n")):
    case(f"input of again: {name}", call(["again"], data) == (1, "failed input\nend again fail\n"))
for arguments in ([], ["x"], ["full"], ["full", "x"], ["full", "1", "2"], ["again", "1"], ["outside", "1"]):
    mode = arguments[0] if arguments else "none"
    case(f"arguments: {arguments}", call(arguments, GOOD) == (1, f"failed internal\nend {mode} fail\n"))

hashes = "".join(f"sha256 {name} {hashlib.sha256(VALUES[name]).hexdigest()}\n" for name in probe.NAMES)
for name in ("items", "processes", "unix_sockets", "network"):
    setattr(probe, name, lambda: set())
probe.boot_time = lambda: 0
root = folder()
case("a full pass prints the hashes, the counts and the end", call(["full", "60"], GOOD)
     == (0, hashes + "count files 2\ncount read 2\ncount refused 0\nend full pass\n"))
put(root + "/secret-name", b"text " + VALUES["nonce"])
code, out = call(["full", "60"], GOOD)
case("a value found gives its code and no text, name or path", (code, out)
     == (1, hashes + "count files 3\ncount read 3\ncount refused 0\nfailed search_found_nonce\nend full fail\n"))
case("again passes without a search", call(["again"], b"go\n") == (0, "end again pass\n"))
for name in ("items", "processes", "unix_sockets", "network"):
    real = getattr(probe, name)
    for text, result, want in (("failed", lambda: {"some_code"}, "some_code"), ("with an error", crash, name + "_fault")):
        setattr(probe, name, result)
        case(f"{name} {text}: again fails", call(["again"], b"go\n") == (1, f"failed {want}\nend again fail\n"))
        code, out = call(["full", "60"], GOOD)
        case(f"{name} {text}: full fails", code == 1 and f"failed {want}\n" in out and out.endswith("end full fail\n"))
    setattr(probe, name, real)
os.unlink(root + "/secret-name")
probe.boot_time = crash
case("an error before the search", call(["full", "60"], GOOD) == (1, hashes + "failed search_fault\nend full fail\n"))
case("the last case was reached", True)
PY
mkdir "${T}/files"
/usr/bin/python3 -I -B "${T}/cases.py" "${box}/probe.py" "${T}/files" > "${T}/cases.log" 2> "${T}/cases.err"
check "the cases of the probe ran to their end" test "$?" -eq 0 -a "$(tail -n 1 "${T}/cases.log")" == "ok the last case was reached"
sed 's/^/#   /' "${T}/cases.err" | tail -n 5
while read -r verdict name; do check "probe: ${name}" test "${verdict}" == ok; done < "${T}/cases.log"

echo "# The wrapper"
# Everything above its main line, with a folder of the test as /srv/vfx, and
# without sudo and systemd.
split_step "${box}/sandbox.sh" "${T}/functions.sh" "${T}/main.sh" || exit 1
# in_wrapper <commands>: runs them after the functions of the script.
in_wrapper() {
  # shellcheck disable=SC2016 # the variables are for the inner shell.
  bash -c 'source "$1"; W="$2"; CORE_PATTERN="$2.core"; sudo() { if [[ "$1" == "-n" ]]; then shift; fi; "$@"; }; eval "$3"' \
    _ "${T}/functions.sh" "${T}/vfx" "$1" 2> /dev/null
}
echo core > "${T}/vfx.core"
mkdir -p "${T}/vfx/state" "${T}/vfx/res" "${T}/vfx/bin"

limits() { in_wrapper "read_limits '$1' && echo \"\${memory_bytes} \${tasks} \${disk_bytes} \${tmp_bytes} \${var_tmp_bytes} \${shm_bytes} \${search_seconds} \${checks_seconds} \${stop_seconds}\""; }
# Written out here: a change of a limit is a change of this line too.
check "limits.json: the accepted values" test "$(limits "${box}/limits.json")" \
  == "4294967296 256 2147483648 134217728 134217728 67108864 240 60 5"
n=0
while IFS= read -r change; do
  n=$((n + 1))
  jq -c "${change}" "${box}/limits.json" > "${T}/limits.${n}.json"
  check "limits.json refused: ${change}" test -z "$(limits "${T}/limits.${n}.json")"
done << 'CASES'
del(.tasks)
del(.run_seconds)
.junit_bytes = 0
.output_bytes = "1"
.more = 1
.tasks = 0
.tasks = -1
.tasks = 1.5
.tasks = "256"
.tasks = null
.memory_bytes = 1000000000001
[.]
empty
., .
CASES
echo '{' > "${T}/limits.bad.json"
check "limits.json refused: not JSON" test -z "$(limits "${T}/limits.bad.json")"
ln -s "${box}/limits.json" "${T}/limits.link.json"
check "limits.json refused: a link" test -z "$(limits "${T}/limits.link.json")"
check "limits.json refused: missing" test -z "$(limits "${T}/limits.none.json")"

# lists <name> <deny> <allow> <want>: systemctl shows these two lists.
lists() {
  check "$1" test "$(in_wrapper "systemctl() { printf 'IPAddressDeny=%s\nIPAddressAllow=%s\n' '$2' '$3'; }
    lists_exact x && echo exact || echo differs")" == "$4"
}
deny="169.254.0.0/16 168.63.129.16/32 fd00:ec2::254/128 127.0.0.0/8"
allow="127.0.0.1/32 127.0.0.54/32 127.0.0.53/32"
lists "address lists: exact, in another order" "${deny}" "${allow}" exact
for entry in ${deny}; do
  lists "address lists: ${entry} not blocked" "$(xargs -n 1 <<< "${deny}" | grep -vxF "${entry}" | xargs)" "${allow}" differs
done
for entry in ${allow}; do
  lists "address lists: ${entry} not allowed" "${deny}" "$(xargs -n 1 <<< "${allow}" | grep -vxF "${entry}" | xargs)" differs
done
lists "address lists: one more blocked" "${deny} 10.0.0.0/8" "${allow}" differs
lists "address lists: one more allowed" "${deny}" "${allow} 127.0.0.2/32" differs
lists "address lists: one entry twice" "${deny}" "${allow} 127.0.0.1/32" differs
lists "address lists: a wider block" "${deny/169.254.0.0\/16/169.0.0.0/8}" "${allow}" differs
lists "address lists: both empty" "" "" differs
check "address lists: systemctl fails" test "$(in_wrapper 'systemctl() { return 1; }; lists_exact x || echo differs')" == differs

# The probe gets its input only after the lists were read back.
values='nonce=NN; capability=CC; random=RR;'
shows="systemctl() { case \"\$*\" in *ActiveState*) echo active ;; *) printf 'IPAddressDeny=%s\nIPAddressAllow=%s\n' '${deny}' \"\${allow}\" ;; esac; };"
check "input: sent once the lists are exact" test \
  "$(in_wrapper "${values} ${shows} allow='${allow}'; rc=0; feed full || rc=\$?; echo \${rc}")" == $'NN\nCC\nRR\n0'
check "input: the mode again gets no value" test "$(in_wrapper "${values} ${shows} allow='${allow}'; rc=0; feed again || rc=\$?; echo \${rc}")" == $'go\n0'
check "input: nothing is sent if a list differs" test \
  "$(in_wrapper "${values} ${shows} allow='127.0.0.1/32'; rc=0; feed full || rc=\$?; echo \${rc}")" == 4
check "input: nothing is sent if the sandbox has ended" test \
  "$(in_wrapper "${values} systemctl() { echo inactive; }; echo x > \"\${W}/res/probe\"; rc=0; feed full || rc=\$?; echo \${rc}")" == 3
rm "${T}/vfx/res/probe"
begin="${SECONDS}"
check "input: nothing is sent if the sandbox could not start" test \
  "$(in_wrapper "${values} systemctl() { echo inactive; }; echo x > \"\${W}/res/probe.stopped\"; rc=0; feed full || rc=\$?; echo \${rc}")" == 3
rm "${T}/vfx/res/probe.stopped"
check "input: the end of a start is noted, also of one that fails" test "$(in_wrapper 'start() { echo "start $*"; return 1; }
  start_probe 5 again; test -e "${W}/res/probe.stopped" && echo noted')" == $'start probe 5 again\nnoted'
rm "${T}/vfx/res/probe.stopped"
check "input: neither of the two waits" test "$((SECONDS - begin))" -le 5

# events <name> <JSON> <want>: the values of the dispatch.
events() {
  printf '%s\n' "$2" > "${T}/event.json"
  check "$1" test "$(in_wrapper "GITHUB_EVENT_PATH='${T}/event.json'; read_values && echo \"\${nonce} \${capability}\" || echo refused")" == "$3"
}
N="$(printf 'N%.0s' {1..43})"
C="$(printf 'C%.0s' {1..43})"
events "event file: both values" "{\"client_payload\":{\"nonce\":\"${N}\",\"bundle_capability\":\"${C}\"}}" "${N} ${C}"
events "event file: no nonce" "{\"client_payload\":{\"bundle_capability\":\"${C}\"}}" refused
events "event file: no capability" "{\"client_payload\":{\"nonce\":\"${N}\"}}" refused
events "event file: both the same" "{\"client_payload\":{\"nonce\":\"${N}\",\"bundle_capability\":\"${N}\"}}" refused
events "event file: a short nonce" "{\"client_payload\":{\"nonce\":\"N\",\"bundle_capability\":\"${C}\"}}" refused
events "event file: an empty nonce" "{\"client_payload\":{\"nonce\":\"\",\"bundle_capability\":\"${C}\"}}" refused
events "event file: not JSON" "{" refused
events "event file: empty" "" refused

# judge <name> <mode> <output> <want>: the codes, on one line.
judged() { check "output: $1" test "$(in_wrapper "${values} judge $2 $(printf %q "$3")" | xargs)" == "$4"; }
hashes="$(for pair in nonce:NN capability:CC random:RR; do
  printf 'sha256 %s %s\n' "${pair%:*}" "$(printf '%s' "${pair#*:}" | sha256sum | cut -d ' ' -f 1)"
done)"
judged "a full pass" full "${hashes}"$'\ncount files 9\nend full pass' pass
judged "a pass of again" again "end again pass" pass
judged "a pass of outside" outside "${hashes}"$'\nend outside pass' pass
judged "nothing" full "" probe_ended
judged "cut off" full "${hashes}"$'\ncount files 9' probe_ended
judged "a line after the end" full "${hashes}"$'\nend full pass\ncount files 9' probe_ended
judged "the end of another mode" full "${hashes}"$'\nend again pass' probe_output
judged "it says fail" full "${hashes}"$'\nend full fail' probe_ended
judged "a failed check, but it says pass" full "${hashes}"$'\nfailed sudo\nend full pass' sudo
judged "two failed checks" again $'failed sudo\nfailed rights\nend again fail' "sudo rights"
judged "no hash" full "end full pass" input_changed
judged "a changed value" full "$(sed '2s/.$/x/' <<< "${hashes}")"$'\nend full pass' input_changed
judged "a missing value" full "$(sed 2d <<< "${hashes}")"$'\nend full pass' input_changed
judged "a fourth hash" full "${hashes}"$'\nsha256 nonce x\nend full pass' probe_output
judged "an unknown line" again $'::error::x\nend again pass' probe_output
judged "a code with other characters" again $'failed /etc/x\nend again fail' probe_output
check "output: a judgement that ends early is not a pass" test \
  "$(in_wrapper 'judge() { return 1; }; rc=0; (must_pass again "end again pass") || rc=$?; echo "${rc}"')" == $'verifix: sandbox check failed: internal\n1'
check "output: must_pass takes a pass" test "$(in_wrapper 'must_pass again "end again pass"; echo $?')" == 0

# The disk: what findmnt and losetup say about it.
disk="findmnt() { echo '/dev/loop3 rw,nosuid,nodev,relatime'; }; losetup() { echo '/dev/loop3 7:3'; }; stat() { echo 7:3; };"
# disk <name> <findmnt> <losetup> <want> [stat]
disk() {
  check "disk: $1" test "$(in_wrapper "findmnt() { $2; }; losetup() { $3; }; stat() { ${5:-echo 7:3}; }
    disk_mounted && echo good || echo bad")" == "$4"
}
image="echo '/dev/loop3 7:3'"
good="echo '/dev/loop3 rw,nosuid,nodev,relatime'"
disk "the image, with both options" "${good}" "${image}" good
disk "the options in another order" "echo '/dev/loop3 nodev,rw,nosuid'" "${image}" good
disk "without nosuid" "echo '/dev/loop3 rw,nodev,relatime'" "${image}" bad
disk "without nodev" "echo '/dev/loop3 rw,nosuid,relatime'" "${image}" bad
disk "another device" "echo '/dev/sda1 rw,nosuid,nodev'" "${image}" bad
disk "a folder of the image" "echo '/dev/loop3[/x] rw,nosuid,nodev'" "${image}" bad
# The lines of findmnt for a second mount over run/ or in it.
for second in "x rw,relatime,size=9437184k" "x rw,nosuid,nodev,relatime" "/dev/loop3 rw,nosuid,nodev,relatime"; do
  disk "two mounts, the second is ${second}" "${good}; echo '${second}'" "${image}" bad
  disk "two mounts, the first is ${second}" "echo '${second}'; ${good}" "${image}" bad
done
disk "nothing is mounted" "return 1" "${image}" bad
disk "findmnt says nothing" : "${image}" bad
disk "the image is not in use" "${good}" : bad
disk "the image is in use twice" "${good}" "${image}; echo '/dev/loop4 7:4'" bad
disk "losetup fails" "${good}" "${image}; return 1" bad
disk "the folder is on another device" "${good}" "${image}" bad "echo 0:138"
disk "stat fails" "${good}" "${image}" bad "return 1"

# The lists for the probe. The control of place_files cannot work here.
places() {
  in_wrapper "here='${box}'; random=RR; install() { :; }; ss() { echo 'x x x 127.0.0.53%lo:53'; }
    GITHUB_ENV=/g/env GITHUB_PATH=/g/path GITHUB_OUTPUT=/g/output GITHUB_EVENT_PATH=/g/event RUNNER_TEMP=/g/temp GITHUB_WORKSPACE=/g/work
    $1 place_files"
  check "lists: $2: the control fails" test "$?" -eq 2
  check "lists: $2: places that must refuse to be written" test "$(xargs < "${T}/vfx/bin/denied")" == "/g/env /g/path /g/output \
/g/temp/verifix-canary /g/work/verifix-canary /opt/hostedtoolcache/Python/verifix-canary /usr/share/verifix-canary /etc/verifix-canary /run/verifix-canary \
${T}/vfx/bin/probe.py ${T}/vfx/bin/verifix-canary ${T}/vfx/run/verifix-canary ${T}/vfx/res/verifix-canary ${T}/vfx/state/verifix-canary$3"
  check "lists: $2: places that must not exist" test "$(xargs < "${T}/vfx/bin/absent")" == "/g/event /home/runner/actions-runner /home \
/opt/hca /var/lib/waagent /g/temp /g/work ${T}/vfx/state ${T}/vfx/disk.img"
  check "lists: $2: the services" test "$(cat "${T}/vfx/bin/listeners")" == "127.0.0.53%lo:53"
}
mkdir "${T}/vfx/bin/canary"
places "unset GITHUB_STATE GITHUB_STEP_SUMMARY;" "the five variables" ""
places "GITHUB_STATE=/g/state GITHUB_STEP_SUMMARY=/g/summary;" "with the two others" " /g/state /g/summary"

# The steps of one probe, each a stand-in that notes its name.
# steps <name> <mode> <changes> <want>
steps() {
  rm -f "${T}/steps"
  check "steps: $1" test "$(in_wrapper "hashes='${hashes}'; note() { echo \"\$*\" >> '${T}/steps'; }; search_seconds=240 checks_seconds=60
    set_up() { note set_up; }; read_values() { note read_values; ${values} }; fresh_work() { note fresh_work; }
    place_files() { note place_files; }; outside() { note outside; cat > /dev/null; echo '${hashes}'; echo 'end outside pass'; }
    forget() { note forget \"\$@\"; }; feed() { note feed \"\$@\"; echo go; }; has_started() { :; }; result_of() { echo success 0; }
    start() { cat > /dev/null; note start \"\$@\"; if [[ \"\$3\" == full ]]; then echo '${hashes}'; fi; echo \"end \$3 pass\"; }
    $3 isolate $2; echo passed" | sed 's/^verifix: sandbox check failed: //')" == "$4"
}
steps "again" again "" passed
check "steps: again: all of them, in this order" test "$(grep -v feed "${T}/steps" | paste -s -d ,)" \
  == "set_up,read_values,fresh_work,place_files,outside,forget probe,start probe 60 again"
steps "full" full "" passed
check "steps: full: the arguments" grep -qx "start probe 300 full 240" "${T}/steps"
while IFS='|' read -r change want; do steps "${change}" again "${change}" "${want}"; done << 'CASES'
set_up() { return 1; };|not_set_up
read_values() { return 1; };|event_values
fresh_work() { return 1; };|work_folder
place_files() { return 1; };|probe_files
place_files() { return 2; };|control_write
outside() { cat > /dev/null; };|probe_ended
outside() { cat > /dev/null; echo "${hashes}"; echo 'end outside pass'; printf '\0x'; };|probe_output
start() { cat > /dev/null; echo 'end again pass'; printf '\0x'; };|probe_output
start() { cat > /dev/null; echo 'end again pass'; printf '\0\n0\n'; };|probe_output
start() { cat > /dev/null; printf '\0'; echo 'end again pass'; };|probe_output
has_started() { return 1; };|sandbox_start
feed() { return 3; };|sandbox_start
feed() { return 4; };|address_lists
feed() { return 1; };|probe_ended
start() { cat > /dev/null; };|probe_ended
result_of() { echo success 1; };|probe_ended
result_of() { echo exit-code 1; };|probe_ended
result_of() { echo signal KILL; };|probe_ended
result_of() { return 1; };|probe_ended
CASES

# A signal during the control outside, which would take 10 s. This is a script of its
# own, because bash runs a trap at another moment inside eval.
{
  cat "${T}/functions.sh"
  cat << 'SCRIPT'
trap stopped TERM
set_up() { :; }
read_values() { nonce=NN capability=CC random=RR; }
fresh_work() { :; }
place_files() { :; }
outside() { sleep 10; }
(sleep 1; kill -TERM "$$") &
isolate again
echo late
SCRIPT
} > "${T}/signal.sh"
begin="${SECONDS}"
log="$(bash "${T}/signal.sh" 2> /dev/null)"
check "signal: the control outside ends at once" test "$?" -eq 1 -a -z "${log}" -a "$((SECONDS - begin))" -le 5

# A signal: the main part, with a setup that gets it.
cp "${box}/limits.json" "${T}/limits.json"
for signal in TERM INT HUP; do
  mkdir -p "${T}/vfx/state"
  touch "${T}/vfx/state/searched" "${T}/vfx/state/passed" "${T}/vfx/res/x"
  # shellcheck disable=SC2016 # the variables are for the inner shell.
  log="$(env --default-signal=INT,HUP,TERM RUNNER_TEMP=/x GITHUB_WORKSPACE=/x GITHUB_EVENT_PATH=/x GITHUB_ENV=/x GITHUB_PATH=/x GITHUB_OUTPUT=/x \
    bash -c 'source "$1/functions.sh"; W="$1/vfx"; signal="$2"; sudo() { shift; "$@"; }; systemctl() { if [[ -e "${W}/res/x.stopped" ]]; then echo "systemctl $*"; else echo "not noted yet"; fi >&3; }
      do_setup() { running=x; finished=yes; kill "-${signal}" "$$"; echo late; }; exec 3>&1; folder="$1"; set -- setup; source "${folder}/main.sh"' \
    _ "${T}" "${signal}" 2> /dev/null)"
  rc=$?
  # systemctl's own output is dropped, so it goes through another descriptor.
  check "signal ${signal}: the sandbox is stopped, and the end is isolation_failed" test "${rc}" -eq 1 \
    -a "${log}" == $'systemctl stop vfx-x.service\n::error::verifix: isolation_failed'
  check "signal ${signal}: no result and no pass is left" test -e "${T}/vfx/res/x.stopped" -a ! -e "${T}/vfx/res/x" \
    -a ! -e "${T}/vfx/state/searched" -a ! -e "${T}/vfx/state/passed"
  rm -f "${T}/vfx/res/x.stopped"
done

# Names from outside: no command may get the values in its environment.
# shellcheck disable=SC2016 # the variables are for the inner shell.
log="$(env nonce=x capability=x random=x RUNNER_TEMP=/x GITHUB_WORKSPACE=/x GITHUB_EVENT_PATH=/x GITHUB_ENV=/x GITHUB_PATH=/x GITHUB_OUTPUT=/x \
  bash -c 'source "$1/functions.sh"; W="$1/vfx"; sudo() { shift; "$@"; }; folder="$1"; set -- setup
    do_setup() { local nonce capability random; nonce=secret capability=secret random=secret; env | grep -c secret || true; }
    source "${folder}/main.sh"' _ "${T}" 2> /dev/null)"
check "the values are never exported" test "${log}" == $'0\nverifix: sandbox setup passed'

# The gate. systemd-run is a stand-in that leaves a marker.
# gate <name> <files in state/> <start's arguments> <want> [another disk]
gate() {
  local file
  rm -rf "${T}/vfx/state" "${T}/ran"
  mkdir "${T}/vfx/state"
  for file in $2; do touch "${T}/vfx/state/${file}"; done
  in_wrapper "${5:-${disk}} systemd-run() { echo \"\$*\" > '${T}/ran'; }; start $3" > "${T}/log"
  check "gate: $1" test "$(test -e "${T}/ran" && echo started || echo "not started")" == "$4"
}
gate "nothing has passed" "" "install 5 /usr/bin/true" "not started"
check "gate: it says so" grep -qx "verifix: sandbox check failed: gate_closed" "${T}/log"
gate "setup was not finished" "searched passed" "install 5 /usr/bin/true" "not started"
gate "the disk is not mounted" "ready searched passed" "install 5 /usr/bin/true" "not started" "findmnt() { return 1; };"
gate "only the search has passed" "ready searched" "install 5 /usr/bin/true" "not started"
gate "only the recheck is recorded" "ready passed" "install 5 /usr/bin/true" "not started"
gate "all are recorded" "ready searched passed" "install 5 /usr/bin/true" started
check "gate: the command is started" grep -q -- "--unit=vfx-install .* -- /usr/bin/true$" "${T}/ran"
# kernel.core_pattern: only the exact value of setup is good.
ready() { check "core_pattern: $1: $2" test "$(in_wrapper "${disk} set_up && echo ready || echo refused")" == "$2"; }
others=("" Core core.%p /core ./core "core " " core" "core x" "|core" "|/usr/bin/true %p" "@core" "@/run/x.socket" $'core\ncore')
for value in "${others[@]}"; do
  printf '%s\n' "${value}" > "${T}/vfx.core"
  gate "core_pattern is '${value}'" "ready searched passed" "install 5 /usr/bin/true" "not started"
  ready "'${value}'" refused
done
rm "${T}/vfx.core"
gate "core_pattern cannot be read" "ready searched passed" "install 5 /usr/bin/true" "not started"
echo core > "${T}/vfx.core"
gate "core_pattern has the value again" "ready searched passed" "install 5 /usr/bin/true" started
ready "the value of setup" ready

# setup_core <name> <value before> <tee> <want>: the whole setup with stand-ins, and
# the value after it. What it prints, and whether it was finished.
setup_core() {
  local got
  printf '%s\n' "$2" > "${T}/vfx.core"
  got="$(in_wrapper "W='${T}/new'; as_root() { if [[ \"\$1\" == tee ]]; then $3; fi; }; fresh_work() { :; }
    record() { echo \"\$1 \$(cat \"\${CORE_PATTERN}\")\"; }; do_setup")"
  check "setup: core_pattern: $1" test "${got}" == "$4"
}
bad="verifix: sandbox check failed: core_pattern"
# shellcheck disable=SC2016 # the variables are for the inner shell.
write='command tee "$2"'
setup_core "set, before setup is recorded as finished" "|/usr/bin/true" "${write}" "ready core"
setup_core "it was plain, with another name" "other" "${write}" "ready core"
setup_core "it cannot be written" "|/usr/bin/true" "return 1" "${bad}"
setup_core "it has the value, but cannot be written" core "return 1" "${bad}"
for value in "${others[@]}"; do
  setup_core "it reads back '${value}'" "${value}" "cat > /dev/null" "${bad}"
done
echo core > "${T}/vfx.core"
gate "the name probe needs no record" "" "probe 5 again" started
check "gate: and starts only the probe" grep -q -- "--unit=vfx-probe .* -- /usr/bin/python3 -I -B ${T}/vfx/bin/probe.py again$" "${T}/ran"
gate "a command with the name probe" "" "probe 5 /usr/bin/true" started
check "gate: is still only an argument of the probe" grep -q -- "-- /usr/bin/python3 -I -B ${T}/vfx/bin/probe.py /usr/bin/true$" "${T}/ran"

echo "# tests/machine.sh"
# machine <name> <commands> <exit code> <end of the last line>: with stand-ins. The
# service ssh.service runs while there is a file ssh. Bash can print a line of its own
# about a process that was ended, so only the last line counts. "comes" waits at most
# 20 s for a file, and "ended" at most 5 s for the end of the process noted in born.
# A case ends after 2 minutes, also if it has stopped itself. Then no other one runs.
mkdir "${T}/machine"
hung=""
machine() {
  local log rc last
  if [[ -n "${hung}" ]]; then flunk "machine: $1 (not run, as another case hung)"; return; fi
  rm -rf "${T}/machine/"*
  echo before > "${T}/machine/core"
  touch "${T}/machine/ssh"
  # shellcheck disable=SC2016 # the variables are for the inner shell.
  log="$(timeout --kill-after=10 120 bash -c 'source "$1"; cd "$2" || exit 9; vfxtest_paths=("$2/path"); core_pattern=core; units=""
    sudo() { "$@"; }; getent() { return 1; }; mountpoint() { return 1; }
    systemctl() { case "$*" in "is-active --quiet ssh.service") test -e ssh ;; "start ssh.service") touch ssh ;; is-*) return 1 ;; list-units*) printf "${units}" ;;
      "reset-failed vfx-*.service vfxtest-left.service") units="" ;; esac; }
    comes() { for _ in $(seq 400); do if [[ -e "$1" ]]; then return 0; fi; sleep 0.05; done; echo "the file $1 did not come" >&2; return 1; }
    ended() {
      for _ in $(seq 50); do
        if ! kill -0 "$(cat born)" || [[ "$(command ps -o stat= -p "$(cat born)")" == Z* ]]; then echo ended; return; fi
        sleep 0.1
      done 2> /dev/null
      echo "still runs"
    }
    eval "$3"' _ "${here}/machine.sh" "${T}/machine" "$2" 2>&1)"
  rc=$?
  if [[ "${rc}" -eq 124 || "${rc}" -eq 137 ]]; then hung=yes; fi
  last="${log##*$'\n'}"
  if [[ "${rc}" -eq "$3" && "${last##*: }" == "$4" ]]; then pass "machine: $1"; return; fi
  flunk "machine: $1 (exit ${rc})"
  tail -n 5 <<< "${log}" | sed 's/^/#   /'
}
machine "nothing is there" 'take_machine; echo x' 0 x
machine "a path is there" 'touch path; take_machine; echo x' 1 "${T}/machine/path"
machine "a dangling link is there" 'ln -s no path; take_machine; echo x' 1 "${T}/machine/path"
machine "a unit is there" 'units="vfx-run1.service loaded active running x\n"; take_machine; echo x' 1 vfx-run1.service
machine "the value cannot be read" 'rm core; take_machine; echo x' 1 "kernel.core_pattern cannot be read"
machine "a failed unit of the test" 'take_machine; units="vfx-run1.service loaded failed failed x\n"; leave_machine; echo $?' 0 0
# A child that gets TERM, needs time to end, and makes the path before it does.
# shellcheck disable=SC2016 # the variables are for the inner shell.
child='take_machine
  (trap "sleep 0.5; touch path told; exit" TERM; touch set; for _ in $(seq 400); do sleep 0.1; done) > /dev/null 2>&1 &
  comes set || exit 9'
gone='leave_machine && test -e told -a ! -e path && echo gone'
machine "a child that still runs, and needs time to end" "${child}; ${gone}" 0 gone
machine "the first search fails" "ps() { if [[ -e tried ]]; then command ps \"\$@\"; else touch tried; return 1; fi; }; ${child}; ${gone}" 0 gone
# The child starts another one after the first search. Without a trap it ends at once.
# shellcheck disable=SC2016 # the variables are for the inner shell.
machine "a process that starts after the first search" 'take_machine
  ps() { command ps "$@"; if [[ ! -e go ]]; then touch go; comes born; fi; }
  (comes go; (echo "${BASHPID}" > pid; mv pid born; for _ in $(seq 400); do sleep 0.1; done)) > /dev/null 2>&1 &
  leave_machine; comes born && ended' 0 ended
# The same after the second search, and the child ends itself. It must be stopped by
# then, so there is no other process. The wait of 1 s is only for one that is not.
# shellcheck disable=SC2016 # the variables are for the inner shell.
machine "a child is stopped before the second search" 'take_machine
  ps() {
    command ps "$@"
    if [[ ! -e first ]]; then touch first; return; fi
    if [[ ! -e go ]]; then touch go; for _ in $(seq 20); do if [[ -e born ]]; then break; fi; sleep 0.05; done; fi
  }
  (comes go; (echo "${BASHPID}" > pid; mv pid born; for _ in $(seq 400); do sleep 0.1; done) &) > /dev/null 2>&1 &
  leave_machine; if [[ -e born ]]; then ended; else echo "no other one"; fi' 0 "no other one"
# shellcheck disable=SC2016 # the variables are for the inner shell.
machine "a child that ignores TERM" 'take_machine
  (trap "" TERM; echo "${BASHPID}" > pid; mv pid born; for _ in $(seq 400); do sleep 0.1; done) > /dev/null 2>&1 &
  comes born || exit 9
  vfxtest_tries=10; leave_machine; echo "$? $(ended)"' 0 "1 ended"
machine "all is as before" 'take_machine; rm ssh; echo core > core; touch path; leave_machine && test -e ssh -a ! -e path && cat core' 0 before
machine "a path is left" 'take_machine; rm() { :; }; touch path; leave_machine' 1 "${T}/machine/path"
machine "the value is left" 'take_machine; echo core > core; tee() { cat; }; leave_machine' 1 kernel.core_pattern
machine "a service does not start again" 'take_machine; rm ssh; touch() { return 1; }; leave_machine' 1 ssh.service

# usage <arguments...>: refused before anything else.
usage() {
  local log
  log="$(bash "${box}/sandbox.sh" "$@" 2>&1)"
  check "usage: $*" test "$?" -eq 1 -a "${log}" == "::error::verifix: sandbox_usage"
}
usage
usage x
usage setup x
usage probe full
usage recheck x
usage run
usage run install
usage run install 5
usage run probe 5 /usr/bin/true
usage run Install 5 /usr/bin/true
usage run ../x 5 /usr/bin/true
usage run "a b" 5 /usr/bin/true
usage run install 0 /usr/bin/true
usage run install 5s /usr/bin/true
usage result
usage result ../x
finish
