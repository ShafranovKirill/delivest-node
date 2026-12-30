#!/usr/bin/env bash
set -euo pipefail

mix_version=$(sed -n 's/.*version: "\([^"]*\)".*/\1/p' mix.exs | head -n 1)
version=${1:-$mix_version}
test "$version" = "$mix_version"
arch=$(uname -m)
test "$arch" = x86_64

MIX_ENV=prod mix deps.get --only prod
MIX_ENV=prod mix release --overwrite
mkdir -p dist
archive="dist/delivest-node-${version}-linux-amd64.tar.gz"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -a _build/prod/rel/delivest_node "$stage/delivest_node"
for release_dir in "$stage/delivest_node/releases/"[0-9]*; do
  if [[ -d "$release_dir" && "$(basename "$release_dir")" != "$version" ]]; then
    rm -rf "$release_dir"
  fi
done
install -D -m 644 deploy/delivest-node.service "$stage/delivest_node/deploy/delivest-node.service"
install -m 644 deploy/delivest-node-router.service deploy/delivest-node-renew.service deploy/delivest-node-renew.timer "$stage/delivest_node/deploy/"
install -m 755 deploy/host_check.py "$stage/delivest_node/deploy/"
cp -r deploy/access "$stage/delivest_node/deploy/"
install -m 755 deploy/router.py "$stage/delivest_node/deploy/router.py"
install -m 755 deploy/install-node.sh "$stage/delivest_node/deploy/install-node.sh"
install -m 755 bin/register-instance bin/replace-credential "$stage/delivest_node/bin/"
install -m 644 README.md "$stage/delivest_node/README.md"
tar -C "$stage" -czf "$archive" delivest_node
(cd dist && sha256sum "$(basename "$archive")" > "$(basename "$archive").sha256")
