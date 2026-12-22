#!/usr/bin/env bash
# Build the throwaway home the recordings run in: `setup.sh DIR`.
#
# `flock` is a small Zig project that compiles and has passing tests. The
# history, branches and scripts give the shell something to predict from, and
# `scripts/suite` prints a long, failing test log on purpose. What wsh does with
# them in the recordings is never staged.
set -euo pipefail

home=${1:?usage: setup.sh DIR}
mkdir -p "$home"/{.config/wsh,.local/share/wsh,.local/bin,run,flock/{src,scripts},notes}
chmod 700 "$home/run"
export HOME=$home
export GIT_AUTHOR_NAME=Dolly GIT_AUTHOR_EMAIL=dolly@example.com
export GIT_COMMITTER_NAME=Dolly GIT_COMMITTER_EMAIL=dolly@example.com

cd "$home/flock"

cat > build.zig <<'ZIG'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{ .name = "flock", .root_module = mod });
    b.installArtifact(exe);

    const run = b.step("run", "Count the flock");
    run.dependOn(&b.addRunArtifact(exe).step);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const fmt = b.step("fmt", "Check the formatting");
    fmt.dependOn(&b.addFmt(.{ .paths = &.{ "src", "build.zig" }, .check = true }).step);
}
ZIG

cat > src/main.zig <<'ZIG'
const std = @import("std");
const wool = @import("wool.zig");

pub fn main() void {
    std.debug.print("{d} sheep, {d} kg of wool\n", .{ 12, wool.yield(12) });
}

test {
    _ = wool;
    _ = @import("fence.zig");
}
ZIG

cat > src/wool.zig <<'ZIG'
const std = @import("std");

/// Kilograms of wool from `sheep` in a year.
pub fn yield(sheep: u32) u32 {
    return sheep * 4;
}

test "a flock of twelve" {
    try std.testing.expectEqual(48, yield(12));
}

test "no sheep, no wool" {
    try std.testing.expectEqual(0, yield(0));
}
ZIG

cat > src/fence.zig <<'ZIG'
const std = @import("std");

pub fn holds(height_cm: u32) bool {
    return height_cm >= 120;
}

test "a low fence does not hold" {
    try std.testing.expect(!holds(80));
}
ZIG

cat > compose.yaml <<'YAML'
services:
  web:
    image: nginx
  db:
    image: postgres
YAML

cat > package.json <<'JSON'
{ "name": "flock", "scripts": { "dev": "vite", "lint": "eslint ." } }
JSON

cat > scripts/shear <<'SH'
#!/bin/sh
echo "12 sheep shorn"
SH

cat > scripts/pens.sh <<'SH'
#!/usr/bin/env bash
set -euo pipefail
declare -A pens=([north]=4 [south]=12 [east]=7)

mapfile -t names < <(printf '%s\n' "${!pens[@]}" | sort)
for (( i = 0; i < ${#names[@]}; i++ )); do
  name=${names[i]}
  [[ $name =~ ^(.)(.*)$ ]] && printf '%-8s %2d\n' \
    "${BASH_REMATCH[1]^}${BASH_REMATCH[2]}" "${pens[$name]}"
  (( total = ${total:-0} + pens[$name] ))
done
echo "total    $total"
SH

# A test log long enough that nobody wants to scroll it.
cat > scripts/suite <<'SH'
#!/bin/sh
sleep 2
i=0
while [ $i -lt 4200 ]; do
  i=$((i + 1))
  echo "test pasture::case_$i ... ok"
  if [ $i -eq 733 ]; then
    echo "test pen::shut ... FAILED"
  fi
done
echo
echo "failures:"
echo
echo "---- pen::shut stdout ----"
echo "thread 'pen::shut' panicked at src/pen.rs:9:5:"
echo "assertion failed: shut"
echo
echo "test result: FAILED. 4200 passed; 1 failed; 0 ignored"
exit 101
SH

# A server that says one line when its port is taken.
cat > scripts/serve <<'PY'
#!/usr/bin/env python3
import http.server, sys
try:
    http.server.HTTPServer(("", int(sys.argv[2])), http.server.SimpleHTTPRequestHandler).serve_forever()
except OSError as error:
    sys.exit(f"serve: {error.strerror}")
PY
chmod +x scripts/suite scripts/serve

printf '.zig-cache\nzig-out\n.venv\n*.log\n*.jsonl\n' > .gitignore
python3 -m venv --without-pip .venv

git init -q -b main
git add -A
git commit -qm 'Count sheep'
for b in feat/shearing fix/low-fence spring; do git branch "$b"; done

export ZIG_GLOBAL_CACHE_DIR=$home/.cache/zig
zig build
zig build test

cat > "$home/.config/wsh/config" <<'WSH'
let python_venv = true
WSH

# What each tape starts with: wsh in the project, without the PS1 vhs exports.
cat > "$home/.local/bin/film" <<'SH'
#!/bin/sh
cd ~/flock
unset PS1 PROMPT_COMMAND
clear
exec "${@:-wsh}"
SH
chmod +x "$home/.local/bin/film"

# Two terminals side by side, for the universal tape.
mkdir -p "$home/bin"
cat > "$home/.config/split" <<'SH'
printf 'set -g %s\n' 'status off' 'default-terminal tmux-256color' \
  'pane-border-style fg=colour8' 'pane-active-border-style fg=colour8' > ~/.tmux.conf
tmux new-session -d -s film wsh
tmux split-window -h -t film wsh
tmux select-pane -t film -L
exec tmux attach -t film
SH

# Plain history, oldest first; wsh upgrades it on the first command.
cat > "$home/.local/share/wsh/history" <<'HIST'
git status
zig build
zig fmt src
zig build test --summary all
git log --oneline --graph
docker compose up -d web
zig build test --summary all
HIST
