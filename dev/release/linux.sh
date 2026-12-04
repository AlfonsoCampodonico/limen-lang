#!/bin/sh
# Build the Linux release for amd64 and arm64 into dist-release/.
#   dev/release/linux.sh 0.2.0 [arm64|amd64]
set -e
cd "$(dirname "$0")/../.."
v="${1:?version}"
# the self-hosted compiler as C (release.sh writes it), which the container
# builds into limen-compiler with only cc
c="dist-release/limen-$v.c.gz"
[ -s "$c" ] || { echo "linux.sh: no $c; write it first: sh dev/compiler-c.sh c dist-release/limen-$v.c && gzip -9 -n dist-release/limen-$v.c" >&2; exit 1; }
archs="${2:-arm64 amd64}"
mkdir -p dist-release
for a in $archs; do
  docker build --platform "linux/$a" -f dev/release/Dockerfile -t "limen-release-$a" .
  docker run --rm --platform "linux/$a" -e VERSION="$v" -v "$PWD/dist-release:/out" "limen-release-$a"
done
