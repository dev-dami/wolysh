#!/usr/bin/env bash
# Re-record the README's GIFs: `docs/gifs/record.sh [NAME...]`.
#
# Needs vhs, ttyd, ffmpeg, Chromium, tmux, jq, Zig and the JetBrains Mono font.
# WSH picks the binary to film (default zig-out/bin/wsh). FONT_DIR names a
# directory holding the font when it is not installed.
#
# Everything runs in private mount, process and network namespaces, where a
# tmpfs adds /home/dolly beside the real homes. The recordings show that instead
# of your own paths, ports are always free, and nothing outlives the script.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)

if [ "${1:-}" != --inside ]; then
  WSH=$(realpath "${WSH:-$root/zig-out/bin/wsh}")
  export WSH
  user=()
  [ "$(id -u)" = 0 ] || user=(--map-root-user)
  exec unshare "${user[@]}" --mount --pid --net --fork --kill-child --mount-proc \
    "$here/record.sh" --inside "$@"
fi
shift

names=("$@")
if [ ${#names[@]} -eq 0 ]; then
  for tape in "$here"/*.tape; do
    name=$(basename "$tape" .tape)
    [ "$name" = common ] || names+=("$name")
  done
fi

ip link set lo up
exec 3< "$root"

if [ -e /home/dolly ]; then
  echo "record.sh: /home/dolly already exists" >&2
  exit 1
fi

# Assemble the new /home on /mnt. The real homes stay in it, because the tools
# and the checkout may live there.
mount -t tmpfs none /mnt
for dir in /home/*/; do
  [ -d "$dir" ] || continue
  mkdir "/mnt/$(basename "$dir")"
  mount --rbind "$dir" "/mnt/$(basename "$dir")"
done
work=/home/.wolysh-gifs
stage=/mnt/.wolysh-gifs
mkdir -p "$stage/docs" "$stage/assets/gifs"
cp -r "$here" "$stage/docs/gifs"
cp "$WSH" "$stage/wsh"
[ -z "${FONT_DIR:-}" ] || cp -r "$FONT_DIR" "$stage/fonts"
mount --rbind /mnt /home

cd "$work"
demo=/home/dolly
docs/gifs/setup.sh "$demo" > /dev/null
install -m 0755 wsh "$demo/.local/bin/wsh"
[ ! -d fonts ] || cp -r fonts "$demo/.fonts"
mv "$demo" "$work/clean"

for name in "${names[@]}"; do
  # A fresh copy of the home each time, so no recording depends on another.
  cp -a "$work/clean" "$demo"
  env -i HOME="$demo" PATH="$demo/.local/bin:$PATH" TERM=xterm-256color \
    LANG=C.UTF-8 XDG_RUNTIME_DIR="$demo/run" TMUX_TMPDIR="$demo/run" \
    SHELL="$demo/.local/bin/wsh" ZIG_GLOBAL_CACHE_DIR="$demo/.cache/zig" \
    VHS_NO_SANDBOX=true vhs "docs/gifs/$name.tape"
  cp "assets/gifs/$name.gif" "/proc/self/fd/3/assets/gifs/$name.gif"
  mv "$demo" "$work/used-$name"
done
