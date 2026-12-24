# Contributing

Thanks for helping improve wolysh. It runs on Linux and
macOS and is built with Zig 0.16.0. The interactive test suite uses Python 3 and a
pseudo-terminal.

## Verify changes

From the repository root, run:

```sh
zig build fmt
zig build test -Dtarget=x86_64-linux -Dcpu=baseline
zig build -Doptimize=ReleaseFast -Dtarget=x86_64-linux -Dcpu=baseline
(set -e; for test_file in tests/*_test.py; do python3 "$test_file"; done)
```

`zig build fmt` runs `zig fmt --check src build.zig build.zig.zon`; run
`zig fmt src build.zig build.zig.zon` to apply it. `zig build check` runs the
format check together with the unit tests. CI runs every command above, including
each `tests/*_test.py` file.

The test suites expect the ReleaseFast binary at `zig-out/bin/wsh` by default.
To run the PTY tests against another binary, set `WSH=/absolute/path/to/wsh`.

On a Mac, use `-Dtarget=aarch64-macos` (or `x86_64-macos`) and
`brew install bash` first: the suites compare with `bash` on `PATH`, and the one
macOS ships is 3.2.

## Linux and macOS

The shell is written against Linux system calls. Import `linux` from
`src/os.zig`, never from `std.os`: on macOS that name is `src/os/darwin.zig`,
which offers the same calls on top of libSystem. A call that only Linux has
needs a counterpart there. `zig build test-exe -Dtarget=aarch64-macos` compiles
the macOS build, tests included, on any machine.

## Where code goes

`src/` is being sorted into layers, following the
[refactor plan](docs/architecture/refactor-plan.md). A file may import its own
layer or a lower one, and holds at most 700 lines of code, not counting tests.
`python3 tests/layout_test.py` checks this in under a second, without a build.

- **New file:** add it to `FILES` in that test, under its layer. If it has tests,
  import it in `src/tests.zig` too.
- **Fixed an old exception:** remove it from the test's lists. Don't add new ones.

## Measure performance

Use the ReleaseFast build and run the benchmark separately from compilation
and tests:

```sh
python3 benchmarks/shell_bench.py --runs 15
python3 benchmarks/compare.py
```

To compare against a saved release binary, add
`--baseline /absolute/path/to/previous/wsh`. `--json` includes every sample and
binary checksums. See [benchmark methodology](benchmarks/README.md) before
making performance claims; CI checks correctness and does not gate on noisy
wall-clock ratios.

## Recordings

The GIFs in the README come from the tapes in `docs/gifs`. When a change alters
what they show, rebuild and run `docs/gifs/record.sh`, or `record.sh NAME` for
one of them. The script lists the tools it needs.

## Pull requests

- Explain the user-visible behavior or bug being addressed.
- Keep changes focused and document language limitations or compatibility
  changes in the README.
- Include the relevant verification results in the pull request description.
- Do not include local build output or editor configuration.

## Releases

Maintainers publish releases by pushing a `vX.Y.Z` tag after the change is
merged. The release workflow runs the test suite and builds an archive for
Linux x86_64, macOS arm64 and macOS x86_64, each with the MIT license and
examples. Nothing is published unless all three pass.

For a release, update the version in `build.zig` and `build.zig.zon`, move
changelog entries into a dated version section, and write
`docs/releases/vX.Y.Z.md`. The workflow verifies that the binary's version
matches the tag and uses that file as the release notes when present. It ships
the notes, language and agent guides, and repeatable benchmarks in the archive.
Release and CI builds explicitly name the target and use `-Dcpu=baseline`,
so a downloaded archive does not require the runner's CPU extensions. A local
source build can use the native CPU for that machine.
