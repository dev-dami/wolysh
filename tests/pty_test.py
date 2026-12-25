#!/usr/bin/env python3
"""Drive wolysh through a real pty and check the interactive behaviour."""
import os
import pty
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from editor_render_test import Screen  # noqa: E402
from osinfo import MACOS, is_running, process_state  # noqa: E402

# Defaults to the ReleaseFast build; override with WSH=/path/to/wsh.
TERM_COLS = 80  # the width wsh assumes when the pty reports none
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHELL = os.path.abspath(os.environ.get("WSH", os.path.join(ROOT, "zig-out/bin/wsh")))
TIMEOUT = 8.0


if not os.path.exists(SHELL):
    print(f"error: {SHELL} does not exist - run `zig build -Doptimize=ReleaseFast` first")
    sys.exit(2)


class Session:
    def __init__(self, extra_env=None):
        self.data_home = tempfile.TemporaryDirectory(prefix="wsh-pty-")
        env = dict(os.environ)
        env["HOME"] = os.path.expanduser("~")
        env["TERM"] = "xterm-256color"
        env["XDG_CONFIG_HOME"] = os.path.join(self.data_home.name, "config")
        env["XDG_DATA_HOME"] = os.path.join(self.data_home.name, "data")
        os.makedirs(os.path.join(env["XDG_DATA_HOME"], "wsh"), exist_ok=True)
        env.update(extra_env or {})
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(ROOT)
            os.execve(SHELL, ["wsh"], env)
            os._exit(127)
        self.buf = b""
        # Everything wsh wrote, never cleared, for `screen_lines`.
        self.stream = b""

    def screen_lines(self):
        """What the terminal shows, without blank rows. The editor redraws
        only the cells that changed, so a line is never written in one piece
        and checks on a typed line must read the replayed screen, not bytes."""
        screen = Screen(80, 24)
        screen.feed(self.stream)
        rows = ["".join(row).rstrip() for row in screen.grid]
        return [row for row in rows if row]

    def read_until(self, needle, timeout=TIMEOUT, regex=False):
        return self.read_until_count(needle, 1, timeout, regex)

    def read_until_count(self, needle, count, timeout=TIMEOUT, regex=False):
        def matched():
            return len(re.findall(needle, self.buf)) >= count if regex else self.buf.count(needle) >= count

        deadline = time.time() + timeout
        while time.time() < deadline:
            if matched():
                return True
            r, _, _ = select.select([self.fd], [], [], 0.2)
            if r:
                try:
                    chunk = os.read(self.fd, 65536)
                except OSError:
                    return False
                if not chunk:
                    return False
                self.buf += chunk
                self.stream += chunk
        return matched()

    def send(self, data):
        os.write(self.fd, data if isinstance(data, bytes) else data.encode())

    def clear(self):
        self.buf = b""

    def drain(self, duration=0.4, first=3.0):
        """Reads what the shell writes in reply to the last key. A busy
        machine can delay wsh's reply by far more than a fixed `duration`, so
        the wait is held open until the first byte arrives (bounded by
        `first`, for keys that print nothing) and then until the output has
        been quiet for `duration`."""
        start = last = time.time()
        got = False
        while True:
            now = time.time()
            if got and now - last >= duration:
                return
            if not got and now - start >= first:
                return
            r, _, _ = select.select([self.fd], [], [], 0.05)
            if not r:
                continue
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            self.buf += chunk
            self.stream += chunk
            got = True
            last = time.time()

    def drain_until(self, ready, timeout=TIMEOUT):
        """Drains until `ready()` holds (a check on the buffer or the replayed
        screen), so a reply that lands late is still seen, and returns it."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.drain(0.25, first=0.5)
            if ready():
                return True
        return ready()

    def job_pid(self, num):
        """The pid from the `[num] PID` line the shell printed when it started
        background job `num`, read from what has been buffered so far."""
        m = re.findall(rb"\[%d\] (\d+)" % num, self.buf)
        return int(m[-1]) if m else None

    @staticmethod
    def wait_pid_dead(pid, timeout=TIMEOUT):
        """Waits until `pid` is a zombie or gone. `kill -9` only queues the
        signal; on a loaded machine the process can still be running when the
        next prompt checks for finished jobs, which is the same race Bash has.
        Waiting here makes the notice check deterministic."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if process_state(pid) in (None, "Z", "X"):
                return True
            time.sleep(0.002)
        return False

    def wait_for_job_terminal(self, timeout=TIMEOUT):
        """Waits until a job rather than the shell owns the terminal, so a
        control key sent next reaches that job instead of the editor.

        The previous job can still own the terminal for a moment after its
        output arrives, so a foreign group alone does not prove the new line
        was read: input typed then reaches the editor while it is still in raw
        mode (no echo, no CR-to-NL), and the job later reads `text\\r` with no
        line end. So it first waits for the command-start mark (OSC 133;C),
        which the shell writes only after it has left raw mode. Callers clear
        the buffer before sending the line."""
        shell_pgrp = os.getpgid(self.pid)
        deadline = time.time() + timeout
        self.read_until(b"\x1b]133;C", timeout)
        while time.time() < deadline:
            try:
                if os.tcgetpgrp(self.fd) != shell_pgrp:
                    return True
            except OSError:
                return False
            self.drain(0.05)
        return False

    def wait_for_foreground_job(self, marker, count=1, timeout=TIMEOUT):
        """Waits until a job owns the terminal and its programs have printed
        `marker`, so a control key sent next reaches them: a Ctrl-Z delivered
        between the handover and the child's exec is ignored."""
        return self.read_until_count(marker, count, timeout) and self.wait_for_job_terminal(timeout)

    def wait_for_program(self, command, timeout=TIMEOUT):
        """Like `wait_for_foreground_job`, for a program that prints nothing:
        waits until the job that owns the terminal has become `command`."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            leader = str(os.tcgetpgrp(self.fd))
            shown = subprocess.run(["ps", "-o", "args=", "-p", leader], capture_output=True, text=True).stdout
            if shown.strip() == command:
                return True
            self.drain(0.02, first=0.05)
        return False

    def close(self):
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.close(self.fd)
            os.waitpid(self.pid, 0)
        except ChildProcessError:
            pass
        self.data_home.cleanup()


results = []


def check(name, ok, detail=""):
    results.append((name, ok, detail))
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"  <- {detail}"))


def strip_ansi(b):
    out = bytearray()
    i = 0
    while i < len(b):
        if b[i] == 0x1B:
            j = i + 1
            if j < len(b) and b[j:j+1] == b"[":
                j += 1
                while j < len(b) and not (0x40 <= b[j] <= 0x7E):
                    j += 1
                j += 1
            elif j < len(b) and b[j:j+1] == b"]":
                # OSC (terminal integration): ends at BEL or ESC \.
                while j < len(b) and b[j] not in (0x07, 0x1B):
                    j += 1
                j += 2 if j < len(b) and b[j] == 0x1B else 1
            else:
                j += 1
            i = j
            continue
        out.append(b[i])
        i += 1
    return bytes(out)


def background_start_test():
    """`wsh -i` started in a background group stops itself with SIGTTOU, as
    Bash does, and costs no CPU while stopped; brought to the foreground and
    continued it draws a prompt and runs a command."""
    home = tempfile.TemporaryDirectory(prefix="wsh-bg-")
    env = {"HOME": home.name, "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
           "TERM": "xterm", "LANG": "C.UTF-8"}
    rpipe, wpipe = os.pipe()
    gor, gow = os.pipe()
    pid, fd = pty.fork()
    live = [pid]

    def cleanup():
        for victim in live:
            try:
                os.kill(victim, signal.SIGKILL)
            except OSError:
                pass
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
        for end in (fd, rpipe, gow):
            try:
                os.close(end)
            except OSError:
                pass
        home.cleanup()

    if pid == 0:
        child = os.fork()
        if child == 0:
            os.setpgid(0, 0)
            os.chdir(home.name)
            os.execve(SHELL, ["wsh", "--no-config", "-i"], env)
            os._exit(127)
        os.write(wpipe, b"%d\n" % child)
        # The group leader of the terminal's session stays alive, so the
        # background group is not orphaned.
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        os.waitpid(child, os.WUNTRACED)
        os.write(wpipe, b"stopped\n")
        os.read(gor, 1)
        os.tcsetpgrp(0, child)
        os.kill(child, signal.SIGCONT)
        os.waitpid(child, 0)
        os._exit(0)
    os.close(wpipe)
    # A shell that never stops (the old spin) must fail here, not hang.
    said = b""
    deadline = time.time() + TIMEOUT
    while b"stopped" not in said and time.time() < deadline:
        if select.select([rpipe], [], [], 0.2)[0]:
            said += os.read(rpipe, 32)
    if not said.split():
        check("a background shell stops itself", False, "no pid reported")
        return cleanup()
    shell = int(said.split()[0])
    live.append(shell)
    if b"stopped" not in said:
        check("a background shell stops itself", False, "still running after %.0f s" % TIMEOUT)
        return cleanup()

    def ticks():
        with open(f"/proc/{shell}/stat") as f:
            fields = f.read().rsplit(")", 1)[1].split()
        return int(fields[11]) + int(fields[12])

    deadline = time.time() + TIMEOUT
    while process_state(shell) != "T" and time.time() < deadline:
        time.sleep(0.05)
    check("a background shell stops itself", process_state(shell) == "T", str(process_state(shell)))
    if not MACOS:
        before = ticks()
        time.sleep(1.0)
        check("a stopped background shell uses no CPU", ticks() - before <= 1, str(ticks() - before))

    # The terminal's foreground group puts the shell's group in front and continues it.
    os.write(gow, b"g")
    buf = b""
    deadline = time.time() + TIMEOUT
    while b"\xe2\x9d\xaf" not in buf and time.time() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if ready:
            try:
                buf += os.read(fd, 4096)
            except OSError:
                break
    check("a background shell draws its prompt once in the foreground", b"\xe2\x9d\xaf" in buf, repr(buf[-200:]))
    os.write(fd, b"echo back-$((1+2))\r")
    deadline = time.time() + TIMEOUT
    while b"back-3\r\n" not in buf and time.time() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if ready:
            try:
                buf += os.read(fd, 4096)
            except OSError:
                break
    check("it runs a command after being continued", b"back-3\r\n" in buf, repr(buf[-200:]))
    cleanup()


def main():
    s = Session()

    # 1. prompt appears - if this fails nothing else is meaningful
    ok = s.read_until(b"\xe2\x9d\xaf")
    check("prompt is drawn", ok, repr(s.buf[-200:]))
    if not ok:
        s.close()
        print("\ncannot continue: the shell never drew a prompt")
        return 1

    # 1b. the cursor must land at the *visible* prompt width. The prompt is ~50
    # bytes once colour codes are included but only ~18 columns wide; measuring
    # bytes parked the cursor far right and drifted the prompt off the output.
    # The prompt marker can arrive before the editor writes cursor placement.
    s.read_until(rb'\x1b\[\d+C', regex=True)
    cols = re.findall(rb'\x1b\[(\d+)C', s.buf)
    visible = strip_ansi(s.buf).replace(b"\r", b"").split(b"\n")[-1]
    visible = visible.decode("utf-8", "replace")
    if cols:
        check(
            "cursor column matches the visible prompt width",
            int(cols[-1]) == len(visible) % TERM_COLS,
            f"sent {int(cols[-1])}, prompt is {len(visible)} columns "
            f"(wraps at {TERM_COLS})",
        )
    else:
        check("cursor column matches the visible prompt width", False, "no cursor move seen")

    # 2. simple command
    s.clear()
    s.send("echo interactive-works\r")
    check("command runs", s.read_until(b"interactive-works"))

    # 3. autosuggestion from history
    s.clear()
    s.send("echo interact")
    s.drain_until(lambda: b"interactive-works" in strip_ansi(s.buf))
    plain = strip_ansi(s.buf)
    check("inline autosuggestion shown", b"interactive-works" in plain, repr(plain[-200:]))

    # accepting it with Right arrow should complete the line
    s.send(b"\x1b[C")
    s.drain(0.2)
    s.send("\r")
    check("autosuggestion accepted and runs", s.read_until(b"interactive-works"))

    # 3b. suggestions prefer the current directory over recency
    s.clear()
    s.send("echo rank-here\r")
    s.read_until(b"rank-here\r\n")
    s.send(f"cd /tmp\recho rank-there\rcd {ROOT}\recho zz-back\r")
    # The last command's output means the `cd` back has run: the lines are
    # taken in order, and a prompt seen earlier belongs to the wrong directory.
    s.read_until(b"zz-back\r\n")
    s.drain()
    s.clear()
    s.send("echo rank-")
    s.drain_until(lambda: (s.screen_lines() or [""])[-1].endswith("echo rank-here"))
    plain = strip_ansi(s.buf)
    shown = s.screen_lines()
    check("suggestion prefers the current directory", shown[-1].endswith("echo rank-here"), repr(shown[-3:]))
    s.send(b"\x15")
    s.drain(0.2)
    with open(os.path.join(s.data_home.name, "data", "wsh", "history"), "rb") as history_file:
        saved = history_file.read()
    check(
        "history file is v3 with status lines and no branch line outside a repository",
        saved.startswith(b"#wsh-history v3\n") and b"\n=" in saved and b"\t/tmp\techo rank-there\n=@" not in saved and b"\t/tmp\techo rank-there\n" in saved,
        repr(saved[-300:]),
    )
    # Inside a repository the entry records the branch HEAD names (none when
    # HEAD is detached), found without running git.
    head_ref = ""
    try:
        branch_out = subprocess.run(
            ["git", "-C", ROOT, "symbolic-ref", "--quiet", "--short", "HEAD"], capture_output=True, text=True
        )
        head_ref = branch_out.stdout.strip() if branch_out.returncode == 0 else ""
        in_repo = subprocess.run(["git", "-C", ROOT, "rev-parse", "--git-dir"], capture_output=True).returncode == 0
    except OSError:
        in_repo = False
    if in_repo:
        want = f"\t{ROOT}\techo rank-here\n=@".encode()
        if head_ref:
            want_branch = f"\t{head_ref}\n".encode()
        else:
            want_branch = b""
        if head_ref:
            check(
                "history records the git branch of the directory in a side line",
                want in saved and want_branch in saved,
                repr(want) + " in " + repr(saved[-400:]),
            )

    # 3c. a command entered over and over outranks a newer one-off, and taking
    # the suggestion is written down as feedback for the next session.
    s.clear()
    # Without `ignoredups` the repeats are stored, and without autosuggestion
    # the typing arms no suggestion to judge, so frequency is the only thing
    # telling the two commands apart.
    s.send("HISTCONTROL=\rlet autosuggest = false\r")
    s.drain(0.6)
    s.send("echo pick-one\recho pick-one\recho pick-one\recho pick-one\recho pick-one\recho pick-one\r")
    check("the repeated command runs each time", s.read_until_count(b"pick-one\r\n", 6))
    s.send("echo pick-two\r")
    s.read_until(b"pick-two\r\n")
    s.send("let autosuggest = true\r")
    s.drain(0.6)
    s.clear()
    s.send("echo pick-")
    s.drain(1.0)
    shown = s.screen_lines()
    check(
        "a repeated command outranks a newer one-off",
        shown[-1].endswith("echo pick-one"),
        repr(shown[-3:]),
    )
    s.send(b"\x1b[C")  # Right takes the suggestion
    s.drain(0.3)
    s.clear()
    s.send("\r")
    check("the suggestion that was taken runs", s.read_until(b"pick-one\r\n"))
    with open(os.path.join(s.data_home.name, "data", "wsh", "history.feedback"), "rb") as feedback_file:
        feedback = feedback_file.read()
    check(
        "an accepted suggestion is recorded as feedback",
        feedback.startswith(b"+") and b"\t1\t" in feedback,
        repr(feedback[-200:]),
    )

    # 4. tab completion of a command name
    s.clear()
    s.send("ech\t")
    s.drain_until(lambda: b"echo " in strip_ansi(s.buf))
    plain = strip_ansi(s.buf)
    check("tab completes 'ech' to 'echo '", b"echo " in plain, repr(plain[-200:]))
    s.send(b"\x15")  # Ctrl-U to clear the line
    s.drain(0.2)

    # 5. typo completion and safe command-not-found suggestions
    s.send("gti\t")
    s.drain_until(lambda: b"git " in strip_ansi(s.buf))
    plain = strip_ansi(s.buf)
    check("tab corrects a transposed command name", b"git " in plain, repr(plain[-200:]))
    s.send(b"\x15")
    s.drain(0.2)
    s.clear()
    s.send("gti\r")
    check(
        "unknown command suggests the likely command",
        s.read_until(b"did you mean: git"),
        repr(strip_ansi(s.buf[-300:])),
    )
    s.clear()
    s.read_until(b"\xe2\x9d\xaf")
    s.send("gt")
    s.drain_until(lambda: any("gt  => git" in r for r in s.screen_lines()))
    plain = strip_ansi(s.buf)
    # Read the replayed screen: with a wrapped prompt the frame-diff redraw
    # writes the hint in pieces, so the raw bytes need not contain it whole.
    check("cached correction appears while typing",
          b"gt  => git" in plain or any("gt  => git" in r for r in s.screen_lines()),
          repr(plain[-200:]))
    s.send(b"\x1b[C")
    s.drain()
    plain = strip_ansi(s.buf)
    # The live completion list may follow the line; the line itself is "git".
    accepted = plain.rsplit(b"\xe2\x9d\xaf", 1)[-1].split(b"\r")[0].strip()
    check("Right accepts the cached command fix", accepted == b"git", repr(plain[-200:]))
    s.send(b"\x15")
    s.drain(0.2)

    # 6. common ls shortcuts are available by default
    s.clear()
    s.send("la\r")
    check("la lists hidden files", s.read_until(b".gitignore"), repr(strip_ansi(s.buf[-300:])))
    s.clear()
    s.send("lh\r")
    check("lh uses long human-readable listing", s.read_until(b"README.md"), repr(strip_ansi(s.buf[-300:])))

    # 7. file completion
    s.clear()
    s.send("cat src/lang/lex\t")
    s.drain_until(lambda: b"src/lang/lexer.zig" in strip_ansi(s.buf))
    plain = strip_ansi(s.buf)
    check("tab completes a path", b"src/lang/lexer.zig" in plain, repr(plain[-300:]))
    s.send(b"\x15")
    s.drain(0.2)

    s.clear()
    s.send("cat readme\t")
    s.drain_until(lambda: (s.screen_lines() or [""])[-1].endswith("cat README.md"))
    plain = strip_ansi(s.buf)
    shown = s.screen_lines()
    check("tab completes paths case-insensitively", shown[-1].endswith("cat README.md"), repr(shown[-3:]))
    s.send(b"\x15")
    s.drain(0.2)

    # 8. history via Up arrow
    s.clear()
    s.send(b"\x1b[A")
    s.drain_until(lambda: any(w in strip_ansi(s.buf) for w in (b"lh", b"echo interact", b"cat src/lang/lex")))
    plain = strip_ansi(s.buf)
    check("up arrow recalls history", b"lh" in plain or b"echo interact" in plain or b"cat src/lang/lex" in plain, repr(plain[-200:]))
    s.send(b"\x15")
    s.drain(0.2)

    # 9. Ctrl-C abandons the line
    s.clear()
    s.send("this should not run")
    s.drain(0.2)
    s.send(b"\x03")
    s.drain_until(lambda: b"^C" in strip_ansi(s.buf))
    plain = strip_ansi(s.buf)
    check("ctrl-c cancels the line", b"^C" in plain, repr(plain[-200:]))
    s.clear()
    s.send("echo after-cancel\r")
    check("prompt recovers after ctrl-c", s.read_until(b"after-cancel"))

    # 8. multi-line continuation with an unclosed brace
    s.clear()
    s.send("if true {\r")
    continuation = s.read_until(b"\xe2\x80\xa6")
    plain = strip_ansi(s.buf)
    check("continuation prompt appears", continuation and b"\xe2\x80\xa6" in plain, repr(plain[-200:]))
    s.send("echo inside-block\r")
    s.drain(0.2)
    s.send("}\r")
    check("block executes after closing brace", s.read_until(b"inside-block"))

    # The whole unfinished construct stays in the editor buffer, so Up/Down
    # can move between its source lines instead of recalling history.
    s.clear()
    s.send("if true {\r")
    s.read_until(b"\xe2\x80\xa6")
    s.send("print first\r")
    s.read_until(b"\xe2\x80\xa6")
    s.send("print second\x1b[A!\r")
    s.read_until(b"\xe2\x80\xa6")
    s.send("}\r")
    s.read_until(b"second")
    s.drain(0.2)
    output = strip_ansi(s.buf).replace(b"\r\n", b"\n")
    check("Up edits the preceding line in a multiline block", b"first!\nsecond\n" in output,
          repr(output[-300:]))

    # 8b. a here-document stays in continuation mode until its delimiter,
    # and its body is data even when it looks like shell syntax.
    s.clear()
    s.send("cat <<'WSH_LITERAL'\r")
    check("here-document opens the continuation prompt", s.read_until(b"\xe2\x80\xa6"),
          repr(strip_ansi(s.buf[-200:])))
    s.clear()
    s.send("first heredoc line\r")
    check("here-document body keeps the continuation prompt", s.read_until(b"\xe2\x80\xa6"),
          repr(strip_ansi(s.buf[-200:])))
    heredoc_body = "if true { print '$HOME | > # \"quoted\"'; }"
    s.clear()
    s.send(heredoc_body + "\r")
    check("syntax-looking heredoc line remains in continuation", s.read_until(b"\xe2\x80\xa6"),
          repr(strip_ansi(s.buf[-200:])))
    s.clear()
    s.send("WSH_LITERAL\r")
    expected_body = b"first heredoc line\n" + heredoc_body.encode() + b"\n"
    # Wait for the whole body, newline included: cat's output can arrive in
    # more than one read, so seeing the last line alone is not enough.
    body_seen = s.read_until(expected_body.replace(b"\n", b"\r\n"))
    output = strip_ansi(s.buf).replace(b"\r\n", b"\n")
    check("multiline heredoc body is emitted literally", body_seen and expected_body in output,
          repr(output[-300:]))

    # 8c. a subshell keeps terminal input in the foreground and returns control.
    s.clear()
    s.send("(cat -; echo SUBSHELL_DONE)\r")
    switched = s.wait_for_job_terminal()
    # The shell announced the command after leaving raw mode, so the job
    # reads in the terminal's normal mode (a regression check for that order).
    import termios
    attrs = termios.tcgetattr(s.fd)
    normal = bool(attrs[0] & termios.ICRNL) and bool(attrs[3] & termios.ICANON) and bool(attrs[3] & termios.ECHO)
    check("the terminal is in normal mode once the command starts", normal, repr(attrs[:4]))
    s.drain(0.3)
    initial = strip_ansi(s.buf)
    initial_lines = [line.strip() for line in initial.replace(b"\r", b"").split(b"\n")]
    still_running = b"SUBSHELL_DONE" not in initial_lines
    check("subshell waits for terminal input", switched and still_running, repr(initial[-200:]))
    s.send("subshell-terminal-input\r")
    echoed = s.read_until_count(b"subshell-terminal-input", 2)
    flags = ""
    if not echoed:
        # An unexplained miss: record the terminal modes the job saw.
        import termios
        attrs = termios.tcgetattr(s.fd)
        flags = " ICRNL=%s ICANON=%s ECHO=%s" % (
            bool(attrs[0] & termios.ICRNL), bool(attrs[3] & termios.ICANON), bool(attrs[3] & termios.ECHO))
    check("subshell cat reads and echoes terminal input", echoed, repr(strip_ansi(s.buf[-300:])) + flags)
    s.clear()
    s.send(b"\x04")
    finished = s.read_until(b"SUBSHELL_DONE")
    prompt_recovered = s.read_until(b"\xe2\x9d\xaf")
    plain = strip_ansi(s.buf)
    done_at = plain.find(b"SUBSHELL_DONE")
    prompt_at = plain.find(b"\xe2\x9d\xaf", done_at)
    check("Ctrl-D finishes subshell and restores parent prompt",
          finished and prompt_recovered and done_at >= 0 and prompt_at > done_at,
          repr(plain[-300:]))

    # 9. job control: background job + jobs builtin
    s.clear()
    s.send("sleep 5 &\r")
    s.drain(0.5)
    s.clear()
    s.send("jobs\r")
    check("jobs lists the background job", s.read_until(b"Running"))

    # 10. Ctrl-Z suspends the foreground job, then bg/fg move it around
    s.clear()
    s.send("/bin/sh -c 'echo armed-$((40 + 2)); exec sleep 30'\r")
    started = s.wait_for_foreground_job(b"armed-42") and s.wait_for_program("sleep 30")
    s.send(b"\x1a")  # Ctrl-Z
    check("ctrl-z stops the foreground job", started and s.read_until(b"Stopped"))

    s.clear()
    s.send("bg\r")
    s.drain(0.4)
    s.clear()
    s.send("jobs\r")
    check("bg resumes the stopped job", s.read_until(b"Running"))

    s.clear()
    s.send("fg\r")
    s.wait_for_job_terminal()
    s.clear()
    s.send(b"\x03")  # Ctrl-C kills the foreground job
    check("fg returns the job to the foreground",
          s.read_until(b"\xe2\x9d\xaf", timeout=TIMEOUT))

    s.clear()
    s.send(
        "parallel -j 2 '/bin/echo scheduled-$((40 + 2)); /bin/sleep 30' "
        "'/bin/echo scheduled-$((40 + 2)); /bin/sleep 30'\r"
    )
    started = s.wait_for_foreground_job(b"scheduled-42", count=2)
    s.clear()
    s.send(b"\x1a")
    check("Ctrl-Z stops the parallel job",
          started and s.read_until(b"\xe2\x9d\xaf", timeout=TIMEOUT))
    s.clear()
    s.send("jobs\r")
    check("jobs lists the stopped parallel scheduler", s.read_until(b"Stopped                 parallel"))
    s.clear()
    s.send("fg\r")
    s.wait_for_job_terminal()
    s.clear()
    s.send(b"\x03")
    check("Ctrl-C cancels parallel workers and restores the prompt",
          s.read_until(b"\xe2\x9d\xaf", timeout=TIMEOUT))

    # 10b. fg on a stopped multi-process job must resume it, not report the
    # stop reports queued by the first Ctrl-Z. Repeated: the race is flaky.
    # These jobs print their marker and then `read`, never `exec`: macOS loses a
    # Ctrl-Z that arrives while a program replaces itself, under any shell.
    def stop_then_fg_rounds(label, command, marker, count, rounds=10):
        bad = []
        for n in range(rounds):
            s.clear()
            s.send(command + "\r")
            ok = s.wait_for_foreground_job(marker, count=count)
            s.clear()
            s.send(b"\x1a")
            ok = ok and s.read_until(b"\xe2\x9d\xaf", timeout=TIMEOUT)
            s.clear()
            s.send("fg\r")
            # After fg the job, not the shell, must own the terminal.
            resumed = ok and s.wait_for_job_terminal()
            # A stale stop report makes fg give the terminal back at once.
            s.drain(0.4)
            owned = os.tcgetpgrp(s.fd) != os.getpgid(s.pid)
            if not (resumed and owned):
                bad.append((n, f"stopped={ok} resumed={resumed} owns_terminal={owned}", s.buf[-200:]))
            s.send(b"\x03")
            s.read_until(b"\xe2\x9d\xaf", timeout=TIMEOUT)
            s.clear()
            s.send("jobs\r")
            s.drain(0.3)
            if b"Stopped" in s.buf:
                bad.append((n, "still stopped"))
                s.send("kill -9 %%\r")
                s.drain(0.3)
        check(label, not bad, f"rounds that did not resume: {bad}")

    stop_then_fg_rounds(
        "fg resumes a stopped parallel job (10 rounds)",
        "parallel -j 3 '/bin/echo pf-$((40 + 2)); /bin/sleep 30' "
        "'/bin/echo pf-$((40 + 2)); /bin/sleep 30' '/bin/echo pf-$((40 + 2)); /bin/sleep 30'",
        b"pf-42", 3)
    stop_then_fg_rounds(
        "fg resumes a stopped pipeline (10 rounds)",
        "/bin/sh -c 'echo pl-$((40 + 2)) >&2; read wait' | /bin/sh -c 'exec sleep 30'",
        b"pl-42", 1)

    # 10c. Ctrl-Z sent the instant the job's first output appears, without
    # waiting for the job to own the terminal, must still stop it: the job
    # takes the terminal itself, as Bash's children do, so the keystroke
    # cannot reach the shell's group. Set WSH_PTY_RACE_ROUNDS to repeat it.
    def early_ctrl_z_rounds(label, command, marker, count, rounds):
        bad = []
        for n in range(rounds):
            s.clear()
            s.send(command + "\r")
            ok = s.read_until_count(marker, count, TIMEOUT)
            s.send(b"\x1a")
            # The prompt returns only once the job has stopped; `jobs` then
            # confirms it (a parallel scheduler stops without a notice).
            ok = ok and s.read_until(b"\xe2\x9d\xaf", timeout=TIMEOUT)
            if ok:
                s.clear()
                s.send("jobs\r")
                ok = s.read_until(b"Stopped")
            if not ok:
                bad.append(n)
            s.drain(0.2)
            s.clear()
            s.send("kill -9 %%\r")
            s.drain(0.3)
            s.send("\r")
            s.drain(0.2)
        check(label, not bad, f"rounds that did not stop: {bad}")

    race_rounds = int(os.environ.get("WSH_PTY_RACE_ROUNDS", "10"))
    early_ctrl_z_rounds(
        f"an immediate Ctrl-Z stops a foreground command ({race_rounds} rounds)",
        "/bin/sh -c 'echo ez-$((40 + 2)); read wait'", b"ez-42", 1, race_rounds)
    early_ctrl_z_rounds(
        f"an immediate Ctrl-Z stops a foreground pipeline ({race_rounds} rounds)",
        "/bin/sh -c 'echo ep-$((40 + 2)) >&2; read wait' | /bin/sh -c 'exec sleep 30'",
        b"ep-42", 1, race_rounds)
    early_ctrl_z_rounds(
        f"an immediate Ctrl-Z stops a foreground parallel ({race_rounds} rounds)",
        "parallel -j 1 '/bin/echo pz-$((40 + 2)); /bin/sleep 30'", b"pz-42", 1, race_rounds)

    # 11. rendering geometry: a wrapped line must keep the cursor inside the
    # terminal, and the prompt must land on the line right after the output.
    s.clear()
    s.send("for i in 1 2 3 4 5 6 {\n    echo marker\n}\r")
    s.drain(1.2)
    after = strip_ansi(s.buf).replace(b"\r", b"").split(b"}")[-1]
    nonempty = [l for l in after.split(b"\n") if l.strip()]
    check("block output renders six lines", after.count(b"marker\n") == 6,
          f"got {after.count(b'marker' + bytes([10]))}")
    check("prompt directly follows the block output",
          bool(nonempty) and b"\xe2\x9d\xaf" in nonempty[-1],
          repr(nonempty[-3:]))

    long_send = "echo " + "x" * 90
    s.clear()
    s.send(long_send)
    s.drain(0.6)
    moves = [int(m) for m in re.findall(rb"\x1b\[(\d+)C", s.buf)]
    check("wrapped input keeps cursor columns inside the terminal",
          bool(moves) and all(m < 80 for m in moves), f"columns sent: {moves[-4:]}")
    s.send(b"\x15")
    s.drain(0.2)

    # 11b. path feedback, theme colours and Alt-arrow word keys
    s.send("echo zzalpha zzbeta zzgamma\r")
    s.read_until(b"zzgamma", 3)
    s.drain(0.3)
    s.clear()
    s.send(b"echo src")
    s.drain(0.4)
    check("an existing path is underlined", b"\x1b[4msrc" in s.buf, repr(s.buf[-120:]))
    s.send(b"\x15")
    s.clear()
    s.send(b"echo no-such-wsh-path")
    s.drain(0.4)
    check("a missing path is not underlined", b"\x1b[4m" not in s.buf, repr(s.buf[-120:]))
    s.send(b"\x15")
    s.send('let color_command = "magenta"\r')
    s.drain(0.4)
    s.clear()
    s.send(b"echo")
    s.drain(0.4)
    check("color_command overrides the command colour", b"\x1b[35mecho" in s.buf, repr(s.buf[-120:]))
    s.send(b"\x15")
    for n, seq in enumerate((b"\x1b[1;3C", b"\x1b\x1b[C")):
        s.drain(0.2)
        s.clear()
        s.send(b"echo zzal")
        s.drain(0.3)
        s.send(seq)
        s.drain(0.3)
        s.send("\r")
        s.drain(0.4)
        out = strip_ansi(s.buf)
        check(f"Alt-Right accepts one word of the suggestion ({n})",
              b"\r\nzzalpha\r\n" in out, repr(out[-160:]))
    # 11b. `let python_venv = true` enters a project's virtualenv on the way
    # in and leaves it on the way out, as node_switch does for `.nvmrc`.
    venv_root = os.path.join(s.data_home.name, "pyproj")
    os.makedirs(os.path.join(venv_root, ".venv", "bin"))
    with open(os.path.join(venv_root, ".venv", "bin", "activate"), "w") as handle:
        handle.write("# a virtualenv\n")
    marker = os.path.join(venv_root, ".venv", "bin", "venvpython")
    with open(marker, "w") as handle:
        handle.write("#!/bin/sh\necho venv-python\n")
    os.chmod(marker, 0o755)

    s.clear()
    s.send("let python_venv = true\r")
    s.read_until(b"\xe2\x9d\xaf")
    s.clear()
    s.send(f"cd {venv_root}\r")
    s.read_until(b"\xe2\x9d\xaf")
    check("entering a project prints nothing about its virtualenv",
          b"wsh: venv" not in s.buf)
    s.clear()
    s.send("echo VENV=$VIRTUAL_ENV\r")
    check("VIRTUAL_ENV names the project's virtualenv",
          s.read_until(("VENV=" + venv_root + "/.venv").encode()))
    s.clear()
    s.send("echo WHICH=$(command -v venvpython)\r")
    check("the virtualenv's bin comes first on PATH",
          s.read_until(("WHICH=" + venv_root + "/.venv/bin/venvpython").encode()))

    s.clear()
    s.send(f"cd {os.getcwd()}\r")
    s.read_until(b"\xe2\x9d\xaf")
    # Outside the project again, `env` is what the shell would give a child:
    # no VIRTUAL_ENV and no virtualenv on PATH. The typed lines avoid `$`, so
    # the live completion list cannot add either name to the buffer.
    s.clear()
    s.send("env | grep VIRTUAL_ENV; echo ENV\"\"DONE\r")
    # The shell builds each marker from two quoted halves, so the echoed
    # command never contains it: only the command's output can match, and
    # the absence check below cannot run on the input alone.
    env_done = s.read_until(b"ENVDONE")
    unset = strip_ansi(s.buf).replace(b"\r", b"")
    check("leaving the project clears VIRTUAL_ENV",
          env_done and b"VIRTUAL_ENV=" not in unset,
          f"marker seen={env_done} " + repr(unset[-200:]))

    s.clear()
    s.send("command -v venvpython; echo PATH\"\"DONE\r")
    path_done = s.read_until(b"PATHDONE")
    path = strip_ansi(s.buf).replace(b"\r", b"")
    check("leaving the project takes its bin off PATH",
          path_done and b"venv/bin" not in path,
          f"marker seen={path_done} " + repr(path[-200:]))

    # `path add` makes the directory the user's own, so leaving keeps it.
    for line in (f"cd {venv_root}", f"path add {venv_root}/.venv/bin", f"cd {os.getcwd()}"):
        s.clear()
        s.send(line + "\r")
        s.read_until(b"\xe2\x9d\xaf")
    s.clear()
    s.send("command -v venvpython; echo KEPT\"\"DONE\r")
    kept_done = s.read_until(b"KEPTDONE")
    kept = strip_ansi(s.buf).replace(b"\r", b"")
    check("leaving the project keeps a bin that `path add` stored",
          kept_done and b".venv/bin/venvpython" in kept,
          f"marker seen={kept_done} " + repr(kept[-200:]))
    s.clear()
    s.send(f"path remove {venv_root}/.venv/bin\r")
    s.read_until(b"\xe2\x9d\xaf")

    # 11c. failure hints: a failing `cd` names the directory that does exist,
    # a failing command on a busy port names the process holding it, and a
    # command that worked says nothing at all.
    s.clear()
    s.send("cd srcc\r")
    suggested = s.read_until(b"hint: no directory srcc")
    plain = strip_ansi(s.buf)
    check("a failed cd suggests the sibling directory",
          suggested and b"did you mean src?" in plain, repr(plain[-300:]))
    # The next prompt is drawn after the hint, never before it.
    hint_at = -1
    deadline = time.time() + 4
    while time.time() < deadline:
        plain = strip_ansi(s.buf)
        hint_at = plain.find(b"hint: no directory srcc")
        if hint_at >= 0 and plain.find(b"\xe2\x9d\xaf", hint_at) > hint_at:
            break
        s.drain(0.1)
    error_at = plain.find(b"No such file or directory")
    check("the hint lands between the error and the next prompt",
          error_at >= 0 and hint_at > error_at and plain.find(b"\xe2\x9d\xaf", hint_at) > hint_at,
          repr(plain[-200:]))

    s.clear()
    s.send("echo fine\r")
    s.read_until(b"fine")
    s.drain(0.3)
    check("a command that worked prints no hint", b"hint:" not in strip_ansi(s.buf), repr(strip_ansi(s.buf)[-200:]))

    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(4)
    busy = listener.getsockname()[1]
    try:
        s.clear()
        s.send(f"false --port {busy}\r")
        held = s.read_until(b"hint: port " + str(busy).encode())
        plain = strip_ansi(s.buf)
        check("a failed command on a busy port names the holder",
              held and b"python" in plain.lower() and f"ports {busy} for details".encode() in plain,
              repr(plain[-300:]))
    finally:
        listener.close()

    s.send("let recovery_hints = false\r")
    s.drain(0.4)
    s.clear()
    s.send("cd srcc\r")
    s.read_until(b"No such file or directory")
    s.drain(0.6)
    check("recovery_hints = false silences the hint",
          b"hint:" not in strip_ansi(s.buf) and b"No such file" in strip_ansi(s.buf),
          repr(strip_ansi(s.buf)[-200:]))

    # 11b. a prompt wider than the terminal wraps: the cursor sits at the
    # wrapped column on the second row, whatever the working directory is.
    w = Session({"PS1": "W" * 100 + "> "})
    ok = w.read_until(b"> ")
    w.drain(0.6)
    check("wide prompt is drawn", ok, repr(w.buf[-200:]))
    wcols = re.findall(rb"\x1b\[(\d+)C", w.buf)
    check("wide prompt cursor column is the wrapped column",
          bool(wcols) and int(wcols[-1]) == 102 % TERM_COLS,
          f"sent {wcols[-1:]}, want {102 % TERM_COLS}")
    w.send("echo wide-ok\r")
    check("wide prompt still runs commands", w.read_until(b"wide-ok\r\n"))
    w.drain(0.4)
    rows = w.screen_lines()
    check("wide prompt wraps onto a second row",
          any(r.startswith("W" * 80) for r in rows) and any(r.startswith("WW") and r.endswith("> echo wide-ok") for r in rows),
          repr(rows[:6]))
    w.close()

    # 11z. job notices and marks follow bash: `[1]+  Stopped`, `[2]-  Terminated`,
    # and `Done` without a mark once a newer job is current.
    j = Session()
    j.read_until(b"\xe2\x9d\xaf")
    j.clear()
    j.send("sleep 10\r")
    j.wait_for_job_terminal()
    j.wait_for_program("sleep 10")
    j.send(b"\x1a")
    check("Ctrl-Z prints the Stopped notice in bash's layout",
          j.read_until(rb"\[1\]\+  Stopped {17}sleep 10", regex=True))
    j.clear()
    j.send("sleep 10 &\r")
    j.read_until(rb"\[2\] \d+", regex=True)
    j.read_until(b"\xe2\x9d\xaf")
    bg_pid = j.job_pid(2)
    j.clear()
    j.send("kill %2\r")
    j.drain(0.5)
    j.wait_pid_dead(bg_pid)
    j.send("jobs\r")
    check("a killed background job reports Terminated with the minus mark",
          j.read_until(rb"\[2\]-  Terminated {14}sleep 10", regex=True))
    check("the stopped job stays current in the jobs listing",
          j.read_until(rb"\[1\]\+  Stopped {17}sleep 10", regex=True))
    j.clear()
    j.send("kill -9 %1; sleep 0.2 &\r")
    j.read_until(b"\xe2\x9d\xaf")
    j.clear()
    j.drain(0.7)
    j.clear()
    j.send("sleep 7 &\r")
    check("a job that finished before the next one started prints Done with no mark",
          j.read_until(rb"\[\d+\]   Done {20}sleep 0\.2", regex=True))
    j.read_until(b"\xe2\x9d\xaf")
    j.clear()
    j.send("echo bg-out-$((6*7)) &\r")
    check("a background job's output is shown", j.read_until(b"bg-out-42"))
    j.close()

    # 11b. a job a signal killed is reported the way Bash reports it
    k = Session()
    k.read_until(b"\xe2\x9d\xaf")
    k.send("sleep 10 &\r")
    k.read_until(rb"\[1\] \d+", regex=True)
    k.read_until(b"\xe2\x9d\xaf")
    bg_pid = k.job_pid(1)
    k.clear()
    k.send("kill -9 %1\r")
    k.read_until(b"\xe2\x9d\xaf")
    k.wait_pid_dead(bg_pid)
    k.send("echo after\r")
    check("a background job killed by a signal is reported before the next prompt",
          k.read_until(rb"\[1\]\+ {2}Killed {18}sleep 10", regex=True))
    k.read_until(b"\xe2\x9d\xaf")
    k.clear()
    k.send('sh -c "kill -9 \\$\\$"\r')
    check("a foreground job killed by a signal prints a bare Killed", k.read_until(b"Killed"))
    k.read_until(b"\xe2\x9d\xaf")
    k.clear()
    k.send('sh -c "kill -15 \\$\\$"\r')
    check("a foreground job ended by SIGTERM prints a bare Terminated", k.read_until(b"Terminated"))
    k.close()

    # 11c. `set -b` reports a finished job at once, as Bash does: while the
    # editor waits for a key (then the prompt and the typed line come back
    # under the notice) and while a foreground command runs
    prompt_mark = b"\xe2\x9d\xaf"
    b = Session()

    def gate(name):
        """A fifo a `cat` job blocks on until `release` closes it, so a job
        ends when the test says, not after a delay."""
        path = os.path.join(b.data_home.name, name)
        os.mkfifo(path)
        return path

    def release(path, timeout=TIMEOUT):
        """Ends the `cat` reading `path`; waits (bounded) until it has opened it.
        Reads the terminal meanwhile: a shell that is still drawing stops when
        nobody does, and then never starts the `cat`."""
        deadline = time.time() + timeout
        # macOS never ends the reader when a writer was turned away before it
        # came, so there the `cat` must be running first.
        while MACOS and time.time() < deadline and not is_running(f"cat {path}"):
            b.drain(0.02, first=0.05)
        if MACOS:
            b.drain(0.2, first=0.2)
        while time.time() < deadline:
            try:
                writer = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
            except OSError:
                b.drain(0.02, first=0.05)
                continue
            # Nor does a reader still in `open` notice a writer that has gone.
            time.sleep(0.05 if MACOS else 0)
            os.close(writer)
            return True
        return False

    def wait_zombie(pid, timeout=TIMEOUT):
        """Waits until child `pid` has ended and is not yet reaped."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            state = process_state(pid)
            if state in (None, "Z"):
                return state == "Z"
            time.sleep(0.02)
        return False

    b.read_until(prompt_mark)
    b.send("set -b\r")
    b.read_until_count(prompt_mark, 2)
    b.clear()
    g1 = gate("g1")
    b.send(f"cat {g1} &\r")
    b.read_until(b"[1] ")
    b.read_until(prompt_mark)
    b.send("echo kept-line")
    b.drain(0.3)
    release(g1)
    done_bg = rb"\[1\]\+ {2}Done {20}cat "
    shown = b.read_until(done_bg, timeout=3, regex=True)
    b.drain(0.5)
    tail = b.buf[re.search(done_bg, b.buf).end():] if shown else b""
    check("set -b reports a finished job while the editor waits", shown, repr(b.buf[-300:]))
    lines = b.screen_lines()
    done_rows = [i for i, line in enumerate(lines) if "Done" in line]
    check("set -b redraws the prompt and the typed line under the notice",
          prompt_mark in tail and done_rows and lines[-1].endswith("echo kept-line")
          and done_rows[-1] < len(lines) - 1,
          repr(lines[-3:]))
    b.clear()
    b.send("\r")
    check("the line typed before the notice still runs", b.read_until(b"kept-line\r\n"))
    b.read_until(prompt_mark)
    b.clear()
    # The foreground command stays blocked until the notice has arrived, so
    # "fg-42" appearing first would mean the notice waited for it.
    g2, g3 = gate("g2"), gate("g3")
    b.send(f"cat {g2} & echo fg-start; cat {g3}; echo fg-$((6*7))\r")
    # Its output, not the echo of the typed line: the shell is still drawing
    # that, and stops when nobody reads the terminal.
    b.read_until(b"\nfg-start")
    release(g2)
    shown = b.read_until(rb"\[1\]\+ {2}Done {20}cat ", timeout=TIMEOUT, regex=True)
    check("set -b reports a finished job while a foreground command runs",
          shown and b"fg-42" not in b.buf, repr(b.buf[-300:]))
    release(g3)
    b.read_until(b"fg-42")
    b.read_until(prompt_mark)
    b.clear()
    # `true` ends while the shell reads, before `cat` is started.
    g3b = gate("g3b")
    b.send(f"/usr/bin/true & read -t 0.5 x < /dev/tty; cat {g3b}; echo late-$((6*7))\r")
    shown = b.read_until(rb"\[1\]\+ {2}Done {20}/usr/bin/true", timeout=TIMEOUT, regex=True)
    check("set -b reports a job that ended before the foreground command started",
          shown and b"late-42" not in b.buf, repr(b.buf[-300:]))
    release(g3b)
    b.read_until(b"late-42")
    b.read_until(prompt_mark)
    b.send("set +b\r")
    b.read_until(prompt_mark)
    b.clear()
    g4 = gate("g4")
    b.send(f"cat {g4} &\r")
    b.read_until(rb"\[1\] \d+", regex=True)
    pid = int(re.search(rb"\[1\] (\d+)", b.buf).group(1))
    release(g4)
    ended = wait_zombie(pid)
    b.drain(0.5)
    check("set +b waits for the next prompt again", ended and b"Done" not in b.buf, repr(b.buf[-300:]))
    b.send("\r")
    check("set +b reports the job at the next prompt", b.read_until(rb"\[1\]\+ {2}Done", regex=True))
    b.drain(0.5)
    b.clear()
    b.send("set -b; n=0; trap 'n=$((n+1))' CHLD\r")
    b.read_until(prompt_mark)
    b.clear()
    g5, g6 = gate("g5"), gate("g6")
    b.send(f"cat {g5} & cat {g6} &\r")
    b.read_until(prompt_mark)
    release(g5)
    b.read_until(rb"\[1\]- {2}Done", timeout=TIMEOUT, regex=True)
    release(g6)
    b.read_until(rb"\[2\]\+ {2}Done", timeout=TIMEOUT, regex=True)
    b.drain(0.5)
    b.clear()
    b.send("echo n=$n\r")
    check("a CHLD trap still runs once per child with set -b", b.read_until(b"n=2"), repr(b.buf[-200:]))
    b.read_until(prompt_mark)
    b.clear()
    g7, g8 = gate("g7"), gate("g8")
    b.send(f"cat {g7} & echo fg2-start; cat {g8}; echo m=$n\r")
    b.read_until(b"\nfg2-start")
    release(g7)
    b.read_until(rb"Done {20}cat ", timeout=TIMEOUT, regex=True)
    release(g8)
    check("a CHLD trap counts a job reported during a foreground wait", b.read_until(b"m=4"), repr(b.buf[-200:]))
    # Linux can turn off the ioctl that puts text on the input line.
    if MACOS:
        b.read_until(prompt_mark)
        b.clear()
        b.send("read -e -i preset x; echo got=$x-\r")
        b.drain(1)
        b.send("\r")
        check("read -i fills the line in", b.read_until(b"got=preset-"), repr(b.buf[-200:]))
    b.close()
    # 11b. terminal modes after a job stops or is killed, as Bash's
    # get_tty_state / set_tty_state: a raw-mode program that stops or dies
    # does not leave the next command's terminal raw, but modes a job set
    # before exiting normally stay.
    t = Session()
    t.read_until(b"\xe2\x9d\xaf")

    def settled():
        """Waits for the command-end mark and the prompt drawn after it."""
        return t.read_until(rb"\x1b\]133;D[\s\S]*\xe2\x9d\xaf", regex=True)

    def modes_at_next_command(tag):
        """(icanon, echo, opost) as `stty -a` in the next command reports
        them, or None when it printed nothing."""
        t.clear()
        t.send(f"stty -a; echo {tag}''_DONE\r")
        if not t.read_until(f"{tag}_DONE".encode()):
            return None
        settled()
        # Only the command's output: the echoed line has the word "echo".
        out = strip_ansi(t.buf.split(b"\x1b]133;C", 1)[-1]).decode(errors="replace")
        words = set(out.replace(";", " ").split())
        if "icanon" not in words and "-icanon" not in words:
            return None
        return ("icanon" in words, "echo" in words, "opost" in words)

    t.clear()
    t.send("sh -c 'stty raw -echo; kill -9 $$'\r")
    t.read_until(b"Killed")
    settled()
    seen = modes_at_next_command("KILLED")
    check("the terminal's modes are restored after a raw-mode job is killed",
          seen == (True, True, True), repr(seen))

    fg_modes = os.path.join(t.data_home.name, "fg-modes")
    t.clear()
    t.send(f"sh -c 'stty raw -echo; kill -STOP $$; stty -a > {fg_modes}'\r")
    t.read_until(b"Stopped")
    settled()
    seen = modes_at_next_command("STOPPED")
    check("the terminal's modes are restored after a raw-mode job stops",
          seen == (True, True, True), repr(seen))
    t.clear()
    t.send("fg; echo FG''_DONE\r")
    t.read_until(b"FG_DONE")
    settled()
    try:
        with open(fg_modes) as f:
            words = f.read().replace(";", " ").split()
    except OSError:
        words = []
    check("fg does not give a stopped job back its own modes, as Bash does",
          "icanon" in words and "echo" in words, repr(words[:40]))

    t.clear()
    t.send("sh -c 'stty -echo'\r")
    settled()
    seen = modes_at_next_command("NORMAL")
    check("modes a job sets before exiting normally are kept",
          seen == (True, False, True), repr(seen))

    t.clear()
    t.send("sh -c 'stty raw; kill -9 $$'\r")
    t.read_until(b"Killed")
    settled()
    seen = modes_at_next_command("KEPT")
    check("a killed job's terminal goes back to the modes the last normal exit left",
          seen == (True, False, True), repr(seen))
    t.close()

    # 12. exit
    s.clear()
    s.send("exit\r")
    s.drain(0.5)
    try:
        os.waitpid(s.pid, os.WNOHANG)
    except ChildProcessError:
        pass
    s.close()

    background_start_test()

    failed = [r for r in results if not r[1]]
    print(f"\n{len(results) - len(failed)}/{len(results)} interactive checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
