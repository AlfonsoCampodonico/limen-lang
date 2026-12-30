#!/bin/sh
# Publishes a release of Limen to npm: the package of each platform, then
# limen-lang, which installs the one that fits.
#   sh npm/publish.sh VERSION [--dry-run]
# It takes the release's archives, checked against its SHA256SUMS, and npm/
# as it is in the release's tag. Needs `npm login`; npm asks for the second
# factor as it goes. Run again after a failure: what is published is left.
set -eu
version=${1:?usage: sh npm/publish.sh VERSION [--dry-run]}
dry=${2:-}
cd "$(dirname "$0")/.."
[ -n "$dry" ] || npm whoami > /dev/null 2>&1 || { echo "publish: run \`npm login\` first" >&2; exit 1; }
git rev-parse --verify --quiet "v$version^{commit}" > /dev/null || git fetch --quiet origin tag "v$version"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src" "$work/archives"
git archive "v$version" npm LICENSE-APACHE LICENSE-MIT | tar -xf - -C "$work/src"
base=https://github.com/AlfonsoCampodonico/homebrew-limen/releases/download/v$version
curl -fsSL "$base/SHA256SUMS" -o "$work/SHA256SUMS"
for p in linux-amd64 linux-arm64 macos-arm64; do
  f=limen-$version-$p.tar.gz
  echo "fetching $f"
  curl -fsSL "$base/$f" -o "$work/archives/$f"
  (cd "$work/archives" && grep "  $f\$" ../SHA256SUMS | shasum -a 256 -c -)
done
node "$work/src/npm/pack.mjs" "$work/archives" "$work/out" > /dev/null

for p in limen-lang-linux-x64 limen-lang-linux-arm64 limen-lang-darwin-arm64 limen-lang; do
  if [ "$(npm view "$p@$version" version 2> /dev/null)" = "$version" ]; then
    echo "$p $version is published already"
  else
    npm publish "$work/out/$p" --access public $dry
  fi
done
