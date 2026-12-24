#!/usr/bin/env bash
# Packs zig-out/bin/wsh into dist/wolysh-$RELEASE_TAG-PLATFORM.tar.gz with its
# checksum. `wsh update` expects the same names (src/app/update.zig).
set -euo pipefail
platform="${1:?usage: package.sh PLATFORM}"
: "${RELEASE_TAG:?}" "${GITHUB_REPOSITORY:?}"

name="wolysh-${RELEASE_TAG}-${platform}"
stage="dist/${name}"
mkdir -p "${stage}/examples" "${stage}/assets" "${stage}/docs/releases" "${stage}/benchmarks"
install -m 0755 zig-out/bin/wsh "${stage}/wsh"
install -m 0644 CHANGELOG.md CONTRIBUTING.md LICENSE SECURITY.md "${stage}/"
install -m 0644 examples/config examples/demo.wsh "${stage}/examples/"
install -m 0644 assets/benchmarks-*.svg assets/sheep.png "${stage}/assets/"
# The recordings outweigh the shell, so the archived README links to them.
sed \
  -e "s#(assets/gifs/#(https://raw.githubusercontent.com/${GITHUB_REPOSITORY}/${RELEASE_TAG}/assets/gifs/#" \
  -e "s#(docs/gifs)#(https://github.com/${GITHUB_REPOSITORY}/tree/${RELEASE_TAG}/docs/gifs)#" \
  -e "s#(src/#(https://github.com/${GITHUB_REPOSITORY}/blob/${RELEASE_TAG}/src/#g" \
  -e "s#(install.sh#(https://github.com/${GITHUB_REPOSITORY}/blob/${RELEASE_TAG}/install.sh#g" \
  -e "s#(docs/architecture/#(https://github.com/${GITHUB_REPOSITORY}/blob/${RELEASE_TAG}/docs/architecture/#g" \
  README.md > "${stage}/README.md"
install -m 0644 docs/language.md docs/agent-workflows.md "${stage}/docs/"
notes_file="docs/releases/${RELEASE_TAG}.md"
if test -f "${notes_file}"; then
  install -m 0644 "${notes_file}" "${stage}/docs/releases/"
fi
install -m 0644 benchmarks/README.md benchmarks/*.py benchmarks/results-*.json "${stage}/benchmarks/"
# COPYFILE_DISABLE keeps macOS metadata files out of the archive.
COPYFILE_DISABLE=1 tar -C dist -czf "dist/${name}.tar.gz" "${name}"
cd dist
if command -v sha256sum >/dev/null; then
  sha256sum "${name}.tar.gz"
else
  shasum -a 256 "${name}.tar.gz"
fi > "${name}.tar.gz.sha256"
