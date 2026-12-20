#!/bin/sh
# Make the next seed from this checkout: when selfhost/ starts using
# something the current seed's compiler cannot compile, or now and then so
# the bootstrap stays one round.
#   sh bootstrap/new-seed.sh
# It builds limen (bootstrap/build.sh, from the current seed), writes the C
# it emits for selfhost/ as _build/seed/limen-seed-N.c.gz (N the next
# number), and rewrites bootstrap/seed.txt to name it. Commit
# bootstrap/seed.txt in a pull request: once it is on main, the seed
# workflow (.github/workflows/seed.yml) makes the same C from that commit,
# checks it against the sha256, and publishes it as the release seed-N.
set -e
cd "$(dirname "$0")/.."
git diff --quiet HEAD -- || {
  echo "new-seed: the tree has uncommitted changes; a seed is a commit's" >&2
  exit 1
}
sh bootstrap/build.sh
old=$(sed -n 's/^seed=//p' bootstrap/seed.txt)
n=$((old + 1))
gz=_build/seed/limen-seed-$n.c.gz
gzip -9 -n -c _build/limen.c > "$gz"
if command -v sha256sum > /dev/null 2>&1; then sum=$(sha256sum _build/limen.c | cut -d' ' -f1)
else sum=$(shasum -a 256 _build/limen.c | cut -d' ' -f1); fi
repo=$(sed -n 's|^url=\(https://github.com/[^/]*/[^/]*\)/releases/.*|\1|p' bootstrap/seed.txt)
sed -e "s|^seed=.*|seed=$n|" \
    -e "s|^url=.*|url=$repo/releases/download/seed-$n/limen-seed-$n.c.gz|" \
    -e "s|^sha256=.*|sha256=$sum|" \
    -e "s|^from=.*|from=$(git rev-parse HEAD)|" \
    bootstrap/seed.txt > bootstrap/seed.txt.new
mv bootstrap/seed.txt.new bootstrap/seed.txt
echo "new-seed: $gz ($(wc -c < "$gz" | tr -d ' ') bytes), seed $n in bootstrap/seed.txt"
