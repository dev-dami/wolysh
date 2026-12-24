# Language guide

wolysh keeps command execution and language expressions in distinct positions.
At statement level, a leading keyword starts a language construct; otherwise,
the line is a command.

| Statement starts with | Meaning |
| --- | --- |
| `let`, `env` | Define a value or update an environment variable |
| `if`, `for`, `while` | Control flow |
| `fn`, `return` | Define a function or return its status |
| `alias`, `break`, `continue` | Aliases and loop control |
| `{`, `!` | Brace group in the current shell, or a negated pipeline |
| Anything else | Run a command or pipeline |

## Values and control flow

```text
let name = "wsh"
let count = 4 * (10 + 2)
let parts = split("a:b:c", ":")

env PATH += "/opt/bin"
env EDITOR = "hx"

if count > 10 {
    print "large"
} else {
    print "small"
}

for file in src/*.zig { print file }
while count > 0 { let count = count - 1 }
```

`$name` and `${name}` expand values in command words. In a language expression,
a bare identifier that names a variable refers to that value. Numeric-looking
values compare numerically; `+` adds numbers and concatenates strings.

## Functions and expressions

```text
fn build(mode = "debug") {
    cargo build --profile $mode
}

let mode = "release"
if exists("Cargo.toml") { build $mode }
```

Expressions support `or`/`||`, `and`/`&&`, comparisons, arithmetic, unary
operators, lists, and function calls. Built-in expression functions include:

```text
exists(p)  is_dir(p)  is_file(p)  is_link(p)
len(x)  empty(x)  int(x)  str(x)  abs(n)  min(..)  max(..)
upper(s)  lower(s)  trim(s)  basename(p)  dirname(p)
env(name, fallback)  contains(s, sub)  starts_with(s, prefix)
ends_with(s, suffix)  split(s, sep)  join(list, sep)
```

Expression functions belong in expressions, not as command arguments. For
example, use `let length = len("abc")`, not `print len("abc")`.

### Autoloaded functions

A command that is not a function, builtin or alias is looked up as
`NAME.wsh` in each directory of `$wsh_function_path` (a `:`-separated list;
the default is `$XDG_CONFIG_HOME/wsh/functions`, else
`~/.config/wsh/functions`) before `PATH` is searched. The file is sourced
once and, if it defines `NAME`, the function runs with the arguments. A file
may use `name() { ... }` or `fn name ... { }`. A file that does not define
`NAME` is not sourced again, and the command falls through to `PATH`. The
directories are listed once and read again when a directory changes. It runs
in interactive shells only; scripts and `-c` behave as Bash does unless
`wsh_autoload=1` is set in the environment or the script. A pipeline stage is
sourced in its own process, so the file cannot change the parent shell. It does
nothing while the directory does not exist.

`funcsave NAME...` writes each defined function's source (as
`declare -f NAME` prints it) to `NAME.wsh` in the first directory,
creating it; `funcsave -d DIR NAME` writes to `DIR`. A name that is not a
function is an error with status 1. `type NAME` reports an autoloadable name
as `a function autoloaded from PATH`. Highlighting treats such names as
commands and completion offers them.

## Command words and expansions

```text
$var  ${var}  ${#var}  ${var:-fallback}  ${var:+alt}
$?  $$  $!  $0  $1  $2  $#  $@  $*  $-
$(command)  `command`  $((expr))  "quoted"  'literal'  ~  ~/path
*  ?  [abc]  >  >>  <  2>  2>>  2>&1  <&  >&  &>  <<WORD  <<-WORD  <<<word
|  &&  ||  &  ;  !  { ...; }
```

Field splitting and globbing apply to unquoted expansions, and `IFS` decides
where fields split (default: space, tab, newline). `"$value"` does not split,
and a quoted `"*"` remains literal. Comments start with `#`.

Arithmetic expansion evaluates an integer expression and substitutes the
result. `$10` follows the POSIX single-digit rule and means `$1` followed by a
literal `0`; write `${10}` for the tenth positional parameter.

```text
let n = 3
echo $((n * 2 + 1))     # 7
echo {a,b}/config       # a/config b/config
echo file{1..3}.log     # file1.log file2.log file3.log
```

Brace expansion covers comma lists and numeric ranges, and runs before
globbing. Arithmetic expansion covers the common integer operators; it is not
a complete POSIX arithmetic implementation.

Redirections apply from left to right, so `command 2>&1 >out.txt` sends stderr
to the original stdout and stdout to the file. File descriptors above 2 are
accepted (`3>log`), as are the duplication and shorthand forms `<&`, `>&`, and
`&>`. An unquoted here-document delimiter enables variable and command
substitution; quoting any part of the delimiter keeps the body literal, and a
`<<-` delimiter strips leading tabs from the body. `<<<word` feeds one word
plus a newline as standard input:

```text
cat <<EOF
Hello, $USER
EOF

cat <<'EOF'
The text $USER stays literal.
EOF

cat <<-EOF
	leading tabs are stripped
	EOF

tr a-z A-Z <<< "here string"
```

Parenthesized command groups run in a child shell process. Variable, directory,
and exit-state changes inside them do not affect the parent; groups can be
pipeline stages. Braced groups run in the current shell, so their changes
persist. Background braced groups (`{ ...; } &`) run in a child process and
register as jobs. `!` negates a pipeline's status, and a `NAME=value` prefix applies to
one command only:

```text
(cd /tmp; pwd)
(printf 'hello\n') | wc -l
{ cd /tmp; pwd; }
! grep -q pattern file
LC_ALL=C sort names.txt
```

Named function parameters are local to each call and restore enclosing bindings
on return, including during recursion. `$0` stays the script name inside a
function, and `source file arg...` gives
the sourced file its own positional parameters.

## Interactive shell

The line editor provides syntax highlighting, history suggestions, tab
completion for commands/paths/variables, typo suggestions for command names,
and a git-aware prompt. Fuzzy matching uses a Bloom-style character filter
before bounded edit-distance checks; regular command lookup does not run it.
The shell caches up to 64 recent failed command names per session and can show
their best correction inline; press Right to accept it.

History suggestions are ranked by frecency and context. Among the history
entries that start with what you typed, wsh scores each one by how recently it
was entered (halving every week), how often it was entered (each doubling
counts), whether it was entered in the current directory, in a directory of
the same project (this one, or under it, or above it), or right after the
command you just ran there, whether it was entered on the git branch that is
checked out now (within the same project), whether it succeeded, and what you
did the last time it was offered. The highest score wins and equal scores go to the newest
entry, so a workflow you repeat in a repository, `zig build test` after
`zig fmt` for example, comes up before a one-off you typed once. A command
whose latest run exited non-zero is suggested only when no successful command
matches. The ranking looks at the newest 10000 entries at most, which keeps a
suggestion cheap on a history of any size. `let suggest = "recent"` always
takes the newest match instead.

Accepting a suggestion with Right, End or Alt-F at the end of the line, and
typing past one to run something else, both count: the command you took gains
score for the prefix it was shown for and the one you passed over loses it.
That feedback lives in the session and in
`$XDG_DATA_HOME/wsh/history.feedback` beside the history file, one append-only
line per reaction, compacted when the shell starts or when it grows past a few
hundred lines (under the history lock, so notes from other shells are kept);
only its last megabyte is read.

The history file (format v3) records the git branch with each entry, so two
branches of one checkout are told apart, which the directory alone cannot do.
wsh reads the branch from the repository's `HEAD` (walking up from the current
directory to `.git`, a directory or the `gitdir:` file of a linked worktree)
and runs no git. It costs one `stat` per suggestion and a read only when
`HEAD` changes. The branch is empty outside a repository and on a detached
`HEAD`, and an entry with no branch gets no branch boost. The branch is stored
in a side line after the entry (`=@TAG`, tab, branch), which a v3 wsh skips, so
an older wsh sharing the file reads and appends to it unharmed; it loses the
branches only if it trims or forgets entries and rewrites the file. The
repository is looked at again before each prompt, so a `git init` in the
current directory is seen at once. Older history files (v2 and plain) load as
they are and are rewritten as v3 the first time a command is saved.

When no history entry matches, the suggestion is what Tab would insert, if
that is unambiguous: the rest of a file, directory, command or variable name,
as fish shows it. Only names that the shell can find without running a
program are suggested, and a completion function never runs for a hint.

Highlighting follows fish. A command word is green when it resolves, cyan
for builtins, functions and aliases, and red when it does not. An argument that
names an existing file or directory (after `~` expansion, relative to the
current directory) is underlined; words with glob characters, `$` or quotes
are skipped, and a frame makes at most 16 such checks, however many lines it
has. An unterminated quote
and an unmatched `)` or `}` show in the error colour.

The colours come from config variables: `color_command`, `color_error`,
`color_param` (arguments), `color_quote`, `color_operator`, `color_comment`,
`color_suggestion` (the autosuggestion) and `color_path` (extra attributes for
existing paths, underline by default). A value is a space-separated list of
`black red green yellow blue magenta cyan white`, their `bright-` variants,
`bold`, `dim`, `italic`, `underline`, or `#rrggbb` for truecolor, for example
`let color_command = "bold #5fd7ff"`. An unset or invalid value keeps the
built-in colour.

### Keys

`set -o vi` in your config switches to vi keys, and `set -o emacs` back to these.

| Key | Action |
| --- | --- |
| Up / Down | Move up or down a screen row, keeping the column; browse history from the first or last row |
| `Ctrl-P` / `Ctrl-N` | Browse history |
| `Ctrl-R` | Search history (Esc or an arrow key keeps the match for editing) |
| Tab | Complete commands, paths, and variables; open the completion menu |
| Right | Accept suggestion or move right |
| Alt-F / `Ctrl-Right` / Alt-Right | Move a word right; at the end of the line, accept the next word of the suggestion |
| Alt-B / `Ctrl-Left` / Alt-Left | Move a word left |
| Home / End, `Ctrl-A` / `Ctrl-E` | Start / end of the current line; End and `Ctrl-E` at the end accept the suggestion |
| `Ctrl-U` / `Ctrl-K` | Kill to the start / end of the current line |
| Alt-Enter | Insert a new line without running the command |
| `Ctrl-_` / Alt-/ / `Ctrl-Shift-Z` | Undo / redo (Alt-/ and Ctrl-Shift-Z, where the terminal sends it; vi normal mode uses `u` and `Ctrl-R`) |
| Alt-R | Bring back the line `Ctrl-C` cancelled (`recall-cancelled`) |
| `Ctrl-C` / `Ctrl-D` | Cancel line / exit on empty input |
| `Ctrl-Z` | Suspend the foreground job |

`Ctrl-C` keeps the line it cancels (it never enters history). At the next
prompt, Up on an empty line offers that line first and then your history, and
Alt-R brings it back too. Only one line is kept; running any command drops it.
Redo steps forward after an undo; typing anything else clears what undo could
redo.

While a word under the cursor has an unquoted `*`, `?` or `[...]` and is an
argument, a dim hint after the line shows how many paths it matches
(`→ 12 files`, `→ no match`, `→ 1000+ files`). It is worked out once per word,
stops counting at 1000, and is skipped for `**` patterns and for directories on
network file systems. The walk is also capped in the entries it reads and the
directories it opens, so a huge directory cannot stall the editor; when the cap
is hit with matches already found, the hint reads `→ many`, and with none found
it says nothing. A history suggestion takes the place of the hint, and Tab
completes the word as before.

Enter on an unfinished command (an open quote, `if` or `{`, a trailing `|`,
`&&`, `||` or `\`, an open heredoc) starts the next line, indented by the
nesting so far, instead of running it. `Ctrl-C` cancels.

When Tab finds several candidates and no longer common prefix to insert, a
completion menu opens below the command line. It lays the candidates out in
columns that fit the terminal, takes at most half the screen, and
ends with an "…and N more" row when the list is longer. While it is open:

| Key | Action |
| --- | --- |
| Tab / Shift-Tab, Down / Up | Select the next / previous candidate |
| Right / Left | Select the candidate in the next / previous column |
| Enter | Keep the selected candidate and close the menu (the line is not run) |
| Esc / `Ctrl-G` | Close the menu and put back the word you typed |
| Any other key | Close the menu, then act as usual |

As you type, the shell decides how much of what it knows is worth showing.
It sorts the candidates for the word at the end of the line into tiers and
uses only what it can find without running a program (files, commands,
variables, options and subcommands read earlier):

| Tier | When | What shows |
| --- | --- | --- |
| High | One candidate, or one dominates: your history already completes it, or every candidate shares four or more characters beyond what you typed | Only the dim inline suggestion (`git ch` shows `eckout main`), no list |
| Medium | Up to twice `autocomplete_rows` candidates (default 4, so 8) | A compact list, best first, in at most `autocomplete_rows` rows |
| Low | More candidates than that, or a one-character word | Nothing until Tab, which opens the full menu, and no inline completion either; a history suggestion still shows inline |
| None | No candidates | Nothing, and no "no matches" message |

Each edit works out one prediction (the history suggestion, the candidates and
the tier), and the inline suggestion and the list both read it.

The list does not flicker. Once it shows for a word it stays until the count
passes three times `autocomplete_rows` or you move to another word.

`let autocomplete = "auto"` is the default and behaves as above. `"always"`
lists the candidates whenever there are some, and `"tab"` lists only on Tab.
`true` and `false` still work and mean `"always"` and `"tab"`.
`let autocomplete_rows = 6` changes the row limit.
While it shows:

| Key | Action |
| --- | --- |
| Tab | Complete as usual; when that opens the menu, select the first candidate |
| Down / Shift-Tab | Select the first / last candidate |
| Esc | Hide the list until the next edit |
| Any other key | Edit the line as usual; the list follows |

The selected candidate replaces the word in the line as you move. Enter with
nothing selected closes the menu and runs the line. The menu is redrawn in
place and erased when it closes, so it never stays in the scrollback. When the
command fills the screen, it scrolls to keep the cursor's line and a few rows
of the menu in view. A screen under four rows has no menu: Tab rings the bell.

Candidates the shell knows something about get a dimmed description in
parentheses, lined up after the names:

| Candidate | Description |
| --- | --- |
| Builtin | Its one-line summary, as `help` lists it |
| Function / keyword | `function` / `keyword` |
| Alias | `alias: ` and its text |
| Command on `PATH` | `command` |
| Variable (`$HO<Tab>`) | Its value, cut to fit, with control characters shown as `^X` |
| Directory / symlink / executable file | `directory` / `link` / `executable` (a plain file has none) |
| Option (`ls -<Tab>`) | Its text from the command's `--help` |
| Subcommand, git ref, process, man page, script | See the table below |

With colours on, file names in the menu are coloured as `ls` colours them,
from `LS_COLORS` (directories, links and executables have the GNU colours
when it is not set).

Descriptions use fewer columns, so the menu may need more rows. When the
terminal is too narrow for them, they are dropped before any name is cut.
Words from `complete` / `compgen` specs have no descriptions. Only the menu
shows them; a single match or a common prefix is inserted as before. Command
completion also offers reserved words such as `while` and `done`, as Bash's
does.

When no candidate starts with the word, completion tries again: first
without case, then for names that hold the word anywhere (`cat ocad` finds
`avocado`), then for names with the letters of the word in order that also
start with its first letter (`cat aprct` finds `apricot`). The best fuzzy
matches come first. In command position, typo corrections take the place of
the fuzzy pass. A `complete` / `compgen` specification is never widened.

A path whose directories do not exist as typed is read as abbreviations, as
in zsh: `cat /u/lo/b<Tab>` completes in `/usr/local/bin/`, and
`cd s/int<Tab>` gives `src/interactive/`. Each abbreviated directory matches
the directories whose names start with it, ignoring case. After `=` in
`--file=src/ma`, `if=/dev/` or `PREFIX=~/lo`, the value completes as a path.

Commands without a `complete` specification get these completions. Only a
program installed in a system directory (`/usr`, `/bin`, `/opt`, ...) or a
compiled program runs with `--help` for a plain Tab; a script of your own
runs only when you complete a word that starts with `-`. Help output is read
once per session.

| Command | Completes |
| --- | --- |
| Any program, word starting with `-` | Options from its `--help` (or the subcommand's), with their descriptions, in the order the help lists them; options already on the line are left out |
| Any program, first or second argument | Subcommands its `--help` lists under a heading such as "Commands:" (`docker`, `docker container`, `go`, `pip`, `rustup`, `apt`, ...), with their descriptions |
| Any program, after an option that takes a value | What the help names the value: directories for `DIR`, users for `USER`, groups for `GROUP`, hosts for `HOST`, signals for `SIGNAL`, else paths (`tar -C <Tab>`) |
| `sudo -u`, `sudo -g`, `env -u` | Users, groups, variable names; the command after the prefix and its options completes as a command |
| `su`, `passwd`, `id`, `groups`, `usermod`, `userdel` | User names |
| `chown`, `chgrp` | Users, and groups after `user:`; groups for `chgrp` |
| `cd`, `pushd` | Directories, and the directories under each `CDPATH` entry (described by the entry) |
| `git` | Subcommands with their descriptions, options, remotes, branches / tags / remote branches (described as such); for `git add` and `git restore`, the modified, deleted and untracked files |
| `make` | Targets of the makefile |
| `ssh`, `scp`, `sftp`, `rsync` | Hosts from `~/.ssh/config` and `~/.ssh/known_hosts` |
| `kill` | Your process ids, described by their names; signals after `-` or `-s`; job specs after `%` |
| `pkill`, `killall`, `pgrep`, `pidof` | The names of your processes |
| `fg`, `bg`, `wait`, `disown` | Job specs |
| `unset`, `export`, `declare`, `local`, `readonly`, `let` | Variable names, described by their values |
| `alias`, `unalias` | Alias names, described by their text |
| `help` | Builtins, described by their summaries |
| `which`, `type`, `whereis`, `hash` | Command names |
| `man` | Page names from `MANPATH`, described by their section; `man 3 <Tab>` keeps section 3 |
| `npm`, `pnpm`, `yarn`, `bun` | Subcommands, and the `scripts` of the nearest `package.json` for `run` (and in place of a subcommand for all but npm) |
| `cargo`, `zig` | Subcommands from `cargo --list` / `zig help`, the options of a subcommand, and `zig build` steps |
| `systemctl` | Subcommands, and units with their descriptions (`--user` is honoured) |

### Failure hints

When an interactive command fails, wsh prints at most two dim lines between
its output and the next prompt, naming the next step. Hints never run
anything: they only say what you could type.

| When | Hint |
| --- | --- |
| Exit 127, and the distribution's `command-not-found` handler is installed | `<name> is not installed — apt install <package>` |
| Exit 127, with no inline correction | `did you mean <command>?` |
| Exit 126, or a command word naming a file without an executable bit | `./x is not executable — chmod +x ./x` |
| A failed `cd` or `pushd` | `no directory srcc — did you mean src?`, the closest existing sibling directory |
| A failure on a line that names a port, while that port is listening | `port 3000 is used by node (pid 2841) — ports 3000 for details`; a port with two owners names both (`node (pid 2841), nginx (pid 77)`), and more are left to `ports` |
| `git ...` with exit 128 where the directory has no `.git` above it | `not a git repository — git init starts one` |

The rows are in the order the rules are considered, and nothing is printed
when none applies. A name the shell already corrected inline is not repeated, and
the package lookup only runs when there is nothing to suggest. The port rule
reads the arguments themselves (`PORT=3000`, `-p 3000`, `--port 3000`,
`--port=3000` and `:3000` anywhere). A port is only reported when the failed
line names it: an exported `PORT` with no mention on the line is not evidence.
The not-installed lookup asks the `command-not-found` handler for at most
300 ms, so a stalled handler cannot hold up the next prompt. `ports` shows
the full table. `let recovery_hints = false` turns hints off.

`ports [PORT...]` lists the TCP sockets in LISTEN state, from `/proc` (on
macOS, from the kernel's process information), as
port, pid and command, in port order; with operands it shows only those
ports and exits 1 when nothing listens on them. macOS shows only your own
processes' sockets unless you are root:

```sh
ports 3000
```

`jobs`, `fg`, `bg`, and `wait` support `%1`, `%+`, and command prefixes.
Foreground jobs receive the terminal and run in their own process groups.
`wait -n` blocks until a job completes; optional operands limit which jobs it
can return. `wait -n` returns 127 when no eligible running or completed job
remains. Already completed jobs retain their exit status until consumed.

Job lines follow Bash: `[1]+  Stopped                 sleep 10`, with the state padded to
24 columns, `+` for the current job, `-` for the previous one and a blank mark for the
others. `jobs -l` adds the process id and puts each further process of a pipeline on its
own line. A job that finished before the next background job started shows `Done` without
a mark, as in Bash. `fg` and `bg` print `no job control` in a shell without it. A
subshell, group or compound command is shown as Bash prints it: `( sleep 1; echo x )`,
`{ sleep 1; }`, and `if`, `while`, `for` and `case` spread over lines.

`wait N` takes a process id (a job's process or any child of the shell), never a
job id: use `wait %N` for a job, as in Bash. A disowned job's processes are still
reaped when they exit.

In a shell without job control (a script, `-c`, anything but an interactive shell
or `set -m`) a background command reads `/dev/null` as standard input, as POSIX
asks and Bash does, unless its input is redirected (`cmd < file &`) or the shell's
input is already a pipe or a redirection (later pipeline stages, a coprocess,
`{ cmd & } < file`). As in Bash, only a compound command's redirection counts:
inside `f < file` a `cmd &` reads `/dev/null` and leaves the file to `f`. With job control it keeps the terminal. `wsh -c` execs its last simple external
command as Bash does, but keeps the fork while a background process is running so
the shell can reap it.

Interactive shells define `la` as `ls -A` and `lh` as `ls -lh` by default;
configuration can override either alias.

### Abbreviations

`abbr -a NAME EXPANSION...` (or `abbr NAME EXPANSION...`) defines a
fish-style abbreviation. Unlike an alias, the editor replaces it as you type:
Space or Enter after `NAME` in command position (the first word of a line, or
the first after `|`, `&&`, `||` or `;`, and still the command after leading
redirections such as `2>/dev/null gs`) swaps in the expansion, so you see the
full text before it runs and history records it. Quoted or escaped words never
expand, and neither does the word after a redirection operator (`> gs` names a
file). Space puts the cursor after the expansion and a space; undo
(Ctrl-_) brings back the abbreviation as you typed it. `abbr`, `abbr -l` and
`abbr --show` list definitions as re-runnable `abbr -a` lines, `abbr -e NAME`
erases one, and `abbr -q NAME` exits 0 if it exists. The highlighter shows an
abbreviation in command position as a valid command. Scripts and `wsh -c`
accept the builtin, but nothing expands there.

Builtins include `cd`, `pwd`, `echo`, `print`, `printf`, `exit`, `export`,
`unset`, `alias`, `unalias`, `abbr`, `jobs`, `fg`, `bg`, `wait`, `parallel`, `out`, `ports`, `history`, `read`,
`test`, `source`, `eval`, `shift`, `type`, `command`, `builtin`, `local`,
`readonly`, `trap`, `umask`, `kill`, `exec`, `pushd`, `popd`, `dirs`, `fc`,
`enable`, `bind`, `caller`, `compopt`, `suspend`, `workspace`, and `:`.
`echo` accepts bundled flags such as `-ne` and interprets escapes; other
commands resolve through `PATH`.

## Workspace awareness

The shell reads the project around the current directory once and remembers
it, so completion can offer what that project actually contains:

```text
zig build <Tab>                 the steps `build.zig` declares, described
docker compose up <Tab>         the services of the compose file
docker-compose logs <Tab>       the same, for the hyphenated command
cargo run -p <Tab>              the package names of the `[workspace] members` of Cargo.toml
cargo build --bin <Tab>         the `[[bin]]` names of Cargo.toml
```

Detection walks up from the current directory to the nearest one holding a
marker — `package.json`, `Cargo.toml`, `build.zig`, `compose.yaml` (or
`compose.yml`, `docker-compose.yml`), `Makefile`, `pyproject.toml`,
`requirements.txt`, `.venv`, `venv` or `.git` — and stays cached until a
marker's mtime changes. `zig build -l` is the one answer that costs a
process and would run the project's code, so completion does not run it:
the steps are read from `build.zig` as text, picking out its
`b.step("name", "description")` calls, and cached until the file changes.
Steps a build script adds by other means do not show. `let workspace_exec =
true` lets completion run `zig build -l` instead, on the first completion
that needs it and never on the prompt path; leave it off for projects you do
not trust. It compiles `build.zig` first, which takes seconds on a cold
cache, so Tab never waits for it: the listing (and `zig build --help` for
`zig build -<Tab>`) runs in the background, Tab waits at most 150 ms and
otherwise shows the steps read from `build.zig`, and a later Tab shows the
real list. It runs once per `build.zig` change, in its own process group
that `wait`, `jobs` and `$!` never see. Only a listing that exits with
status 0 is kept; one that fails is not retried for 30 s. One still running
after 120 s is killed with everything it started, and so is one whose shell
was killed. `exec` and `exit` stop a listing still running. A Node project's `package.json` scripts, a Makefile's targets
and a compose file's services come from reading the file, not from running
it.

`workspace` prints the same answer as one block:

```text
$ workspace
root: /home/dami/shop
  git: main
  node: shop
  scripts: dev test
  cargo: shop-cli
  members: shop-core shop-cli
  bins: shop
  zig steps: install test
  make: all clean
  compose: web db
  python: pyproject.toml
  venv: /home/dami/shop/.venv
```

Python virtualenvs work as they do in a shell that has run
`source .venv/bin/activate`, without running it: an interactive shell that
sets `let python_venv = true` puts the nearest `.venv/bin` or `venv/bin` at
or above the current directory first on `PATH`, sets `VIRTUAL_ENV`, and puts
back what was there before when you leave. Only what the shell added is
undone: a `.venv/bin` that was already on `PATH`, or an inherited
`VIRTUAL_ENV`, stays, and turning `python_venv` off inside the project undoes
the activation too. It is off by default, and scripts
resolve commands as Bash does, so a script never sees it.

## Node projects and tools written for Bash

An interactive shell runs a command that `PATH` does not have from the
nearest `node_modules/.bin` at or above the current directory, as `npx`
would find it: `vite`, `eslint` or `tsc` run without `npx`, are highlighted
as commands and complete in command position (described as
`node_modules/.bin`). `PATH` always wins, so a project cannot replace `ls`
or `git`. Scripts resolve commands as Bash does and never look there.
`let node_bin = false` turns it off.

Entering a directory with an `.nvmrc` or `.node-version` (in it or above
it) puts the bin directory of that Node version first on `PATH`, using the
versions nvm (`$NVM_DIR`, default `~/.nvm`) or fnm (`$FNM_DIR`,
`~/.local/share/fnm`, `~/.fnm`) installed. No nvm code runs, so it costs a
few file checks. The file may name `20`, `v20.11`, `20.11.0`, `node` or an
nvm alias such as `lts/iron`. wsh says `wsh: node v20.11.1 (.nvmrc)` when it
switches and names a version that is not installed once. Leaving the
project takes the entry off `PATH` again. `let node_switch = false` turns it
off.

Setup that other shells need a plugin or a port for runs as it is, because
wsh runs Bash code:

| Tool | Setup |
| --- | --- |
| npm, pnpm, yarn completion | `eval "$(npm completion)"`: npm's own Bash completion answers Tab |
| nvm | `source "$NVM_DIR/nvm.sh"`: the real `nvm` function, no `nvm.fish` or `bass` |
| Python virtual environments | `source venv/bin/activate` and `deactivate`, no `activate.fish` |
| Rust, Go, SDK environment files | `source ~/.cargo/env` and similar `env` files |
| `.env` files | `set -a; . ./.env; set +a` or `export $(grep -v '^#' .env \| xargs)` |
| Prompt tools | `eval "$(starship init bash)"`: its `PROMPT_COMMAND` hook runs |

## Updating

`wsh update` replaces the running `wsh` with the latest release from
GitHub. It needs curl or wget and tar. It checks the archive against its
SHA-256 file, runs the new binary to check that it reports the release
version, and only then renames it over the old one, so a failed update
changes nothing. `wsh update --check` only reports the installed and the
latest version, and `--force` installs the latest release even when it is
not newer. A binary in a directory you cannot write needs
`sudo wsh update`. Releases are built for Linux x86_64 and for
macOS on Apple silicon and Intel. Because
`update` is a command, run a script named `update` as `wsh ./update`.

## Parallel tasks and syntax checks

```text
parallel -j 2 'cargo check' 'cargo test'
parallel --jobs 4 --fail-fast --report checks.jsonl 'task one' 'task two'
```

Commands use Wolysh syntax and inherit the current environment, variables,
functions, and aliases. Each task has an isolated shell state; stdout, stderr,
and stdin are shared unless redirected. The default limit is the available
CPU count. `--fail-fast` stops queued tasks after observing a failure and waits
for tasks already started. `--report` writes completion and skipped-task records
as JSONL, separate from task output.

`wsh -n` / `--check` accepts the same script, `-c`, and standard-input modes as
normal execution, parses the source, and returns 0 for valid syntax or 2 for a
syntax error. It does not execute commands or substitutions. It cannot validate
commands stored in strings for later `eval`, function calls, or `parallel`.

See [agent workflows](agent-workflows.md) for report fields and exit semantics.

## Configuration

Configuration is loaded from `$XDG_CONFIG_HOME/wsh/config` or
`~/.config/wsh/config`; history is stored under `$XDG_DATA_HOME/wsh/history`.
See [`examples/config`](../examples/config) for a working example.

`wsh config` finds and changes the interactive settings without reading this
page. It does not start a shell (`wsh config list` is the same as `wsh config`):

```sh
wsh config                    # every setting: value, source, default, description
wsh config get suggest        # the effective value; the source goes to stderr
wsh config set suggest recent # validate, then store it in settings.wsh
wsh config unset suggest      # remove it from settings.wsh
wsh config path               # where your config file is
wsh config edit               # open your config in $VISUAL or $EDITOR (vi otherwise)
```

A script named `config` in the current directory runs as a script, the way
Bash runs any script file given by name: `wsh config ARG...` runs `./config`
with those arguments when that regular file is there. A bare `wsh config`, and
a word the command takes after `config` (`list`, `get`, `set`, `unset`,
`path`, `edit`, `help`, `-h`, `--help`), always reach the command, so
`wsh config` or `wsh config list` beside such a script (your own rc file, in
`~/.config/wsh`) still lists the settings. Write
`wsh ./config` to run the script whatever the arguments are.

`set` and `unset` never edit your config. They write only
`settings.wsh`, a file `wsh config` owns next to it
(`$XDG_CONFIG_HOME/wsh/settings.wsh`, else `~/.config/wsh/settings.wsh`). Each
change regenerates the whole file: a header comment and one
`let NAME = '<value>'` line per setting, all sorted by name (lines for names
this wsh does not know, from a newer wsh, sort among them). Do not hand-edit it;
change it with `wsh config`. `set` creates the file and directory when missing
and writes through a temporary file and `rename`, so the file is never half
written.

An interactive shell loads, in order, the universal-variable store, your
config, then `settings.wsh`. A later one wins, so a value set with
`wsh config set` overrides the same name in your config. `--no-config` skips
both files, and `--rcfile FILE` replaces only the config; `settings.wsh` still
loads.

`get` prints the value on stdout, so `$(wsh config get NAME)` is just the value,
and says where it comes from on stderr:

| Source | Meaning |
| --- | --- |
| `(set by wsh config)` | the value is in `settings.wsh` |
| `(config line N)` | your config sets it to a literal on line N |
| `(computed in config line N)` | your config sets it from an expression, so the value is only known by running it |
| `(default)` | nothing sets it |

`unset` removes the name from `settings.wsh` only. When your config also sets
that name it says so and gives the line, because the value then comes from
your config again; edit that file to change it. `list` shows the same sources
in its FROM column and reads each file once.

`set` checks the value against the setting (booleans are `true` or `false`,
`suggest` is `context` or `recent`, `history_limit` a positive number). A
mistyped name suggests the closest one and exits with status 2, as does an
invalid value. Text values are written single-quoted (a `'` inside becomes
`' + "'" + '`), so the file never runs `$(...)`, backticks or `$variables` in
them; a custom `prompt` still expands those when the prompt is drawn. If
`settings.wsh` cannot be read in full (a permission error, or over 16 MiB),
`set` and `unset` exit with status 1 and leave it untouched. The
universal-variable store is guarded the same way (over 8 MiB). A change that
would make the file larger than that limit is refused too, so what
`wsh config` writes can always be read back, and a startup config over 16 MiB
(or not readable in full) prints a warning and is not run, instead of running
a truncated prefix.

When `settings.wsh` has a line `wsh config` did not write, the file is handled
cautiously. A well-formed line for a name this wsh does not know (for example
one written by a newer wsh) is skipped with a one-line warning at startup, the
rest loads, and a later `set` or `unset` keeps that line as it is. A line that
is not `let NAME = '<literal>'` makes startup skip the whole file with a
warning, and `set` and `unset` refuse to write, naming the line, until you fix
or remove it.

`get` and `list` read your config without running it: they scan top-level
`let NAME = value` lines only, so a value set inside an `if`, a function or a
sourced file may differ from what is shown. A script file named `config` must
be run as `wsh ./config`.

Every setting, as `wsh config` lists them:

| Setting | Default | Meaning |
| --- | --- | --- |
| `prompt` | empty | Prompt text; empty uses the built-in prompt. `$variables` and `$(...)` expand when it is drawn |
| `git_prompt` | `true` | Show the git branch in the built-in prompt |
| `autosuggest` | `true` | Inline history suggestions while typing |
| `suggest` | `context` | `context` ranks by directory and previous command, `recent` takes the newest match |
| `highlight` | `true` | Syntax highlighting of the command line |
| `completion` | `true` | Tab completion |
| `autocomplete` | `auto` | Live completion list: `auto`, `always`, `tab` (`true` and `false` mean `always` and `tab`) |
| `autocomplete_rows` | `4` | Most rows the live list takes |
| `node_bin` | `true` | Run commands `PATH` lacks from the nearest `node_modules/.bin` |
| `node_switch` | `true` | Follow `.nvmrc` and `.node-version` when entering a directory |
| `recovery_hints` | `true` | Failure hints after a command fails |
| `python_venv` | `false` | Enter a project's `.venv` or `venv` on arrival and leave it on the way out |
| `workspace_exec` | `false` | Let completion run `zig build -l`, which executes the project's `build.zig`; off reads it as text |
| `history_limit` | `5000` | Most history entries kept |
| `color_command`, `color_error`, `color_param`, `color_quote`, `color_operator`, `color_comment`, `color_suggestion`, `color_path` | empty | Editor colours; empty is the built-in colour |

### Universal variables and `path`

`universal NAME=VALUE` (or `universal NAME VALUE`) sets a variable in this
shell and stores it, so every later and every other interactive shell has it,
as with fish's `set -U`. `universal -x NAME=VALUE` also exports it, and a plain
`universal NAME=VALUE` on an exported variable keeps it exported.
`universal -e NAME...` erases variables from the shell and the store, and
`universal` alone lists the stored variables as lines that set them again.
Bash's `set` is unchanged: there is no `set -U`. Only interactive shells keep
in step with the store: `universal` and `path add` in a script or `-c` command
change that shell and the store but do not import the rest of it (including
`wsh_user_paths`).

Changes are made under a lock beside the store. When another shell holds it,
`universal` and `path add` wait up to 8 seconds for it to be released, then
fail with `the store is locked by another shell` and change nothing. Ctrl-C
ends the wait at once with status 130; traps and timers run as usual.

The store is `$XDG_CONFIG_HOME/wsh/universal` or `~/.config/wsh/universal`,
mode 0600, replaced atomically on every change. It is text with one variable
per line, `FLAG<TAB>NAME<TAB>VALUE`: FLAG is `x` for an exported variable and
`-` for a shell variable, and in VALUE `\\` is a backslash, `\n` a newline and
`\r` a carriage return. Lines starting with `#` are comments.

An interactive shell loads the store before the configuration file, so the
configuration can override it (`wsh --no-config` skips both). Before each
prompt it checks the file with one `stat` and reloads only when it changed, so
a variable set in one terminal shows up in the others at their next prompt.
Only variables whose stored value changed are applied, so a value you set by
hand in one shell is kept until the stored value changes.

`path` edits PATH:

- `path add [-a|--append] [--session] DIR...` puts the directories first (or
  last with `-a`) and skips any already on PATH. It warns about a directory
  that does not exist but still adds it. Without `--session` the change is
  kept in the universal variable `wsh_user_paths` (a colon list), whose
  directories every interactive shell puts at the front of PATH at startup,
  as fish does with `fish_user_paths`. Directories added with `-a` are kept in
  it too, so a fresh shell puts them first.
- `path remove DIR...` takes directories off PATH and out of `wsh_user_paths`.
- `path list` prints PATH one directory per line, numbered, marking directories
  that are `(missing)` and repeats as `(duplicate)`.

## Coprocesses and key bindings

`coproc [NAME] command` runs the command in the background with a pipe to its
input and another from its output. `NAME[0]` is the descriptor to read from,
`NAME[1]` the one to write to, and `NAME_PID` the process id; `NAME` defaults to
`COPROC`. Naming a coprocess works with compound commands, as in Bash. Once
the coprocess exits, these variables are unset where Bash reaps jobs: before
the next top-level command (a new line of a script, sourced file or `eval`
text, but not inside a function body, brace group or `if` body), after a
`for` body or a `while` test, or after the shell waits for a foreground
command or `wait`. Commands later on the same `;` list still see them.

`bind` changes single-key bindings in the line editor: `bind '"\C-g": kill-line'`,
`bind '"\ex": undo'` or `bind -x '"\C-o": cmd'`, which runs a shell command
with `READLINE_LINE` and `READLINE_POINT` set. `bind -l` lists the function
names and `bind -p` the current bindings. Key sequences of more than one key and
keyboard macros are not supported.

## Known limitations

- A list bound with `let` (wsh's own syntax) expands to every element as
  `$name`; a Bash array gives element 0, as in Bash.
- Regular expressions with back-references give up (no match) after a fixed
  amount of work instead of running for exponential time.
- `BASH_ENV` is ignored: a non-interactive wolysh reads no startup file. Load
  one yourself with `source FILE`, or run the script with Bash.
- `read -e` uses the terminal driver's line editing, not the line editor.
- `<` and `>` in `[[ ]]` compare bytes; Bash orders them by the current
  locale's collation.
- `declare -f` prints a function as it was written, not reformatted.
- Aliases are expanded when a command runs, not when it is read, so an alias
  defined on a line applies later on the same line. Scripts expand them only
  after `shopt -s expand_aliases`, as in Bash.
- Most `shopt` names that only affect interactive Bash (`cdspell`,
  `histverify`, the `compat*` levels, ...) are accepted and remembered but
  change nothing. `set -o` options `verbose`, `keyword`, `monitor`,
  `onecmd`, `posix`, `privileged`, `functrace`, `nolog` and `hashall` are
  accepted the same way.
- `set -b` (`set -o notify`) reports a finished background job at once, also
  while the editor waits for a key and while a foreground command runs. wsh
  prints the notice on its own line and redraws the prompt and the typed line
  below it; Bash prints it inline, over the line being edited. This is a
  deliberate difference.
- In scripts `which` is the external program, as under Bash; at the prompt it
  is a builtin that also names aliases, functions and builtins.

See the [PTY tests](../tests/pty_test.py) and [contributor guide](../CONTRIBUTING.md)
for verification instructions.
