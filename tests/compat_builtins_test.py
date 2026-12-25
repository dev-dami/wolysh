#!/usr/bin/env python3
"""End-to-end checks that wsh builtins behave like their bash counterparts."""
import os
import pathlib
import pty
import re
import select
import shlex
import socket
import signal
import subprocess
import tempfile
import time
import unittest

from osinfo import MACOS


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"


def run_shell(command, **kwargs):
    kwargs.setdefault("cwd", ROOT)
    return subprocess.run(
        [str(SHELL), "--no-config", "-c", command],
        capture_output=True,
        timeout=10,
        check=False,
        **kwargs,
    )


def run_bash(command, **kwargs):
    kwargs.setdefault("cwd", ROOT)
    return subprocess.run(
        ["bash", "--norc", "--noprofile", "-c", command],
        capture_output=True,
        timeout=10,
        check=False,
        **kwargs,
    )


class Session:
    """A wsh instance on a pty, as in tests/pty_test.py."""

    def __init__(self):
        self.data_home = tempfile.TemporaryDirectory(prefix="wsh-builtins-pty-")
        env = dict(os.environ)
        env["TERM"] = "xterm-256color"
        env["XDG_CONFIG_HOME"] = os.path.join(self.data_home.name, "config")
        env["XDG_DATA_HOME"] = os.path.join(self.data_home.name, "data")
        os.makedirs(os.path.join(env["XDG_DATA_HOME"], "wsh"), exist_ok=True)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            # Start outside any repository so the prompt does no git lookups.
            os.chdir("/")
            os.execve(str(SHELL), ["wsh"], env)
            os._exit(127)
        self.buf = b""

    def read_until(self, needle, timeout=8.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if needle in strip_ansi(self.buf):
                return True
            ready, _, _ = select.select([self.fd], [], [], 0.2)
            if ready:
                try:
                    chunk = os.read(self.fd, 65536)
                except OSError:
                    return False
                if not chunk:
                    return False
                self.buf += chunk
        return needle in strip_ansi(self.buf)

    def send(self, data):
        os.write(self.fd, data if isinstance(data, bytes) else data.encode())

    def clear(self):
        self.buf = b""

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


def strip_ansi(data):
    # Terminal integration adds OSC title and prompt marks around output.
    data = re.sub(rb"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", b"", data)
    return re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", data)


PRINTF_CASES = [
    ["%-6s|%5s|\\n", "ab", "cd"],
    ["%05d|%-5d|%+d|% d|\\n", "42", "-7", "5", "6"],
    ["%x %X %o %#x %#o %u\\n", "255", "255", "8", "255", "8", "-1"],
    ["%.3s|%10.2f|%-10.3e|\\n", "abcdef", "3.14159", "1234.5"],
    ["%g %g %g %g %G\\n", "0.0001", "1e10", "100000", "1234567", "0.00001"],
    ["%*d|%-*d|%.*f\\n", "5", "42", "4", "7", "2", "3.14159"],
    ["%.0d|%.3d|%08.3d|\\n", "0", "7", "7"],
    ["%d %d %d\\n", "'A", '"B', "0x1f"],
    ["%d\\n", "abc"],
    ["%d\\n", "12abc"],
    ["%x %o\\n", "08", "0x"],
    ["%s %s\\n", "a", "b", "c"],
    ["%s\\n"],
    ["%b|\\n", "a\\tb", "c\\0101d", "e\\x41f"],
    ["x%by\\n", "stop\\cnow", "more"],
    ["\\101\\0101\\x41\\u00e9\\n"],
    ["%q\\n", "a b", "it's", "", "~a", "a~", "#a", "a#", "a,b", "*?[]", "{x}", "a\tb", "\x01"],
    ["%e %E %f %F\\n", "1.5", "-2.25e-5", "1e300", "inf"],
    ["%a %A %.3a\\n", "1", "0.1", "1.999999"],
    ["%.0f %.0f %.0f %.2f\\n", "0.5", "1.5", "2.5", "2.675"],
    ["%#g %#.3g %g %g\\n", "1", "1", "1e-5", "123456789"],
    ["%.17g %.20g %08.3f|%-8.2e|\\n", "0.1", "0.1", "-1.5", "-2.5"],
    ["%f\\n", "3.5abc"],
    ["%c%c|%5c|\\n", "hello", "w", "x"],
    ["%5%"],
    ["%z"],
    ["abc%"],
    ["-%s\\n", "x"],
]


class EnableTests(unittest.TestCase):
    def test_a_disabled_builtin_is_looked_up_as_a_program_until_enabled(self):
        for command in (
            "enable -n echo; type -t echo; echo hi; enable echo; type -t echo; echo ok",
            "enable -n test; type -t test; enable test; type -t test; test 1 -eq 1; echo $?",
            "enable -n echo; enable echo; enable -n nosuchbuiltin; echo $?",
        ):
            with self.subTest(command=command):
                ours = run_shell(command)
                theirs = run_bash(command)
                self.assertEqual(ours.stdout, theirs.stdout)
                self.assertEqual(ours.returncode, theirs.returncode)


class PrintfTests(unittest.TestCase):
    def test_printf_matches_bash(self):
        for case in PRINTF_CASES:
            command = "printf " + " ".join(shlex.quote(arg) for arg in case)
            if MACOS and "%a" in command:
                continue  # its C library starts the hexadecimal digits elsewhere
            with self.subTest(command=command):
                ours = run_shell(command)
                theirs = run_bash(command)
                self.assertEqual(ours.stdout, theirs.stdout)
                self.assertEqual(ours.returncode, theirs.returncode)
                self.assertEqual(bool(ours.stderr), bool(theirs.stderr))

    def test_out_of_range_number_matches_bash_5_3(self):
        # Recorded from bash 5.3; bash 5.2 prints the same value but exits 0.
        result = run_shell("printf '%d\\n' 99999999999999999999")
        self.assertEqual(result.stdout, b"9223372036854775807\n")
        self.assertEqual(result.stderr, b"wsh: printf: 99999999999999999999: Numerical result out of range\n")
        self.assertEqual(result.returncode, 1)

    def test_invalid_number_is_reported(self):
        result = run_shell("printf '%d\\n' abc")
        self.assertEqual(result.stdout, b"0\n")
        self.assertEqual(result.stderr, b"wsh: printf: abc: invalid number\n")
        self.assertEqual(result.returncode, 1)

    def test_time_conversion_matches_bash(self):
        command = ("printf '%(%F %T %a %b %e %j %z %Z)T|%(%s %U %W %V %G)T\\n' 0 0 1719835200 1719835200 "
                   "1705320000 1705320000 4102444800 4102444800; printf '[%20(%F)T][%-6(%y)T][%.4(%Y)T]\\n' 0 0 0")
        for tz in ("UTC", "Europe/London", "America/New_York", "AEST-10AEDT,M10.1.0,M4.1.0/3"):
            with self.subTest(tz=tz):
                env = dict(os.environ, TZ=tz, LC_ALL="C")
                result = run_shell(command, env=env)
                self.assertEqual(result.returncode, 0, result.stderr)
                # macOS's own localtime gets 1970 wrong where summer time
                # ran, so there these two are what Bash prints on Linux.
                expected = {
                    "Europe/London": b"1970-01-01 01:00:00 Thu Jan  1 001 +0100 BST|0 00 00 01 1970\n"
                    b"2024-07-01 13:00:00 Mon Jul  1 183 +0100 BST|1719835200 26 27 27 2024\n"
                    b"2024-01-15 12:00:00 Mon Jan 15 015 +0000 GMT|1705320000 02 03 03 2024\n"
                    b"2100-01-01 00:00:00 Fri Jan  1 001 +0000 GMT|4102444800 00 00 53 2099\n"
                    b"[          1970-01-01][70    ][1970]\n",
                    "AEST-10AEDT,M10.1.0,M4.1.0/3": b"1970-01-01 11:00:00 Thu Jan  1 001 +1100 AEDT|0 00 00 01 1970\n"
                    b"2024-07-01 22:00:00 Mon Jul  1 183 +1000 AEST|1719835200 26 27 27 2024\n"
                    b"2024-01-15 23:00:00 Mon Jan 15 015 +1100 AEDT|1705320000 02 03 03 2024\n"
                    b"2100-01-01 11:00:00 Fri Jan  1 001 +1100 AEDT|4102444800 00 00 53 2099\n"
                    b"[          1970-01-01][70    ][1970]\n",
                }.get(tz) if MACOS else None
                self.assertEqual(result.stdout, expected or run_bash(command, env=env).stdout)
        now = run_shell("printf '%(%s)T'")
        self.assertLess(abs(int(now.stdout) - int(time.time())), 5)

    def test_printf_v_assigns(self):
        result = run_shell("printf -v out '%s-%03d' x 7; echo \"[$out]\"")
        self.assertEqual(result.stdout, b"[x-007]\n")
        self.assertEqual(result.returncode, 0)


class ReadTests(unittest.TestCase):
    def assert_same(self, ours, theirs):
        wsh = run_shell(ours)
        bash = run_bash(theirs)
        self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)
        self.assertEqual(wsh.returncode, bash.returncode)

    def test_eof_status_and_partial_line(self):
        script = 'printf "abc" | { read x; echo "rc=$? x=[$x]"; }; printf "" | { read y; echo "rc=$? y=[$y]"; }'
        self.assert_same(script, script)

    def test_while_read_terminates(self):
        ours = ('printf "a\\nb" | { while true { read -r "line"; let st = "$?"; if st != 0 { break }; '
                'echo "got $line"; }; echo "last=[$line]"; }')
        theirs = 'printf "a\\nb" | { while read -r line; do echo "got $line"; done; echo "last=[$line]"; }'
        self.assert_same(ours, theirs)

    def test_posix_while_read_once_supported(self):
        script = 'printf "1\\n2\\n" | { n=0; while read -r "v"; do n=$((n + v)); done; echo "sum=$n"; }'
        check = subprocess.run([str(SHELL), "--no-config", "-n", "-c", script], capture_output=True, timeout=10)
        if check.returncode != 0:
            self.skipTest("POSIX while/do loops are not parsed by this build")
        self.assert_same(script, script)

    def test_ifs_prefix_assignment_splits(self):
        script = 'IFS=: read -r a b <<< "x:y"; echo "[$a] [$b]"; IFS=: read -r c d e <<< "1::3:"; echo "[$c] [$d] [$e]"'
        self.assert_same(script, script)

    def test_ifs_prefix_shadows_shell_variable(self):
        script = 'IFS=,; IFS=: read -r a b <<< "x:y"; echo "[$a] [$b] [$IFS]"'
        self.assert_same(script, script)

    def test_field_splitting_rules(self):
        # Names are quoted because wsh expands a bare word that names a variable.
        script = (
            'read "a" "b" <<< "  one two  three  "; echo "[$a] [$b]"; '
            'read "a" "b" <<< "x\\ y z"; echo "[$a] [$b]"; '
            'read -r "a" "b" <<< "x\\ y z"; echo "[$a] [$b]"; '
            'IFS=: read "a" "b" <<< "x:y:"; echo "[$a] [$b]"; '
            'IFS=: read "a" "b" <<< "x:y::"; echo "[$a] [$b]"; '
            'printf "  keep  \\n" | { read; echo "[$REPLY]"; }'
        )
        self.assert_same(script, script)

    def test_character_counts_and_delimiters(self):
        script = (
            'printf "abcdef" | { read -n 3 x; echo "rc=$? [$x]"; }; '
            'printf "ab\\ncdef" | { read -n 3 x; echo "rc=$? [$x]"; }; '
            'printf "ab\\ncdef" | { read -N 4 x; echo "rc=$? [$x]"; }; '
            'printf "ab" | { read -n 3 x; echo "rc=$? [$x]"; }; '
            'printf "a:b:c" | { read -d : x; read -d : y; echo "[$x] [$y]"; }; '
            'printf "a\\0b\\0" | { read -r -d "" x; echo "rc=$? [$x]"; }'
        )
        self.assert_same(script, script)

    def test_array_option_stores_a_list(self):
        ours = 'read -a "arr" <<< "a b  c"; printf "<%s>" "${arr[@]}"; echo'
        theirs = 'read -a arr <<< "a b  c"; printf "<%s>" "${arr[@]}"; echo'
        self.assert_same(ours, theirs)

    def test_timeout_reports_status_above_128(self):
        script = 'sleep 1 | { read -t 0.2 x; echo "rc=$?"; }'
        self.assert_same(script, script)

    def test_invalid_options_and_names(self):
        for script in ("read -z x <<< a", "read 1x <<< a", "read -n abc x <<< a", "read -t abc x <<< a", "read -u 9 x"):
            with self.subTest(script=script):
                wsh = run_shell(script)
                bash = run_bash(script)
                self.assertEqual(wsh.returncode, bash.returncode)
                self.assertTrue(wsh.stderr.startswith(b"wsh: read: "))


class GetoptsTests(unittest.TestCase):
    def test_getopts_loop_matches_bash(self):
        body_wsh = ('fn parse() { OPTIND=1; while true { getopts ":ab:c" "o" "$@"; let st = "$?"; '
                    'if st != 0 { break }; echo "o=$o arg=${OPTARG:-} ind=$OPTIND"; }; echo "end ind=$OPTIND"; }; ')
        body_bash = ('parse() { OPTIND=1; while getopts ":ab:c" o "$@"; do '
                     'echo "o=$o arg=${OPTARG:-} ind=$OPTIND"; done; echo "end ind=$OPTIND"; }; ')
        calls = "parse -a -b val -c rest; parse -ac -bval x; parse -x -b; parse -- -a; parse -a - b"
        wsh = run_shell(body_wsh + calls)
        bash = run_bash(body_bash + calls)
        self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)

    def test_diagnostics_without_silent_mode(self):
        wsh = run_shell('getopts "a:" "o" -x; echo "o=$o"; OPTIND=1; getopts "a:" "o" -a; echo "o=$o"')
        self.assertEqual(wsh.stdout, b"o=?\no=?\n")
        self.assertIn(b"illegal option -- x", wsh.stderr)
        self.assertIn(b"option requires an argument -- a", wsh.stderr)

    def test_usage_errors(self):
        self.assertEqual(run_shell("getopts").returncode, 2)
        self.assertEqual(run_shell("getopts ab 1x -a").returncode, 1)


class MapfileTests(unittest.TestCase):
    def test_mapfile_options_match_bash(self):
        cases = [
            ('mapfile -t "arr" <<< "a\nb\nc"; printf "<%s>" "${arr[@]}"; echo',
             'mapfile -t arr <<< "a\nb\nc"; printf "<%s>" "${arr[@]}"; echo'),
            ('printf "l1\\nl2\\nl3\\nl4\\n" | { mapfile -t -s 1 -n 2 "arr"; printf "<%s>" "${arr[@]}"; echo; }',
             'printf "l1\\nl2\\nl3\\nl4\\n" | { mapfile -t -s 1 -n 2 arr; printf "<%s>" "${arr[@]}"; echo; }'),
            ('printf "a:b:c" | { readarray -t -d : "arr"; printf "<%s>" "${arr[@]}"; echo; }',
             'printf "a:b:c" | { readarray -t -d : arr; printf "<%s>" "${arr[@]}"; echo; }'),
            ('mapfile <<< "m"; printf "<%s>" "$MAPFILE"; echo',
             'mapfile <<< "m"; printf "<%s>" "${MAPFILE[@]}"; echo'),
        ]
        for ours, theirs in cases:
            with self.subTest(script=theirs):
                wsh = run_shell(ours)
                bash = run_bash(theirs)
                self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)
                self.assertEqual(wsh.returncode, bash.returncode)

    def test_callback_runs_per_quantum(self):
        wsh = run_shell('fn cb() { echo "cb $1 [$2]" }; mapfile -t -C cb -c 1 "arr" <<< "u\nv"')
        self.assertEqual(wsh.stdout, b"cb 0 [u]\ncb 1 [v]\n")

    def test_invalid_arguments(self):
        for script in ("mapfile -t 1x <<< a", "mapfile -u 9 arr", "mapfile -n x arr <<< a"):
            with self.subTest(script=script):
                self.assertEqual(run_shell(script).returncode, run_bash(script).returncode)


class UlimitTests(unittest.TestCase):
    def test_open_files_matches_bash(self):
        for script in ("ulimit -n", "ulimit -Hn", "ulimit -S -n 256; ulimit -n", "ulimit -c -n", "ulimit -p"):
            with self.subTest(script=script):
                self.assertEqual(run_shell(script).stdout, run_bash(script).stdout)

    def test_errors(self):
        self.assertEqual(run_shell("ulimit -n abc").returncode, 1)
        self.assertEqual(run_shell("ulimit -z").returncode, 2)
        if MACOS:
            self.assertEqual(run_shell("ulimit -i").returncode, 2)
            self.assertIn(b"User defined signal 1", run_shell("sh -c 'kill -USR1 $$'; :").stderr)
        result = run_shell("ulimit -a")
        self.assertIn(b"open files                          (-n) ", result.stdout)
        self.assertEqual(result.stdout.count(b"\n"), 11 if MACOS else 17)


class TypeTests(unittest.TestCase):
    def test_type_t_matches_bash(self):
        names = "ll if then fi do done case '[[' '{' '!' time in echo cd ls definitely-missing-xyz"
        wsh = run_shell(f"shopt -s expand_aliases; alias ll='ls -l'; fn f() {{ echo hi }}; type -t f {names}; echo rc=$?")
        bash = run_bash(f"shopt -s expand_aliases; alias ll='ls -l'; f() {{ echo hi; }}; type -t f {names}; echo rc=$?")
        self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)

    def test_type_and_command_forms(self):
        for script in ("type -p ls echo; echo rc=$?", "type -P echo", "type ls if echo",
                       "command -v ls if echo missing-xyz; echo rc=$?", "command -V echo",
                       "PATH=/nonexistent command -pv sh", "type -x ls; echo rc=$?"):
            with self.subTest(script=script):
                wsh = run_shell(script)
                bash = run_bash(script)
                self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)

    def test_command_p_uses_the_standard_path(self):
        result = run_shell("PATH=/nonexistent command -p sh -c 'echo ran'")
        self.assertEqual(result.stdout, b"ran\n")


class MiscBuiltinTests(unittest.TestCase):
    def test_help(self):
        listing = run_shell("help")
        self.assertEqual(listing.returncode, 0)
        self.assertIn(b"read", listing.stdout)
        self.assertIn(b"language overview", listing.stdout)
        one = run_shell("help getopts")
        self.assertEqual(one.stdout.splitlines()[0], b"getopts: getopts optstring name [arg ...]")
        missing = run_shell("help definitely-missing")
        self.assertEqual(missing.returncode, 1)
        self.assertIn(b"no help topics match", missing.stderr)

    def test_hash_is_truthful(self):
        result = run_shell("hash; hash -r; hash sh; echo rc=$?; hash -t sh; hash missing-xyz; echo rc=$?")
        self.assertEqual(result.stdout.splitlines()[0], b"hash: hash table empty")
        self.assertIn(b"rc=0", result.stdout)
        self.assertIn(b"rc=1", result.stdout)
        self.assertNotEqual(run_shell("hash -p /bin/sh x").returncode, 0)

    def test_umask_forms_match_bash(self):
        script = ("umask 022; umask; umask -S; umask -p; umask -p -S; umask u=rwx,g=rx,o=; umask; "
                  "umask g+w; umask; umask o-x,a+r; umask; umask -S 077; umask 999; echo rc=$?")
        wsh = run_shell(script)
        bash = run_bash(script)
        self.assertEqual(wsh.stdout, bash.stdout)

    def test_times_and_logout(self):
        self.assertRegex(run_shell("times").stdout, rb"^\d+m\d+\.\d{3}s \d+m\d+\.\d{3}s\n\d+m\d+\.\d{3}s \d+m\d+\.\d{3}s\n$")
        result = run_shell("logout; echo rc=$?")
        self.assertEqual(result.stdout, b"rc=1\n")
        self.assertIn(b"not login shell", result.stderr)
        login = subprocess.run([str(SHELL), "--no-config", "-l", "-c", "logout 3; echo unreachable"],
                               capture_output=True, timeout=10)
        self.assertEqual(login.returncode, 3)
        self.assertEqual(login.stdout, b"")

    def test_export_readonly_alias_listings(self):
        # Names are quoted because wsh expands a bare word that names a variable.
        script = ("export WSH_COMPAT_X='a\"b$c'; export -p | grep 'WSH_COMPAT'; "
                  "export -n WSH_COMPAT_X; echo \"[$WSH_COMPAT_X]\"; export -p | grep -c 'WSH_COMPAT'; "
                  "readonly WSH_RO=1; readonly -p | grep 'WSH_RO'; "
                  "alias b1=ls a1=\"echo it's\"; alias -p; unalias -a; alias -p; unalias missing; echo rc=$?")
        wsh = run_shell(script)
        bash = run_bash(script)
        self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)

    def test_directory_stack_matches_bash(self):
        script = ("cd /tmp; pushd /usr; pushd /; dirs; dirs -v; dirs -p; dirs +1; dirs -0; "
                  "pushd +2; popd +1; popd; pwd; popd; echo rc=$?; pushd; echo rc=$?; dirs -c; dirs")
        wsh = run_shell(script)
        bash = run_bash(script)
        self.assertEqual(wsh.stdout, bash.stdout, wsh.stderr)

    def test_jobs_and_disown(self):
        result = run_shell("sleep 5 > /dev/null & sleep 6 > /dev/null & jobs -p | wc -l; jobs -r %1; disown %1; jobs; "
                           "disown -h %2; jobs -l %2 | wc -l; kill %2; disown -a; jobs; disown %9; echo rc=$?")
        lines = result.stdout.decode().splitlines()
        self.assertEqual(lines[0].strip(), "2")
        self.assertRegex(lines[1], r"^\[1\]-  Running +sleep 5")
        self.assertRegex(lines[2], r"^\[2\]\+  Running +sleep 6")
        self.assertEqual(lines[3].strip(), "1")
        self.assertEqual(lines[4], "rc=1")
        self.assertIn(b"%9: no such job", result.stderr)


class PortsTests(unittest.TestCase):
    """`ports` names a listener this test starts on a port the kernel picks."""

    def setUp(self):
        self.listener = socket.socket()
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.port = self.listener.getsockname()[1]

    def tearDown(self):
        self.listener.close()

    def test_a_listening_socket_is_named(self):
        result = run_shell(f"ports {self.port}")
        self.assertEqual(result.returncode, 0, result.stderr)
        fields = result.stdout.decode().split()
        self.assertEqual(fields[0], str(self.port))
        self.assertEqual(fields[1], str(os.getpid()))
        self.assertIn("python", fields[2].lower())

    def test_the_listing_holds_every_listener(self):
        result = run_shell("ports")
        self.assertEqual(result.returncode, 0, result.stderr)
        ports = [int(line.split()[0]) for line in result.stdout.decode().splitlines()]
        self.assertIn(self.port, ports)
        self.assertEqual(ports, sorted(ports))

    def test_a_free_port_exits_one(self):
        spare = socket.socket()
        spare.bind(("127.0.0.1", 0))
        free = spare.getsockname()[1]
        spare.close()
        result = run_shell(f"ports {free}")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, b"")

    def test_a_bad_port_is_a_usage_error(self):
        result = run_shell("ports http")
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"not a port", result.stderr)


class InteractiveReadTests(unittest.TestCase):
    def setUp(self):
        self.session = Session()
        self.assertTrue(self.session.read_until(b"\xe2\x9d\xaf"), "the shell never drew a prompt")

    def tearDown(self):
        self.session.close()

    # The read prompt also appears in the echoed command line, so wait for it
    # at the start of a fresh line: typing earlier would race the editor.
    def test_silent_read_does_not_echo(self):
        s = self.session
        s.clear()
        s.send('read -s -p "pw: " "pw"; echo "got=$pw"\r')
        self.assertTrue(s.read_until(b"\npw: "), strip_ansi(s.buf))
        s.clear()
        s.send("hunter2\r")
        self.assertTrue(s.read_until(b"got=hunter2"), strip_ansi(s.buf))
        self.assertNotIn(b"hunter2", strip_ansi(s.buf).replace(b"got=hunter2", b""))

    def test_single_character_read_returns_without_enter(self):
        s = self.session
        s.clear()
        s.send('read -n 1 -p "key? " "key"; echo "|key=$key"\r')
        self.assertTrue(s.read_until(b"\nkey? "), strip_ansi(s.buf))
        s.send("x")
        self.assertTrue(s.read_until(b"|key=x"), strip_ansi(s.buf))

class AbbrTests(unittest.TestCase):
    def test_add_list_query_and_erase(self):
        script = (
            "abbr -a gco git checkout; abbr gp git push; abbr -a q \"it's ok\"; "
            "abbr -l; abbr -q gco; echo q=$?; abbr -q nope; echo q=$?; "
            "abbr -e gco; echo e=$?; abbr -q gco; echo q=$?; abbr -e gco 2>/dev/null; echo e=$?"
        )
        out = run_shell(script).stdout.decode()
        self.assertEqual(
            out,
            "abbr -a -- gco 'git checkout'\nabbr -a -- gp 'git push'\nabbr -a -- q 'it'\\''s ok'\n"
            "q=0\nq=1\ne=0\nq=1\ne=1\n",
        )

    def test_list_output_can_be_run_again(self):
        script = "abbr -a a 'x y'; abbr --show > /tmp/wsh-abbr-$$; abbr -e a; . /tmp/wsh-abbr-$$; rm /tmp/wsh-abbr-$$; abbr"
        self.assertEqual(run_shell(script).stdout.decode(), "abbr -a -- a 'x y'\n")

    def test_list_replays_option_like_and_glob_names(self):
        script = (
            "abbr -a -- -g 'git status'; abbr -a -- 'a*b' 'x y'; abbr -a -- 'q?' z; "
            "abbr > /tmp/wsh-abbr1-$$; eval \"$(cat /tmp/wsh-abbr1-$$)\"; "
            "abbr > /tmp/wsh-abbr2-$$; cmp /tmp/wsh-abbr1-$$ /tmp/wsh-abbr2-$$ && echo same; "
            "cat /tmp/wsh-abbr2-$$; rm /tmp/wsh-abbr1-$$ /tmp/wsh-abbr2-$$"
        )
        out = run_shell(script).stdout.decode()
        self.assertEqual(
            out,
            "same\nabbr -a -- -g 'git status'\nabbr -a -- 'a*b' 'x y'\nabbr -a -- 'q?' z\n",
        )

    def test_nothing_expands_outside_the_editor(self):
        result = run_shell("abbr -a gco echo expanded; gco hi")
        self.assertEqual(result.returncode, 127)
        self.assertEqual(result.stdout, b"")

    def test_bad_usage(self):
        self.assertEqual(run_shell("abbr -a onlyname").returncode, 2)
        self.assertEqual(run_shell("abbr --bogus").returncode, 2)


class HistoryWriteTests(unittest.TestCase):
    def test_history_w_bare_filename(self):
        script = "history -s x; history -w backup; cat backup"
        with tempfile.TemporaryDirectory() as bash_dir, tempfile.TemporaryDirectory() as wsh_dir:
            b = run_bash(script, cwd=bash_dir)
            w = run_shell(script, cwd=wsh_dir)
            self.assertTrue(os.path.exists(os.path.join(wsh_dir, "backup")), w.stderr)
            self.assertEqual(w.returncode, b.returncode, w.stderr)
            # wsh keeps its own history file format; the command is the last
            # tab-separated field of the entry line.
            self.assertEqual(w.stdout.strip().splitlines()[-1].split(b"\t")[-1], b.stdout.strip())


if __name__ == "__main__":
    unittest.main()
