"""What the suites need to know about processes, on Linux and macOS.

One rule they all follow: close a pseudo-terminal before waiting for the
process on it. macOS keeps an exiting process that owns a terminal around until
its output has been read or the other side is closed."""
import os
import subprocess
import sys

MACOS = sys.platform == "darwin"


def process_state(pid):
    """The state letter of `pid` (`S`, `T`, `Z`, ...), or None when it is gone."""
    if MACOS:
        shown = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        return shown[:1] or None
    try:
        with open(f"/proc/{pid}/stat") as stat:
            return stat.read().rsplit(")", 1)[1].split()[0]
    except OSError:
        return None


def pids():
    if MACOS:
        shown = subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout
        return [int(pid) for pid in shown.split()]
    return [int(entry) for entry in os.listdir("/proc") if entry.isdigit()]


def session_members(sid):
    """Live processes in session `sid`."""
    members = []
    for pid in pids():
        try:
            if os.getsid(pid) != sid:
                continue
        except OSError:
            continue
        if process_state(pid) not in (None, "Z"):
            members.append(pid)
    return members


def open_paths(pid):
    """The paths `pid` holds descriptors on."""
    if MACOS:
        shown = subprocess.run(["lsof", "-nP", "-a", "-p", str(pid), "-Fn"], capture_output=True, text=True).stdout
        return [line[1:] for line in shown.splitlines() if line.startswith("n")]
    fd_dir = f"/proc/{pid}/fd"
    links = []
    try:
        for entry in os.listdir(fd_dir):
            links.append(os.readlink(f"{fd_dir}/{entry}"))
    except OSError:
        pass
    return links


def process_table():
    """Every process as (pid, parent, process group, state letter)."""
    if MACOS:
        shown = subprocess.run(["ps", "-axo", "pid=,ppid=,pgid=,stat="], capture_output=True, text=True).stdout
        rows = [line.split() for line in shown.splitlines()]
        return [(int(row[0]), int(row[1]), int(row[2]), row[3][:1]) for row in rows if len(row) == 4]
    rows = []
    for pid in pids():
        try:
            with open(f"/proc/{pid}/stat") as stat:
                fields = stat.read().rsplit(")", 1)[1].split()
        except OSError:
            continue
        rows.append((pid, int(fields[1]), int(fields[2]), fields[0]))
    return rows


def is_running(command):
    """Whether a process was started with exactly this command line."""
    shown = subprocess.run(["ps", "-axo", "args="], capture_output=True, text=True).stdout
    return command in (line.strip() for line in shown.splitlines())


def _bash_is_reference():
    try:
        shown = subprocess.run(["bash", "-c", "echo $BASH_VERSION"], capture_output=True, text=True).stdout
    except OSError:
        return False
    return shown.startswith("5.2.")


# wolysh follows Bash 5.2. Other versions word and time their job reports in
# their own way, so those comparisons only hold against 5.2.
BASH_IS_REFERENCE = _bash_is_reference()
