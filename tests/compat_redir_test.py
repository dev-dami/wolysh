#!/usr/bin/env python3
"""Redirections, process substitution, quoting, tilde and globbing, checked
against bash wherever both shells accept the same script."""
import os
import pathlib
import pty
import re
import select
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

from osinfo import BASH_IS_REFERENCE, MACOS


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"
BASH = shutil.which("bash")
# wsh enables these by default; bash needs them switched on first, on a line
# of their own so the extended patterns parse.
BASH_PRELUDE = "shopt -s globstar extglob\n"


def run_shell(command, cwd=ROOT, env=None):
    return subprocess.run(
        [str(SHELL), "--no-config", "-c", command],
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=10,
        check=False,
    )


def run_bash(command, cwd, env=None):
    return subprocess.run(
        [BASH, "--norc", "--noprofile", "-c", BASH_PRELUDE + command],
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=10,
        check=False,
    )


def normalize_errors(stderr):
    """bash prefixes errors with `bash: line N:`; wsh says `wsh:`."""
    return re.sub(rb"(?m)^(?:/\S*/)?bash: line \d+: ", b"wsh: ", stderr)


def shell_env(**extra):
    env = dict(os.environ)
    env["LC_ALL"] = "C"
    env.update(extra)
    return env


def wsh_supports(command):
    return run_shell(command).returncode == 0


class Tree:
    """A scratch directory with a small file tree for glob checks."""

    def __init__(self):
        self.temp = tempfile.TemporaryDirectory(prefix="wsh-redir-")
        self.path = pathlib.Path(self.temp.name)
        for directory in ["a/b/c", "a-b", "d", ".hid/x"]:
            (self.path / directory).mkdir(parents=True)
        for name in ["a/x.zig", "a/b/y.zig", "a/b/c/z.zig", "a-b/q.zig", "top.zig",
                     ".hid/x/h.zig", ".dot.zig", "B.zig"]:
            (self.path / name).write_text("")
        (self.path / "link").symlink_to("a")

    def cleanup(self):
        self.temp.cleanup()


@unittest.skipIf(BASH is None, "bash is required for the comparisons")
class RedirectCompatibilityTests(unittest.TestCase):
    def setUp(self):
        self.tree = Tree()
        self.env = shell_env(HOME="/home/wsh-test", OLDPWD="/var")

    def tearDown(self):
        self.tree.cleanup()

    def same_as_bash(self, script, check_stderr=True):
        """Runs `script` in fresh copies of the tree under both shells."""
        if MACOS and "/proc/" in script:
            self.skipTest("needs /proc")
        results = []
        for runner in (run_bash, lambda c, cwd, env: run_shell(c, cwd=cwd, env=env)):
            tree = Tree()
            try:
                results.append(runner(script, tree.path, self.env))
            finally:
                tree.cleanup()
        bash, wsh = results
        self.assertEqual(wsh.stdout.decode(), bash.stdout.decode(), f"stdout differs for: {script}")
        if check_stderr and not BASH_IS_REFERENCE:
            self.assertEqual(bool(wsh.stderr), bool(bash.stderr), f"stderr differs for: {script}")
        elif check_stderr:
            self.assertEqual(wsh.stderr.decode(), normalize_errors(bash.stderr).decode(), f"stderr differs for: {script}")
        self.assertEqual(wsh.returncode, bash.returncode, f"status differs for: {script}")
        return wsh

    # --- /dev/stdin and friends follow the shell's own descriptors -------------

    def test_dev_stdin_in_a_function_reads_the_function_redirection(self):
        self.same_as_bash("echo hello > f\nf(){ cat </dev/stdin; }\nf <f\n")

    def test_dev_stdin_in_a_background_job_inside_a_function(self):
        self.same_as_bash("echo hello > f\ng(){ cat </dev/stdin & wait; }\ng <f\n")

    def test_dev_stdin_in_group_subshell_and_builtin(self):
        self.same_as_bash(
            "echo hello > f\n{ cat </dev/stdin; } <f\n( cat </dev/stdin ) <f\n"
            "k(){ read x </dev/stdin; echo got=$x; }\nk <f\n"
        )

    def test_dev_fd_names_a_numbered_descriptor(self):
        self.same_as_bash("echo hello > f\ncat 3<f </dev/fd/3\nm(){ cat </dev/fd/0; }\nm <f\n")

    def test_dev_stdout_and_stderr_in_a_function(self):
        self.same_as_bash(
            "w(){ echo out >/dev/stdout; echo err >/dev/stderr; echo e2 2>/dev/stdout >&2; }\n"
            "w >o 2>e\ncat o; echo --; cat e\n"
            "v(){ echo both 2>/dev/stdout >&2; }\nv 2>&1 >/dev/null | cat\n"
        )

    def test_dev_fd_in_a_pipeline_stage_follows_the_pipe(self):
        self.same_as_bash("/bin/echo x 3>&1 >/dev/fd/3 | wc -c\n/bin/echo y 3>&1 >/dev/stdout | wc -c\n")

    def test_dev_fd_of_a_descriptor_closed_by_the_command_fails(self):
        self.same_as_bash("exec 3>f\n/bin/echo hi 3>&- 1>/dev/fd/3\necho rc=$?\ncat f\n")

    def test_dev_fd_closed_while_a_temporary_holds_its_number_fails(self):
        # `>f` puts a shell temporary at the free fd 64; `{v}>&-` closes 64 for
        # the command, so /dev/fd/64 must not reach that temporary.
        self.same_as_bash(
            "v=64\n/bin/echo marker >f {v}>&- >/dev/fd/64\necho rc=$?\ncat f\n"
            "echo builtin >g {v}>&- >/dev/fd/64\necho rc=$?\ncat g\n"
            "/bin/echo again >h {v}>&- 64>h2 >/dev/fd/64\necho rc=$?\ncat h h2\n"
        )

    def test_dev_stdout_on_the_shells_own_file_truncates_as_bash_does(self):
        # Bash opens /dev/stdout by path with O_TRUNC, so it truncates a regular
        # file the shell's stdout points at, in a stage, a function or a group.
        # wsh must do exactly the same, no more and no less.
        for body in (
            "echo a; echo b | cat >/dev/stdout; echo c",
            "echo a; echo b | cat >/dev/fd/1; echo c",
            "f(){ echo b >/dev/stdout; }; echo a; f; echo c",
            "echo a; echo b >/dev/stdout; echo c",
            "echo a; exec >/dev/stdout; echo b",
        ):
            with self.subTest(body=body):
                self.same_as_bash("{ " + body + "\n} > o\ncat o | od -c\n")

    def test_dev_stdout_append_and_noclobber_keep_the_shells_own_file(self):
        for body in (
            "echo a; echo b | cat >>/dev/stdout; echo c",
            "set -C; echo a; echo b | cat >/dev/stdout; echo c",
            "echo a; echo b | cat 2>/dev/null >/dev/stdout >/dev/null; echo c",
        ):
            with self.subTest(body=body):
                self.same_as_bash("{ " + body + "\n} > o\ncat o | od -c\n")

    def test_noclobber_error_names_the_path_as_written(self):
        self.same_as_bash("echo old >f\n{ set -C; echo a >/dev/stdout; echo rc=$?; } >f\ncat f\n")

    def test_named_descriptor_sees_the_commands_own_descriptors(self):
        self.same_as_bash("true 4>f {v}>&4\necho rc=$?\ntrue 4>f {w}>/dev/fd/4\necho rc=$?\n")

    def test_failed_redirection_after_a_named_descriptor_leaks_no_fd(self):
        script = (
            "n(){ c=0; for f in /dev/fd/*; do case ${f##*/} in 1[0-9]) c=$((c+1));; esac; done; echo $c; }\n"
            "before=$(n); exec 19</dev/null; echo sees=$(( $(n) - before )); exec 19<&-\n"
            "for i in 1 2 3; do\n"
            "  /usr/bin/true {v}>/dev/null </nonexistent 2>/dev/null\n"
            "  : {w}>/dev/null </nonexistent 2>/dev/null\n"
            "  /usr/bin/true {x}>/dev/null 3>/dev/null </nonexistent 2>/dev/null\n"
            "done\n"
            "echo grew=$(( $(n) - before ))\n"
            "echo \"[${v-unset}]\"\n"
        )
        result = run_shell(script)
        self.assertIn(b"sees=1\n", result.stdout, result.stderr)
        self.assertIn(b"grew=0\n", result.stdout, result.stderr)
        # Bash drops the variable for an external command.
        self.assertIn(b"[unset]", result.stdout)

    def test_dev_stdout_in_a_piped_stage_leaves_the_shells_file_alone(self):
        # The stage's fd 1 is the pipe, so Bash truncates nothing the shell's
        # own stdout points at.
        self.same_as_bash(
            "{ echo start; echo a >/dev/fd/1 | cat >/dev/null; /bin/echo b >/dev/stdout | cat >/dev/null\n"
            "echo c 2>/dev/stdout >/dev/null | cat >/dev/null; } >o\ncat o | od -c\n"
        )

    def test_dev_fd_a_stage_cannot_open_fails_the_stage(self):
        self.same_as_bash("{ echo s; true | /bin/echo e >/dev/fd/9; echo rc=$?; } >o\ncat o\necho hi | cat >/dev/fd/7\necho rc=$?\n")

    def test_named_move_closes_the_source_descriptor(self):
        self.same_as_bash(
            "/bin/sh -c 'echo hi >&4' 4>f {v}>&4-\necho rc=$?\ncat f\n"
            "echo in >f\n/bin/sh -c 'cat <&4' 4<f {v}<&4-\necho rc=$?\n"
            "exec 5>g\n: {v}>&5-\necho kept >&5\ncat g\n"
            "fn(){ echo fn >&6; }\nexec 6>g\nfn {v}>&6- 2>/dev/null\necho rc=$?\n"
            "exec 4>g\nexec {u}>&4-\necho x >&4\necho rc=$?\n"
            "true 4>f {v}>&4\n/bin/sh -c 'echo dup >&4' 4>f {v}>&4\ncat f\n"
        )

    def test_later_named_redirections_keep_earlier_descriptors(self):
        # `{w}>&-` and `{v}>wb` run left to right: /dev/fd/$w and 4>&3 already
        # named what those descriptors held, as in Bash.
        self.same_as_bash(
            "exec {w}>wa\n/bin/echo X >/dev/fd/$w {w}>&- {v}>wb\necho wa:; cat wa; echo wb:; cat wb\n"
            "exec 3>x\n/bin/sh -c 'echo Y >&4' 4>&3 {v}>&3-\necho rc=$?\ncat x\n"
            "exec 3>y\n/bin/echo Z 4>&3 >/dev/fd/4 {v}>&3- | cat\ncat y\n"
        )

    def test_named_close_under_a_command_leaves_the_shells_descriptor(self):
        # `{v}>&-` closes the descriptor for that command only; `exec {v}>&-`
        # is what closes the shell's own.
        self.same_as_bash(
            "exec {v}>f\necho \"v=$v\"\n/bin/ls /proc/self/fd {v}>&- | tr '\\n' ' '; echo\n"
            "echo kept >&$v\ncat f\n"
            "echo hi | { /bin/ls /proc/self/fd {v}>&- | tr '\\n' ' '; }; echo\n"
            "echo more >&$v\ncat f\n"
            "exec {v}>&-\n[ -e /proc/self/fd/$v ]; echo rc=$?\n"
        )

    def test_named_close_of_an_unopened_descriptor_leaves_later_files_alone(self):
        # Closing a descriptor nobody opened does nothing, as in Bash; the
        # command's own file may sit on that number while the shell sets up.
        self.same_as_bash(
            "v=64\n/bin/echo ext {v}>&- >f\necho rc=$?; cat f\n"
            "echo builtin {v}>&- >g\necho rc=$?; cat g\n"
        )

    def test_named_close_of_a_standard_descriptor_closes_it_in_the_child(self):
        self.same_as_bash(
            "v=0\n/bin/sh -c '[ -e /proc/self/fd/0 ]; echo exists=$?' {v}<&-\n"
            "/bin/sh -c '[ -e /proc/self/fd/0 ]; echo exists=$?' <&-\n"
            "v=2\n/bin/sh -c '[ -e /proc/self/fd/2 ]; echo exists=$?' {v}>&-\n"
            "cat <&-; echo rc=$?\n"
        )

    def test_read_from_a_closed_descriptor_reports_a_read_error(self):
        # `read` asks whether its input is a terminal; that must not trip over
        # EBADF. Bash prints the strerror text and returns 1.
        self.same_as_bash(
            "read x <&-; echo rc=$?\n"
            "read -s x <&-; echo rc=$?\n"
            "read -n1 x <&-; echo rc=$?\n"
            "read x < /; echo rc=$?\n"
            "[ -t 0 ] <&-; echo t=$?\n"
        )

    def test_later_named_descriptor_reuses_one_the_command_closed(self):
        # `{w}` gets the lowest number free as the command sees it, so the
        # descriptor `{v}>&-` just closed; the shell's own `v` is back after.
        self.same_as_bash(
            "exec {v}>f\n{ echo group >&$v; } {v}>&- {w}>g\necho \"v=$v w=$w\"\n"
            "/bin/sh -c 'basename \"$(readlink /proc/self/fd/10)\"' {v}>&- {w}>h\n"
            "echo after >&$v\necho f:; cat f; echo g:; cat g\n"
        )

    def test_named_descriptor_on_an_external_command_does_not_leak(self):
        # Bash opens `{v}` in the forked child, so the shell keeps neither the
        # descriptor nor the variable.
        self.same_as_bash(
            "for i in 1 2 3; do /usr/bin/true {v}>/dev/null; done\n"
            "ls /proc/$$/fd | grep -c '^1[0-9]$'\n"
            "/usr/bin/true {v}>/dev/null; echo \"v=[$v]\"\n"
            "/usr/bin/true {v}>/dev/null | cat; echo \"v=[$v]\"\n"
            "v=5; /usr/bin/true {v}>/dev/null; echo \"v=$v\"\n"
            "/bin/sh -c 'echo hi >&4' 4>f {w}>&4-\n/usr/bin/true {x}>/dev/null; echo \"x=$x\"\n"
            "ls /proc/$$/fd | grep -c '^1[0-9]$'\n"
        )

    def test_named_descriptor_release_keeps_what_the_last_pipe_stage_assigned(self):
        self.same_as_bash(
            "shopt -s lastpipe\nv=old\n/bin/echo new {v}>/dev/null | read v\necho \"v=$v\"\n"
        )

    def test_named_descriptor_with_a_prefix_assignment_restores_the_variable(self):
        self.same_as_bash(
            "v=old; v=tmp /usr/bin/true {v}>/dev/null; echo \"v=$v\"\n"
            "v=7; v=tmp /usr/bin/true {v}>/dev/null; echo \"v=$v\"; { echo x >&$v; } 2>/dev/null; echo rc=$?\n"
            "v=old; v=tmp /usr/bin/true {v}>/dev/null | cat; echo \"v=$v\"\n"
            "v=old; v=tmp /usr/bin/true {v}>/dev/null &\nwait; echo \"v=$v\"\n"
        )

    def test_named_descriptor_release_restores_an_array(self):
        self.same_as_bash(
            "v=(a b c); /usr/bin/true {v}>/dev/null; echo \"${v[@]}\"; declare -p v\n"
            "declare -A m=([k]=1); /usr/bin/true {m}>/dev/null; declare -p m\n"
            "v=(a b c); /usr/bin/true {v}>/dev/null | cat; declare -p v\n"
        )

    def test_named_special_path_in_a_forked_stage_reads_the_stage_input(self):
        self.same_as_bash(
            "echo hi | { cat <&$v; } {v}</dev/stdin\n"
            "echo hi | { /bin/cat <&$v; } {v}<&0\n"
            "echo hi | { cat; } {v}</dev/stdin\n"
            "echo out | { echo piped >&$v; } {v}>/dev/stdout | cat\n"
        )

    def test_copy_of_a_named_descriptor_in_a_forked_stage_follows_the_stage(self):
        # `3<&$v` and `/dev/fd/$v` name `v`'s descriptor as the child wires
        # it, so they read the pipe rather than the shell's input.
        self.same_as_bash(
            "echo hi | { cat <&3; echo rc=$?; } {v}<&0 3<&$v\n"
            "echo hi | { /bin/cat <&3; } {v}</dev/stdin 3<&$v\n"
            "f() { cat <&3; echo rc=$?; }\n"
            "echo hi | f {v}<&0 3<&$v\n"
            "echo hi | ( cat <&3; echo rc=$? ) {v}<&0 3<&$v\n"
            "echo hi | { cat </dev/fd/$v; } {v}<&0\n"
            "echo hi | { cat <&3; echo rc=$?; } {v}<&0 3<&$v {v}<&-\n"
            "echo hi | cat <&3 {v}<&0 3<&$v 2>/dev/null; echo rc=$?\n"
            "echo hi | /bin/cat <&3 {v}<&0 3<&$v 2>/dev/null; echo rc=$?\n"
            "{ cat <&3; echo rc=$?; } {v}<&0 3<&$v <<<here\n"
        )

    def test_named_descriptor_stays_for_builtins_and_exec(self):
        self.same_as_bash(
            ": {v}>f; echo $v; ls /proc/$$/fd | grep -c '^1[0-9]$'\n"
            "{ echo g; } {w}>/dev/null; echo $w\n"
            "exec {e}>f2; echo $e; echo hi >&$e; cat f2\n"
            "ls /proc/$$/fd | grep -c '^1[0-9]$'\n"
        )

    # --- exec ----------------------------------------------------------------

    def test_exec_keeps_a_numbered_descriptor_open(self):
        self.same_as_bash(
            "exec 3>out; echo builtin >&3; /bin/sh -c 'echo child >&3'; exec 3>&-\n"
            "cat out\necho gone >&3\necho status=$?\n"
        )

    def test_exec_redirects_the_shells_own_output(self):
        result = run_shell("exec >log 2>&1; echo one; ls /nonexistent-wsh-path; echo two >&2", cwd=self.tree.path)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")
        log = (self.tree.path / "log").read_text()
        self.assertTrue(log.startswith("one\nls: "), log)
        self.assertTrue(log.endswith("two\n"), log)

    def test_exec_replaces_standard_input(self):
        self.same_as_bash("printf 'a\\nb\\n' > in\nexec <in\nread x\necho got $x\ncat\n")

    def test_exec_read_write_descriptor(self):
        self.same_as_bash("echo data > f\nexec 4<>f\ncat <&4\nexec 4>&-\necho more >> f\ncat f\n")

    def test_exec_with_a_command_applies_redirects_first(self):
        result = run_shell("exec /bin/echo replaced > out; echo never", cwd=self.tree.path)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertEqual((self.tree.path / "out").read_text(), "replaced\n")

    def test_exec_rejects_unsupported_options(self):
        result = run_shell("exec -a name /usr/bin/true")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stderr, b"wsh: exec: -a: unsupported option\n")

    def test_named_descriptor(self):
        self.same_as_bash("exec {fd}>f\necho $fd\necho via >&$fd\nexec {fd}>&-\ncat f\n")
        # bash names the unexpanded word; wsh names the descriptor.
        result = run_shell("exec {fd}>f; exec {fd}>&-; echo again >&$fd; echo status=$?", cwd=self.tree.path)
        self.assertEqual(result.stdout, b"status=1\n")
        self.assertEqual(result.stderr, b"wsh: 10: Bad file descriptor\n")

    # --- operators -------------------------------------------------------------

    def test_wide_descriptor_numbers(self):
        self.same_as_bash("echo x 10>f >&10\ncat f\n{ echo ten >&12; } 12>g\ncat g\necho y 33>h 1>&33\ncat h\n")

    def test_pipe_amp_carries_stderr(self):
        self.same_as_bash("ls /nonexistent-wsh-path |& cat\necho out |& cat\n{ echo a; echo b >&2; } |& cat\n")

    def test_clobber_and_read_write_operators(self):
        self.same_as_bash("echo one > f\necho two >| f\ncat f\necho abc > g\ncat 0<> g\necho hi 1<> h\ncat h\n")

    def test_group_redirects_the_named_descriptor(self):
        self.same_as_bash("{ echo out; echo err >&2; } 2>/dev/null\n{ echo out; echo err >&2; } >/dev/null 2>e\ncat e\n")

    def test_duplication_and_move(self):
        self.same_as_bash("echo moved 3>&1 >&3-\necho both >&f\ncat f\necho hi >&7\necho status=$?\n")

    def test_open_errors_report_the_reason(self):
        self.same_as_bash("cat < /nonexistent-wsh\necho status=$?\necho x > /nonexistent-wsh/f\necho status=$?\n")

    @unittest.skipUnless(wsh_supports("set -C"), "set -C is not available in this build")
    def test_noclobber(self):
        self.same_as_bash(
            "echo one > f\nset -C\necho two > f\necho status=$?\necho three &> f\n"
            "echo four >| f\ncat f\necho x > /dev/null\necho null=$?\necho new > g\ncat g\n"
        )

    # --- process substitution --------------------------------------------------

    def test_process_substitution_as_arguments(self):
        self.same_as_bash(
            "cat <(echo a) <(echo b)\ndiff <(printf 'a\\n') <(printf 'b\\n')\necho status=$?\n"
            "paste <(printf '1\\n2\\n') <(printf 'x\\ny\\n')\ncat <(echo {a,b})\n"
        )

    def test_process_substitution_as_redirect_target(self):
        self.same_as_bash("cat < <(printf 'p\\nq\\n')\nread x < <(echo first)\necho $x\n")

    def test_output_process_substitution(self):
        result = run_shell("echo hi > >(tr a-z A-Z)", cwd=self.tree.path)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"HI\n")

    def test_process_substitution_paths(self):
        result = run_shell("echo <(true) --file=<(true)")
        self.assertRegex(result.stdout.decode(), r"^/dev/fd/\d+ --file=/dev/fd/\d+\n$")

    @unittest.skipIf(MACOS, "needs /proc")
    def test_process_substitution_descriptors_are_closed_and_reaped(self):
        result = run_shell(
            "/bin/ls /proc/self/fd > before; cat <(echo a) >/dev/null; /bin/ls /proc/self/fd > after\n"
            "diff before after && echo same\n/bin/sleep 0.2\nps -o stat= --ppid $$\n",
            cwd=self.tree.path,
        )
        self.assertEqual(result.stderr, b"")
        self.assertEqual(result.stdout.decode().split("\n")[0], "same")
        self.assertNotIn("Z", result.stdout.decode())

    # --- $(< file) ------------------------------------------------------------

    def test_file_substitution(self):
        self.same_as_bash(
            "printf 'line1\\nline2\\n\\n' > f\necho \"$(< f)\"\nx=$(<f)\necho \"$x\"\n"
            "echo \"[$(< /nonexistent-wsh)]\"\n"
        )

    def test_file_substitution_starts_no_process(self):
        result = run_shell("echo $$ > f; echo \"$(< f)\" $$", cwd=self.tree.path)
        first, second = result.stdout.decode().split()
        self.assertEqual(first, second)

    # --- ANSI-C quoting ---------------------------------------------------------

    def test_ansi_c_quoting(self):
        self.same_as_bash(
            "printf '%s|' $'a\\tb' $'it\\'s' $'\\x41\\101' $'\\e[0m' $'\\cA' $'q\\\\' $'\\xZ' | od -c\n"
            "echo $\"plain\" \"$'x'\"\ncat <<< $'x\\ny'\nv=$'q\\nr'\necho \"$v\"\n"
        )

    # --- tilde ------------------------------------------------------------------

    def test_tilde_prefixes(self):
        self.same_as_bash(
            "echo ~ ~/x ~root ~nosuchuser-wsh/x ~- a=~/x b=~:~ c=x:~ x:~ ~:x ~root: --opt=~\n"
            "echo \"~\" ~\"/x\" ~/\"x\"\n"
            "export P=~/bin:~/lib\necho $P\nx=~:~/a\necho $x\nreadonly R=~/r\necho $R\n"
        )

    def test_tilde_plus_is_the_working_directory(self):
        result = run_shell("cd /tmp; echo ~+/x", env=shell_env())
        self.assertEqual(result.stdout, b"/tmp/x\n")

    # --- globbing ---------------------------------------------------------------

    def test_globstar(self):
        self.same_as_bash(
            "echo **\necho **/\necho **/*.zig\necho */*\necho a/**\necho a/**/\necho **/b\necho link/**\n"
            "echo */ a/*/ /bin/sh*\n"
        )

    def test_bracket_classes(self):
        self.same_as_bash("echo [[:upper:]]* [![:lower:]]* [^a-z]* [[:bogus:]]* [ab [! a]\n")

    def test_extended_globs(self):
        self.same_as_bash("echo !(*.zig)\necho @(a|d)\necho +(a)*\necho *(a|-|b)\necho ?(a)-b\n")

    def test_glob_options(self):
        self.same_as_bash(
            "shopt -s dotglob\necho *\nshopt -u dotglob\nshopt -s nocaseglob\necho b*\nshopt -u nocaseglob\n"
            "shopt -s nullglob\necho x nomatch* y\nshopt -u nullglob\necho x nomatch* y\n"
        )

    def test_failglob_stops_the_command(self):
        result = run_shell("shopt -s failglob; echo nomatch*; echo status=$?", cwd=self.tree.path)
        self.assertEqual(result.stdout, b"status=1\n")
        self.assertEqual(result.stderr, b"wsh: no match: nomatch*\n")

    def test_globstar_and_extglob_can_be_switched_off(self):
        result = run_shell("shopt -u globstar extglob; echo **/b.zig; echo @(a)", cwd=self.tree.path)
        self.assertEqual(result.stdout, b"**/b.zig\n@(a)\n")

    @unittest.skipUnless(wsh_supports("set -f"), "set -f is not available in this build")
    def test_noglob(self):
        self.same_as_bash("set -f\necho *\nset +f\necho *.zig\n")

    # --- shopt ------------------------------------------------------------------

    def test_shopt(self):
        result = run_shell(
            "shopt nullglob; shopt -p extglob failglob; shopt -s bogus; echo status=$?\n"
            "shopt -q nullglob; echo q=$?; shopt -s nullglob; shopt -q nullglob; echo q=$?\n"
            "shopt -su nullglob; echo both=$?; shopt -x; echo bad=$?"
        )
        self.assertEqual(
            result.stdout,
            b"nullglob       \toff\nshopt -s extglob\nshopt -u failglob\nstatus=1\nq=1\nq=0\nboth=1\nbad=2\n",
        )
        self.assertEqual(
            result.stderr,
            b"wsh: shopt: bogus: invalid shell option name\n"
            b"wsh: shopt: cannot set and unset shell options simultaneously\n"
            b"wsh: shopt: -x: invalid option\nshopt: usage: shopt [-pqsu] [-o] [optname ...]\n",
        )

    def test_shopt_lists_every_option(self):
        result = run_shell("shopt")
        names = [line.split()[0] for line in result.stdout.decode().splitlines()]
        # Every name Bash lists is accepted, in Bash's order.
        bash = subprocess.run(["bash", "-c", "shopt"], capture_output=True, check=True)
        expected = [line.split()[0] for line in bash.stdout.decode().splitlines()]
        if BASH_IS_REFERENCE:
            self.assertEqual([name for name in names if name in expected], expected)
        else:
            # Bash 5.3 has two new options and another order.
            self.assertEqual(set(expected) - set(names) - {"array_expand_once", "bash_source_fullpath"}, set())
            self.assertEqual(names[:2] + names[-1:], ["autocd", "assoc_expand_once", "xpg_echo"])


@unittest.skipIf(BASH is None, "bash is required for the comparisons")
class FifoRedirectTests(unittest.TestCase):
    """A FIFO named by an asynchronous command or a pipeline stage is opened
    by the child: opening one waits for the other end, which the shell itself
    may be the one to provide, as in Bash."""

    def run_in_fifo_dir(self, command, shell_args):
        with tempfile.TemporaryDirectory(prefix="wsh-fifo-") as directory:
            os.mkfifo(os.path.join(directory, "p"))
            process = subprocess.Popen(
                shell_args + [command], cwd=directory, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
            )
            try:
                return process.communicate(timeout=5)[0].decode(), process.returncode
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.communicate()
                return "HANG", None

    def same_as_bash(self, script):
        bash = self.run_in_fifo_dir(script, [BASH, "--norc", "--noprofile", "-c"])
        wsh = self.run_in_fifo_dir(script, [str(SHELL), "--no-config", "-c"])
        self.assertNotEqual(wsh[0], "HANG", f"wsh hangs on: {script}")
        self.assertEqual(wsh, bash, f"differs from bash for: {script}")

    def test_background_output_to_a_fifo(self):
        self.same_as_bash("/bin/echo x > p & cat p; wait")
        self.same_as_bash("echo b > p & cat p; wait")
        self.same_as_bash("{ echo z; } > p & cat p; wait")
        self.same_as_bash("echo c >>p & cat p; wait")

    def test_background_input_from_a_fifo(self):
        self.same_as_bash("cat < p & echo y > p; wait")
        self.same_as_bash("while read l; do echo \"got $l\"; done <p & echo h >p; wait")
        self.same_as_bash("/bin/cat <p & echo l >p; wait $!; echo $?")

    def test_pipeline_stage_with_a_fifo(self):
        self.same_as_bash("cat <p | cat & echo q >p; wait")
        self.same_as_bash("echo a > p | cat p")
        self.same_as_bash("cat < p | echo r > p")

    def test_background_redirection_alone(self):
        self.same_as_bash("false; >p & cat p; wait $!; echo done $?")

    def test_background_fifo_with_noclobber_and_descriptors(self):
        self.same_as_bash("set -C; /bin/echo e >p & cat p; wait")
        self.same_as_bash("cat 3<p <&3 & echo g >p; wait")
        self.same_as_bash("/bin/echo s >p 2>&1 & cat p; wait")

    def test_background_fifo_job_can_be_killed_while_waiting(self):
        self.same_as_bash("/bin/cat <p & kill $!; wait $!; echo $?")

    def test_assignment_in_the_background_stays_out_of_the_shell(self):
        self.same_as_bash('x=1 & wait; echo "[${x-unset}]"')

    def test_stage_with_only_redirections_still_runs(self):
        self.same_as_bash(">f | cat; ls f")
        self.same_as_bash("echo hi | >g; ls g")
        self.same_as_bash('y=2 | cat; echo "[${y-unset}]"')

    def test_stage_with_only_assignments_keeps_its_substitution_status(self):
        self.same_as_bash('x=$(exit 3) | true; echo "${PIPESTATUS[*]}"')
        self.same_as_bash("true | x=$(exit 4); echo $?")
        self.same_as_bash("set -o pipefail; x=$(exit 5) | cat; echo $?")
        self.same_as_bash("x=$(exit 6) & wait $!; echo $?")
        self.same_as_bash("x=1 | cat; echo $?")

    def test_stage_whose_redirection_fails_does_not_end_the_pipeline(self):
        # The message starts with the shell's own name, so it is left out. The
        # stage before a failed one writes nothing: whether a write gets
        # SIGPIPE there is a race, in Bash too.
        for script in [
            '>nodir/f | cat; echo "${PIPESTATUS[*]}"',
            'echo a >nodir/f | cat; echo "${PIPESTATUS[*]}"',
            'cat <nodir/f | wc -c; echo "${PIPESTATUS[*]}"',
            ': | cat >nodir/f | cat; echo "${PIPESTATUS[*]}"',
            ': | cat >nodir/f; echo "${PIPESTATUS[*]}"',
            ': | cat <nodir/f | wc -c; echo "${PIPESTATUS[*]}"',
        ]:
            with self.subTest(script=script):
                self.same_as_bash("exec 2>/dev/null; " + script)

    def test_regular_file_is_still_opened_by_the_shell(self):
        self.same_as_bash("echo hi > out & wait; cat out")


class Session:
    """A wsh running on a pty (the helper from tests/pty_test.py)."""

    def __init__(self):
        self.data_home = tempfile.TemporaryDirectory(prefix="wsh-redir-pty-")
        env = dict(os.environ)
        env["TERM"] = "xterm-256color"
        env["XDG_CONFIG_HOME"] = os.path.join(self.data_home.name, "config")
        env["XDG_DATA_HOME"] = os.path.join(self.data_home.name, "data")
        os.makedirs(os.path.join(env["XDG_DATA_HOME"], "wsh"), exist_ok=True)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(self.data_home.name)
            os.execve(str(SHELL), ["wsh"], env)
            os._exit(127)
        self.buf = b""

    def visible(self):
        # Drop escape sequences (colours, paste mode, OSC marks) so checks see text.
        text = re.sub(rb"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", b"", self.buf)
        return re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", text)

    def read_until(self, *needles, timeout=8.0):
        """Reads until the screen has shown every one of `needles`, in order. To
        wait for output and then a prompt, pass both: they can arrive together."""

        def shown():
            text = self.visible()
            for needle in needles:
                _, found, text = text.partition(needle)
                if not found:
                    return False
            return True

        deadline = time.time() + timeout
        while time.time() < deadline:
            if shown():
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
        return shown()

    def send(self, data):
        os.write(self.fd, data.encode())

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


class InteractiveExecTests(unittest.TestCase):
    PROMPT = b"\xe2\x9d\xaf"

    def test_editor_still_draws_after_exec_moves_stderr_and_stdin(self):
        s = Session()
        try:
            self.assertTrue(s.read_until(self.PROMPT), s.buf[-200:])
            s.send("exec 2>/dev/null 4>side\r")
            s.buf = b""
            self.assertTrue(s.read_until(self.PROMPT), s.buf[-200:])
            s.send("echo shown; echo hidden >&2; echo aside >&4\r")
            self.assertTrue(s.read_until(b"\nshown", self.PROMPT), s.buf[-200:])
            s.send("exec </dev/null; cat side\r")
            self.assertTrue(s.read_until(b"\naside", self.PROMPT), s.buf[-200:])
            s.send("echo still-here\r")
            self.assertTrue(s.read_until(b"\nstill-here"), s.buf[-200:])
            # Only the typed command line may mention it, never the output.
            self.assertNotIn(b"\nhidden", s.buf)
        finally:
            s.close()

    def test_ansi_c_string_with_escaped_quote_is_complete(self):
        s = Session()
        try:
            self.assertTrue(s.read_until(self.PROMPT), s.buf[-200:])
            s.send("echo $'it\\'s done'\r")
            self.assertTrue(s.read_until(b"it's done"), s.buf[-200:])
        finally:
            s.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
