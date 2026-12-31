# Changelog

All notable changes to wolysh are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `install.sh` installs the newest release with one command, on Linux and macOS.
- `benchmarks/compare.py` times eight jobs in wolysh, fish, Bash and zsh, and
  the Benchmarks workflow runs it on clean Linux and macOS machines.

### Changed

- `wsh run -d` no longer waits while old runs are read and expired ones deleted:
  that happens in a separate process, so starting a run takes the same time
  however many runs are stored. Automatic names may skip past a run that was
  just deleted.
- The README has badges, an install command that picks the build for your
  machine, and benchmark charts of all four shells in milliseconds, for Linux
  and for a Mac, instead of wolysh as a percentage of Bash.
- New recordings in the README show the command line catching mistakes before Enter, and getting
  a cancelled or older line back.
- The source is organised in layers, one folder each, and the largest files are
  split. Nothing changes in how the shell behaves.
- Scripts do less work: a function is parsed once and not on every call, plain
  words and `$name` skip the general expansion passes, and globs, arithmetic and
  `${x##*.}` have shorter paths.
- `$(echo ...)`, `$(printf ...)` and other bodies that only print run inside the
  shell. Programs start without copying the shell first (`posix_spawn` on macOS).
- The release build compiles with less work and gives a smaller binary: sorting
  and message formatting are compiled once and not once for each use.
- A command typed ahead of the first prompt, or pasted with several lines,
  runs sooner: pressing Enter no longer builds the completion list for a line
  that is about to run, and the shell starts with less set-up work.

### Fixed

- A variable that a function or builtin assigns under a prefix assignment
  (`x=1 f`, `x=1 eval 'x=2'`) no longer outlives the call when it was unset
  before it, as in Bash.
- `declare -g` in a function sets the global also when a `local` or a prefix
  assignment of that name hides it. The value was lost before.
- `ulimit -s` can change the stack limit on macOS. It always failed with
  "Invalid argument".
- `command` and `builtin` run `eval`, `source`, `.`, `return`, `break` and
  `continue`. They reported "command not found" and "not a shell builtin".
- `universal NAME=value` no longer fails with "the store is locked by another
  shell" when many shells save at once and one is passed over for more than 8
  seconds. It keeps waiting while the store is still being rewritten, up to 60
  seconds, and still gives up after 8 seconds if the lock holder does nothing.
- A port held by Node 24 is reported as `node`, not `MainThread`, in `ports` and
  in the hint after a command fails on a busy port.
- Input nested 400 or more levels deep is a syntax error with status 2
  ("nested too deeply") instead of a crash of the shell. Every nesting
  construct counts one level per level: `(`, `{`, `if` (and its condition),
  `while`, `until`, `for`, `select`, `case`, function bodies, `[[ (`, `let (`,
  unary `-` and `!`, and wsh's own `if x { }`. A chain of native `else if` links
  counts one level per link. Nested `$(...)` and `$((...))` stop at 400 with an
  error, and arithmetic parentheses stop at about 340, where the arithmetic
  evaluator's own recursion limit ("expression recursion level exceeded")
  applies. Long flat input is not nesting and has no limit: `elif`, `&&`, `||`,
  `;`, `a + b + c`, `a[0][0]...` and `[[ a && b && ... ]]` chains of 100000
  parse and run, and a pipeline of any length parses (each stage still runs as
  its own process).
- A signal that was ignored when the shell started stays ignored in the programs
  it runs, as in Bash, so `nohup wsh script` protects them from a hangup too.
- An interactive `wsh` started in the background now stops itself and waits to
  be brought to the foreground, as Bash does, instead of using a whole CPU.
- `mkfifo p; echo x > p & cat p` no longer hangs the shell: a background
  command or pipeline stage opens a FIFO in its own process, as in Bash.
- `x=1 &` no longer sets `x` in the shell, and `>f | cat` creates `f`.
- A pipeline stage or background job with only assignments keeps the status of
  its command substitution (`x=$(exit 3) | true` gives `3 0`).
- A pipeline stage whose redirection cannot be opened reports status 1 and the
  other stages still run, as in Bash.
- The shell starts and runs commands and functions under a small stack limit
  (`ulimit -s 64`) instead of crashing. A function call uses less than half the
  stack it did, and nesting that would overflow the stack stops with "maximum
  function call depth reached".

## [0.9.0] - 2026-12-22

### Added

- macOS support, on Apple silicon and Intel. The same shell with the same
  features: pipelines and job control, the editor, background runs, sessions,
  `ports` and `workspace`. Releases now carry `macos-arm64` and `macos-x86_64`
  archives next to the Linux one, and `wsh update` fetches the right one.
  `src/os.zig` picks the system layer; `src/os/darwin.zig` is the macOS one.

### Fixed

- A new terminal no longer waits for the disk to confirm a write of the
  suggestion statistics before it shows the first prompt.
- A login shell keeps the `PATH` a profile exports when `/bin/sh` is an old
  Bash, whose `command -p` reported the default one instead.
- A mistyped `cd` is matched against symbolic links to directories too.
- `set -b` reports a job that ended just before a foreground command started
  while that command runs, not after it.
- The `/` in `let half = n / 2` is no longer underlined as if it named the
  root directory.

## [0.8.0] - 2026-12-22

### Added

- History records the git branch (read from `HEAD`, no git process, none
  outside a repository or when detached) in a side line `=@TAG<TAB>BRANCH`
  after the entry, and suggestions entered on the branch now checked out
  outrank those from another branch of the same project. The file stays
  format v3, so an older wsh reads it and appends to it as before; it skips
  the branch lines and loses them only when it trims, forgets entries or runs
  `history -w` (each rewrites the file from the entries it holds). The
  branch is looked up again at each prompt, so a `git init` shows at once.
- Confidence-aware completion while typing. `let autocomplete = "auto"` (the
  new default) shows only the inline suggestion when one candidate
  dominates, a compact list of up to `autocomplete_rows` rows (new, default
  4, replacing the fixed 8) when a few candidates are plausible, and nothing
  until Tab when there are many or the word is one character. `"always"`
  lists whenever there are candidates, `"tab"` only on Tab; `true` and
  `false` map to those two. Low confidence shows no inline extension, and one
  edit ranks history and builds candidates once for both the suggestion and
  the list.
- Line editor: redo (`redo`, Alt-/ and Ctrl-Shift-Z; Ctrl-R in vi normal mode),
  recalling a line `Ctrl-C` cancelled (`recall-cancelled`, Alt-R, or Up on an
  empty line) and a dim glob preview (`→ 12 files`) after an argument with
  `*`, `?` or `[...]`. The preview is bounded in the entries it reads and the
  directories it opens, skips network file systems at every level, and shows
  `→ many` when the walk is cut off. Enter on an incomplete command already continued on the
  next line; that is now covered by a terminal test.
- Fish-style highlighting feedback: an argument that names an existing file
  or directory is underlined (at most 16 checks per frame, shared by all
  lines of a multi-line command), and an
  unterminated quote or an unmatched `)` or `}` shows in the error colour.
- Themable editor colours: `color_command`, `color_error`, `color_param`,
  `color_quote`, `color_operator`, `color_comment`, `color_suggestion` and
  `color_path` take colour names, `bold`, `dim`, `underline` or `#rrggbb`.
- Alt-Right (also `ESC ESC [ C`) accepts one word of the suggestion at the
  end of the line, and Alt-Left moves a word left.
- `wsh config` lists every interactive setting with its value, source, default
  and meaning, and `get`, `set`, `unset`, `path` and `edit` manage them without
  starting a shell. `set` and `unset` never edit your config: they write
  `settings.wsh` next to it (sorted `let NAME = '...'` lines, regenerated
  atomically), which loads after the config and so wins. `get` prints the
  value and, on stderr, whether it is set by `wsh config`, on a config line,
  computed in the config or the default; `unset` notes when your config also
  sets the name. `set` checks the value's type and a mistyped name suggests
  the closest setting. Text values are written single-quoted, so one such as
  `$(cmd)` is stored literally and never runs; a `prompt` still expands its
  variables when drawn. A file that cannot be read in full (a permission
  error, or over 16 MiB) is left untouched and the command exits 1. An
  unknown name in `settings.wsh` (from a newer wsh) skips only its own line
  at startup and survives a rewrite; any other malformed line skips the file.
- Autoloading runs only in interactive shells (opt in for scripts with
  `wsh_autoload=1`), and a pipeline stage sources its file in its own process.
  `funcsave` replaces a symlinked `NAME.wsh` rather than writing through it.
- Autoloaded functions: a command that is not a function, builtin or alias
  is looked up as `NAME.wsh` in each directory of `$wsh_function_path`
  (default `$XDG_CONFIG_HOME/wsh/functions`) before `PATH`. `funcsave` saves
  a function there. `type` and `which` report autoloadable names, and
  highlighting and completion know them.
- `abbr` defines fish-style abbreviations. The editor expands one in command
  position when you press Space or Enter, so you see the full text first and
  history records it. `abbr -l`, `-e` and `-q` list, erase and query them. A word after a
  redirection operator (`> gs` names a file) is never expanded, and a command
  after leading redirections (`2>/dev/null gs`) still is.
- Universal variables, like fish's `set -U`: `universal NAME=VALUE` sets a
  variable and stores it in `~/.config/wsh/universal` (mode 0600), `-x`
  exports it, `-e` erases it and `universal` alone lists the store. Interactive
  shells load it before the configuration file and reload it before a prompt
  when another terminal changed it; scripts and `-c` commands never import the
  store. A store that cannot be read in full (a permission error, or over
  8 MiB) is left untouched and the command exits 1.
- `path add [-a] [--session] DIR...`, `path remove DIR...` and `path list`,
  like fish's `fish_add_path`. `path add` skips directories already on PATH
  and, without `--session`, keeps them in the universal variable
  `wsh_user_paths`, which every interactive shell puts on PATH at startup.
  In a script or `-c` command it does not import the rest of the store.
- Failure hints: after an interactive command fails, up to two dim lines name
  the next step before the prompt. A missing command gets the package the
  distribution's `command-not-found` handler names, or the closest known
  command when the shell has not corrected it inline; a file without an
  executable bit gets the `chmod +x` it needs; a failed `cd` gets the closest
  sibling directory; a failure while a port in the arguments or in `$PORT` is
  listening gets the process holding it (up to two owners when several
  listen); `git` outside a repository gets `git init`. A port hint needs the
  failed line to name the port, so an exported `PORT` alone is not evidence.
  The command-not-found helper gets 300 ms, so a stalled handler cannot block
  the next prompt. Nothing is ever run for a hint, and
  `let recovery_hints = false` turns them off.
- `ports [PORT...]` lists the TCP sockets in LISTEN state with their port, pid
  and command, read from `/proc`. With operands it shows only those ports and
  exits 1 when none of them is listening.
- `benchmarks/ux_bench.py` measures the latency a person feels rather than
  script speed: keystroke echo, the inline suggestion, and cold and warm Tab
  completion in a directory of 2,000 files, as median, p95 and max against
  targets, with a JSON report and `--compare fish,zsh,bash`.
  `tests/ux_bench_smoke_test.py` checks that it reports every metric.
- Workspace awareness: the shell reads the project around the current
  directory and remembers it, and completion offers what that project holds:
  `zig build <Tab>` lists the steps declared with `b.step(...)` in
  `build.zig`, read as text and never run (`let workspace_exec = true`, new,
  default `false`, runs `zig build -l` instead), `docker compose up|run|logs|exec|restart|stop <Tab>` (and
  `docker-compose`) the services of the compose file, and `cargo run -p
  <Tab>` / `cargo build --bin <Tab>` the workspace members and binaries.
  Detection walks up to the nearest root holding `package.json`,
  `Cargo.toml`, `build.zig`, a compose file, a Makefile, `pyproject.toml`,
  `requirements.txt`, a virtualenv or `.git`, and re-reads a marker only
  when its mtime changes, so the prompt path stays cheap.
- `workspace` prints that project as one block: the root, the git branch,
  and the scripts, build steps, make targets, compose services, Python
  files and virtualenv it holds.
- `let python_venv = true` makes an interactive shell enter a project's
  `.venv` or `venv` on arrival — its `bin` first on `PATH` and
  `VIRTUAL_ENV` set — and leave it on the way out, as `node_switch` does for
  `.nvmrc`. It is off by default, and scripts never see it. Leaving undoes
  only what the activation added, so an inherited `.venv/bin` on `PATH` stays,
  and turning `python_venv` off inside a project undoes it.
- Suggestion feedback: taking a suggestion (Right, End, Alt-F at the end) or
  typing past one and running something else moves that command up or down for
  the prefix it was shown for. It is kept per session and in
  `$XDG_DATA_HOME/wsh/history.feedback`, an append-only sidecar compacted when
  the shell starts or when it grows past a few hundred lines, under the
  history lock so concurrent notes are kept. Only its last megabyte is read.

### Changed

- Behaviour change: a background command (`cmd &`) in a shell without job
  control (a script, `-c`, anything but an interactive shell or `set -m`)
  now reads `/dev/null` as standard input, as POSIX asks and Bash does, so
  `true && read x &` no longer competes with the script for its input. A
  command whose input is redirected (`cmd < file &`, `{ cmd & } < file`),
  that sits in a pipeline after the first stage or that runs in a coprocess
  keeps it, and with job control nothing changes. As in Bash, a simple
  command's redirection does not count for the commands it runs: inside
  `f < file` a `cmd &` reads `/dev/null` and leaves the file to `f`. A script that relied on the old behaviour must
  redirect the input explicitly.
- History suggestions are ranked by frecency and context instead of a fixed
  order of tiers. Among prefix matches wsh scores recency (halving every week),
  frequency, the current directory, the same project, the command entered just
  before, and success, and takes the highest score, the newest entry on a tie,
  so a workflow repeated in a repository outranks a one-off. The newest 10000
  entries are looked at at most, and the history file format is unchanged.
- The line editor redraws only the cells that changed while you type: a
  printable character at the end of the line writes itself (and its colour)
  with no erase sequence, instead of clearing and repainting the whole line,
  so typing no longer flickers. A partial redraw keeps the colour that was
  active at the cut. Wrapped, multi-line, menu and resized frames still
  repaint in full.
- `universal`, `path add` and `wsh config set` wait up to 8 seconds (was 2)
  for another shell's store lock, and the wait sleeps until the lock is
  released instead of polling, so a shell writing in a burst cannot starve
  the others. The wait leaves the shell's signals alone: a `trap ... ALRM`,
  a timer inherited across `exec` and Ctrl-C behave as with no other shell
  holding the lock, and Ctrl-C ends the wait at once (status 130, nothing
  changed). Accepting a suggestion waits at most a few milliseconds for the
  history directory lock, so it never slows typing.

### Fixed

- `run kill` stops a run whose group leader has exited (a zombie, or reaped)
  while its supervisor still relays output for other processes in the
  group, and falls back to the held run lock where pidfds are not
  available, instead of saying the supervisor is gone.
- The interactive shell stops a background workspace helper (`zig build -l`
  for Tab) by signalling its supervisor through a pidfd, which then kills
  its own group, instead of signalling the group id, which may belong to an
  unrelated group once the supervisor has exited. A helper that stopped its
  own group is resumed so it can end, and `trap '' TERM` reaches the helper.
- Leaving a project keeps its virtualenv's `bin` on `PATH` when `path add`
  added it meanwhile, here or in another terminal. `path add` inside the
  project no longer ignores that directory as already present.
- The session daemon writes session records without `fsync`, so waiting for
  one no longer stalls its other sessions. Run records are still synced,
  falling back to an unsynced write when `fsync` fails.
- The session daemon no longer waits for the runs directory lock during
  housekeeping, so a paused `run rm` or `run status` cannot stall its
  sessions; the daemon retries the busy runs on its next pass.
- Abbreviation expansion keeps an extended glob group (`@(a|b)`, `!(x)`,
  `*.@(c|h)`) inside its word, so its parentheses no longer look like
  separators and an argument such as `gco` is no longer expanded:
  `echo @(a|b) gco` stays put while `echo @(a|b); gco` still expands.
- A sweep or `run rm` acting on a run no longer holds the run's lock, so a
  run whose supervisor died never looks running to another `run` command
  meanwhile. `run kill` also checks that the run's supervisor is still the
  process that started it, and that the group leader is still its child,
  before it signals the group, so it never signals a reused process group.
- Abbreviation expansion treats a `#` right after a `$(...)` as part of
  the word, not a comment, so `echo $(pwd)#x; gco` still expands `gco`.
- The highlighter reads `$'...'` strings with `\'` escapes, so a `$(` inside
  one no longer opens a substitution and hides a stray `)`.

- A detached run's command now waits until its meta data is published. When
  publishing fails and `wsh run -d` reports that the run did not start, the
  command has not run, so a retry does not repeat its work.
- Two sweeps that both find a run with no recorded end (for example two
  `run status` calls) no longer overwrite each other: the end is set only if
  the meta data reread under the run's lock still has none, so the first
  stamp is kept.
- A run sweep or `run rm` no longer deletes or rewrites a different run
  that took over a run's name after it was loaded: the act now locks the
  run directory and rechecks its start time and supervisor first.
- Abbreviation expansion no longer treats `# <<EOF` as a here-document,
  compares here-document delimiters in full (they were cut at 64 bytes) and
  removes only syntactic quotes from them (`<<'a"b'` is `a"b`).
- The highlighter ignores a `$(` in single quotes or after a backslash, so a
  later stray `)` is flagged again.
- `wsh config get` and `wsh config list` no longer report a universal variable
  the shell's reader ignores, such as `universal history_limit=0`: they now
  apply the reader's own rule for each setting, so the value and its source
  fall through to the next one (`history_limit` 5000, default) instead of
  showing `0 (universal variable)`. A value the reader takes is shown as the
  shell holds it (`yes` as `true`, 500 `autocomplete_rows` as 100), and those
  it takes that `settings.validate` would refuse, such as a `prompt` with a
  newline, still apply.
- The highlighter no longer paints a `case` pattern (`x)`, `(x)`, `a|b)`) as an
  unknown command, on one line or across lines; the word after `)` is a command
  again.
- In a pipeline stage, a copy of a `{v}` descriptor made by the same command
  (`echo hi | { cat <&3; } {v}<&0 3<&$v`) and `/dev/fd/$v` now read the
  stage's pipe, as in Bash, instead of the shell's own input.
- `wsh run wait --timeout` could return up to 1 ms before the full duration had
  passed, because the deadline came from a millisecond reading that rounds
  down. The deadline now rounds up.
- `abbr` lists `abbr -a -- NAME 'EXPANSION'` with a quoted name, so a listing
  with a name such as `-g` or `a*b` replays. The editor no longer expands an
  abbreviation at the start of a here-document body line, or after a `)` that
  closes `$(...)`. Text after `$(...)`, an extended glob group or an array
  literal keeps the role of the word it belongs to (`X=$(pwd)@(x) gco` expands,
  `diff <(ls) gco` does not), and a `$(...)` inside one still takes commands.
- The highlighter no longer paints a valid closing `}`, `)`, `done` or `esac`
  on a continuation line as an error: the open-delimiter depth now carries
  from the earlier lines of a multi-line buffer. Lines inside a string that
  spans lines are coloured as text, so their brackets no longer count.
- An `exit` in an autoloaded file called from an expression stops the rest of
  that expression and the calls around it.
- `benchmarks/ux_bench.py` no longer reports its own latency as the shell's:
  a startup sample starts before the fork and ends at the last byte of the
  first prompt, a keystroke sample counts the whole render rather than the
  first pty read, and a shell that finishes no run is left out instead of
  reported with every metric empty.
- Autoloaded functions: a relative `wsh_function_path` such as `functions`
  follows `cd` even when two directories share a modification time, and what
  a function file prints while loading goes through the command's own
  redirections (`f >out`).
- `/dev/fd/N` after `{v}>&-` closed N fails as a closed descriptor, as in
  Bash, even when a shell temporary of the same command holds N
  (`v=64; cmd >f {v}>&- >/dev/fd/64` no longer writes to `f`).
- A running `wsh run wait NAME` stops with "removed while waiting" when its
  run is replaced by a new run of the same name, instead of reporting the
  new run's status. `wsh run wait --match` also checks this right after it
  opens the log, so it never prints a line from the new run's output.
- A finished run whose final record never landed (its supervisor died, or the
  write failed) is no longer deleted as soon as a `run` command sweeps it when
  it was quiet: the sweep records the time it noticed the end and keeps the
  run for the full `WSH_RUN_TTL` from then.
- `wsh config get` and `wsh config list` report a setting stored as a
  universal variable (`universal workspace_exec=true`) with its value and
  `universal` as the source, instead of the default.
- An interactive shell whose universal store could not be read at startup
  tries again before each prompt, instead of never syncing with it.
- The glob preview no longer freezes while typing: `*` matching backtracks
  over the name instead of retrying every suffix of every star, so a pattern
  like `*a*a*a…b` against a long `aaa…` name costs polynomial work rather than
  exponential, and the preview's new matching-step budget stops a pattern that
  still nests badly (shown as `→ many`, or no preview). Expansion for a command
  the user runs is exact and unchanged.
- The glob preview keeps a backslash inside double quotes unless it escapes
  `$`, a backtick, `"`, `\` or a newline, as the shell does, so `"a\q"*`
  previews `a\q.txt` instead of `aq.txt` (and no longer says `no match`).
- The glob preview stops the word at an unquoted `;`, `&`, `|`, `(`, `)`,
  `<` or `>`, so `ls *.txt;` previews `*.txt` instead of the word `*.txt;` and
  reporting `no match`. Quoted or escaped operators, and the parentheses of an
  extended pattern such as `@(a|b)*`, stay in the word.
- `read x <&-` no longer panics (or misbehaves in release builds): it prints
  `read error: 0: Bad file descriptor` and returns 1, as Bash does. Terminal
  mode checks treat any error as "not a terminal".
- One Tab no longer runs the same timing-out `tool --help` twice (option
  discovery and the subcommand fallback share one failure record).
- A `{varname}` redirection on an external command no longer leaks a
  descriptor in the shell.
- A redirection that fails (`cmd {v}>file <missing`) now closes the
  `{varname}` descriptors and any other descriptors the command had already
  opened, and leaves `v` as it was, instead of leaking them in the shell.

- `/dev/stdin`, `/dev/stdout`, `/dev/stderr` and `/dev/fd/N` in a redirection
  follow the shell's own descriptors, as in Bash: `f(){ cat </dev/stdin; }; f
  <file` and `read x </dev/stdin` inside a function or group now read the
  redirected input instead of failing with "No such device or address".
  In a pipeline stage they name the stage's own pipe, so `echo a >/dev/fd/1
  | cat` inside `{ ...; } >file` no longer empties `file`, and a stage that
  cannot open such a path reports why and fails with status 1.
- `{v}>&N-` and `{v}<&N-` move descriptor N as in Bash: the command runs
  without N (`exec {v}>&N-` closes it for good) instead of keeping a copy.
- Redirections apply left to right when `{v}` ones follow: in `cmd
  >/dev/fd/$w {w}>&- {v}>file`, cmd writes to what `$w` held, not to `file`
  that took its number.
- A command's `{v}>&-` works as in Bash: a later `{w}>file` of the same
  command gets the number it closed, closing a descriptor nobody opened no
  longer swallows the command's own output file (`v=64; cmd {v}>&- >f`), and
  a closed 0, 1 or 2 is really closed in the program, also for `<&-`.
- `wait N` always takes a process id, never a job id, as in Bash: `wait 1`
  waits for the process with pid 1 (a job's process or any child of the
  shell) and reports 127 when it is no child. Use `wait %1` for a job.
- A disowned job's processes are still reaped when they exit, as Bash does,
  so `disown` no longer leaves zombies. They stay out of `jobs` and a bare
  `wait`.
- `wsh -c` keeps the fork for its last external command while a background
  process is still running, so the shell can reap it. Bash execs there too
  and leaves the process a zombie once it exits.
- The `chmod +x` hint still shows for a non-executable file when
  `shopt -u expand_aliases` makes a same-named alias inert.
- Highlighting treats a backslash-escaped quote inside `$'...'` as part of
  the string.
- `path add` and `path remove` print their diagnostics after the store lock
  is released, so a stalled stderr reader cannot make other shells fail with
  a busy store. An interrupted `universal -e` stops at once instead of
  erasing the remaining names.
- A core dump is shown for the second of two processes killed by the same
  signal in one job notice.
- Under `set -b`, a session request and a `trap ... CHLD` handler wake the
  editor, and a finished job is reported during reverse search.
- A foreground launch that fails after forking kills and reaps the children
  and takes the terminal back.
- A job resets its signals before it takes the terminal, and they stay
  blocked from fork until then, so an early Ctrl-Z always stops it.
- `wait` and `jobs` inside a trap action drop finished jobs where Bash does,
  and a trap action no longer drops a job the script already waited for.
- The job text keeps `return` statements in a function body, and `! time !`
  parses; the kill-notice line stays right after loops, lookahead and
  continued words.
- The supervisor fallback closes descriptors above 4095, and the store-lock
  helper also closes inherited descriptors on kernels before 5.9 (the wait
  then polls).
- Cached zig step names are copied, and Cargo workspace member directories
  are watched before their manifests are read.

- `trap '' CHLD` no longer hangs the next foreground command. The shell
  keeps SIGCHLD at its default, so it still reads every child's status, and
  starts programs with it ignored, as Bash does. The same holds when wsh
  inherits SIGCHLD ignored, in a script without `#!` run after
  `trap '' CHLD`, and in an interactive shell after a failed `exec`, which
  used to lose every later status.
- A run's supervisor that could not get its own process group kills only
  the program it started, never the shell's group, and signals it through a
  pidfd, so a pid reused after the program was reaped is never killed.
- A background job, coprocess or `lastpipe` writer whose job record cannot
  be allocated is killed and reaped instead of left untracked.
- `kill PID` collects the exit of a finished background child first (the job
  and its status stay), so a builtin-only loop such as
  `sleep 1 & until ! kill -0 $!; do :; done` ends as in Bash instead of
  spinning on the unreaped zombie forever.
- `select` with an empty list (`select x; do ...; done` with no positional
  parameters) no longer prints the prompt: the loop does not run and exits 0,
  as in Bash.
- A last input line with no newline is end of input for `select` (prompt,
  then a newline), not a choice, as in Bash.
- `! time cmd` now times the pipeline and negates its status, as Bash does,
  instead of running an external `time` command; `time` and `!` can come in
  either order and a repeated `time` reports once.
- A backgrounded timed job (`time sleep 1 &`) prints its `time` report from
  the background child when the job ends, not immediately.
- `! time cmd` now times the pipeline and negates its status, as Bash does,
  instead of running an external `time` command; `time` and `!` can come in
  either order and a repeated `time` reports once.
- `select` with an empty list (`select x; do ...; done` with no positional
  parameters) no longer prints the prompt: the loop does not run and exits 0,
  as in Bash.
- A last input line with no newline is end of input for `select` (prompt,
  then a newline), not a choice, as in Bash.
- `select` with an empty list (`select x; do ...; done` with no positional
  parameters) no longer prints the prompt: the loop does not run and exits 0,
  as in Bash.
- A background command (`cmd &`) in a shell without job control (a script
  or `-c`, not `set -m`) now starts with SIGINT and SIGQUIT ignored, as
  POSIX requires and Bash does. What it forks itself, a coprocess, and a
  `trap` in a background subshell are unaffected.
- A kill notice for a job that ended inside a multi-line `( )`, `{ }`, `if`
  or `while` names the line of its closing token, and one inside a `for`,
  `case` or function the header line, as Bash's reader does, not the line of
  the inner command.
- A killed `( ... )` subshell or coproc now shows in the kill notice as Bash
  prints it: a forked subshell execs its last external command, so the
  parent's notice carries the `( ... )` text, a nested `( ( K ) )` runs in
  place, a coproc reads `coproc NAME cmd`, and command and process
  substitutions print no notice.
- `wsh -c` (and `-i -c`) now execs its last simple external command, as
  Bash does when nothing is left to do after it: the parent sees the
  program's own exit or signal (not `128+n`), and the program's `$PPID` is
  the shell's parent. The shell keeps the fork when an `EXIT`, `ERR` or
  signal trap is set, the command has a redirection, or it is not the last
  top-level command (a pipeline, `&&` chain after a list, or a script file).
- `set -b` (`set -o notify`) reports a finished background job at once, as
  Bash does: at an idle prompt (the prompt and the typed line are redrawn
  under the notice) and while a foreground command waits. A `trap ... CHLD`
  still runs once per child, and children reaped before the trap was set no
  longer count toward its first runs.
- The terminal's modes are restored after a foreground job stops or is
  killed by a signal, as Bash does, so an editor suspended with Ctrl-Z or a
  `stty raw` program killed with `kill -9` no longer leaves the next command
  in raw mode. Modes a job sets before it exits normally (`stty -echo`) are
  kept, and `fg` does not give a job back its own modes, as in Bash.
- `fg` gives the job the terminal before it sends SIGCONT, as Bash does, so
  a job that reads as soon as it resumes no longer stops again on SIGTTIN.
- A background job killed by a signal is reported as Bash reports it. A
  shell without a terminal prints `NAME: line N: 4242 Killed  cmd` at the
  next line it reads (or at the end of the text), for `jobs`, `wait` and
  `wait %N`, and nothing for SIGINT, SIGPIPE, SIGTERM or a trapped signal. A
  foreground job killed by a signal prints a bare `Killed` interactively, and
  nothing follows a last `-c` command that Bash would exec. Inside a function
  a `-c` text defines, the notice is named `environment`, as Bash names it.
- A subshell (`( jobs )`, `{ jobs; } | cat`, `$( (jobs) )`) starts without
  the parent's jobs, as in Bash, while `jobs | cat` and `$(jobs)` still list
  them.
- A foreground job under job control now takes the terminal in the child
  itself (`tcsetpgrp` after `setpgid`, with SIGTTOU ignored first), as Bash
  does, as well as from the shell. Before, the shell handed the terminal over
  after `fork`, so a Ctrl-Z typed right after the job's first output could
  reach the shell's own group and be lost instead of stopping the job. This
  covers pipelines and single commands, `command NAME`, `parallel` and the
  login helper shell.
- A script no longer leaves its finished background jobs as zombies until
  it next runs `wait` or `jobs` (2000 after a loop of 2000 `cmd &`, which
  could exhaust the process limit). Like Bash's SIGCHLD handler, wsh now
  reaps them before it forks again and keeps each status in the job table,
  so `wait`, `jobs` and coprocess variables change exactly where they did.
- `jobs`, `jobs -l` and the notices for stopped and finished jobs now print
  Bash's layout (`[1]+  Stopped                 sleep 10`, pids on pipeline
  continuation lines), and the current (`+`) and previous (`-`) job move as
  in Bash: a stopped job keeps the mark, a finished job is reaped before the
  next background job is added, and `fg`, `bg` and `%+`/`%-` use them.
  Without job control `fg` and `bg` report `no job control`.
- Job lines name a background subshell, group or compound command the way
  Bash prints it (`( sleep 1; echo x )`, `{ sleep 1; }`, `if` and loops over
  several lines, redirections such as `1>&2`) instead of `(subshell)` and
  `{group}`. The text keeps `!` and `time` before a subshell or group, and
  `a && b &` now runs the whole list as one background job and shows it
  whole (before, `a` ran in the foreground). `&>file`, `>&file`, `<&-`,
  here-documents (body after the whole command, quoted delimiters), function
  definitions inside a group (`function f () { ... }` over several lines) and
  spaced-out `[[ ]]` tests print as Bash prints them.
- `jobs %N`, `kill` and `disown` no longer drop finished jobs before they
  look one up, so a job reaped during `wait -n %1` is still there for
  `kill %2`. A script's `jobs; wait %1` gets the job's status, `kill` on a
  finished job succeeds and lists it again, and `wait %1` drops a job it
  reports a second time, as in Bash.
- With `workspace_exec` on, Tab after `zig build ` or `zig build -` no longer
  blocks while `zig build -l` or `zig build --help` compiles `build.zig`
  (5 to 45 s on a cold cache). The run goes to the background, Tab waits at
  most 150 ms and falls back to the steps read from `build.zig`, and a later
  Tab shows the real list. The run is invisible to `wait`, `jobs` and `$!`,
  is stopped by `exec` and `exit`, and is killed after 120 s even when the
  shell itself was killed.
- A background `zig build -l` or `--help` runs under a small supervisor, so
  at the 120 s limit, or as soon as the shell is gone (even by SIGKILL), its
  supervised process group ends. A process that `build.zig` started in a new
  session or process group is outside it and can outlive the shell. Only a
  listing that exits with status 0 is kept; one that fails or is killed
  part-way is not taken for a partial step list, and is retried after 30 s.

- `read -s` clears the terminal's echo before it prints the `-p` prompt, as
  Bash does, so input typed the moment the prompt appears is never echoed.
- With `-c`, `jobs` no longer lists a finished background job, as Bash drops
  it once reaped (a script file still lists it once); `wait $pid` still
  reports its status. A `CHLD` trap runs once per reaped child, not once per
  burst of signals.
- `wait` forgets jobs and statuses where Bash does: a bare `wait` discards
  the remembered statuses of finished jobs except the `$!` job, so
  `wait $pid` afterwards reports 127 (`wait: pid N is not a child of this
  shell`). With `-c`, a job reaped before `wait %N`, `wait -n`, `kill %N` or
  `disown %N` ran is gone. In a script, a job `wait %N` reported stays until
  the line ends, a loop pass or a foreground command, so
  `wait %1; wait %1` on one line reports its status twice.
- A script named `config` in the current directory runs as a script again:
  `wsh config ARG...` runs `./config` when ARG is not a word the command
  takes, while a bare `wsh config` and `wsh config list`, `get`, `set`,
  `unset`, `path`, `edit`, `help` and `-h`/`--help` still reach the command,
  even beside a file named `config`. `wsh ./config` always runs the script.
- With `extglob` off the glob preview counted `+(a)`, `@(a|b)` and `!(a)` as
  globs and showed `→ no match` for them, though the expander leaves such a
  word as typed and there is nothing to expand. Those words now get no
  preview, and every extglob operator is highlighted the way the shell runs
  it: the group stays part of its word, so neither paren is an operator. `?(a)`
  and `*(a)` keep a live `?`/`*` and still preview as the glob they are.
- `fg` on a stopped `parallel` job often returned 147 at once and left the
  job stopped. Each worker, which has no job control, treated the Ctrl-Z of
  its own child as a job stop and sent `SIGSTOP` to the whole group, so the
  scheduler was stopped again after `SIGCONT`. Without job control a stopped
  child is now just waited on, as Bash does.
- Atomic writes of `wsh run` records and the agent daemon's pid and metadata
  files use a random temporary name created exclusively and without
  following symlinks, and replace a symlinked target instead of writing
  through it.
- A coprocess that exited quickly could lose `NAME` and `NAME_PID` before
  the next command on the same line ran, so
  `coproc FOO { echo hi; }; read -u ${FOO[0]} l` sometimes failed with an
  invalid descriptor. The variables now go only where Bash reaps jobs:
  before the next top-level command (on a new line of a `-c` string, script,
  piped script, sourced file or `eval` text, but not inside a function body,
  brace group or `if` body), after a `for` body or a `while` test, and after
  waiting for a foreground child or `wait`.

## [0.7.0] - 2026-12-01

### Added

- `wsh update` installs the latest release from GitHub. It checks the
  archive's SHA-256 and the new binary's version before one rename replaces
  the old binary, so a failed update changes nothing. `--check` only
  reports, `--force` reinstalls.
- Node projects without plugins: an interactive shell runs commands that
  `PATH` lacks from the nearest `node_modules/.bin` (`vite`, `eslint`), and
  entering a directory with `.nvmrc` or `.node-version` puts that Node
  version, as nvm or fnm installed it, first on `PATH`. `let node_bin =
  false` and `let node_switch = false` turn them off.

- Alt-Enter inserts a new line without running the command.
- The completion menu describes candidates, fish-style: a builtin's summary,
  `function`, `alias: <text>`, `keyword` and `command` for command names, the
  value of a variable, and `directory`, `link` or `executable` for paths.
  Descriptions line up after the names and are dropped on a terminal too
  narrow for them. Command completion also offers reserved words such as
  `while`, as Bash does.
- Completion of options for any program, fish-style: a word that starts with
  `-` offers the short and long options from the program's `--help`, in the
  order the help lists them, each with its description.
- Fallback matching, as fish does it: when no candidate starts with the word,
  completion tries again without case, then for a substring, then for a fuzzy
  subsequence, best match first.
- Abbreviated paths, as zsh expands them: `/u/lo/b<Tab>` completes in
  `/usr/local/bin/`. After `=` (`--file=`, `if=`, `PREFIX=`) the value
  completes as a path.
- Argument completion with descriptions for `kill` (process ids and
  signals), `pkill` and its relatives, `man`, `unset` / `export` and the
  other variable builtins, `alias` / `unalias`, `help`, `which` / `type`,
  `npm` / `pnpm` / `yarn` / `bun` scripts, `cargo`, `zig`, `systemctl`, and
  `cd` with `CDPATH`. Git subcommands, branches, tags and remote branches
  are described, and `git add` offers the changed and untracked files.
- A live completion list, as zsh-autocomplete shows it: the candidates for
  the word being typed are listed below the line as you type, and Tab or
  Down selects one. `let autocomplete = false` turns it off.
- Subcommands of any program that lists them in its `--help` (`docker`,
  `docker container`, `go`, `pip`, `rustup`, `apt`, ...), with their
  descriptions, and the options of a subcommand from its own help.
- The value of an option completes as the help names it: directories after
  `tar -C`, users after `--user`, and so on. `sudo -u` offers users and the
  command after `sudo` and its options completes as a command. `su`, `chown`
  (`user:group`), `chgrp` and the user tools complete users and groups.
- Options already on the line are not offered again, and file names in the
  menu are coloured from `LS_COLORS`.
- When history has no suggestion, the inline suggestion is the unambiguous
  completion of the word being typed. At the end of the line, Alt-F and
  `Ctrl-Right` accept the suggestion one word at a time.

### Changed

- An ambiguous Tab opens a completion menu below the command line instead of
  printing every candidate into the scrollback. Tab, Shift-Tab and the arrow
  keys move a highlighted selection that replaces the word as it moves, Enter
  keeps it, and Esc or `Ctrl-G` restores the typed word. The menu fits the
  terminal width, is capped at half the screen with an
  "…and N more" row, and is erased as soon as another key is pressed, so a
  second Tab no longer prints the list again.
- Completing a command name no longer offers plain files such as
  `README.md`, which cannot run. Directories are still offered, and inside a
  directory (`./`) so are executables, as fish does.
- Inline suggestions rank history by context. Among commands that start with
  what you typed, wsh prefers one entered in the current directory right after
  the command you just ran, then one entered in the current directory, then the
  newest anywhere. A command whose latest run failed is suggested only when no
  successful one matches. `let suggest = "recent"` restores the old
  newest-match behaviour.
- The history file moves to format v3, which records each entry's time,
  directory and previous command, plus its exit status and duration once it
  finishes. Older files load unchanged and are upgraded on the first new
  entry. wsh 0.6.0 and earlier read a v3 file wrongly, so avoid running old
  and new versions against the same history file at once. Entry times now
  survive a restart, so `HISTTIMEFORMAT` shows when commands were entered.

### Fixed

- `eval` skips a leading `--` and rejects other options, as Bash does. Among
  other things, this makes `eval "$(starship init bash)"` start without an
  error.
- Shells sharing a history file take turns changing it. Before, a shell
  trimming the file could drop a command another shell had just saved.
- Editing multi-line and wrapped commands draws correctly:
  - Up and Down move one screen row at a time through a wrapped line,
    keeping the column, and reach history only from the first or last row.
    After recalling a multi-line command, Up goes on to the one before it
    instead of climbing through its lines.
  - Wide characters (CJK, emoji) at the right edge no longer put the cursor
    one column off.
  - With the cursor at the end of a line that exactly fills the width, the
    cursor no longer appears at the start of the next line.
  - A command taller than the terminal scrolls with the cursor instead of
    redrawing lines twice and losing the cursor off the top.
  - Ctrl-C with the cursor on an earlier line keeps the later lines on
    screen, and `^C` appears after the whole command.
  - A command that exactly fills the width is no longer followed by a blank
    line before its output.
  - Continuation prompts indent by how deeply the command is nested, not by
    line number.
  - Ctrl-L redraws every line of a multi-line prompt.
- Home, End, Ctrl-A, Ctrl-E, Ctrl-K and Ctrl-U act on the current line of a
  multi-line command. At the start or end of a line, Ctrl-U and Ctrl-K join it
  to the line before or after. In vi mode, `j` and `k` move between lines,
  and `0`, `^`, `$`, `I`, `A`, `D` and `C` act on the current line.
- End and Ctrl-E at the end of the line accept the grey suggestion, as the
  documentation says.
- Esc and the arrow keys end a Ctrl-R search on the match and keep it for
  editing, as in Bash, instead of dropping it.
- The completion menu stays visible when a multi-line command fills the
  screen: the command scrolls to keep the cursor's line and a few menu rows
  in view, so Tab no longer changes the word with no menu shown. On a
  screen under four rows Tab rings the bell instead of opening the menu.
- Output from a `bind -x` command or Ctrl-X Ctrl-E starts right below a
  command whose last line exactly fills the terminal width, without a blank
  line in between.
- Up and Down, and `j` and `k` in vi mode, remember the column they started
  from, so moving through a shorter line no longer loses it, as in vim. Any
  other move or an edit sets a new column.
- Resizing the terminal no longer leaves a stale copy of the prompt behind
  on terminals that re-wrap text when resized (GNOME Terminal and other VTE
  terminals, kitty, iTerm2, Windows Terminal), and still works on terminals
  that do not (xterm). Since the two cannot be told apart, the redraw starts
  as high as either kind needs, which may clear a line or two of earlier
  output just above the prompt.

## [0.6.0] - 2026-10-31

### Added

- Builtins `enable`, `bind`, `caller`, `fc`, `compopt` and `suspend`, and the
  `coproc` keyword (`NAME[0]` reads from the coprocess, `NAME[1]` writes to it,
  `NAME_PID` holds its process id).
- `export -f` and `readonly -f`; exported functions reach child shells as
  `BASH_FUNC_name%%` and are restored on startup.
- `history -n`, `-p` and `-s`, `shopt -o`, `read -e`, `-E` and `-i`.
- `complete`/`compopt` with `-D`, `-E` and `-I`, `complete -s`, and the
  `arrayvar`, `binding`, `disabled`, `enabled`, `helptopic`, `service`,
  `setopt` and `shopt` actions.
- Back-references (`\1` to `\9`) in `[[ =~ ]]` patterns, matched by a
  backtracking engine that gives up after a fixed amount of work.
- `run` and `session`, as builtins and as `wsh run ...` and `wsh session ...`:
  background runs that outlive the caller and keep their output in
  `output.log` (`run -d`, `status`, `wait --match`, `logs --since`, `kill`,
  `rm`), and named shells that keep their state between calls (`session new`,
  `exec`, `attach`, `ls`, `kill`), served by a per-user `wsh --daemon`.
  An attached session keeps its terminal: a foreground command continues
  after a detach, the next attach replays the newest 64 KiB of output, and
  terminal resizes reach the session. A `session exec` request keeps a line
  that is partly typed at the attached prompt. A client more than 1 MiB
  behind slows the session's output down, as under tmux; a client that reads
  nothing for 5 seconds (`WSH_ATTACH_STALL_MS`) is dropped, and the session
  continues.
  `session ls` shows each session's
  current directory.
  `wsh run` and `wsh session` no longer run a script file with that name; use
  `wsh ./run`.
- `out`, for asking questions about command output within a byte budget:
  `out budget N` summarises a log around its errors, failures and summaries
  with exact `lines A–B` elision markers, `out find` ranks lines fzf-style,
  `out grep` searches exactly or by regex, `out failures` lists failed tests for
  cargo, pytest, Go, Jest, Vitest, Zig, unittest, Maven/Gradle, Mocha and RSpec
  (exit 1 on failures, 2 when no test output is recognised), and `out lines`
  and `out stats` follow up. Input is stdin, `--file` or a background run's log
  (`--run`); `--json` gives JSON lines.
- Namerefs: `declare -n`, `local -n`, `unset -n` and `${!ref}`, followed in
  variable, array, environment and readonly lookups.
- Bash's `let EXPR...` builtin; `let NAME = value` stays wsh's binding.
- `FUNCNAME`, `BASH_SOURCE` and `BASH_LINENO` as call-stack arrays (with
  `source` frames), `BASH_VERSION`, `BASH_VERSINFO`, `BASH`, `BASHPID`,
  `MACHTYPE`, `SRANDOM`, `SHELLOPTS`, `BASH_COMMAND`, `BASH_SUBSHELL`,
  `DIRSTACK`, `GROUPS`, `HISTCMD`, `BASH_ALIASES` and the `IFS`, `PS4`,
  `OPTIND` and `OPTERR` defaults.
- Every `set -o` option Bash has: `braceexpand`, `noexec` and `physical` take
  effect; the rest are accepted. `shopt` lists every Bash option, with
  `lastpipe`, `expand_aliases`, `inherit_errexit`, `promptvars` and
  `shift_verbose` in effect.
- `PS0`, `PROMPT_COMMAND` arrays and `HISTTIMEFORMAT`.
- `wait -f` and `wait -p VAR`; `wait $pid` reports a job already waited for.
- `printf -v 'a[i]'`, `${x@P}`, `echo -e '\xHH'`, `'\uHHHH'` and `'\UHHHHHHHH'`.
- `set -x` shows `for` and `case` lines.
- `run logs NAME --failures`, `--budget N`, `--find QUERY`, `--grep TEXT` and
  `--stats` ask `out` about a background run's log.
- `benchmarks/shell_bench.py` times background runs, sessions and `out`
  against their nearest Bash counterparts.

### Changed

- `$name` on a Bash array is its element 0, as in Bash; lists bound by `let`
  still expand to every element.
- Scripts expand aliases only after `shopt -s expand_aliases`, and `type` and
  `command -v` ignore aliases that would not expand. In scripts `which` is the
  external program.
- "NAME: command not found", worded as in Bash; spelling suggestions only at
  an interactive prompt.
- A failed arithmetic expansion, or an assignment to a readonly variable,
  ends a non-interactive shell, as in Bash.
- Input that ends inside a quote is a syntax error; a here-document ended by
  the end of input runs with a warning.
- `echo -- x` prints `--`, as in Bash.
- Ctrl-D on an empty line in an attached session prints a hint instead of
  detaching.

### Fixed

- After the "There are stopped jobs." warning, an empty or cancelled line now
  disarms it, so only an immediately repeated `exit` leaves the shell.
- `export NAME=value` also updates an existing shell variable, assigning to an
  exported variable updates what children see, and a local that shadows an
  exported variable (`local PATH=...`) is exported and restored.
- `$IFS` read as empty, so `IFS=$OLD` broke word splitting.
- Coprocess descriptors could not be used in redirections, and a coprocess's
  variables now go when it exits.
- A script without `#!` runs in wsh instead of failing with "Exec format
  error"; `wsh FILE` reports a missing, unreadable, directory or binary file
  as Bash does.
- A `$(...)` body ending in a `\`-newline continuation kept a literal
  backslash.
- A function may be defined after `&&` and `||`; `fn a b` calls a function
  named `fn`.
- `shift` past the end is quiet unless `shopt -s shift_verbose`.
- Sessions work under a state directory whose socket path is longer than a
  Unix socket address holds.

## [0.5.0] - 2026-10-06

Most of Bash's scripting language now works in wsh. The scripting features
below are compared against Bash 5.3 in the test suite; `docs/language.md` lists
the known differences.

### Added

- POSIX and Bash control flow: `if`/`elif`/`fi`, `case` with `;&` and `;;&`,
  `until`, `select`, POSIX function definitions, `local`, and the `time`
  keyword.
- `[[ ]]` with pattern, regular-expression (`=~`, `BASH_REMATCH`), integer and
  file tests; `(( ))`; and C-style `for (( init; test; step ))` loops. Regular
  expressions use a new linear-time POSIX ERE engine.
- Bash parameter expansion (`${var:=}`, `${var:?}`, `${var#pat}`,
  `${var/pat/rep}`, `${var:off:len}`, case modification, `${!name}`,
  `${!prefix*}`), indexed and associative arrays, `declare`/`typeset`
  attributes, and special variables such as `RANDOM`, `SECONDS` and `LINENO`.
- Bash integer arithmetic in `$(( ))`: every operator, bases (`16#ff`),
  assignment, comma and the conditional operator.
- `test` and `[` follow POSIX argument rules and support Bash's operators.
- Redirections: `exec` redirections, `{fd}>file`, `<>`, `>|`, process
  substitution `<( )` and `>( )`, ANSI-C quoting `$'...'`, Bash tilde rules,
  extended globbing and the glob `shopt` options.
- `set` with POSIX options, `set -euo pipefail`, `PIPESTATUS`, `set -x` with
  `PS4`, and `trap` for signals, `EXIT`, `ERR`, `DEBUG` and `RETURN`.
- Builtins: Bash `read`, `mapfile`/`readarray`, `getopts`, `printf` (including
  `%(fmt)T`), `help`, `type`, `command -v`, `hash`, `ulimit`, `times`,
  `logout`, `umask -S`, `pushd`/`popd`/`dirs`, and the Bash forms of `export`,
  `readonly` and `alias`.
- Command line: `-c` with `$0`, `-s`, `-i`, `-l`/`--login`, `-o`/`+o` and the
  set option letters; scripts streamed on standard input; `import-env` for the
  exported environment of a POSIX script.
- Interactive shell: UTF-8 line editing with a kill ring, undo, bracketed
  paste and vi mode; history expansion; programmable completion (`complete`,
  `compgen`); keyword highlighting that honours `NO_COLOR`; `PS1` escapes,
  `PROMPT_COMMAND`, and `precmd`, `preexec` and `chpwd` hooks.

### Changed

- A bare word in a command argument stays literal: `status=x; git status` runs
  `git status`. Bare names still refer to variables inside language
  expressions (`if count > 10 {`, `print name`).
- `name=value` sets a shell variable without exporting it, so `unset` removes
  it and child processes do not see it unless it is exported.
- `wsh -c 'cmd' a b` sets `$0` to `a` and `$1` to `b`, as `bash -c` does.
- `read` returns 1 at end of input, which ends `while read` loops.
- An expansion error such as `${x:?message}` stops a non-interactive shell with
  status 1.
- Functions take precedence over builtins of the same name; `builtin` reaches
  the builtin.
- Native expression arithmetic is exact for integers and rejects non-numeric
  operands instead of treating them as 0.
- Background jobs print `[1] pid` only in interactive shells.

### Fixed

- `cd -` returns to the previous directory.
- `return` in a sourced file returns to the caller instead of ending it.
- `for`, `while` and `if` blocks honour redirections such as `> file`.
- `$((minInt / -1))` no longer crashes the shell.
- Ctrl-C stops `while` loops and `wait -n`; SIGHUP keeps history and is noticed
  while the prompt is being drawn.
- Multi-line history entries survive a reload.
- The first stage of a pipeline joins its process group before running.
- Brace ranges and word lists are no longer cut off at fixed sizes.

## [0.4.1] - 2026-10-04

### Fixed

- Linux x86_64 release archives now target the baseline CPU instead of the
  GitHub runner's native CPU. This prevents `SIGILL` on CPUs without the
  runner's instruction extensions.
- CI and release tests use the same baseline x86_64 target as the archive.

## [0.4.0] - 2026-10-04

### Added

- Native `parallel` builtin with bounded concurrency (`-j` / `--jobs`),
  CPU-count defaults, fail-fast queueing, and optional JSONL task reports.
- `wsh -n` / `--check` validates command strings, scripts, and standard input
  without executing commands or substitutions.
- Reproducible shell benchmarks covering startup, arithmetic, external
  commands, pipelines, waits, and bounded parallel workloads against Bash.
- Agent workflow documentation and user-local ReleaseFast installation.

### Changed

- `wait -n` blocks on kernel child events instead of polling every millisecond,
  and honors explicit job or PID operands.
- Process launches avoid temporary duplicates of standard descriptors when
  the mappings cannot overwrite one another.
- Child environment entries are formatted directly into null-terminated
  buffers, removing an allocation and copy per entry.

### Fixed

- Waiting for a partially reaped pipeline retains the last stage's exit status.
- `wait $!` can consume a background job whose last process was already reaped.
- Waiting for a stopped job preserves it for later resumption.

## [0.3.5]

### Fixed

- `wait` consumes jobs that finished before it was called, preserving their
  exit status and removing them from the job table.

## [0.3.4]

### Fixed

- Multiple numbered redirects no longer collide with temporary file descriptors
  and send output to the wrong file.
- Function parameters are local to each call and restore enclosing bindings,
  including during recursion.
- Command-prefix assignments stay within their pipeline stage, including
  builtins and command groups; repeated assignments restore the original value.
- Background brace groups run in a child process and register as jobs.

## [0.3.0]

Compatibility and correctness work across expansion, grammar, execution, and
the builtin set. wolysh is still early-stage software and is not a Bash or
POSIX drop-in; [docs/language.md](docs/language.md) lists what remains missing.

### Added

- Expansion: `$((...))` arithmetic expansion; brace expansion, both lists
  (`{a,b}`) and numeric ranges (`{1..3}`).
- Grammar and execution: optional counts for `break` and `continue`
  (`break 2`); in-process brace groups (`{ ...; }`); pipeline negation with
  `!`; temporary environment assignments (`NAME=value cmd`); redirections on
  file descriptors above 2 together with the `<&`, `>&`, and `&>` forms;
  `<<-` tab-stripping here-documents and `<<<` here-strings.
- Builtins: `:` `printf` `type` `command` `builtin` `shift` `umask` `kill`
  `exec` `local` `readonly` `trap` `pushd` `popd` `dirs`.

### Changed

- `$@`, `$*`, and `$-` now expand in command words.
- `$10` follows the POSIX single-digit rule: it expands `$1` followed by a
  literal `0`.
- `$0` keeps the script name inside functions, and `source` accepts positional
  arguments for the sourced file.
- `IFS` is honored when splitting unquoted expansions into fields.
- `echo` accepts bundled flags and interprets escape sequences, including
  `\0nnn`, which `printf` also accepts.
- The version string is single-sourced: `build.zig` defines it, and the binary
  and tests read it from the generated `build_options` module. No output format
  change: `wsh --version` still prints `wolysh <version>`.

### Fixed

- Braced positional and special parameters (`${1}`, `${10}`, `${@}`, `${*}`,
  `${?}`, `${!}`, `${-}`, `${#}`) now expand instead of producing an empty
  string.
- Escaped backticks inside command substitution are no longer treated as the
  start of a nested substitution.
- Redirect descriptors above 2: a later `N>&M` is no longer clobbered by the
  close of an earlier redirect's temporary descriptor, and duplicating a
  descriptor the shell never opened is an error rather than a silent no-op.
- Command-prefix assignments are rolled back when a later assignment on the
  same command line fails to expand, so nothing leaks into the shell.
- `readonly` is enforced for bare `NAME=value` assignments (in addition to
  `let`, `env`, `set`, `export`, and `unset`).
- `wait`: named job and pid operands are honored, `wait -n` returns whichever
  job finishes first, and `wait` with no operands returns `0`.
- `test` / `[`: an operand that looks like a unary flag is compared when a
  binary operator follows (`test -n = -n`).
- `trap`: a first argument naming a signal is treated as the handler rather
  than silently resetting the listed signals.
- `kill -0` / `kill -s 0` test whether the target exists.
- A failed `exec` exits a non-interactive shell with status 127.
- Redirects on a brace group (`{ ...; } 2>file`) are accepted.

### Infrastructure

- `build.zig.zon` added with the package name, version, minimum Zig version,
  and the paths shipped in a source archive.
- `zig build fmt` (included in `zig build check`) runs `zig fmt --check` over
  `src`, `build.zig`, and `build.zig.zon`, and CI enforces it.
- Unit tests in `src/main.zig` and `src/interactive/prompt.zig` are wired into
  the `zig build test` aggregator and now run.
- `CHANGELOG.md` and `.editorconfig` added.

[Unreleased]: https://github.com/dev-dami/wolysh/compare/v0.9.0...HEAD
[0.9.0]: https://github.com/dev-dami/wolysh/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/dev-dami/wolysh/compare/fc9d203...v0.8.0
[0.7.0]: https://github.com/dev-dami/wolysh/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/dev-dami/wolysh/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/dev-dami/wolysh/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/dev-dami/wolysh/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/dev-dami/wolysh/compare/v0.3.5...v0.4.0
[0.3.5]: https://github.com/dev-dami/wolysh/compare/v0.3.4...v0.3.5
[0.3.4]: https://github.com/dev-dami/wolysh/compare/v0.3.3...v0.3.4
[0.3.0]: https://github.com/dev-dami/wolysh/releases/tag/v0.3.0
