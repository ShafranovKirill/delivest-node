#!/usr/bin/env bash
# Run from the repository root. Optional second argument is the 0.4.3 archive.
set -euo pipefail
version=$(sed -n 's/.*version: "\([^"]*\)".*/\1/p' mix.exs | head -1)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "${1:-dist/delivest-node-$version-linux-amd64.tar.gz}" "$stage/archive.tar.gz"
if [[ -n ${2:-} ]]; then cp "$2" "$stage/previous.tar.gz"; fi
cp scripts/test-service-container.sh "$stage/test"
image=$(docker build -q - < scripts/test-service.Dockerfile)
tar -C "$stage" -cf - . | docker run --rm -i --network none --cap-add NET_ADMIN \
  --cap-add SYS_PTRACE "$image" bash -ec 'tar --no-overwrite-dir -xf -; exec bash /test "$1"' _ "$version"
