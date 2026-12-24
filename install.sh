#!/bin/sh
# Installs the newest wolysh release for this machine:
#
#   curl -fsSL https://raw.githubusercontent.com/dev-dami/wolysh/master/install.sh | sh
#
# The binary goes to ~/.local/bin, or to $WSH_INSTALL_DIR. Nothing else is
# written, and no setting or login shell is changed.
set -eu

# In a function, so that a download cut short runs nothing.
main() {
  repo=https://github.com/dev-dami/wolysh
  dir=${WSH_INSTALL_DIR:-$HOME/.local/bin}
  case $dir in
    /*) ;;
    *) dir=$PWD/$dir ;;
  esac

  case $(uname -sm) in
    'Linux x86_64') machine=linux-x86_64 ;;
    'Darwin arm64') machine=macos-arm64 ;;
    'Darwin x86_64') machine=macos-x86_64 ;;
    *) fail "there is no build for $(uname -sm). Build it from source: $repo#install" ;;
  esac

  # The address of the newest release ends in its version.
  version=$(curl -fsSLo /dev/null -w '%{url_effective}' "$repo/releases/latest") ||
    fail "can't reach $repo"
  version=${version##*/}
  case $version in
    v[0-9]*) ;;
    *) fail "can't tell which release is the newest" ;;
  esac
  name=wolysh-$version-$machine

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 1' HUP INT TERM
  cd "$tmp"

  echo "Downloading wolysh $version for $machine"
  for file in "$name.tar.gz" "$name.tar.gz.sha256"; do
    curl -fsSLo "$file" "$repo/releases/download/$version/$file" || fail "can't download $file"
  done
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c "$name.tar.gz.sha256" >/dev/null 2>&1
  else
    shasum -a 256 -c "$name.tar.gz.sha256" >/dev/null 2>&1
  fi || fail "the download is damaged: its checksum doesn't match"

  tar -xzf "$name.tar.gz"
  mkdir -p "$dir"
  install -m 0755 "$name/wsh" "$dir/wsh"
  installed=$("$dir/wsh" --version) || fail "$dir/wsh was installed but doesn't run"
  echo "Installed $installed in $dir"

  case :$PATH: in
    *":$dir:"*) echo 'Start it with: wsh' ;;
    *) printf 'Start it with: %s\nTo type just wsh, add %s to your PATH.\n' "$dir/wsh" "$dir" ;;
  esac
}

fail() {
  echo "install.sh: $1" >&2
  exit 1
}

main
