#!/bin/sh
# Put this repository's packages (packages/) into the package index, at a
# release that is out:
#   dev/release/index.sh 0.9.31 ../limen-index
# Each package whose limen.toml has a description gets an entry for the
# release's tag at the end of its file in the checkout of limen-index given,
# unless its directory is as it was at its last entry. The index's CI, which
# adds every entry, is set to the release too. Nothing is committed or
# pushed: it prints what to run.
#
# The limen on the PATH ($LIMEN for another) writes the entries, from a
# checkout of the tag made for it. The tag must be on GitHub, as `limen add`
# fetches it from there.
set -e
[ $# -eq 2 ] || { echo "usage: dev/release/index.sh VERSION INDEX_CHECKOUT" >&2; exit 2; }
version=${1#v}
index=$(cd "$2" && pwd)
limen=${LIMEN:-limen}
cd "$(dirname "$0")/../.."
url=https://github.com/AlfonsoCampodonico/limen-lang.git
tag="v$version"
commit=$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}") || { echo "index.sh: there is no tag $tag here" >&2; exit 1; }
git ls-remote --tags "$url" | grep -q "^$commit	refs/tags/$tag" || { echo "index.sh: $url has no tag $tag at $commit; push it first" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
git clone -q --no-checkout . "$tmp/src"
git -C "$tmp/src" checkout -q "$commit"
git -C "$tmp/src" remote set-url origin "$url"
for toml in "$tmp"/src/packages/*/limen.toml; do
  grep -q '^description = ' "$toml" || continue
  name=$(basename "$(dirname "$toml")")
  file="$index/$name.toml"
  last=
  [ ! -f "$file" ] || last=$(sed -n 's/^commit = "\(.*\)"$/\1/p' "$file" | tail -1)
  if [ -n "$last" ] && git diff --quiet "$last" "$commit" -- "packages/$name"; then
    echo "$name: as it was at its last entry"
    continue
  fi
  "$limen" index entry "$tmp/src/packages/$name" > "$tmp/entry" 2> "$tmp/said" || { cat "$tmp/said" >&2; exit 1; }
  # a commit can have more tags than the release's
  grep -q "^tag = \"$tag\"\$" "$tmp/entry" || { echo "index.sh: $name's entry is not for $tag:" >&2; cat "$tmp/entry" >&2; exit 1; }
  # what it says besides the entry: that the version breaks programs
  sed -n '/^limen: warning/,$p' "$tmp/said" >&2
  if [ -f "$file" ]; then echo >> "$file"; fi
  cat "$tmp/entry" >> "$file"
  echo "$name: $tag"
done
sed "s/^  LIMEN_VERSION: .*/  LIMEN_VERSION: $version/" "$index/.github/workflows/ci.yml" > "$tmp/ci"
cat "$tmp/ci" > "$index/.github/workflows/ci.yml"
echo "look at it, then: cd $index && git add -A && git commit -m \"Limen's packages at $tag\" && git push"
