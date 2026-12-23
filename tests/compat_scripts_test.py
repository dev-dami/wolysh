#!/usr/bin/env python3
"""Whole-script differential tests: each case runs as a script under bash and
under wsh, and status and standard output must match (and standard error too,
unless the case says only the status matters). These are the idioms real
bash scripts are made of, so a failure here is a script that cannot move
over."""
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest

from osinfo import BASH_IS_REFERENCE

ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = pathlib.Path(os.environ.get("WSH", ROOT / "zig-out/bin/wsh")).resolve()
BASH = shutil.which("bash")
ENV = dict(os.environ, LC_ALL="C.UTF-8")
# Only a hang guard: a script that forks a few hundred processes takes several
# seconds on an idle machine and several times that on a busy one.
SCRIPT_TIMEOUT = 60


def normalize(stderr):
    stderr = re.sub(rb"(?m)^[^\n]*?: line \d+: ", b"sh: ", stderr)
    return re.sub(rb"(?m)^(bash|wsh): ", b"sh: ", stderr)


def run(shell, script, workdir, piped=False):
    """Runs `script` as a file, or with `piped` as a script read from standard input."""
    path = pathlib.Path(workdir) / "case.sh"
    path.write_text(script + "\n")
    command = [BASH] if shell == "bash" else [str(SHELL), "--no-config"]
    stdin = {"input": (script + "\n").encode()} if piped else {"stdin": subprocess.DEVNULL}
    done = subprocess.run(
        [*command] if piped else [*command, str(path)],
        cwd=workdir,
        env=ENV,
        capture_output=True,
        timeout=SCRIPT_TIMEOUT,
        check=False,
        **stdin,
    )
    return done.returncode, done.stdout, normalize(done.stderr).replace(str(path).encode(), b"SCRIPT")


# (name, script, compare standard error too, read the script from standard input,
#  attempts)
CASES = []


def case(name, script, stderr=True, piped=False, attempts=1):
    CASES.append((name, script, stderr, piped, attempts))


# --- namerefs ---------------------------------------------------------------
case("nameref_scalar", "v=1; declare -n r=v; echo $r; r=2; echo $v")
case("nameref_local_param", 'f() { local -n ref=$1; ref=changed; }; x=orig; f x; echo $x')
case("nameref_array_append", 'add() { local -n a=$1; a+=("$2"); }; arr=(a b); add arr c; add arr d; echo "${arr[@]}" ${#arr[@]}')
case(
    "nameref_array_element",
    'arr=(a b c d); g() { local -n a=$1; a[1]=X; echo "${a[@]}" "${#a[@]}" "${!a[@]}"; '
    'for e in "${a[@]}"; do printf "<%s>" "$e"; done; echo; }; g arr',
)
case("nameref_assoc", 'declare -A m; h() { local -n mm=$1; mm[k]=val; mm[j]=2; }; h m; echo "${m[k]} ${#m[@]}"')
case("nameref_unset_element", 'arr=(a b c); declare -n p=arr; unset "p[0]"; echo "${arr[@]}"')
case("nameref_indirect_name", 'v=1; declare -n r=v; echo "${!r}"; unset -n r; echo "[${r-unset}] v=$v"')
case("nameref_creates_target", "declare -n q=newvar; q=hello; echo $newvar")
case("nameref_command_substitution", 'w() { local -n o=$1; o=$(echo computed); }; w res; echo $res')
case(
    "nameref_repointed_in_loop",
    "item1=A; item2=B; for n in 1 2; do declare -n cur=item$n; echo $cur; done",
)
case("nameref_chain", "chain1=end; declare -n c2=chain1; declare -n c3=c2; echo $c3; c3=changed; echo $chain1")
case("nameref_declare_p", "x=1; declare -n p=x; declare -p p")
case("nameref_read_target", 'read_into() { local -n out=$1; read -r out <<< "line"; }; read_into got; echo $got')
case("nameref_arithmetic", "inc() { local -n n=$1; (( n++ )); }; cnt=5; inc cnt; inc cnt; echo $cnt")
case("nameref_scope_restored", "r=outer; f() { local -n r=other; r=set; }; other=0; f; echo $r $other")

# --- let --------------------------------------------------------------------
case("let_assignment", 'let x=5+5; echo $x; let "y = x * 2" z=3; echo $y $z; let x++; echo $x')
case("let_status", "let 0; echo $?; let 1; echo $?; let 'a=0'; echo $?")
case("let_division_by_zero", "let 1/0; echo $?", stderr=False)

# --- special variables --------------------------------------------------------
case("ifs_save_and_restore", 'v="a  b c"; OLD=$IFS; IFS=,; w="x,y z"; printf "[%s]" $w; IFS=$OLD; printf "[%s]" $v; echo')
case("ifs_default_value", 'printf "%s" "$IFS" | od -An -c')
case("ifs_unset_restores_splitting", 'IFS=,; unset IFS; v="a b"; printf "[%s]" $v; echo')
case("ifs_default_keeps_carriage_return", r'printf "[%s]" $(printf "a\r\nb") | od -An -c')
case("bash_version_is_set", 'echo "${BASH_VERSINFO[0]}"; [[ -n $BASH_VERSION ]] && echo set; echo ${#BASH_VERSINFO[@]}')
case("bash_path_runs", '"$BASH" -c "echo ok" 2>/dev/null || echo "$BASH" | grep -c /')
case("bashpid", 'echo $(( BASHPID == $$ )); (echo $(( BASHPID != $$ )))')
case("shellopts_follow_set", 'set -e; set -u; case $SHELLOPTS in *errexit*nounset*) echo both;; esac')

# --- arrays and the call stack -----------------------------------------------
case("array_without_subscript_is_element_zero", 'a=(x y z); echo $a "$a" ${#a[@]} ${#a}')
case("assoc_without_subscript_is_key_zero", 'declare -A m=([0]=zero [k]=v); echo $m')
case("bash_rematch_without_subscript", '[[ abc =~ b(c) ]]; echo $BASH_REMATCH ${BASH_REMATCH[1]}')
case("bash_source_is_the_script", 'echo "${BASH_SOURCE[0]##*/} ${#BASH_SOURCE[@]} $0" | sed "s|/[^ ]*/||"')
case("script_dir_idiom", 'd=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); [[ -f $d/case.sh ]] && echo found')
case("is_sourced_idiom", '[[ "${BASH_SOURCE[0]}" == "$0" ]] && echo main || echo sourced')
case("funcname_stack", 'a() { b; }; b() { echo "${FUNCNAME[@]} $FUNCNAME ${FUNCNAME[1]} ${#FUNCNAME[@]}"; }; a; echo "[${FUNCNAME-unset}]"')
case("bash_lineno", 'f() { echo "${BASH_LINENO[0]}"; }\nf\n\nf')
case(
    "source_sets_bash_source_and_funcname",
    'printf "lib() { echo \\"in lib: \\${FUNCNAME[0]} \\${BASH_SOURCE[0]##*/}\\"; }\n'
    'echo \\"top of lib: \\${FUNCNAME[0]} \\${BASH_SOURCE[0]##*/} \\${BASH_SOURCE[1]##*/}\\"\n" > lib.sh\n'
    'source ./lib.sh; lib; echo "after: [${FUNCNAME-unset}]"',
)
case("caller_in_function", 'f() { caller; caller 0; }; f')

# --- shell options --------------------------------------------------------------
case("lastpipe_read", 'shopt -s lastpipe; echo "a b c" | read x y z; echo "$x|$y|$z"')
case("lastpipe_while_loop", "shopt -s lastpipe; printf '1\\n2\\n3\\n' | while read -r n; do s=$((s+n)); done; echo sum=$s")
case("lastpipe_mapfile_and_status", 'shopt -s lastpipe; printf "x\\ny\\n" | mapfile -t arr; echo ${#arr[@]}; false | true | cat; echo "${PIPESTATUS[@]}"')
case("lastpipe_pipefail", "shopt -s lastpipe; set -o pipefail; false | read w; echo $?")
case("lastpipe_off_by_default", 'echo z | read zz; echo "zz=${zz-unset}"')
case("inherit_errexit", 'shopt -s inherit_errexit; set -e; x=$(false; echo no); echo "x=$x"')
case("no_inherit_errexit", 'set -e; x=$(false; echo yes); echo "x=$x"')
case("braceexpand_off", "set +B; echo {a,b}; set -B; echo {a,b}; set +o braceexpand; echo {1..3}")
case("noexec", "echo before; set -n; echo never")
case("physical_cd", "mkdir -p real; ln -sfn real link; set -P; cd link; pwd | sed 's|.*/||'")
case("shellopts_lists_set_options", 'set -o pipefail -u; echo $SHELLOPTS')
case("set_o_names_accepted", "set -o posix -o verbose -o monitor -o keyword -o notify +o posix +o verbose +o monitor +o keyword +o notify; echo ok")
case("shopt_q_known_names", "for o in lastpipe inherit_errexit huponexit checkwinsize histappend; do shopt -q $o; echo $o=$?; done")
case("shopt_p_default", "shopt -p lastpipe sourcepath")
case("aliases_are_off_in_scripts", "alias say='echo aliased'\nsay hi")
case("expand_aliases_turns_them_on", "shopt -s expand_aliases\nalias say='echo aliased'\nsay hi; shopt expand_aliases")
case("command_v_ignores_aliases_that_do_not_expand", "alias ls='ls -l'\ncommand -v ls; type -t ls")
case(
    "export_updates_the_variable",
    'X=1; export X=2; echo $X; env | grep ^X=; declare -i n=1; export n=2+3; echo $n; export X+=z; echo $X',
)
case("exported_local_is_restored", 'f(){ local L=1; export L=2; env | grep ^L=; }; f; echo "[${L-unset}]"; env | grep -c ^L=')
case("local_shadows_an_exported_variable", 'export G=g; g(){ local G=inner; env | grep ^G=; }; g; env | grep ^G=')
case("local_path_changes_lookup", 'h(){ local PATH=/nope; ls >/dev/null 2>&1; echo $?; }; h; ls / >/dev/null && echo ok')
case("assignment_updates_an_exported_variable", 'export N=1; N=$((N+1)); env | grep ^N=')
case("which_is_the_program_in_scripts", "which sh | grep -c /; type -t which")
case("script_without_shebang_runs_in_a_shell", "printf 'echo ran \"$@\"\\n' > nosb; chmod +x nosb; ./nosb a; command ./nosb b; (exec ./nosb c)")
case("substitution_ending_in_a_continuation", 'x="$(echo a \\\n   )"; echo "[$x]"; y=`echo b \\\n`; echo "[$y]"')

# --- builtins ------------------------------------------------------------------
case("printf_v_array_element", 'printf -v "arr[2]" %s q; echo "${arr[2]}"; declare -A m; printf -v "m[k]" "%d" 42; echo ${m[k]}')
case("echo_hex_escapes_and_double_dash", 'echo -e "\\x41\\x4a|\\101|\\0101|\\xZ"; echo -- -n')
case("prompt_transform", 'x="a b"; echo ${x@P}; p="\\u \\$((1+1))"; USER=me; echo "${p@P}"; shopt -u promptvars; echo "${p@P}"')
case(
    "wait_p_and_remembered_status",
    # The first job is held open by a release file, so `wait -n` can only
    # report the second job no matter how the machine schedules the two.
    'rm -f job-release; '
    "/bin/sh -c 'i=0; while [ ! -e job-release ] && [ $i -lt 1500 ]; do i=$((i+1)); sleep 0.01; done' & a=$!; "
    '( exit 4 ) & b=$!; '
    'wait -n -p who; echo "rc=$? $(( who == b ))"; '
    ': > job-release; '
    'wait -f $a; echo $?; wait -p w2 $a; echo "rc=$? $(( w2 == a ))"; wait $b; echo "b=$?"; '
    'wait -n -p none; echo "rc=$? [${none-unset}]"',
)
case("readonly_assignment_stops_the_script", "readonly RO=1; RO=2; echo not-reached")
case("readonly_in_subshell_continues", "readonly RO=1; (RO=3); echo after:$?")
case(
    "coproc_variables_go_when_it_exits",
    'coproc FOO { echo hi; }; read -u ${FOO[0]} l; echo "$l"; wait $FOO_PID; echo "[${FOO[0]-gone}] [${FOO_PID-gone}]"',
)
# The coprocess exits during `read -t` on an idle FIFO (no fork, no loop), so
# these pin down where Bash reaps it: not between the commands of one `;`
# list, but at a new line, after a `for` body or a `while` test, or after a
# foreground child.
# Bash 5.2 itself now and then reaps such a coprocess early (about 1 run in
# 60 here), so these timing cases get a few attempts to agree.


def timed_case(name, script, **options):
    case(name, script, attempts=3, **options)


COPROC_EXITED = 'rm -f f; mkfifo f; exec 3<>f; coproc FOO { echo hi; }; read -t 0.3 -u 3 x;'
timed_case(
    "coproc_variables_stay_until_a_reap_point",
    COPROC_EXITED + ' read -u ${FOO[0]} l; echo "$l [${FOO_PID:+set}]"; wait $FOO_PID; echo "[${FOO_PID-gone}]"',
)
timed_case("coproc_variables_go_at_a_new_line", COPROC_EXITED + '\necho "[${FOO_PID-gone}]"')
# Only the second pass prints: Bash itself sometimes reaps before the first.
timed_case(
    "coproc_variables_go_after_a_for_body",
    COPROC_EXITED + ' for i in 1 2; do if [ $i = 2 ]; then echo "[${FOO_PID-gone}]"; fi; done',
)
timed_case(
    "coproc_variables_go_after_a_while_test",
    COPROC_EXITED + ' i=0; while echo "c[${FOO_PID:+set}]"; ((i++ < 1)); do echo "[${FOO_PID:+set}]"; done',
)
timed_case("coproc_variables_go_after_a_foreground_child", COPROC_EXITED + ' /usr/bin/true; echo "[${FOO_PID-gone}]"')
# Bash reaps before each top-level command of a parsed text, whatever runs it
# (a piped script, `.`, `eval`), but never between the lines of a function
# body, brace group or `if` body.
COPROC_DELAY = 'rm -f f; mkfifo f; exec 3<>f\ncoproc FOO { :; }\nread -t 0.3 -u 3 x\n'
timed_case("coproc_variables_go_at_a_new_line_of_a_piped_script", COPROC_DELAY + 'echo "[${FOO_PID-gone}]"', piped=True)
timed_case(
    "coproc_variables_go_at_a_new_line_of_a_sourced_file",
    "printf '%s' '" + COPROC_DELAY + "echo \"[${FOO_PID-gone}]\"' > s.sh\nf() { . ./s.sh; }\nf",
)
timed_case(
    "coproc_variables_go_before_an_eval",
    'rm -f f; mkfifo f; exec 3<>f; coproc FOO { :; }; read -t 0.3 -u 3 x; eval \'echo "[${FOO_PID-gone}]"\'',
)
timed_case(
    "coproc_variables_stay_in_a_function_body",
    'rm -f f; mkfifo f; exec 3<>f\nf() {\n coproc FOO { :; }\n read -t 0.3 -u 3 x\n echo "[${FOO_PID:+set}]"\n}\nf',
)
timed_case(
    "coproc_variables_stay_in_a_brace_group",
    'rm -f f; mkfifo f; exec 3<>f\n{\n coproc FOO { :; }\n read -t 0.3 -u 3 x\n echo "[${FOO_PID:+set}]"\n}',
)
timed_case(
    "coproc_variables_stay_in_an_if_body",
    'rm -f f; mkfifo f; exec 3<>f\nif true; then\n coproc FOO { :; }\n read -t 0.3 -u 3 x\n echo "[${FOO_PID:+set}]"\nfi',
)

# --- more Bash variables -------------------------------------------------------
case("bash_command", 'f() { echo "BC=[$BASH_COMMAND]"; }; f; trap \'echo "err: $BASH_COMMAND"\' ERR; false')
case("bash_subshell", 'echo "$BASH_SUBSHELL $(echo $BASH_SUBSHELL) $( (echo $BASH_SUBSHELL) )"; (echo $BASH_SUBSHELL)')
case("dirstack", 'pushd /tmp >/dev/null; echo "${#DIRSTACK[@]} ${DIRSTACK[0]}"; popd >/dev/null; echo ${#DIRSTACK[@]}')
case("groups", 'echo $(( ${#GROUPS[@]} > 0 )) $(( GROUPS[0] == $(id -g) ))')
case("bash_aliases", "alias ll='ls -l'\necho ${BASH_aliases-x} ${BASH_ALIASES[ll]}")
case("optind_opterr_defaults", "echo $OPTIND $OPTERR")

# --- errors -------------------------------------------------------------------------
case("command_not_found_message", "nonexistent_command_xyz; echo $?")
case("arithmetic_expansion_error_stops_the_script", "echo before; x=$((1/0)); echo after", stderr=False)
case("arithmetic_command_error_continues", "((1/0)); echo after:$?; let 1/0; echo after:$?", stderr=False)
case("arithmetic_error_in_a_pipeline_stage", "echo $(( 1/0 )) | cat; echo after", stderr=False)
case("arithmetic_error_in_a_subshell", "( echo $((1/0)) ); echo after:$?", stderr=False)
case("unterminated_double_quote", 'echo "abc', stderr=False)
case("unterminated_single_quote", "echo 'abc", stderr=False)
case("unterminated_backquote", "echo `x", stderr=False)
case("heredoc_ended_by_end_of_file", "cat <<EOF\nbody", stderr=False)
case("shift_past_the_end_is_quiet", "shift 2; echo $?; shopt -s shift_verbose; shift 2 2>/dev/null; echo $?")
case("function_defined_after_and_or", "true && f() { echo x; }; f; false || g() { echo y; }; g; true && function m { echo m; }; m; false && n() { :; }; type -t n || echo none")
case("function_named_fn", 'fn() { echo "args: $#"; }; fn a b c')
case("xtrace_for_and_case", 'set -x; for i in "a b" c; do :; done; case "x y" in x*) echo m;; esac')

# --- hash --------------------------------------------------------------------
case("hash_r_is_silent", "hash -r; echo ok")

# --- coprocesses ----------------------------------------------------------------
case("coproc_default_name", 'coproc cat; echo hi >&${COPROC[1]}; read -u ${COPROC[0]} l; echo $l')
case(
    "coproc_named_group",
    'coproc FOO { sort; }; printf "b\\na\\n" >&${FOO[1]}; eval "exec ${FOO[1]}>&-"; cat <&${FOO[0]}; wait; echo done',
)


# --- finished jobs and the CHLD trap ----------------------------------------------
# A script file lists a finished job once and then forgets it (Bash). The
# `-c` form (CommandStringTests below) never lists one.
case("jobs_finished_listed_once", "/usr/bin/true & sleep 0.3; jobs >o1; jobs >o2; wc -l <o1; wc -l <o2")
case("jobs_wait_pid_after_listing", "(exit 3) & p=$!; sleep 0.3; jobs >/dev/null; wait $p; echo wp=$?; wait $p; echo wp2=$?")
# A CHLD trap runs once per reaped child, not once per burst of SIGCHLD. The
# cases where two children exit together are in ChldCoalescingTests, because
# Bash then sometimes counts one.
case("trap_chld_background_then_foreground", "trap 'echo chld' CHLD; (exit 1) & sleep 0.3; echo x")
case("trap_chld_foreground_once", "trap 'echo chld' CHLD; /usr/bin/true; echo x")
case("trap_chld_wait_one_pid", "trap 'echo chld' CHLD; sleep 0.2 & wait $!; echo end")
# A trap action does not drop a job already waited for: the second wait still reports 7.
case("trap_chld_keeps_a_waited_job", "trap true CHLD; (exit 3) & (sleep 0.2; exit 7) & wait %1; wait %2; wait %2; echo $?")

# A bare `wait` forgets finished jobs' statuses, except the `$!` job (Bash).
# `wait %N` keeps a job in a script's table until the line ends, or until a
# loop pass or a foreground command, where Bash cleans up its jobs.
case("wait_bare_keeps_last_bg_status", "(exit 3) & p=$!; sleep 0.1; wait; wait $p; echo $?")
case("wait_bare_forgets_older_status", "(exit 3) & q=$!; (exit 4) & sleep 0.1; wait; wait $q 2>/dev/null; echo $?; wait %2; echo $?")
case("wait_job_twice_same_line", "(exit 3) & sleep 0.1; wait %1; echo $?; wait %1; echo $?")
case("wait_job_twice_two_lines", "(exit 3) & sleep 0.1; wait %1; echo $?\nwait %1; echo $?")
case("wait_job_then_foreground", "(exit 3) & sleep 0.1; wait %1; echo $?; /usr/bin/true; wait %1; echo $?; kill %1; echo $?")
case("wait_job_in_loop", "(exit 3) & sleep 0.1; for i in 1 2; do wait %1; echo $?; done")
case("wait_job_then_jobs", "(exit 3) & sleep 0.1; wait %1; echo $?; jobs; wait %1; echo $?")
case("wait_job_then_substitution", "(exit 3) & sleep 0.1; wait %1; echo $?; x=$(echo); wait %1; echo $?")
case("wait_job_then_new_job", "(exit 3) & sleep 0.1; wait %1; echo $?; true & wait %1; echo $?")
case("wait_n_drops_job", "(exit 3) & sleep 0.1; wait -n; echo $?; wait %1; echo $?")
case("wait_reaped_job_kill_disown", "(exit 3) & sleep 0.1; kill %1; echo $?; disown %1; echo $?")
case("wait_pid_after_pipeline", "sleep 0.2 & p=$!; echo x | cat; [ $p = $! ] && echo same; wait $p; echo $?")
# A script reaps finished background jobs before it forks again, as Bash's
# SIGCHLD handler does, so they do not pile up as zombies (100 of them before,
# against a limit of 5); their statuses, `jobs` entries and coprocess variables
# still last until Bash would drop them. A hundred rounds show the pile-up and
# keep the case short on a busy machine.
ZOMBIES = (
    "for i in $(seq 100); do /usr/bin/true & echo x | cat >/dev/null; done; "
    "n=$(ps -A -o ppid= -o stat= | awk -v p=$$ '$1 == p { all++ } $1 == p && $2 ~ /Z/ { z++ } END { print all ? z + 0 : 99 }'); [ \"$n\" -le 5 ] && echo few zombies"
)
case("finished_jobs_are_reaped", ZOMBIES)
case("finished_jobs_are_reaped_piped", ZOMBIES, piped=True)
case("reaped_job_keeps_status", "(exit 3) & sleep 0.1; echo x | cat; x=$(echo y); wait %1; echo $?; wait %1; echo $?")
case("reaped_job_keeps_status_lines", "(exit 3) & sleep 0.1\necho x | cat; x=$(echo y)\nwait %1; echo $?")
case("reaped_coproc_keeps_vars", "coproc FOO { exit 0; }; sleep 0.1; echo x | cat; x=$(echo y); echo ${FOO_PID:+set}\necho ${FOO_PID:-gone}")


BASH_5_2_ONLY = ("coproc_variables_go_after_a_while_test", "expand_aliases_turns_them_on")


class ScriptTests(unittest.TestCase):
    pass


def make(name, script, stderr, piped, attempts):
    def test(self):
        if name in BASH_5_2_ONLY and not BASH_IS_REFERENCE:
            self.skipTest("Bash 5.2 behaviour")
        for _ in range(attempts):
            with tempfile.TemporaryDirectory() as workdir:
                expected = run("bash", script, workdir, piped)
                actual = run("wsh", script, workdir, piped)
            if actual == expected:
                break
        self.assertEqual(actual[:2], expected[:2], f"status/stdout differ for:\n{script}")
        if stderr:
            self.assertEqual(actual[2], expected[2], f"stderr differs for:\n{script}")

    return test


@unittest.skipUnless(BASH_IS_REFERENCE, "compares job reports with Bash 5.2")
class CommandStringTests(unittest.TestCase):
    """`bash -c` drops a finished job as soon as it is reaped, so `jobs` never
    lists it, `jobs %1` fails, and `wait $pid` still has the status."""

    def check(self, script):
        out = []
        for command in ([BASH, "-c", script], [str(SHELL), "--no-config", "-c", script]):
            done = subprocess.run(command, env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
            out.append((done.returncode, done.stdout))
        self.assertEqual(out[1], out[0], script)

    def test_finished_jobs_are_not_listed(self):
        self.check("/usr/bin/true & sleep 0.3; jobs; echo A; jobs; echo B")
        # Bash itself prints 0 or 1 here (it reaps asynchronously), so only wsh's answer is pinned.
        done = subprocess.run([str(SHELL), "--no-config", "-c", "for i in $(seq 100); do /usr/bin/true & done; sleep 0.5; jobs | wc -l"], env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
        self.assertEqual(done.stdout, b"0\n")
        self.check("/usr/bin/true & sleep 0.3; jobs -l; jobs -p; echo A")
        self.check(
            "for i in $(seq 100); do /usr/bin/true & echo x | cat >/dev/null; done; "
            "n=$(ps -A -o ppid= -o stat= | awk -v p=$$ '$1 == p { all++ } $1 == p && $2 ~ /Z/ { z++ } END { print all ? z + 0 : 99 }'); [ \"$n\" -le 5 ] && echo few zombies"
        )

    def test_finished_job_spec_is_gone(self):
        self.check("/usr/bin/true & sleep 0.3; jobs %1; echo rc=$?")

    def test_running_job_still_listed_count(self):
        self.check("/usr/bin/true & sleep 5 & sleep 0.3; jobs -p | wc -l; kill %2")

    def test_wait_pid_after_jobs(self):
        self.check("(exit 3) & p=$!; sleep 0.3; jobs; wait $p; echo wp=$?; wait $p; echo wp2=$?")

    def test_wait_forgets_reaped_jobs(self):
        # The job is reaped before `wait` runs, so `%1` and `wait -n` miss it.
        self.check("(exit 3) & sleep 0.1; wait %1 2>/dev/null; echo $?; wait %1 2>/dev/null; echo $?")
        self.check("(exit 3) & sleep 0.1; wait -n; echo $?")
        self.check("(exit 3) & sleep 0.1; kill %1 2>/dev/null; echo $?; disown %1 2>/dev/null; echo $?")
        self.check("(exit 3) & p=$!; sleep 0.1; wait; wait $p 2>/dev/null; echo $?")
        self.check("sleep 0.1 & wait %1; echo $?; wait %1 2>/dev/null; echo $?")
        self.check("(exit 5) & sleep 0.1; x=$(echo y); wait $!; echo $? $x")

    def test_wait_next_reports_only_the_job_it_returns(self):
        snippet = "/bin/sh -c 'sleep 0.02; exit 5' & /bin/sh -c 'exit 7' & wait -n %1; echo $?; wait %2; echo $?; wait -n; echo $?"
        self.check(snippet)
        # The same snippet as a script file.
        with tempfile.TemporaryDirectory() as workdir:
            path = pathlib.Path(workdir) / "s.sh"
            path.write_text(snippet + "\n")
            out = []
            for command in ([BASH, str(path)], [str(SHELL), "--no-config", str(path)]):
                done = subprocess.run(command, env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
                out.append((done.returncode, done.stdout))
        self.assertEqual(out[1], out[0])
        self.assertEqual(out[0][1], b"5\n7\n127\n")


class ExecLastCommandTests(unittest.TestCase):
    """`-c` execs its last simple external command, as Bash does: the parent
    sees the program's own exit or signal, and its `$PPID` is the shell's
    parent. Anything the shell must still do afterwards (a trap, a redirect,
    a command after it) keeps the fork."""

    KILL = 'sh -c "kill -9 \\$\\$"'
    PPID = 'echo shell=$$; sh -c \'echo ppid=$PPID\''

    def run_both(self, script, flags=()):
        out = []
        for command in ([BASH, *flags, "-c", script], [str(SHELL), "--no-config", *flags, "-c", script]):
            done = subprocess.run(command, env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
            out.append(done)
        return out

    def status(self, script, flags=()):
        bash, wsh = self.run_both(script, flags)
        self.assertEqual(wsh.returncode, bash.returncode, script)
        return wsh.returncode

    def parent_is_shell(self, script, flags=()):
        """True when the last command's `$PPID` is the shell, not its parent."""
        answers = []
        for done in self.run_both(script, flags):
            shell = re.search(rb"shell=(\d+)", done.stdout)
            ppid = re.search(rb"ppid=(\d+)", done.stdout)
            self.assertTrue(shell and ppid, (script, done.stdout))
            answers.append(shell.group(1) == ppid.group(1))
        self.assertEqual(answers[1], answers[0], script)
        return answers[1]

    def test_signal_status_reaches_the_parent(self):
        # Killed by 9 means the parent sees the signal, not a shell's 128+9.
        self.assertEqual(self.status(self.KILL), -9)
        self.assertEqual(self.status(self.KILL, ("-i",)), -9)
        self.assertEqual(self.status(self.KILL + "\n"), -9)
        self.assertEqual(self.status(self.KILL + " # comment"), -9)
        self.assertEqual(self.status("true; " + self.KILL), -9)
        self.assertEqual(self.status("true\n" + self.KILL), -9)
        self.assertEqual(self.status("true && " + self.KILL), -9)
        self.assertEqual(self.status("false || " + self.KILL), -9)

    def test_last_command_parent_is_the_shells_parent(self):
        self.assertFalse(self.parent_is_shell(self.PPID))
        self.assertFalse(self.parent_is_shell(self.PPID, ("-i",)))
        self.assertFalse(self.parent_is_shell("true; " + self.PPID))

    def test_the_shell_stays_when_it_has_more_to_do(self):
        self.assertEqual(self.status(f"trap 'echo bye' EXIT; {self.KILL}"), 137)
        self.assertEqual(self.status(f"trap '' EXIT; {self.KILL}"), 137)
        self.assertEqual(self.status(f"trap 'echo e' ERR; {self.KILL}"), 137)
        self.assertEqual(self.status(f"trap 'echo x' INT; {self.KILL}"), 137)
        self.assertEqual(self.status(f"{self.KILL} >/dev/null"), 137)
        self.assertEqual(self.status(f"true | {self.KILL}"), 137)
        self.assertEqual(self.status(f"{{ {self.KILL}; }}"), 137)
        self.assertEqual(self.status(f"({self.KILL})"), 137)
        self.assertEqual(self.status(f"! {self.KILL}"), 0)
        self.assertEqual(self.status(f"eval '{self.KILL}'"), 137)
        self.assertTrue(self.parent_is_shell("trap 'true' EXIT; " + self.PPID))

    def test_a_chain_beyond_the_first_list_keeps_the_fork(self):
        # `true; true && K` is not a lone `&&` list, so Bash forks for K.
        self.assertEqual(self.status("true; true && " + self.KILL), 137)
        self.assertEqual(self.status(f"true && {self.KILL} || true"), 0)
        self.assertEqual(self.status("true && true; " + self.KILL), -9)

    def test_background_children_keep_the_fork(self):
        # Bash execs here too, and the background `sleep` it leaves becomes
        # a zombie child of the exec'd program. wsh keeps the fork while a
        # background process runs, so the last command's parent is still the
        # shell; an exec in place would make it the shell's own parent. The
        # job sleeps far longer than the script lives, so it is live when the
        # last command starts however slow the machine is, and the test ends it.
        script = "sleep 30 >/dev/null 2>&1 & echo bg=$!; " + self.PPID
        done = subprocess.run([str(SHELL), "--no-config", "-c", script], env=ENV, capture_output=True,
                              stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
        bg = re.search(rb"bg=(\d+)", done.stdout)
        try:
            shell = re.search(rb"shell=(\d+)", done.stdout)
            ppid = re.search(rb"ppid=(\d+)", done.stdout)
            self.assertTrue(bg and shell and ppid, done.stdout)
            self.assertEqual(ppid.group(1), shell.group(1), "the last command ran in the shell's own process")
        finally:
            if bg:
                try:
                    os.kill(int(bg.group(1)), signal.SIGKILL)
                except ProcessLookupError:
                    pass
        # Once the job is gone it still execs, as Bash does.
        self.assertFalse(self.parent_is_shell("sleep .01 & wait; " + self.PPID))
        self.assertEqual(self.status("sleep .01 & wait; " + self.KILL), -9)

    def test_a_script_file_does_not_exec(self):
        with tempfile.TemporaryDirectory() as workdir:
            codes = []
            for command in ([BASH], [str(SHELL), "--no-config"]):
                path = pathlib.Path(workdir) / "k.sh"
                path.write_text(self.KILL + "\n")
                done = subprocess.run([*command, str(path)], env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
                codes.append(done.returncode)
            self.assertEqual(codes, [137, 137])


class NestedSubshellTests(unittest.TestCase):
    """A subshell that is the last command of a subshell runs in the same
    process, but still has its own traps, depth and (empty) job table."""

    def same(self, script):
        out = []
        for command in ([BASH, "-c", script], [str(SHELL), "--no-config", "-c", script]):
            done = subprocess.run(command, env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=SCRIPT_TIMEOUT, check=False)
            out.append((done.returncode, done.stdout))
        self.assertEqual(out[1], out[0], script)

    def test_inner_exit_trap_does_not_replace_the_outer_one(self):
        self.same("(trap 'echo outer' EXIT; (trap 'echo inner' EXIT))")

    def test_the_depth_counts_the_inner_subshell(self):
        self.same('( (echo "$BASH_SUBSHELL") )')

    def test_the_inner_subshell_starts_without_the_outer_jobs(self):
        self.same("( sleep 0.3 & ( jobs ) )")

    def test_a_trap_action_cleans_up_what_wait_and_jobs_report(self):
        self.same("trap '(exit 7) & wait %1; jobs; echo end' USR1; kill -USR1 $$")

    def test_a_subshell_forked_in_a_trap_starts_with_no_hold(self):
        self.same("trap '( (exit 7) & wait %1; jobs; echo end )' USR1; kill -USR1 $$")


@unittest.skipUnless(BASH_IS_REFERENCE, "compares job reports with Bash 5.2")
class JobTableTests(unittest.TestCase):
    """The `jobs` listing, `jobs -l`, the `+` and `-` marks and fg/bg without
    job control must match bash, under -c and as a script file."""

    def check(self, script, keep_line=False, ignore_job_text=False):
        with tempfile.TemporaryDirectory() as workdir:
            path = pathlib.Path(workdir) / "case.sh"
            path.write_text(script + "\n")

            def answer(shell, mode):
                command = [shell, "--no-config"] if shell == str(SHELL) else [shell]
                command += ["-c", script] if mode == "-c" else [str(path)]
                done = subprocess.run(command, env=ENV, capture_output=True, stdin=subprocess.DEVNULL,
                                      cwd=workdir, timeout=SCRIPT_TIMEOUT, check=False)
                stdout = re.sub(rb"\b\d{3,}\b", b"PID", done.stdout)
                stderr = re.sub(rb"(?m)^[^\n]*?: (line \d+: )?", rb"sh: \1" if keep_line else b"sh: ", done.stderr)
                stderr = re.sub(rb"\b\d{3,}\b", b"PID", stderr)
                if ignore_job_text:
                    # Bash execs the lone command of a coprocess and names it
                    # in the notice; wsh names the whole `coproc` command.
                    stderr = re.sub(rb"(?m)^(sh: .*?PID +\w+ +(?:\(core dumped\) )?).*$", rb"\1CMD", stderr)
                return (done.returncode, stdout, stderr)

            for mode in ("-c", "file"):
                actual = answer(str(SHELL), mode)
                # Bash races with its own children in some of these, rarely:
                # it may be asked again, wsh may not.
                for _ in range(3):
                    expected = answer(BASH, mode)
                    if actual == expected:
                        break
                self.assertEqual(actual, expected, (mode, script))

    def test_jobs_lists_two_jobs_with_marks(self):
        self.check("sleep 5 & sleep 6 & sleep 0.1; jobs; jobs -l; jobs -p; kill %1 %2")

    def test_jobs_long_pipeline_continuation(self):
        self.check("sleep 5 | sleep 6 | cat & sleep 0.1; jobs; jobs -l; kill %1")

    def test_current_and_previous_specs(self):
        self.check("sleep 5 & sleep 6 & sleep 7 & sleep 0.1; jobs %+; jobs %-; jobs %%; jobs %1; kill %1 %2 %3")

    def test_a_finished_job_stays_until_bash_drops_it(self):
        # A plain `jobs` drops reported jobs before listing, `jobs %N` after;
        # `kill` marks a job unreported; `wait` drops a job it reports twice.
        # The job sleeps first: Bash itself races when a child exits before it
        # has registered the job, and then varies the `+` mark run to run. The
        # parent then sleeps well past the job: polling `kill -0` cannot stand
        # in, since Bash reaps in its SIGCHLD handler and wsh reaps with the
        # next foreground command, and a foreground `sleep` poll makes Bash
        # itself vary with where the exit lands.
        settle = "sleep 1"
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; wait %1; jobs; echo end")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; jobs; jobs; jobs %1; echo $?")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; jobs; wait %1; echo $?; wait %1; echo $?")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; jobs; jobs %1; echo $?; jobs %1; echo $?")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; jobs; kill %1; echo $?; jobs; jobs; echo end")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; jobs; disown %1; echo $?; jobs; echo end")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; wait %1; echo $?; wait %1; echo $?; wait %1; echo $?")
        self.check(f"/bin/sh -c 'sleep 0.1; exit 3' & {settle}; wait %1; jobs %1; kill %1; echo $?")

    def test_kill_notices_name_a_subshell_or_coproc_and_substitutions_stay_quiet(self):
        # A forked `( )` execs its last external command as Bash does, so the
        # parent's notice shows the `( ... )` text; a nested `( ( K ) )` runs in
        # place, and command and process substitutions print no notice.
        k = "sh -c 'kill -9 $$'"
        for script in (
            f"( {k} )",
            f"( true; {k} )",
            f"( {k} ) >/dev/null",
            f"( {k} ) 2>&1",
            f"( ( {k} ) )",
            f"( ( true; {k} ) )",
            f"( {k}; )",
            f"( {k} ) | cat",
            f"( {k} ) &\nwait",
            f"( {k} ) && echo no",
            f"x=$( {k} ); echo x",
            f"cat <( {k} )\nsleep 0.2",
            f"coproc {k}\nsleep 0.3\nwait",
            f"coproc {{ {k}; echo hi; }}\nsleep 0.3\nwait",
        ):
            self.check(script)

    def test_a_job_reaped_during_wait_next_stays_for_the_job_builtins(self):
        # Job 1 ends only once job 2 has left the process table, which only the
        # shell's reaping during `wait -n` can cause. So job 2 is always reaped
        # inside the wait, however slowly the forks run, and no delay has to
        # outlast them. Each run starts by removing the earlier shell's file.
        waiter = (
            "n=0; until [ -s pid ] || [ $n -ge 1000 ]; do n=$((n+1)); sleep 0.01; done; read p < pid; "
            "n=0; while kill -0 $p 2>/dev/null && [ $n -lt 1000 ]; do n=$((n+1)); sleep 0.01; done; exit 5"
        )
        start = f"rm -f pid; /bin/sh -c '{waiter}' & /bin/sh -c 'echo $$ > pid; exit 7' & wait -n %1; "
        self.check(start + "kill %2; echo $?")
        self.check(start + "disown %2; echo $?")
        self.check(start + "jobs %2; echo $?; jobs %2; echo $?")
        self.check(start + "jobs; echo $?")

    def test_subshell_group_and_compound_job_text(self):
        # Bash prints its normalised command text for a subshell, a group and
        # a compound command: `( a; b )`, `{ a; }`, `if` over several lines.
        forms = [
            "( sleep 1; echo x )",
            "( sleep 1 && echo a || echo b )",
            "( sleep 1; )",
            "{ sleep 1; echo \"a b\"; }",
            "{ sleep 1 | cat; }",
            "( ( sleep 1 ) )",
            "{ { sleep 1; }; }",
            "( sleep 1 ) | cat",
            "{ sleep 1; } | { cat; }",
            "( sleep 1 ) 2>&1",
            "( sleep 1 ) >> /dev/null 2>&1",
            "{ sleep 1; } 3>&1 >&2",
            "( sleep 1; sleep 2 & )",
            "( a=1 sleep 1 )",
            "while true; do sleep 1; done",
            "until false; do sleep 1; done",
            "for i in 1 2; do sleep 1; done",
            "for ((i=0;i<1;i++)); do sleep 1; done",
            "if true; then sleep 1; else sleep 2; fi",
            "if true; then sleep 1; elif false; then :; fi",
            "case x in x|y) sleep 1;; z) :;; esac",
            "( if true; then sleep 1; fi )",
            "{ if true; then sleep 1; fi; sleep 2; }",
            "while true; do if true; then sleep 1; fi; done",
            "( for i in a; do while true; do sleep 1; done; done )",
            "f() { sleep 1; }; f | cat",
            "! ( sleep 1 )",
            "! { sleep 1; }",
            "! sleep 1 | cat",
            "( sleep 1 ) && ( sleep 2 )",
            "[[ -n x ]] && sleep 1",
            "sleep 1 && sleep 2 || sleep 3 | cat",
            "! sleep 1 && ! sleep 2",
            "sleep 1 &>/dev/null",
            "sleep 1 &>>/dev/null",
            "sleep 1 >&/dev/null",
            "sleep 1 <&-",
            "{ f() { sleep 1; sleep 2 & sleep 3 | cat; }; sleep 3; }",
            "( function g { sleep 1; }; sleep 2 )",
            "{ f() ( sleep 1 ) >/dev/null; sleep 3; }",
            "{ f() { g() { sleep 1; }; sleep 2; }; sleep 3; }",
            "sleep 1 <<E @\nx\nE\n",
            "sleep 1 <<-E @\n\tx\nE\n",
            "sleep 1 <<'E' @\n$x\nE\n",
            "sleep 1 <<E >/dev/null @\nx\nE\n",
            "sleep 1 <<A <<B @\na\nA\nb\nB\n",
            "{ sleep 1 <<E\nx\nE\nsleep 2; }",
            "{ if true; then sleep 1 <<E\nx\nE\nfi; }",
            "{ [[  -n x  ]]; sleep 1; }",
            "{ [[ -n x &&\n   -z \"a   b\" ]]; sleep 1; }",
            "{ [[ x =~ (a|  b) ]]; sleep 1; }",
            "{ ((i=1+2)); sleep 1; }",
            "{ (( i = 1 +   2 )); sleep 1; }",
        ]
        for form in forms:
            # `@` marks where `&` goes when the form continues on later lines.
            if "@" in form:
                head, _, body = form.partition("\n")
                self.check(head.replace("@", "&") + "\n" + body + "sleep 0.1; jobs; kill %1")
            else:
                self.check(form + " & sleep 0.1; jobs; kill %1")

    # Waits until the last background process is gone or a zombie, on a
    # condition rather than a fixed sleep, so a loaded machine cannot make
    # Bash still say "Running". The last `sleep` is a foreground wait that
    # always happens, where a job already dead would let the loop run zero
    # times and `jobs` list it (as Bash does) instead of the notice. The read
    # can fail as the process is reaped; that error is not under test.
    UNTIL_DEAD = ('p=$!; until [ ! -e /proc/$p ] || { read -r _ _ s _ 2>/dev/null < /proc/$p/stat; [ "$s" = Z ]; }; '
                  'do sleep 0.01; done; '
                  'sleep 0.01')

    def test_a_job_killed_by_a_signal_is_reported_as_bash_reports_it(self):
        for sig in ("-9", "-1", "-15", "-SEGV"):
            start = f"sleep 5 & kill {sig} $!; {self.UNTIL_DEAD}; "
            self.check(start + "echo a; echo b", keep_line=True)
            self.check(start + "jobs; echo a", keep_line=True)
            self.check(start + "wait; echo a", keep_line=True)
            self.check(f"sleep 5 & kill {sig} $!; wait %1; echo $?", keep_line=True)
            self.check(start + "jobs | cat; echo a", keep_line=True)
        self.check(f"sleep 5 & kill -9 $!; {self.UNTIL_DEAD}; exit 3", keep_line=True)
        self.check(f"sleep 5 &\nkill -9 $!\n{self.UNTIL_DEAD}\necho a\necho b", keep_line=True)
        for sig in ("-9", "-15", "-INT", "-SEGV"):
            self.check(f'sh -c "kill {sig} \\$\\$"; echo a', keep_line=True)

    def test_a_builtin_only_loop_on_kill_0_sees_a_finished_job_end(self):
        # Bash reaps the child in its SIGCHLD handler; `timeout` makes a
        # regression fail instead of hang.
        self.check("sleep 0.2 & until ! kill -0 $! 2>/dev/null; do :; done; echo gone")
        self.check("sleep 0.2 & p=$!; while kill -0 $p 2>/dev/null; do :; done; echo gone; wait $p; echo $?")
        self.check("sleep 0.2 & while kill -0 $!; do sleep 0.05; done 2>/dev/null; echo gone")
        self.check("(exit 3) & p=$!; until ! kill -0 $p 2>/dev/null; do :; done; wait $p; echo $?")
        self.check("sleep 0.2 &\nuntil ! kill -0 $! 2>/dev/null\ndo\n:\ndone\necho gone\njobs")

    def test_a_function_defined_in_a_command_string_is_named_environment(self):
        self.check("f() { sleep 0.3 & kill -9 $!; sleep 0.1; echo in; }; f; echo out", keep_line=True)

    def test_a_subshell_starts_without_the_parents_jobs(self):
        start = "sleep 0.3 & "
        self.check(start + "( jobs )", keep_line=True)
        self.check(start + "{ jobs; } | cat", keep_line=True)
        self.check(start + "(jobs) | cat", keep_line=True)
        self.check(start + 'x=$( (jobs) ); echo "[$x]"', keep_line=True)
        self.check(start + "jobs | cat", keep_line=True)
        self.check(start + 'x=$(jobs); echo "[$x]"', keep_line=True)
        self.check(start + "( jobs; echo in ); echo out", keep_line=True)

    def test_background_commands_ignore_interrupt_and_quit(self):
        # POSIX: an asynchronous command of a shell without job control starts
        # with SIGINT and SIGQUIT ignored. What it forks itself does not
        # inherit that, and `set -m`, a coprocess and a trap in the child all
        # lift it.
        for sig in ("INT", "QUIT"):
            self.check(f"sh -c 'kill -{sig} $$; echo alive' & wait; echo rc=$?")
            self.check(f"sh -c 'kill -{sig} $$; echo alive' | cat & wait; echo rc=$?")
            self.check(f"( sh -c 'kill -{sig} $PPID'; echo after ) & wait; echo rc=$?")
            self.check(f"{{ sh -c 'kill -{sig} $PPID'; echo after; }} & wait; echo rc=$?")
            self.check(f"f() {{ sh -c 'kill -{sig} $PPID'; echo after; }}; f & wait; echo rc=$?")
            self.check(f"( trap 'echo got' {sig}; sh -c 'kill -{sig} $PPID'; echo after ) & wait; echo rc=$?")
            self.check(f"coproc X {{ sh -c 'kill -{sig} $$; echo alive'; }}; cat <&${{X[0]}}; wait; echo rc=$?",
                       ignore_job_text=True)
        # What a background subshell or list forks keeps the default action.
        self.check("( sh -c 'kill -INT $$; echo alive' ) & wait; echo rc=$?")
        self.check("true && sh -c 'kill -INT $$; echo alive' & wait; echo rc=$?")
        self.check("grep SigIgn /proc/self/status & wait")
        self.check("{ grep SigIgn /proc/self/status; } & wait")

    def test_kill_notice_names_the_line_bash_has_read(self):
        # Bash has read a whole compound command before it runs, so a notice
        # raised inside it names the closing `)`, `}`, `fi` or `done`; a
        # `for`, `case` or function names its own header line.
        start = "sleep 5 &\n"
        body = "kill -9 $!\n  sleep 0.2\n"
        forms = [
            "{ " + body + "}",
            "( " + body + ")",
            "if true; then " + body + "fi",
            "while true; do " + body + "  break\ndone",
            "for i in 1; do " + body + "done",
            "case 1 in 1) " + body + ";;\nesac",
            "f() { " + body + "}\nf",
            "{ kill -9 $!; sleep 0.2\n  for i in 1\n  do\n  :\n  done\n  :\n  }",
        ]
        for form in forms:
            self.check(start + form + "\necho end", keep_line=True)

    def test_kill_notice_line_after_a_loop(self):
        k = "sh -c 'kill -9 $$'"
        # The loop's header line does not outlive the loop.
        self.check("{\n  for i in 1; do :; done\n  " + k + "; }", keep_line=True)
        self.check("{\n  case 1 in 1) :;; esac\n  " + k + "; }", keep_line=True)

    def test_fg_and_bg_without_job_control(self):
        self.check("fg; echo rc=$?; bg; echo rc=$?; sleep 5 & sleep 0.1; fg %1; echo rc=$?; bg %1; echo rc=$?; kill %1")


class BackgroundProcessTests(unittest.TestCase):
    """Background processes without job control: what `wait N` names, what
    a disowned process leaves behind and what an asynchronous command reads.
    Standard output and the status must match Bash, under -c and as a file."""

    def check(self, script, stdin=b"hi\n"):
        with tempfile.TemporaryDirectory() as workdir:
            path = pathlib.Path(workdir) / "case.sh"
            path.write_text(script + "\n")
            (pathlib.Path(workdir) / "in.txt").write_bytes(b"from-file\n")
            for mode in ("-c", "file"):
                out = []
                for shell in (BASH, str(SHELL)):
                    command = [shell, "--no-config"] if shell == str(SHELL) else [shell]
                    command += ["-c", script] if mode == "-c" else [str(path)]
                    done = subprocess.run(command, env=ENV, capture_output=True, input=stdin,
                                          cwd=workdir, timeout=SCRIPT_TIMEOUT, check=False)
                    out.append((done.returncode, done.stdout))
                self.assertEqual(out[1], out[0], (mode, script))

    def test_wait_with_a_number_names_a_pid_not_a_job(self):
        # `wait 3` is pid 3, never job 3: that takes `%3`.
        self.check("(sleep .1; exit 42) & p=$!; for i in 1 2 3 4; do sleep .3 & done; "
                   "wait 3 2>/dev/null; echo r=$?; wait %3; echo j=$?; wait \"$p\"; echo p=$?")

    def test_a_disowned_process_is_still_reaped(self):
        # Bash keeps reaping it, so no zombie stays; `wait` reports 0 for it.
        self.check("sleep .05 & p=$!; disown; sleep .3; "
                   "[ -e /proc/$p ] && echo zombie || echo reaped; wait $p; echo w=$?; jobs; wait; echo end")
        self.check("(sleep .1; exit 7) & p=$!; disown; wait $p; echo w=$?")

    def test_an_asynchronous_command_reads_dev_null(self):
        # POSIX: without job control an asynchronous list reads /dev/null
        # unless its input is redirected, by itself or an enclosing command.
        for script in (
            "cat & wait",
            "true && cat & wait",
            "true && read v & wait; echo \"[$v]\"",
            "true && { read v; echo \"[$v]\"; } & wait",
            "(cat) & wait",
            "{ cat; } & wait",
            "f() { cat; }; f & wait",
            "exec <in.txt; cat & wait",
            "x=$(cat & wait); echo \"[$x]\"",
            "{ cat & wait; } | cat",
            # Input a redirection or a pipe gave it stays.
            "cat <&0 & wait",
            "cat <in.txt & wait",
            "(cat) <in.txt & wait",
            "{ cat & wait; } <in.txt",
            "(cat & wait) <in.txt",
            "( (cat) & wait ) <in.txt",
            "echo piped | { true && cat & wait; }",
            "cat | cat & wait",
            "if :; then cat & wait; fi <in.txt",
            "f() { cat & wait; } <in.txt; f",
            "f() { cat & wait; }; { f; } <in.txt",
        ):
            self.check(script)

    def test_a_simple_command_redirection_does_not_reach_its_async_commands(self):
        # Only a compound command's redirection sets Bash's `stdin_redir`:
        # inside `f <file` an asynchronous command reads /dev/null, so the
        # file stays for f's foreground readers.
        for script in (
            "f() { read x & wait; read y; echo \"y=$y\"; }; f <in.txt",
            "f() { cat & wait; }; f <in.txt; echo end",
            "f() { cat & wait; }; f <in.txt & wait; echo end",
            "f() { cat & wait; }; f <in.txt | cat; echo end",
            "f() { cat & wait; }; g() { f; }; g <in.txt; echo end",
            "eval 'cat & wait' <in.txt; echo end",
        ):
            self.check(script)

    def test_a_coprocess_keeps_its_pipe_for_its_async_commands(self):
        # The coprocess reads the shell's pipe, so `cat &` inside it does too.
        self.check('coproc { cat & wait; }; echo abc >&"${COPROC[1]}"; '
                   'read -t 2 x <&"${COPROC[0]}"; echo "x=$x"')


class ChldCoalescingTests(unittest.TestCase):
    """Bash coalesces two SIGCHLDs that arrive together and so sometimes runs a
    CHLD trap once fewer than the number of exits. wsh runs the trap once per
    exit, so these pin wsh to the exact count and accept either count from Bash."""

    def check(self, script, tail, exits):
        with tempfile.TemporaryDirectory() as workdir:
            b_status, b_out, _ = run("bash", script, workdir)
            w_status, w_out, _ = run("wsh", script, workdir)
        self.assertEqual(w_status, b_status)
        self.assertEqual(w_out, b"chld\n" * exits + tail)
        body = b_out[: len(b_out) - len(tail)]
        self.assertTrue(b_out.endswith(tail))
        self.assertIn(body, (b"chld\n" * exits, b"chld\n" * (exits - 1)))

    def test_two_background_children(self):
        self.check("trap 'echo chld' CHLD; (exit 1) & (exit 2) & wait", b"", 2)

    def test_two_children_under_set_m(self):
        self.check("set -m; trap 'echo chld' CHLD; (exit 1) & (exit 2) & wait", b"", 2)

    def test_a_signal_the_shell_sends_itself_is_counted(self):
        self.check("trap 'echo chld' CHLD; (exit 1) & wait; kill -CHLD $$; echo end", b"end\n", 2)

    def test_a_disowned_exit_is_counted(self):
        self.check("trap 'echo chld' CHLD; (exit 0) & disown; (exit 0) & sleep 0.3; echo end", b"end\n", 3)


class NativeSyntaxTests(unittest.TestCase):
    """wsh's own statements keep working next to their Bash namesakes."""

    def test_let_binding_with_spaces_is_the_native_statement(self):
        with tempfile.TemporaryDirectory() as workdir:
            status, out, _ = run("wsh", 'let x = 4; let y = x * 2; echo $x $y', workdir)
        self.assertEqual((status, out), (0, b"4 8\n"))


for _name, _script, _stderr, _piped, _attempts in CASES:
    setattr(ScriptTests, f"test_{_name}", make(_name, _script, _stderr, _piped, _attempts))

if __name__ == "__main__":
    unittest.main()
