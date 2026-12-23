<p align="center">
  <img src="assets/sheep.png" alt="The wolysh sheep, unimpressed" width="140">
</p>

<h1 align="center">wolysh</h1>

<p align="center">
  <b>A developer-first shell, written in Zig.</b><br>
  Its own readable scripting language, Bash compatibility, and project tools built in.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="docs/language.md">Language guide</a> ·
  <a href="docs/agent-workflows.md">Agent workflows</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

![A wolysh session: a suggested test command is accepted and run, Tab picks a git branch, a mistyped cd gets a hint, and a for loop runs over the source files](assets/gifs/hero.gif)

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

## Install

Linux and macOS. One binary, no dependencies.

On a Mac, set `p` to `macos-arm64` (Apple silicon) or `macos-x86_64` (Intel), and
use `shasum -a 256` in place of `sha256sum`.

```sh
v=v0.9.0
p=linux-x86_64
curl -fLO "https://github.com/dev-dami/wolysh/releases/download/$v/wolysh-$v-$p.tar.gz" &&
  curl -fLO "https://github.com/dev-dami/wolysh/releases/download/$v/wolysh-$v-$p.tar.gz.sha256" &&
  sha256sum -c "wolysh-$v-$p.tar.gz.sha256" &&
  tar -xzf "wolysh-$v-$p.tar.gz" &&
  mkdir -p ~/.local/bin &&
  install -m 0755 "wolysh-$v-$p/wsh" ~/.local/bin/wsh
~/.local/bin/wsh
```

With `~/.local/bin` on your `PATH`, start it with `wsh` and get new releases with
`wsh update`.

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
  <source media="(prefers-color-scheme: dark)" srcset="assets/benchmarks-dark.svg">
  <img src="assets/benchmarks-light.svg" alt="Bar charts of eight jobs in four shells, in milliseconds, in the order wolysh, fish, Bash, zsh: start and exit 0.4, 1.2, 0.7, 0.9; open a terminal and run a command 6.2, 9.6, 1.9, 2.2; a 20,000-step loop 15, 51, 27, 29; 10,000 function calls 13, 31, 16, 58; match 5,000 files 10 times 21, 36, 23, 27; 200 command substitutions 31, 10, 57, 47; 40 two-program pipelines 22, 24, 28, 32; start 100 programs 34, 30, 41, 47">
</picture>

Eight jobs every one of these shells can do, each written in that shell's own
syntax. wolysh is quickest at five. fish wins command substitution, because it
runs `$(echo hi)` without starting a process, and is a little quicker at starting
programs. Bash and zsh reach your first command sooner. On a Mac wolysh is
quickest at four, and only Bash beats it to the first command, but fish takes
pipelines too. See [every job and result](benchmarks/README.md), or run
[the script](benchmarks/compare.py) yourself.

## More

- [Language guide](docs/language.md): syntax, key bindings, every setting, and what differs from Bash
- [Agent workflows](docs/agent-workflows.md): `parallel`, `wsh run`, `wsh session` and `out` in full
- [Demo script](examples/demo.wsh) and [example config](examples/config)
- [Contributing](CONTRIBUTING.md) and [security policy](SECURITY.md)

Every GIF here is recorded from [a script](docs/gifs) against the real shell.

[MIT](LICENSE)
