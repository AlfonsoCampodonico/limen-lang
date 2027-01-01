#!/bin/sh
# Run the tests a release goes out on, and write down what passed, so that
# they can run ahead of it: release.sh prints the list, and nobody waits for
# tests between "release" and the release.
#   dev/release/test.sh                 every mode, with _build/limen
#   dev/release/test.sh --release 0.9.0 every mode, with this platform's limen
#                                       out of dist-release/, the one that is
#                                       published (release.sh --prepare)
#   dev/release/test.sh [...] dev tools only these modes
#   dev/release/test.sh --again         also those that passed already
#   dev/release/test.sh --passed        run nothing: say what passed
#
# The modes, one after another, as each uses every core:
#   plain       test/run.py: the program tests and the commands' own
#   sanitizers  the same under ASan, UBSan and TSan (two thirds of the time)
#   dev         the program tests as development builds
#   quick       the program tests as --quick builds
#   tools       lsp, mcp, run --watch, the sandbox, packages
#   grammar     the grammar against every test program
#
# What passed is in dist-release/tested, for this platform and these files:
# the commit's, but for the version in selfhost/release.lmn and the documents
# CI skips too (ci.yml). So tests of main still count once the commit that
# sets the version is on top. A mode already passed for the same files is not
# run again.
set -e
cd "$(dirname "$0")/../.."

die() { echo "test.sh: $*" >&2; exit 1; }
modes="plain sanitizers dev quick tools grammar"
limen=_build/limen
release=
again=
passed=
while :; do
  case "$1" in
    --release) release=${2:?--release takes a version}; shift 2 ;;
    --again) again=1; shift ;;
    --passed) passed=1; shift ;;
    -*) die "no option $1" ;;
    *) break ;;
  esac
done
want=${*:-$modes}
for m in $want; do
  case " $modes " in *" $m "*) ;; *) die "no mode $m (there are: $modes)" ;; esac
done

log=dist-release/tested
platform="$(uname -s)-$(uname -m)"
files=$(
  {
    git ls-tree -r HEAD | awk -F '\t' '
      $2 == "selfhost/release.lmn" { next }
      $2 != "SPEC.md" && $2 ~ /\.md$/ { next }
      $2 ~ /^docs\// || $2 ~ /^LICENSE/ { next }
      { print }'
    git show HEAD:selfhost/release.lmn | sed 's/^    "[0-9][0-9.a-z-]*"$/    VERSION/'
  } | git hash-object --stdin
)
# the line of the last pass of mode $1, or nothing
last() { [ -f "$log" ] && awk -v k="$files $platform $1" 'index($0, k " ") == 1 { l = $0 } END { print l }' "$log"; }

if [ -n "$passed" ]; then
  missing=
  for m in $modes; do
    l=$(last "$m" || true)
    if [ -n "$l" ]; then echo "tested: $m, $(echo "$l" | cut -d' ' -f4-)"
    else missing="$missing $m"; fi
  done
  if [ -n "$missing" ]; then echo "NOT tested on $platform with these files:$missing"; fi
  exit 0
fi

git diff --quiet HEAD -- || die "the tree has uncommitted changes to tracked files"
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
if [ -n "$release" ]; then
  [ "$(cat "dist-release/ready-$release" 2>/dev/null)" = "$(git rev-parse HEAD)" ] \
    || die "dist-release/ has no $release of this commit; run: dev/release/release.sh --prepare $release"
  case "$platform" in
    Darwin-arm64) p=macos-arm64 ;;
    Linux-x86_64) p=linux-amd64 ;;
    Linux-aarch64) p=linux-arm64 ;;
    *) die "no release for $platform" ;;
  esac
  tar -C "$tmp" -xzf "dist-release/limen-$release-$p.tar.gz"
  limen="$tmp/limen-$release/bin/limen"
else
  sh bootstrap/build.sh
fi
limen=$(cd "$(dirname "$limen")" && pwd)/limen
sum=$(shasum -a 256 < "$limen" | cut -c1-12)
mkdir -p dist-release

mode() {
  case "$1" in
    plain) python3 test/run.py --limen "$limen" ;;
    sanitizers) python3 test/run.py --limen "$limen" --asan --tsan ;;
    dev) python3 test/run.py --limen "$limen" --dir test/run --dev --no-eval ;;
    quick) python3 test/run.py --limen "$limen" --dir test/run --quick --no-eval ;;
    tools)
      python3 test/lsp_stdio.py "$limen" --limen &&
      python3 test/lsp_cases.py "$limen" &&
      python3 test/lsp_rename.py "$limen" &&
      python3 test/watch.py "$limen" &&
      (cd test && python3 mcp_stdio.py "$limen" && python3 mcp_timeout.py "$limen") &&
      python3 test/sandbox.py "$limen" &&
      python3 test/limits.py "$limen" &&
      python3 test/packages.py "$limen" &&
      python3 test/compat.py "$limen"
      ;;
    grammar) PATH="$(dirname "$limen"):$PATH" sh grammar/check-suite.sh ;;
  esac
}

failed=
for m in $want; do
  if [ -z "$again" ] && [ -n "$(last "$m" || true)" ]; then
    echo "== $m: passed already ($(last "$m" | cut -d' ' -f4-))"
    continue
  fi
  echo "== $m"
  t=$(date +%s)
  if mode "$m"; then
    s=$(( $(date +%s) - t ))
    echo "$files $platform $m $(date -u +%Y-%m-%dT%H:%MZ), $s s, limen $sum${release:+ of the $release package}" >> "$log"
    echo "== $m: ok, $s s"
  else
    failed="$failed $m"
    echo "== $m: FAILED, $(( $(date +%s) - t )) s"
  fi
done
[ -z "$failed" ] || die "failed:$failed"
