# Refactor plan

A plan to reshape `src/` so the features in the vision have a place to go. What
exists today is in [capabilities.md](capabilities.md).

**The refactor changes no behaviour.** It moves code, cuts wrong-way references
and adds a check that stops them coming back. New features start after it.

**Done:** steps 1 to 15. No file imports a higher layer, and 6 files hold more than
700 lines of code, down from 22 when the check began. Step 16 waits until a feature
needs it. The rest of this page is the plan as written, with the file names from
before step 3; [the last tables](#where-every-file-went) say where each one is now.

## The problem

`src/` has 113 files and 70,833 lines, 12,959 of them tests. File length is the
visible symptom. The larger problem is what the files import:

- **78 of 113 files are in one import loop**, 52,000 of the 71,000 lines. The
  parser imports a builtin. Variable expansion imports the prompt. The process
  launcher reaches `Shell` through a clock function.
- **The loop is shallow.** Put the files into layers and only **24 of 614
  references** point the wrong way. All 24 are listed below, each with its fix.
- **`Shell` holds everything**: 78 fields and 127 methods, used by 56 files.
- **State is hidden in file-level variables**: 123 of them. Completion has 14,
  so two completions can't run at once, and async suggestions need that.

So the order is: stop it getting worse, fix the references, then split files.
Splitting first would give smaller files in the same loop.

## Target layout

One folder per layer. **A file may import its own folder or a lower one, never a
higher one.**

```text
src/
  main.zig        start here; picks a mode
  app/            arguments, startup, settings command, update
  interactive/    line editor, menus, prompt, hints, recovery
  builtins/       one file per builtin, plus the table
  context/        what surrounds you: project, ports, completion candidates
  runtime/        runs, sessions, daemon; later tasks, events, records
  exec/           statements, pipelines, redirects, functions, parallel
  shell/          Shell state, variables, expansion, arithmetic, history, traps
  lang/           lexer, parser, syntax tree
  query/          the engine behind `out`
  base/           system calls, files, clock, processes, text helpers
```

Read it top to bottom: each folder may use the ones below it. Two pairs are
side by side and may not import each other: `context` and `runtime`, `lang` and
`query`. `base` never knows that a `Shell` exists.

## The 24 references to fix

Checked by simulating every import with these fixes in place. What remains is
three calls into `agent/state`, covered under step 2.

**Eight are files in the wrong place.** Move the file and the reference is fine.

| File | Goes to | Because |
| --- | --- | --- |
| `gitbranch` | `base` | Uses only files and system calls |
| `interactive/term` | `base` | Raw mode and terminal size. Needs no `Shell` |
| `interactive/bindings` | `shell` | Imports nothing |
| `interactive/theme` | `shell` | Plain data inside the shell's settings |
| `interactive/histexpand` | `shell/history` | Rewrites history text. No screen needed |
| `command_suggest`, `node` | `exec` | Used while looking up a command |
| `agent/cli` | `builtins` | It is the `run` and `session` builtins |

**Seven want one small thing** that belongs lower.

| Who | Wants | Move it to |
| --- | --- | --- |
| `login` | `validName` | `base/names.zig` |
| `node` | `compareVersions` | `base/version.zig` |
| `expand` | `errnoText` | `base`. Don't merge it with `proc.errorText`: the messages differ |
| `parser` | the names of `test` operators | `lang/test_ops.zig` |
| `executor/conditional` | the `test` operators themselves | `exec/test_ops.zig` |
| `agent/runs` | the log query in `builtins/out` | `query/`, taking an allocator and open files. Messages keep their `wsh: out:` prefix, and `--run` lookup stays in the builtin |
| `builtins/ports` | the builtin context, `Ctx` | Listing ports goes to `context/ports.zig`. The builtin stays |

**Nine call upward for a real reason.** They become six pointers, as
`subst_runner` and `trap_runner` already are.

| Pointer | Replaces |
| --- | --- |
| Builtin table | `command` and `command_suggest` importing `builtins` |
| Directory changed | `exec` and `pipeline` importing the interactive session |
| Open a process substitution | `expand` importing `procsub` |
| Render a prompt string (`${x@P}`) | `expand` importing the prompt |
| Attached prompt: open, read, close | `sessions` importing the editor and prompt |
| Completion candidates (`compgen`) | `builtins/complete` importing completion, until step 12 moves that code down |

Rules for the pointers:

- **Install them on the first lines of `main`.** `wsh run`, `wsh session` and the
  daemon leave `main` before `exec.install` runs today, and a session's host makes
  its own `Shell`.
- **Unit tests install them through one shared helper.** 53 tests in `exec.zig`
  call `install` and expect builtins to exist. A missing pointer fails loudly.
- **The directory pointer is empty unless a prompt is running**, because it is
  checked after every statement. Both call sites stay, so `cd x && make` still
  runs `chpwd` before `make`.
- **The attached prompt keeps one editor open between requests**, so a half-typed
  line survives as it does now.

### The builtins loop

`exec` creates the builtin context, so `Ctx` and `Builtin` go to
`exec/builtin.zig`, not `builtins/`. That alone still leaves 11 files in the loop.
The rest goes when `describe`, `process`, `enable` and `help` read the table
through the pointer, `assignText` and `splitElementName` move to `shell`, and
`runExternal` moves to `exec`.

### Loops that stay

Four small groups keep importing each other, each inside one folder:

- **The language core**, 8 files: `shell`, `expand`, `arith`, `arrays`, `strict`,
  `autoload`, `set_options`, `special_vars`. The language needs it: `${a[i+1]}`.
- `exec`, `pipeline` and `redirect`.
- `editor` and `vi`.
- `fs`, `os` and `sys`.

## Splitting the large files

Target: 200 to 700 lines of code per file, with one job you can name in five
words. Tests move with the code they test.

| File (code lines) | Becomes |
| --- | --- |
| `interactive/complete` (3,082) | In `context/completion/`: `spec`, `text`, `paths`, `names`, `helptext`, `helper`, `generate`. In `interactive/complete/`: `line` (parse what's typed), `arguments`, `tools` (git, npm, systemctl), `describe`, and the entry point |
| `interactive/editor` (2,763) | `frame` (layout and drawing changes), `keys`, `dispatch`, `render`, `edit`, `suggest`, `menu`, and the `Editor` struct |
| `output_query` (2,533) | `lines`, `text`, `classify`, `format`, `budget`, `search`, `failures`, `recognizer`, `recognizer_text` |
| `shell` (2,307) | `options`, `vars`, `env`, `funcs`, `traps`, `cwd`, `wait`, `reap`, `config`, and the `Shell` struct |
| `expand` (2,110) | `param`, `param_syntax`, `scan`, `brace`, and field splitting |
| `parser` (1,904) | `command`, `compound`, `cond`, `function`, `heredoc`, `expr`, `util`, and the `Parser` struct |
| `history` (1,406) | `format`, `store`, `rank`, `feedback`, and the `History` struct |
| `agent/runs` (1,339) | `common`, `start`, `wait`, `logs`, `manage` |
| `builtins` (1,283) | `echo`, `names`, `job_wait`, `kill`, `control`, and the table |
| `workspace` (1,236) | `types`, `parse`, `project`, `venv`, `steps`, `summary` |
| `proc` (1,108) | `signals`, `lookup`, `wait`, `supervisor`, and launching |
| `exec` (986, plus 861 of tests) | `errors`, `loops`, `tests`, and running statements |
| `agent/sessions` (923) | `client`, `frames`, `host`, `relay` |
| `agent/state` (516) | `procinfo`, and the state folder. The clock and file writes left in step 2 |
| `main` (790) | `app/args`, `app/startup`, `interactive/repl` |

Second pass, with clear seams but less urgent:

| File (code lines) | Becomes |
| --- | --- |
| `regex` (1,015) | `parse`, `compile`, `vm`, `backtrack` |
| `builtins/printf` (988) | `format`, `integer`, `float` |
| `builtins/out` (907) | `args` and `input`. The query part has already moved to `query/` in step 6 |
| `executor/pipeline` (871) | `coproc`, `background`, and running a pipeline |
| `builtins/read` (726) | `read` and `mapfile` |

**Leave whole.** Their parts only ever change together:
`lexer`, `arith`, `strict`, `recover`, `executor/redirect`, `os/darwin`, the
output recogniser, `parseCommand` and `renderFrame`.

**A struct can still be split.** Zig keeps a struct's methods inside it, but they
can be aliases to functions in other files. Checked on Zig 0.16.0:

```zig
pub const Shell = struct {
    // ...fields...
    pub const getVar = vars.getVar; // lives in shell/vars.zig
};
```

Every `sh.getVar(...)` call stays as it is.

## Steps

Each step is one pull request that passes on its own.

| # | Step | Needs | Result |
| --- | --- | --- | --- |
| 1 | **Guard.** A test, `tests/layout_test.py`, that knows the layer of every file, from the map at the end. Today's wrong-way references and oversized files are listed as exceptions, and the lists may only shrink. With the final map the first list starts at 18: the 24, less the eight misplaced files and `ports`, plus the three calls into `agent/state`. Code inside `test` blocks is exempt | – | It can't get worse |
| 2 | **Base.** Clock, safe file writes, names, versions and error text move out of `agent/state` and others | 1 | `proc` and `history` no longer reach `Shell` |
| 3 | **Folders.** A script moves every file and rewrites its imports. Update `AGENTS.md` and `CONTRIBUTING.md`. `tests/pty_test.py` completes `src/lex` to `src/lexer.zig`, so give it a fixture file | 2 | Final paths, moved once |
| 4 | **Builtins.** `exec/builtin.zig`, the table pointer, the shared test helper | 3 | The 28-file loop is gone |
| 5 | **Shell and exec.** The `test` operators, then the directory, process substitution and prompt string pointers | 4 | |
| 6 | **Runtime.** The log query, the attached prompt and `compgen` pointers, and message types into `wire`. Port listing moves to `context/ports.zig` | 4 | With step 5, no wrong-way references left |
| 7 | Split `output_query` and `workspace` | 5, 6 | |
| 8 | Split `runs`, `sessions` and `state` | 5, 6 | |
| 9 | Split `proc`, `exec` and `main` | 5, 6 | |
| 10 | Split `expand` and `parser` | 5, 6 | |
| 11 | Split `history` | 5, 6 | |
| 12 | Split `complete`, put its 14 variables in one struct, and move candidates to `context/completion/` | 5, 6 | Ready for async suggestions |
| 13 | Split `editor` | 12 | |
| 14 | Split `builtins`, then the second-pass files | 9 | |
| 15 | Split the `Shell` methods into files | 9, 10 | |
| 16 | Group the `Shell` fields: `io`, `flow`, `jobs`, `script`, `paths` | 15 | |

Agents can work on steps 7 to 12 at the same time, under two rules. Each original
file stays as the front door: it re-exports its parts and imports their tests, so
callers and `src/tests.zig` don't change. The guard keeps one exception list per
folder, so branches don't collide.

Before step 12 moves the candidates down, three things they use must go to
`shell` or `lang`: `shopt` names, `set` option names and keywords.

Step 16 is the riskiest, since it edits about 60 files. It is also optional: no
planned feature is blocked on it.

Now is a good time for step 3. The only open pull request is #23, the old 0.7.0
release.

### Rules for every step

1. Move or change, never both in one commit.
2. No renamed public functions, and no new abstraction. An interface arrives with
   its second user.
3. No empty folders or placeholder files for later features.
4. All four CI checks pass on Linux, and the suite passes on macOS.
5. The release binary grows by no more than 1%, and startup and the loop
   benchmark are no slower. Function pointers must stay out of hot loops.
6. The number of tests never drops. Zig silently skips tests in files nobody
   imports.
7. Steps 4 and 6 add end-to-end tests: a builtin run through `session exec`, and
   an attached session that keeps a half-typed line.

## Where each new feature goes

| Feature | Home | Needs step |
| --- | --- | --- |
| Diagnostics with a code, position and suggested fix | `base/diagnostic.zig`, printed as text or JSON | 4, since builtins print through `Ctx` |
| Hints that carry a reason ("Last used yesterday") | `context/suggestion.zig`, drawn by the editor | 12, 13 |
| Async suggestions | `context/provider.zig`: each source says if it is instant or slow | 12 |
| Search history by folder, status or date | `shell/history/query.zig` | 11 |
| Execution record: one ID, exact arguments, folder, who asked, status, time, output | `base/record.zig`, stored by `runtime/records.zig` | 8, 11 |
| Tasks: restart, readiness, dependencies, CPU and memory | `runtime/tasks/` | 8 |
| Event stream, and "when X happens, run Y" | `runtime/events.zig` and an `on` builtin | 8 |
| Exact arguments for `run` and `session exec` | `runtime/runs/start.zig` | 8 |
| Execution policies | `base/proc/policy.zig`, applied just before a program starts. Path rules must also cover redirections and builtins, which wolysh runs itself | 9 |
| JSON in the language | `base/json.zig` and a builtin | 4 |
| Agent protocol, such as MCP | `app/serve.zig`, on top of `runtime` | 8 |

## Releases

The proposed phases, mapped to real version numbers. Most of phase V0.1 has
already shipped.

| Release | Phase | Contents |
| --- | --- | --- |
| 0.10 | V0.1 | This refactor. Inline hints for `zig`, `cargo` and `git` |
| 0.11 | V0.2 | Suggestions with reasons, async sources, history search, diagnostics, free-port suggestion |
| 0.12 | V0.3 | Execution records, one task list, restarts, readiness, events |
| 0.13 | V0.4 | Result format with a version number, exact arguments, event subscription, policies, agent protocol |
| 1.0 | V1.0 | Stable formats and extension points |

Execution records come before tasks and events because history, tasks, audit and
agents would otherwise each invent their own.

## Risks

- **Reading a failed command's error text.** Many programs change their output
  when it isn't a terminal, so wolysh can't quietly capture it. Recovery should
  first check facts (is a port taken, is a package missing), and read text only
  from `run`, where output is captured already.
- **Exact arguments change behaviour.** `run -- 'make | tee log'` depends on
  words being joined. Keep that, and add an explicit exact form.
- **Policies need the kernel.** Checking command names is easy to get around.
  Linux has Landlock and seccomp. On macOS `sandbox-exec` is deprecated, so say
  plainly what each system enforces.
- **Reboot survival** needs a service manager (systemd or launchd) and storage
  outside the runtime folder. Decide before the task format is fixed.

## Where every file went

Step 3 moved the files. Names on the right are the old ones, without `src/` and
`.zig`. Each file kept its own name, except `agent/cli`, now `builtins/agent`.

| Folder | Files |
| --- | --- |
| `base` | `compound`, `fs`, `fuzzy`, `gitbranch`, `helper_proc`, `interactive/term`, `interactive/wcwidth`, `os`, `os/darwin`, `proc`, `quote`, `regex`, `sys`, `timed_lock`, `value`. New: `atomic_file`, `clock`, `errno`, `names`, `version` |
| `lang` | `ast`, `lexer`, `parser`, `executor/completeness`, `executor/cmdtext`. New: `test_ops` |
| `query` | `output_query`, and the log query from `builtins/out` |
| `shell` | `shell`, `arith`, `arrays`, `autoload`, `command_cache`, `expand`, `glob`, `history`, `jobs`, `param_ops`, `set_options`, `settings`, `special_vars`, `strict`, `universal`, `interactive/bindings`, `interactive/histexpand`, `interactive/theme` |
| `exec` | `exec`, `command_suggest`, `login`, `node`, `parallel`, `stdin_script`, and the rest of `executor/`. New: `builtin`, `test_ops` |
| `context` | `workspace`. New: `ports`, `completion/` |
| `runtime` | `agent/daemon`, `agent/pty`, `agent/runs`, `agent/sessions`, `agent/state`, `agent/wire` |
| `builtins` | `builtins`, `agent/cli`, everything in `builtins/` |
| `interactive` | the rest of `interactive/` |
| `app` | `config_cmd`, `update` |
| `src` | `main`, `tests` |

Steps 7 to 15 then split the large ones. A file that was split keeps its name and
what it exports, and its parts are in a folder of the same name:

| File | Parts |
| --- | --- |
| `base/proc` | `launch`, `lookup`, `signals`, `supervisor`, `wait` |
| `base/regex` | `backtrack`, `chars`, `compile`, `parse`, `vm` |
| `lang/parser` | `command`, `compound`, `cond`, `expr`, `function`, `heredoc`, `words` |
| `query/output_query` | `budget`, `classify`, `failure`, `failures`, `format`, `lines`, `recognizer`, `recognizer_text`, `search`, `text` |
| `shell/expand` | `brace`, `fields`, `param`, `param_syntax`, `scan`, `substitute` |
| `shell/history` | `feedback`, `format`, `rank`, `store` |
| `shell/shell` | `cwd`, `env`, `funcs`, `options`, `reap`, `traps`, `vars`, `wait` |
| `exec/exec` | `errors`, `loops`, `tests` |
| `exec/pipeline` | `background`, `coproc` |
| `context/workspace` | `parse`, `project`, `steps`, `summary`, `types`, `venv` |
| `runtime/runs` | `common`, `logs`, `manage`, `start`, `wait` |
| `runtime/sessions` | `client`, `common`, `frames`, `host`, `relay` |
| `runtime/state` | `procinfo` |
| `builtins/printf` | `escapes`, `float`, `numbers`, `quoting` |
| `builtins/read` | `input`, `mapfile` |
| `interactive/complete` | `arguments`, `describe`, `git`, `options`, `processes`, `tools` |
| `interactive/editor` | `dispatch`, `edit`, `frame`, `history`, `keys`, `menu`, `render`, `suggest` |

Four went elsewhere:

- `main` became `app/args`, `app/startup`, `interactive/config` and `interactive/repl`.
- `builtins/builtins` keeps the table. `echo`, `names`, `job_wait`, `kill` and
  `control` are beside it.
- The sources of completion candidates are in `context/completion/`, without the
  editor: `candidates`, `generate`, `helper`, `helptext`, `line`, `match`, `names`, `paths`, `spec`.
- The reserved words are in `lang/keywords`, and the `shopt` names in
  `shell/shopt_names`.
