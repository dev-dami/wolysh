# What wolysh can do today

Measured on 0.9.0 (`f36c4ef`) against the vision below. Every row was checked by
running the binary or reading the code named in it. The plan that follows from
this is in [refactor-plan.md](refactor-plan.md).

> **Wolysh: the shell for the future of terminal work.**
> Built for humans. Designed for agents. Engineered for speed.
>
> The product is a modern execution runtime wrapped in an ergonomic shell. AI is
> one consumer of that runtime, not the product.

## Summary

| Area | Today | In one line |
| --- | --- | --- |
| Editing, completion, startup | **Have** | Strong defaults with no config file. Startup is the fastest of the shells we benchmark |
| Repository-aware completion | **Have**, with holes | Reads npm, make, cargo, zig, compose and Python projects. Some never hint inline |
| Error recovery | **Partly** | Five rules, never run for you. They cannot see what the failed command printed |
| History | **Partly** | Stores time, folder, branch, status and duration. You can't search by any of them |
| Background tasks | **Partly** | `wsh run` is solid. No restarts, resource use, dependencies or events |
| Agent interface | **Partly** | Runs, sessions and `out` work well. No shared result format, no event stream |
| Structured diagnostics | **Missing** | Errors are text, printed directly from about 480 places |
| Event-driven automation | **Missing** | Prompt hooks and traps only |
| Execution policies | **Missing** | No limits on commands, paths, network or resources |
| Works offline, no LLM | **Have** | Only `wsh update` uses the network |

## Autocomplete: from commands and history to intent

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Knows the repository | Have, with holes | `workspace.zig` finds scripts, make and zig targets, cargo members, compose services and virtualenvs. Tab and the inline hint use them | `zig`, `cargo`, `git` and `systemctl` are cut from inline hints by name (`complete.zig:1253`) |
| Knows installed dependencies | Partly | `node_modules/.bin` is completed and run; a virtualenv can join `PATH` | Only executables. No package names, no "this module isn't installed" |
| Learns from failures | Have | A command that failed last time ranks below one that worked (`history.zig:100`) | Worked or failed only. The kind of failure isn't kept |
| Knows active services | Missing | `ports` lists listeners and owners | Never consulted while typing |
| "Detected development script · Last used yesterday" | Missing | Both facts are stored already (`workspace.summary`, history time) | A hint is a bare text suffix. It can't carry a reason, and nothing draws a second line |
| Never slows typing | Partly | Helper programs run only on Tab, with time limits; `zig build -l` runs in the background | Work happens inside the key handler. A late answer waits for your next key. Your own completion functions (`complete -F`) have no time limit |

## Errors: from exit codes to diagnostics

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Explains a failure | Partly | Rules for: not executable, command not found, `cd` typo, port in use, not a Git repository (`recover.zig`) | A rule gets only the line, status and folder. Python's "Address already in use" gets no hint unless the port is in the command |
| "Port 3000 in use · node (PID 4218) · use 3001" | Partly | Names the port, process and PID | Never suggests a free port |
| Never runs a fix for you | Have | Hints only print | None |
| Machine-readable errors | Missing | `wsh --check` prints one sentence and exits 2 | No error code, position or suggested fix as data |

## History: from command list to execution record

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Stores context | Have | Time, folder, branch, previous command, status and milliseconds, per entry | Duration is written to the file, then dropped when read back |
| Search by context | Missing | Prefix, substring and Ctrl-R | "Failed here last week" can't be asked |
| Read a past command's output | Missing | Only `wsh run` keeps output | No link between a history entry and a run |

## Background work: from job control to tasks

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Tasks outlive the shell | Have | Each run has its own supervisor | Nothing survives a reboot. State lives in the runtime folder, and finished runs are cleaned up after 24 hours by default (`WSH_RUN_TTL`) |
| One list of tasks | Partly | `wsh run status` shows name, state, status, time and command | `&` jobs and runs are separate lists with separate IDs |
| Wait until ready | Partly | `run wait --match TEXT` waits for a log line | No wait for a port, URL or file |
| CPU and memory per task | Missing | `time` and `times` measure a command | Nothing samples a run |
| Restart policies | Missing | None | The supervisor records one exit and stops |
| Dependencies | Missing | `parallel` runs a flat queue | No "after X succeeds" |

## Automation: from scripts to events

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Run something when an event happens | Missing | `precmd`, `preexec`, `chpwd` and traps | Hooks fire only at an interactive prompt, not in `-c`, scripts or `session exec` |
| Subscribe to process events | Missing | `run wait` watches one run | No event stream another process can read |

## Agents and data

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Persistent sessions | Have | `wsh session` keeps folder, variables, functions and jobs | Output is only in memory. Nothing records what was run |
| Structured results | Partly | `--json` on `run`, `session` and `out`; `parallel --report` | None on `jobs`, `ports`, `history`, `workspace` or `type`. No version number in any format |
| One result with status, time, stdout and stderr | Missing | Each command has part of it | `run` merges stdout and stderr into one log |
| Query long output | Have | `out` recognises 11 kinds of test and build output | Works on runs and files, not sessions |
| Exact arguments | Missing | `run` and `session exec` join words with spaces, as `ssh` does (documented) | `run -d -- sh -c 'a; b'` runs `b` in the outer shell. An agent, and later a policy, needs the exact arguments |
| Typed values | Partly | The language has numbers, strings, lists and maps | No JSON in the language. Pipes carry bytes only |
| Agent protocol (MCP) | Missing | An internal socket protocol for sessions | Nothing public |

## Security

| Target | State | What exists | Gap |
| --- | --- | --- | --- |
| Private state | Have | Folders 0700, socket 0600, and the caller's user ID is checked | Any process of the same user can use any session |
| Policies on commands, paths and network | Missing | `ulimit` only | No allow or deny list, no sandbox, no memory or time limit per task |
| Record of what an agent ran | Partly | Each run stores command, folder, times and status | `session exec` isn't recorded, and nothing records who asked |

## What to build on

- **Runs** (`runtime/runs.zig`): supervisor, metadata and log per task. The start of the task runtime.
- **The session protocol** (`runtime/wire.zig`): framed JSON that can also pass open files. Enough for an event stream.
- **The project model** (`workspace.zig`): cached per folder, already used by completion and the prompt.
- **History metadata** (`history.zig`): most of an execution record is on disk already.
- **The background helper** (`helper_proc.zig`): time-limited child processes, the base for asynchronous suggestions.
- **Two launch points**: a user's program starts in `tryExec` (`proc.zig:667`) or in the `exec` builtin (`builtins.zig:1129`). wolysh also starts programs of its own: the login and `import-env` helper (`login.zig:181`), the editor for `wsh config edit` (`config_cmd.zig:531`), and the supervisor and daemon. A policy on programs must decide on each of these. A policy on paths must also cover redirections and builtins, which never start a program.
