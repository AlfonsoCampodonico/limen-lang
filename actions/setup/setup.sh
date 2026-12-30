#!/bin/sh
# Installs a release of Limen on a GitHub runner, for this action and for
# actions/caps: LIMEN_VERSION, or the latest. The archive is checked against
# the release's SHA256SUMS. Needs no sudo, unlike limen-lang.org/install,
# which adds an apt repository.
set -eu
releases=https://github.com/AlfonsoCampodonico/homebrew-limen/releases
fail() { echo "::error::Limen: $*"; exit 1; }
fetch() { curl -fsSL --retry 3 --retry-delay 2 "$@"; }

case "${RUNNER_OS:-}-${RUNNER_ARCH:-}" in
  Linux-X64) platform=linux-amd64 ;;
  Linux-ARM64) platform=linux-arm64 ;;
  macOS-ARM64) platform=macos-arm64 ;;
  *) fail "there is no build for ${RUNNER_OS:-this system} on ${RUNNER_ARCH:-this processor}: use a Linux runner, or a macOS one with Apple silicon" ;;
esac

version=${LIMEN_VERSION#v}
if [ -z "$version" ]; then
  # where releases/latest redirects, and not the API, which has a limit
  version=$(fetch -I -o /dev/null -w '%{url_effective}' "$releases/latest") || fail "cannot reach GitHub"
  version=${version##*/tag/v}
fi
case "$version" in
  "" | *[!0-9.]*) fail "\`$version\` is not a version, such as 1.2.0" ;;
esac

dir=$RUNNER_TEMP/limen-$version
if [ ! -x "$dir/bin/limen" ]; then
  archive=limen-$version-$platform.tar.gz
  work=$(mktemp -d "$RUNNER_TEMP/limen.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  fetch "$releases/download/v$version/$archive" -o "$work/$archive" || fail "there is no $archive in release $version"
  fetch "$releases/download/v$version/SHA256SUMS" -o "$work/SHA256SUMS" || fail "release $version has no SHA256SUMS"
  want=$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1 }' "$work/SHA256SUMS")
  if command -v sha256sum > /dev/null; then got=$(sha256sum "$work/$archive"); else got=$(shasum -a 256 "$work/$archive"); fi
  [ -n "$want" ] && [ "${got%% *}" = "$want" ] || fail "$archive does not match its checksum"
  tar -xzf "$work/$archive" -C "$work"
  rm -rf "$dir"
  mv "$work/limen-$version" "$dir"
fi

"$dir/bin/limen" --version || fail "limen $version does not run here: on Linux it needs glibc 2.35 (Ubuntu 22.04, Debian 12) or later"
command -v cc > /dev/null || echo "::warning::Limen builds programs with a C compiler, and there is none here: install gcc or clang"
echo "$dir/bin" >> "$GITHUB_PATH"
{
  echo "version=$version"
  echo "cache=${LIMEN_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/limen}"
} >> "$GITHUB_OUTPUT"
