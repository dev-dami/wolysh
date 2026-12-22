<p><img src="assets/sheep-logo.png" alt="wolysh sheep logo" width="64" /></p>

# wolysh (`wsh`)

**A fast, readable Linux shell for developers and agent workflows.**

wolysh combines everyday Linux commands with a readable scripting language.
Commands stay commands; arithmetic, conditions, loops, and functions get their
own syntax. It is written in Zig and uses native Linux process and job control.

## Download

**[Get the latest Linux x86_64 release](https://github.com/dev-dami/wolysh/releases/latest)**

The release archive includes the shell, examples, license, and checksum.
Once installed, `wsh update` fetches and installs the next release.

<p><img src="assets/terminal-script-example.png" alt="wolysh running a script and cargo build" width="100%" /></p>

<details>
<summary>Interactive prompt</summary>
<p><img src="assets/terminal-session.png" alt="wolysh interactive prompt" width="100%" /></p>
</details>

## Why wolysh

- Run familiar commands, pipes, redirects, and globs.
- Merge stderr with stdout, feed commands with here-documents, and isolate work in subshells.
- Write scripts with expressions, `if`, loops, and functions.
- Use fish- and zsh-style completion: option descriptions from `--help`,
  fuzzy and substring matching, abbreviated paths (`/u/lo/b`), git, process,
  man page and package script completion, and inline hints.
- Use syntax highlighting, history suggestions, and `Ctrl-R`.
- Define fish-style abbreviations with `abbr`, and keep variables and `PATH`
  entries across terminals with `universal` and `path add`.
- Completion shows only as much as it is sure of: an inline suggestion when one
  candidate dominates, a short list when a few are plausible, and nothing
  until Tab otherwise. History suggestions are ranked by recency, frequency,
  directory and project, and adapt to the ones you accept or pass over.
- See the next step when a command fails: the package that provides a missing
  command, a `chmod +x`, the closest directory for a failed `cd`, or the
  process holding a port. Hints only print; they never run anything.
- Complete what the project holds, not only what the shell knows: `zig build`
  steps, compose services, Cargo workspace members, and `workspace` to see
  them in one block.
- Work in Node projects without `npx` or nvm plugins: `node_modules/.bin`
  commands run directly, and `.nvmrc` switches Node as you `cd`. Bash setup
  such as `npm completion`, `nvm.sh` and `venv/bin/activate` runs as it is.
- Get typo suggestions with a Bloom-style prefilter; normal command lookup
  skips fuzzy work.
- Cache recent misses for fast inline corrections on the next attempt.
- Use quick `la` and `lh` shortcuts for common `ls` options.
- Manage foreground/background jobs with `Ctrl-Z`, `bg`, and `fg`.
- Run independent tasks with native `parallel -j N`, fail-fast queueing,
  and JSONL task reports.
- Check generated scripts with `wsh --check` before executing them.
- Keep background commands and all their output with `wsh run -d`, and keep
  named shells between calls with `wsh session`.
- Ask questions of long output with `out`: a summary within a byte budget,
  the failed tests, or the lines matching a fuzzy query, with exact line
  ranges to read next.

```text
let workers = 4 * 2
if workers > 4 {
    print "Building with $workers workers"
    cargo build --jobs $workers
}
```

## Performance snapshot

![Dark dumbbell plot comparing startup, loop time, memory, and binary size as percentages of their reference measurements](assets/benchmarks.svg)

Measurements are from one development machine, not a standardized benchmark.
The loop result covers this 20,000-iteration workload; results vary by machine
and workload.

The [repeatable benchmark suite](benchmarks/README.md) compares the current
worktree, the previous release, and Bash with interleaved samples. It covers
startup, arithmetic, external commands, pipelines, event-driven waits, and
bounded parallel tasks.

## Agent and developer workflows

Build once with `zig build -Doptimize=ReleaseFast`, then invoke the native
binary directly. Non-interactive commands skip prompt, history, and config
loading:

```sh
./zig-out/bin/wsh --check script.wsh
./zig-out/bin/wsh --no-config -c "parallel -j 2 --fail-fast --report checks.jsonl 'zig build check' 'zig build -Doptimize=ReleaseFast'"
```

`parallel` runs Wolysh command strings in isolated child processes, inherits
functions and variables, and refills a slot as soon as a task finishes. Reports
record task indexes, exit statuses, and elapsed times separately from command
output. See the [agent workflow guide](docs/agent-workflows.md) for the contract
and examples.

`wsh run -d --name test -- cargo test` starts a command that outlives the call
and keeps its output in a log; `run wait`, `run logs --since OFFSET` and
`run status --json` follow it. `wsh session exec work -- 'cd src'` runs in a
named shell that keeps its directory, variables and functions. Because `run`,
`session` and `update` are commands, run a script file with one of those
names as `wsh ./run`. A bare `wsh config` always lists settings;
`wsh config ARG...` runs a regular file `./config` when ARG is not a config
word, and `wsh ./config` always runs it.

<details>
<summary>Build from source</summary>

Linux x86_64 is the currently tested target. Building requires Zig 0.16.0:

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/wsh
```

To install the source build, run `sudo install -m 0755 zig-out/bin/wsh /usr/local/bin/wsh`.

For a user-local installation without sudo:

```sh
zig build -Doptimize=ReleaseFast --prefix "$HOME/.local"
"$HOME/.local/bin/wsh" --version
```

Add `$HOME/.local/bin` to your existing shell's `PATH` if it is not already there.

</details>

## Project status

Runs most Bash scripts unchanged. POSIX and Bash control flow (`case`,
`until`, `[[ ]]`, `(( ))`, C-style `for`), functions, namerefs, indexed and
associative arrays, Bash parameter expansion, process substitution, extended
globbing, `set -euo pipefail`, traps, and the Bash variables, options and
builtins scripts depend on are implemented and compared against Bash in the
test suite; nvm's `nvm.sh` and its fast tests behave as under Bash. See the
[language guide](docs/language.md) for features, configuration, key bindings,
and the remaining differences.

Recent changes are recorded in the [changelog](CHANGELOG.md).

- [Contributing](CONTRIBUTING.md)
- [Security policy](SECURITY.md)
- [Demo script](examples/demo.wsh)

## License

MIT. See [LICENSE](LICENSE).
