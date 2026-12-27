#!/bin/sh
# Bring the book up to a release:
#   dev/release/book.sh 0.9.0            update, rebuild, push
#   dev/release/book.sh --prepare 0.9.0  update and rebuild, push nothing, and
#                                        keep the result in dist-release/book
#   dev/release/book.sh --dry-run 0.9.0  the same, and keep nothing
#
# A book kept by --prepare is pushed as it is when it still fits: this
# commit, the same notes, today's date, and nothing new on the book's main
# since. Otherwise it is built again.
#
# release.sh runs it last. It clones limen-book into a temporary directory
# (your own checkout is left alone), adds the release notes
# (dist-release/notes-0.9.0.md) to tools/releases.md under "## 0.9.0 · date",
# points tools/home.html at 0.9.0, rebuilds the book with this repository's
# compiler (make book c: every example checked and run, the playground's
# wasm, build/server.c), and commits "0.9.0" on the book's main branch.
# A version already in tools/releases.md is not added again.
#
# Needs a C compiler (limen is built from the seed: bootstrap/build.sh),
# the wasm toolchain, python3, and git push access to the book.
set -e
cd "$(dirname "$0")/../.."
repo=$PWD

dry=
keep=
case "$1" in
  --dry-run|-n) dry=1; shift ;;
  --prepare) dry=1; keep=1; shift ;;
esac
v="${1:?usage: dev/release/book.sh [--dry-run | --prepare] VERSION}"
case "$v" in v*) echo "book.sh: give the version without the v ($v)" >&2; exit 2 ;; esac
book_repo=${LIMEN_BOOK_REMOTE:-https://github.com/AlfonsoCampodonico/limen-book.git}
notes="$repo/dist-release/notes-$v.md"

die() { echo "book.sh: $*" >&2; exit 1; }

[ -s "$notes" ] || die "no release notes at $notes"
date=$(LC_ALL=C date '+%-d %B %Y')
kept="$repo/dist-release/book"
# what the kept book was built from
of="$(git rev-parse HEAD) $(shasum -a 256 < "$notes" | cut -d' ' -f1) $date"

if [ -z "$dry" ] && [ -f "$kept/.git/limen-release" ]; then
  main=$(git ls-remote "$book_repo" refs/heads/main | cut -f1)
  { read -r was; read -r base; } < "$kept/.git/limen-release"
  if [ "$was" = "$of" ] && [ "$base" = "$main" ] && [ -z "$(git -C "$kept" status --porcelain)" ]; then
    if [ "$(git -C "$kept" rev-parse HEAD)" = "$main" ]; then
      echo "the book is already at $v"
    else
      git -C "$kept" push -q origin HEAD:main
      echo "the book is at $v, as it was prepared"
    fi
    exit 0
  fi
  echo "the prepared book is of another commit, day, notes or main; building it again"
fi

sh "$repo/bootstrap/build.sh" || die "could not build limen (bootstrap/build.sh)"
command -v python3 >/dev/null || die "python3 is not installed"

d=$(mktemp -d)
trap 'rm -rf "${d:?}"' EXIT
git clone --quiet --depth 1 "$book_repo" "$d/book"
b="$d/book"
base=$(git -C "$b" rev-parse HEAD)
keep() {
  [ -n "$keep" ] || return 0
  printf '%s\n%s\n' "$of" "$base" > "$b/.git/limen-release"
  rm -rf "${kept:?}"
  mv "$b" "$kept"
}

# tools/releases.md: the notes, newest first, before the first release
if grep -q "^## $v · " "$b/tools/releases.md"; then
  echo "tools/releases.md already has $v"
else
  awk -v head="## $v · $date" -v notes="$notes" '
    !done && /^## / {
      print head; print ""
      while ((getline line < notes) > 0) print line
      print ""
      done = 1
    }
    { print }
  ' "$b/tools/releases.md" > "$b/tools/releases.md.new"
  mv "$b/tools/releases.md.new" "$b/tools/releases.md"
  grep -q "^## $v · " "$b/tools/releases.md" || die "could not add $v to tools/releases.md"
fi

# tools/home.html: the release the hero links to
sed -e "s|>Limen [0-9][0-9.]* for macOS and Linux<|>Limen $v for macOS and Linux<|" \
  "$b/tools/home.html" > "$b/tools/home.html.new"
mv "$b/tools/home.html.new" "$b/tools/home.html"
grep -q ">Limen $v for macOS and Linux<" "$b/tools/home.html" \
  || die "could not point tools/home.html at $v"

# everything generated from them, with this release's compiler; an example
# whose output changed stops here (run make expected in the book, review
# and push that, then run this again)
# (-o play: the wasm is not built again when it is already there, from this
# commit, as in a release, where wasm.sh has just built it)
old=
if [ -s _build/wasm/limen.wasm ] && [ "$(cat _build/wasm/of 2>/dev/null)" = "$(shasum -a 256 < _build/limen.c)" ]; then old="-o play"; fi
# shellcheck disable=SC2086
make $old -C "$b" book c LIMEN_REPO="$repo" LIMEN="$repo/_build/limen" \
  || die "the book does not build with $v; see above"

if git -C "$b" diff --quiet && [ -z "$(git -C "$b" ls-files --others --exclude-standard)" ]; then
  echo "the book is already at $v"
  keep
  exit 0
fi
git -C "$b" --no-pager diff --stat
git -C "$b" --no-pager diff -- tools/

if [ -n "$dry" ] && [ -z "$keep" ]; then
  echo "dry run: would commit \"$v\" and push it to the book's main branch"
  exit 0
fi
git -C "$b" add -A
git -C "$b" commit -q -m "$v"
if [ -n "$keep" ]; then
  keep
  echo "prepared: \"$v\" for the book's main branch, in $kept"
  exit 0
fi
git -C "$b" push -q origin HEAD:main
echo "the book is at $v"
