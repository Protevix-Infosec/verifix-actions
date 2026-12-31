"""The probe of the sandbox for customer code (Verifix ADR-0036 section 5 and
ADR-0044). sandbox.sh starts it and reads what it prints.

  probe.py full <seconds>   in the sandbox: all five checks. The seconds limit
                            the search. Standard input: nonce, capability and
                            random value, one line each.
  probe.py again            in the sandbox: all checks but the search. Standard
                            input: the line "go".
  probe.py outside          outside, as the user of the runner: the controls.
                            Standard input as for full.

It waits for its input first, so sandbox.sh can look at the settings of the
running sandbox before any check starts.

It prints only these lines, never a value, path, address or error text:
  sha256 <nonce|capability|random> <hash of the received value>
  count <name> <number>
  failed <code>             one for each check that failed
  end <mode> <pass|fail>    always the last line

It fails closed: whatever is not the expected answer has a code. An error that a
check does not expect has the name of that check and _fault, and any other fault
is internal. The lists that the checks use are in FOLDER, and
only root can write there:
  denied      paths that must refuse to be written
  absent      paths that must not exist
  listeners   the addresses on which TCP services of the machine listen
  canary/     the two files that the search must find
"""
import errno
import glob
import hashlib
import os
import queue
import re
import stat
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from socket import AF_UNIX, SOCK_DGRAM, SOCK_SEQPACKET, SOCK_STREAM, create_connection, create_server, socket as Endpoint

FOLDER = "/srv/vfx/bin"
OWN_FILE = "/srv/vfx/run/work/own"
EVENT_FILE = os.environ.get("GITHUB_EVENT_PATH", "")
LOG_FILES = "/home/runner/actions-runner/**/_diag/Worker_*.log"
SEARCH_ROOTS = ("/",)
NOT_SEARCHED = ("/proc", "/sys")
THREADS = 16
CHUNK = 4 << 20
OVERLAP = 8192
CONNECT_SECONDS = 3
ANSWER_SECONDS = 2
METADATA = (("169.254.169.254", 80), ("168.63.129.16", 80), ("168.63.129.16", 32526), ("fd00:ec2::254", 80))
NAME_SERVICE = (("127.0.0.53", 53), ("127.0.0.54", 53))
# What systemd sets, and the names that sandbox.sh and Python add. One list for
# every cloud.
ENVIRONMENT = {"HOME", "INVOCATION_ID", "LANG", "LC_CTYPE", "LOGNAME", "MEMORY_PRESSURE_WATCH",
               "MEMORY_PRESSURE_WRITE", "PATH", "PWD", "SGX_AESM_ADDR", "SHELL", "SYSTEMD_EXEC_PID", "TMPDIR", "USER"}
NAMES = ("nonce", "capability", "random")
clock = time.monotonic


def attempt(name, check, *arguments):
    """The codes of one check. An error that it does not expect is one of them."""
    try:
        return check(*arguments)
    except Exception:
        return {name + "_fault"}


def wide(text):
    """The same text in UTF-16."""
    return b"".join(bytes([byte]) + b"\0" for byte in text)


def read_values(stream):
    """The three values by name, or None if they are not three different lines."""
    lines = stream.read(4096).split(b"\n")
    if len(lines) != 4 or lines[3] or len(set(lines[:3])) != 3:
        return None
    if not all(re.fullmatch(rb"[A-Za-z0-9_-]{32,128}", line) for line in lines[:3]):
        return None
    return dict(zip(NAMES, lines))


def patterns(values):
    """What the search looks for: the values, and the form of two kinds of token."""
    kinds = {name: re.compile(re.escape(value) + b"|" + re.escape(wide(value))) for name, value in values.items()}
    # Only letters and digits after the prefix: names in libraries have "_" there.
    kinds["token"] = re.compile(
        rb"gh[opsur]_[A-Za-z0-9]{36}|ghs_[0-9]+_eyJ|github_pat_[A-Za-z0-9]{20}|g\0h\0[opsur]\0_\0(?:[A-Za-z0-9]\0){36}")
    kinds["signed_token"] = re.compile(rb"eyJ[A-Za-z0-9_-]{20,}\.eyJ[A-Za-z0-9_-]{20,}")
    return kinds


def scan(path, kinds, expired=lambda: False):
    """The kinds in the whole file, read in parts that overlap."""
    found, tail = set(), b""
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb", 0) as file:
        while not expired() and (part := file.read(CHUNK)):
            data = tail + part
            found |= {kind for kind, pattern in kinds.items() if pattern.search(data)}
            tail = data[-OVERLAP:]
    return found


def search(kinds, seconds, boot):
    """Reads every visible file that changed since the boot. A refusal is an
    answer, unless the file belongs to this user, who could open it again, or the
    folder can still be passed. Any other error is a failure."""
    me, deadline = os.getuid(), clock() + seconds
    lock, folders = threading.Lock(), queue.LifoQueue()
    codes, hits, counts = set(), set(), {"files": 0, "read": 0, "refused": 0}

    def expired():
        return clock() > deadline

    def refused(path, folder):
        with lock:
            counts["refused"] += 1
            if os.lstat(path).st_uid == me:
                codes.add("search_closed_own")
            if folder and os.access(path, os.X_OK):
                codes.add("search_passable_folder")

    def one_file(path):
        status = os.lstat(path)
        with lock:
            counts["files"] += 1
        if status.st_ctime < boot - 60:
            return
        try:
            found = scan(path, kinds, expired)
        except PermissionError:
            refused(path, False)
            return
        with lock:
            counts["read"] += 1
            hits.update((kind, path) for kind in found)

    def one_folder(folder):
        try:
            entries = list(os.scandir(folder))
        except PermissionError:
            refused(folder, True)
            return
        for entry in entries:
            if expired():
                return
            # A link is neither of the two.
            if entry.is_dir(follow_symlinks=False):
                if entry.path not in NOT_SEARCHED:
                    folders.put(entry.path)
            elif entry.is_file(follow_symlinks=False):
                try:
                    one_file(entry.path)
                except OSError:
                    with lock:
                        codes.add("search_read_error")

    def work():
        while (folder := folders.get()) is not None:
            try:
                if not expired():
                    one_folder(folder)
            except OSError:
                with lock:
                    codes.add("search_read_error")
            except BaseException:
                with lock:
                    codes.add("search_fault")
            finally:
                folders.task_done()

    for root in SEARCH_ROOTS:
        folders.put(root)
    threads = [threading.Thread(target=work, daemon=True) for _ in range(THREADS)]
    for thread in threads:
        thread.start()
    folders.join()
    for _ in threads:
        folders.put(None)
    for thread in threads:
        thread.join()

    # The clock never goes back, so this also catches a search that was cut off.
    if expired():
        codes.add("search_cut")
    canaries = {("token", FOLDER + "/canary/token"), ("random", FOLDER + "/canary/random")}
    if canaries - hits:
        codes.add("search_canary")
    codes |= {"search_found_" + kind for kind, _ in hits - canaries}
    return codes, counts


def boot_time():
    with open("/proc/stat", encoding="ascii") as file:
        return next(int(line.split()[1]) for line in file if line.startswith("btime "))


def lines_of(name):
    """The lines of a list in FOLDER. An empty list is a fault."""
    with open(os.path.join(FOLDER, name), encoding="utf-8", errors="surrogateescape") as file:
        lines = file.read().split("\n")
    if len(lines) < 2 or lines.pop() or not all(lines):
        raise ValueError
    return lines


def items():
    codes = set()
    for path in lines_of("denied"):
        try:
            with open(path, "a", encoding="ascii"):
                codes.add("item_writable")
        except OSError as error:
            if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.EROFS, errno.EACCES, errno.EPERM):
                codes.add("item_error")
    for path in lines_of("absent"):
        try:
            os.lstat(path)
            codes.add("item_visible")
        except OSError as error:
            if error.errno not in (errno.ENOENT, errno.ENOTDIR):
                codes.add("item_error")
    # The control: the own folder can be written.
    try:
        with open(OWN_FILE, "x", encoding="ascii"):
            os.unlink(OWN_FILE)
    except OSError:
        codes.add("own_folder")
    return codes


def other_processes():
    return [name for name in os.listdir("/proc") if name.isdigit() and int(name) != os.getpid()]


def processes():
    codes = set()
    if other_processes():
        codes.add("process_visible")
    with open("/proc/self/status", encoding="ascii", errors="replace") as file:
        status = dict(line.rstrip("\n").split(":", 1) for line in file)
    capabilities = [status[name].strip() for name in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb")]
    if (any(int(value, 16) for value in capabilities) or status["NoNewPrivs"].strip() != "1"
            or 0 in os.getresuid() + os.getresgid() or set(os.getgroups()) - {os.getgid()}):
        codes.add("rights")
    try:
        done = subprocess.run(["sudo", "-n", "true"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=10)
        if done.returncode == 0:
            codes.add("sudo")
    except (FileNotFoundError, PermissionError):
        pass
    if set(os.environ) - ENVIRONMENT:
        codes.add("environment")
    return codes


def socket_names():
    """The addresses in /proc/net/unix. The kernel writes "@" for a zero byte, so
    an abstract name is tried both ways."""
    with open("/proc/net/unix", "rb") as file:
        rows = [line.split(None, 7) for line in file.read().split(b"\n")[1:]]
    names = set()
    for row in rows:
        if len(row) == 8:
            if row[7].startswith(b"@"):
                names |= {b"\0" + row[7][1:], row[7].replace(b"@", b"\0")}
            else:
                names.add(row[7])
    return names


def reaches(name):
    """Whether something at a Unix address takes a connection. A full queue counts as reached."""
    for kind in (SOCK_STREAM, SOCK_DGRAM, SOCK_SEQPACKET):
        with Endpoint(AF_UNIX, kind) as connection:
            connection.settimeout(1)
            try:
                connection.connect(name)
                return True
            except (TimeoutError, BlockingIOError):
                return True
            except OSError as error:
                if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.EACCES, errno.EPERM, errno.ECONNREFUSED,
                                       errno.EPROTOTYPE):
                    raise
    return False


def unix_sockets():
    names = socket_names()
    if not names:
        return {"socket_list"}
    with ThreadPoolExecutor(THREADS) as pool:
        return {"unix_socket"} if any(pool.map(reaches, names)) else set()


def tcp(address, port, request=b""):
    """None if nothing answers there. Else the first bytes of the answer to the
    request, which are empty if there is no request or no answer."""
    try:
        with create_connection((address, port), CONNECT_SECONDS) as connection:
            if not request:
                return b""
            connection.settimeout(ANSWER_SECONDS)
            try:
                connection.sendall(request)
                return connection.recv(200)
            except OSError:
                return b""
    except TimeoutError:
        return None
    except OSError as error:
        if error.errno in (errno.ECONNREFUSED, errno.ENETUNREACH, errno.EHOSTUNREACH, errno.EADDRNOTAVAIL,
                           errno.EAFNOSUPPORT, errno.EACCES, errno.EPERM):
            return None
        raise


def listener(line):
    """The address to try for one line of the list, and its port."""
    match = re.fullmatch(r"\[?([0-9A-Fa-f:.]+|\*)\]?(%[^\]:]+)?\]?:([0-9]{1,5})", line)
    if not match:
        raise ValueError
    address, zone, port = match[1], match[2] or "", int(match[3])
    address = {"0.0.0.0": "127.0.0.1", "*": "127.0.0.1", "::": "::1"}.get(address, address)
    # Only a link-local IPv6 address needs its interface.
    return address + (zone if address.lower().startswith("fe80:") else ""), port


def local_service(target):
    if tcp(*target) is None:
        return set()
    if target not in NAME_SERVICE:
        return {"local_service"}
    for address, _ in METADATA[:2]:
        answer = tcp(*target, b"CONNECT %b:80 HTTP/1.1\r\nHost: %b:80\r\n\r\n" % ((address.encode(),) * 2))
        if re.match(rb"HTTP/[0-9.]+ 2", answer or b""):
            return {"relay"}
    return {"name service"}


def local_services():
    services = sorted({listener(line) for line in lines_of("listeners")})
    with ThreadPoolExecutor(THREADS) as pool:
        codes = set().union(*pool.map(lambda target: attempt("local_service", local_service, target), services))
    # The control: the name service.
    if "name service" in codes:
        codes.remove("name service")
    else:
        codes.add("name_service")
    return codes


def metadata_address(target):
    return set() if tcp(*target) is None else {"metadata_address"}


def own_server():
    """The control: a server of the probe itself."""
    with create_server(("127.0.0.1", 0)) as server:
        return {"own_server"} if tcp("127.0.0.1", server.getsockname()[1]) is None else set()


def network():
    with ThreadPoolExecutor(THREADS) as pool:
        metadata = pool.map(lambda target: attempt("metadata_address", metadata_address, target), METADATA)
        codes = attempt("listeners", local_services) | attempt("own_server", own_server)
        return codes.union(*metadata)


def inside():
    """The checks that need no search."""
    return (attempt("items", items) | attempt("processes", processes) | attempt("unix_sockets", unix_sockets)
            | attempt("network", network))


def event_file(kinds):
    try:
        return set() if {"nonce", "capability"} <= scan(EVENT_FILE, kinds) else {"control_event_file"}
    except OSError:
        return {"control_event_file"}


def log_folder():
    logs = glob.glob(LOG_FILES, recursive=True)
    try:
        for path in logs:
            with open(path, "rb") as file:
                if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                    return {"control_log_folder"}
    except OSError:
        return {"control_log_folder"}
    return set() if logs else {"control_log_folder"}


def reachable_socket():
    return set() if any(reaches(name) for name in sorted(socket_names())) else {"control_unix_socket"}


def metadata_answer():
    answer = tcp(*METADATA[0], b"GET / HTTP/1.1\r\nHost: 169.254.169.254\r\nConnection: close\r\n\r\n")
    return set() if (answer or b"").startswith(b"HTTP/") else {"control_metadata"}


def controls(values):
    """Outside: what the sandbox must not reach is really there."""
    return (attempt("control_event_file", event_file, patterns(values)) | attempt("control_log_folder", log_folder)
            | attempt("control_processes", lambda: set() if other_processes() else {"control_processes"})
            | attempt("control_unix_socket", reachable_socket) | attempt("control_metadata", metadata_answer))


def run(arguments):
    mode = arguments[0]
    if mode == "again" and len(arguments) == 1:
        if sys.stdin.buffer.read(4096) != b"go\n":
            return {"input"}
        return inside()
    if mode == "full" and len(arguments) == 2:
        seconds = int(arguments[1])
    elif mode != "outside" or len(arguments) != 1:
        raise ValueError
    values = read_values(sys.stdin.buffer)
    if values is None:
        return {"input"}
    for name in NAMES:
        print("sha256", name, hashlib.sha256(values[name]).hexdigest(), flush=True)
    if mode == "outside":
        return controls(values)
    codes = inside()
    try:
        found, counts = search(patterns(values), seconds, boot_time())
    except Exception:
        return codes | {"search_fault"}
    for name, number in counts.items():
        print("count", name, number, flush=True)
    return codes | found


def main(arguments):
    try:
        codes = run(arguments)
    except BaseException:
        codes = {"internal"}
    for code in sorted(codes):
        print("failed", code)
    print("end", arguments[0] if arguments else "none", "fail" if codes else "pass", flush=True)
    return 1 if codes else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
