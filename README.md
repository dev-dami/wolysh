<p align="center">
  <img src="assets/sheep.png" alt="The wolysh sheep, unimpressed" width="140">
</p>

<h1 align="center">wolysh</h1>

<p align="center">
  <b>A developer-first shell, written in Zig.</b><br>
  Its own readable scripting language, Bash compatibility, and project tools built in.<br>
  One small binary for macOS and Linux.
</p>

<p align="center">
  <a href="https://github.com/dev-dami/wolysh/releases/latest"><img src="https://img.shields.io/github/v/release/dev-dami/wolysh?style=flat-square&amp;color=d97757" alt="Latest release"></a>
  <a href="https://github.com/dev-dami/wolysh/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/dev-dami/wolysh/ci.yml?branch=master&amp;style=flat-square&amp;label=tests" alt="Test status"></a>
  <a href="#install"><img src="https://img.shields.io/badge/macOS-Apple%20silicon%20%7C%20Intel-4a6fa5?style=flat-square&amp;logo=apple&amp;logoColor=white" alt="macOS, Apple silicon and Intel"></a>
  <a href="#install"><img src="https://img.shields.io/badge/Linux-x86__64-4a6fa5?style=flat-square&amp;logo=linux&amp;logoColor=white" alt="Linux x86_64"></a>
  <a href="https://ziglang.org"><img src="https://img.shields.io/badge/built%20with-Zig-f7a41d?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Built with Zig"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/dev-dami/wolysh?style=flat-square&amp;color=4a6fa5" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#how-fast">Benchmarks</a> ·
  <a href="docs/language.md">Language guide</a> ·
  <a href="docs/agent-workflows.md">Agent workflows</a> ·
  <a href="#whats-next">What's next</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

![A wolysh session: a suggested test command is accepted and run, Tab picks a git branch, a mistyped cd gets a hint, and a for loop runs over the source files](assets/gifs/hero.gif)

## Install

macOS 13 or later (Apple silicon or Intel), or Linux x86_64:

```sh
curl -fsSL https://raw.githubusercontent.com/dev-dami/wolysh/master/install.sh | sh
```

[The script](install.sh) checks the download and puts one binary in
`~/.local/bin`. It changes nothing else.

With `~/.local/bin` on your `PATH`, start it with `wsh` and get new releases with
`wsh update`.

<details>
<summary>Install by hand</summary>

Paste this in Bash or zsh. On a Mac, don't use a browser instead: the builds are
not notarised by Apple, and macOS refuses to open one a browser downloaded.

```sh
v=$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/dev-dami/wolysh/releases/latest)
v=${v##*/}
f=wolysh-$v-$(uname -sm | sed 's/Darwin /macos-/; s/Linux /linux-/')
u=https://github.com/dev-dami/wolysh/releases/download/$v
curl -fL -O "$u/$f.tar.gz" -O "$u/$f.tar.gz.sha256" &&
  { sha256sum -c "$f.tar.gz.sha256" 2>/dev/null || shasum -a 256 -c "$f.tar.gz.sha256"; } &&
  tar -xzf "$f.tar.gz" &&
  mkdir -p ~/.local/bin &&
  install -m 0755 "$f/wsh" ~/.local/bin/wsh &&
  ~/.local/bin/wsh
```

</details>

<details>
<summary>Build from source</summary>

Needs Zig 0.16.0.

```sh
zig build -Doptimize=ReleaseFast --prefix "$HOME/.local"
~/.local/bin/wsh --version
```

</details>

## How fast

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/benchmarks-linux-dark.svg">
  <img src="assets/benchmarks-linux-light.svg" alt="Bar charts of eight jobs in four shells on Linux, in milliseconds, in the order wolysh, fish, Bash, zsh: start and exit 0.5, 1.6, 0.9, 1.1; open a terminal and run a command 8.6, 12, 2.4, 3.1; a 20,000-step loop 23, 74, 42, 44; 10,000 function calls 19, 46, 24, 83; match 5,000 files 10 times 31, 48, 34, 38; 200 command substitutions 33, 9.0, 62, 51; 40 two-program pipelines 31, 33, 37, 42; start 100 programs 41, 37, 49, 57">
</picture>

Eight jobs all four shells can do, each written in that shell's own syntax.
wolysh is quickest at five on Linux and four on a Mac.

fish wins command substitution, because it runs `$(echo hi)` without starting a
process. It also starts programs quicker and, on a Mac, runs pipelines quicker.
Bash and zsh reach your first command sooner on Linux: 2.4 and 3.1 ms, against
8.6. On a Mac, wolysh and Bash tie there.

<details>
<summary><b>The same jobs on a Mac</b> (Apple silicon)</summary>
<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/benchmarks-macos-dark.svg">
  <img src="assets/benchmarks-macos-light.svg" alt="Bar charts of eight jobs in four shells on a Mac, in milliseconds, in the order wolysh, fish, Bash, zsh: start and exit 6.6, 10, 14, 9.9; open a terminal and run a command 11, 27, 11, 15; a 20,000-step loop 40, 107, 77, 79; 10,000 function calls 30, 64, 56, 110; match 5,000 files 10 times 47, 83, 86, 91; 200 command substitutions 135, 16, 186, 165; 40 two-program pipelines 152, 130, 154, 176; start 100 programs 321, 257, 365, 330">
</picture>

</details>

See [every job and result](benchmarks/README.md), or run
[the script](benchmarks/compare.py) yourself.

## You see the mistake before Enter

A command that doesn't exist is red. A pattern shows how many files it matches.

![gerp is red and a pattern ending in .zg says no match; corrected to .zig it says 3 files, and grep turns green](assets/gifs/preview.gif)

## It finishes your command

Grey text is a guess from your history, this project and what you just ran.
<kbd>→</kbd> takes all of it, <kbd>Alt</kbd>+<kbd>F</kbd> takes one word.

![Typing "zig b" suggests "zig build test --summary all"; after it runs, "gi" suggests "git log --oneline --graph", accepted word by word](assets/gifs/suggest.gif)

## Tab reads your project

<kbd>Tab</kbd> offers the steps in your `build.zig`, the services in your compose
file, a command's options, and paths from their first letters.

![Tab lists zig build steps with descriptions, compose services with their images, the options of git commit, and expands /u/lo/b to /usr/local/bin](assets/gifs/complete.gif)

## A failure tells you what to try

It only prints the hint. It never runs it.

![Four failures and their hints: gti suggests git, cd scirpts suggests scripts, a script without its executable bit gets the chmod command, and a taken port names the process holding it](assets/gifs/recover.gif)

## You get the line back

<kbd>Alt</kbd>+<kbd>R</kbd> brings back the line you just cancelled.
<kbd>Ctrl</kbd>+<kbd>R</kbd> finds one from your history, ready to edit.

![A cancelled git commit line returns with Alt+R and runs; then Ctrl+R finds git log --oneline --graph from "gra", and it shows the new commit](assets/gifs/rescue.gif)

## Short to type, clear to read

An abbreviation expands when you press <kbd>Space</kbd>, so you always see the
real command before it runs.

![gsw becomes git switch as Space is pressed, then Tab completes the branch name](assets/gifs/abbr.gif)

## Set it once, in every terminal

![EDITOR and a PATH entry set in the left terminal are there in the right one at its next prompt](assets/gifs/universal.gif)

## It knows where it is

Virtualenvs switch on as you enter a project and off as you leave, with
`let python_venv = true` in your config. Node versions follow `.nvmrc` too.

![Outside the project python3 is the system's; after cd flock it is the virtualenv's, and workspace lists the project's git branch, scripts, build steps and services](assets/gifs/project.gif)

## Scripts you can read

![A function with a default argument, arithmetic and an if, typed at the prompt with highlighting and called twice](assets/gifs/language.gif)

## Your Bash still runs

Same script, both shells, same bytes. [What still differs](docs/language.md#known-limitations).

![A Bash script with associative arrays, mapfile, process substitution and a regex match prints identical output under bash and wsh](assets/gifs/bash.gif)

## Built for agents and long jobs

**Run things side by side**, and get a report a program can read.

![Three one-second jobs finish in about a second, and the JSONL report gives each one's status and time](assets/gifs/parallel.gif)

**Start it, walk away, ask later.** The run and its log outlive the shell.

![A test suite runs in the background; wsh run status, wait and logs --failures follow it](assets/gifs/run.gif)

**Read the one line that matters**, not the other 4,208.

![out failures finds the single failed test in a 4,209-line log, and out budget 400 fits a summary into 400 bytes](assets/gifs/out.gif)

**Keep a shell between calls**, with its directory and variables.

![A named session remembers cd src and a variable from one wsh session exec call to the next](assets/gifs/session.gif)

## Keys worth knowing

| Press | To |
| --- | --- |
| <kbd>→</kbd> | take the whole suggestion |
| <kbd>Alt</kbd>+<kbd>F</kbd> | take its next word |
| <kbd>Tab</kbd> | complete, or open the menu |
| <kbd>Ctrl</kbd>+<kbd>R</kbd> | search your history |
| <kbd>Alt</kbd>+<kbd>R</kbd> | bring back the line you cancelled |
| <kbd>Alt</kbd>+<kbd>Enter</kbd> | add a line without running it |
| <kbd>Ctrl</kbd>+<kbd>_</kbd> | undo |

[All of them](docs/language.md#keys), and vi mode with `set -o vi`.

## What's next

| Release | What it brings |
| --- | --- |
| **0.10** | Grey text for build steps, `cargo` commands and git branches you have never typed. Today only <kbd>Tab</kbd> offers them |
| **0.11** | Suggestions that say why, history you can search by folder, status or date, and a free port when yours is taken |
| **0.12** | One list for all background work, with restarts, readiness checks and events |
| **0.13** | Limits on what a command may do, and one versioned result format for agents |
| **1.0** | Formats and extension points that stay stable |

These are plans and may change. [What wolysh does today](docs/architecture/capabilities.md)
lists what works and what's missing, and [the plan](docs/architecture/refactor-plan.md#releases)
has the detail.

## Inside

Zig and its standard library, nothing else. The source is in layers, and a file
may only use its own layer or a lower one. A test enforces that.

| Layer | What it does |
| --- | --- |
| [`app`](src/app) | settings and updates |
| [`interactive`](src/interactive) | line editor, menus, prompt, hints |
| [`builtins`](src/builtins) | `cd`, `printf`, `out` and the rest |
| [`context`](src/context), [`runtime`](src/runtime) | your project; background runs and sessions |
| [`exec`](src/exec) | pipelines, redirections, functions, `parallel` |
| [`shell`](src/shell) | variables, expansion, history |
| [`lang`](src/lang), [`query`](src/query) | lexer and parser; the engine behind `out` |
| [`base`](src/base) | system calls, files, processes |

## More

- [Language guide](docs/language.md): syntax, key bindings, every setting, and what differs from Bash
- [Agent workflows](docs/agent-workflows.md): `parallel`, `wsh run`, `wsh session` and `out` in full
- [Demo script](examples/demo.wsh) and [example config](examples/config)
- [Contributing](CONTRIBUTING.md) and [security policy](SECURITY.md)

Every GIF here is recorded from [a script](docs/gifs) against the real shell.

[MIT](LICENSE)
