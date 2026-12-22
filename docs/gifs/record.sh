#!/usr/bin/env bash
# Re-record the README's GIFs: `docs/gifs/record.sh [NAME...]`.
#
# Needs vhs, ttyd, ffmpeg, Chromium, tmux, jq, Zig and the JetBrains Mono font.
# WSH picks the binary to film (default zig-out/bin/wsh). FONT_DIR names a
# directory holding the font when it is not installed.
#
# Everything runs in private mount, process and network namespaces with /home
# replaced by a tmpfs. The recordings show /home/dolly instead of your
# own paths, ports are always free, and nothing outlives the script.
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

# The checkout may live under /home, so work from a copy on a tmpfs. It is
# assembled on /mnt and moved over /home once nothing there is needed.
mount -t tmpfs none /mnt
mkdir -p /mnt/stage/docs /mnt/stage/assets/gifs
cp -r "$here" /mnt/stage/docs/gifs
cp "$WSH" /mnt/stage/wsh
[ -z "${FONT_DIR:-}" ] || cp -r "$FONT_DIR" /mnt/stage/fonts
mount --move /mnt /home 2> /dev/null || mount --bind /mnt /home

cd /home/stage
demo=/home/dolly
docs/gifs/setup.sh "$demo" > /dev/null
install -m 0755 wsh "$demo/.local/bin/wsh"
[ ! -d fonts ] || cp -r fonts "$demo/.fonts"
mv "$demo" /home/clean

for name in "${names[@]}"; do
  # A fresh copy of the home each time, so no recording depends on another.
  cp -a /home/clean "$demo"
  env -i HOME="$demo" PATH="$demo/.local/bin:$PATH" TERM=xterm-256color \
    LANG=C.UTF-8 XDG_RUNTIME_DIR="$demo/run" TMUX_TMPDIR="$demo/run" \
    SHELL="$demo/.local/bin/wsh" ZIG_GLOBAL_CACHE_DIR="$demo/.cache/zig" \
    VHS_NO_SANDBOX=true vhs "docs/gifs/$name.tape"
  cp "assets/gifs/$name.gif" "/proc/self/fd/3/assets/gifs/$name.gif"
  mv "$demo" "/home/used-$name"
done
