#!/bin/sh
# Bring the book up to a release:
#   dev/release/book.sh 0.9.0            update, rebuild, push
#   dev/release/book.sh --dry-run 0.9.0  update and rebuild, push nothing
#
# release.sh runs it last. It clones limen-book into a temporary directory
# (your own checkout is left alone), adds the release notes
# (dist-release/notes-0.9.0.md) to tools/releases.md under "## 0.9.0 · date",
# points tools/home.html at 0.9.0, rebuilds the book with this repository's
# compiler (make book c: every example checked and run, the playground's
# wasm, build/server.c), and commits "0.9.0" on the book's main branch.
# A version already in tools/releases.md is not added again.
#
# Needs this repository built (dune build), the wasm toolchain, python3,
# and git push access to the book.
set -e
cd "$(dirname "$0")/../.."
repo=$PWD
# make runs from the book, and in a git worktree dune would otherwise pick
# the main checkout's root
DUNE_ROOT=$repo
export DUNE_ROOT

dry=
case "$1" in --dry-run|-n) dry=1; shift ;; esac
v="${1:?usage: dev/release/book.sh [--dry-run] VERSION}"
case "$v" in v*) echo "book.sh: give the version without the v ($v)" >&2; exit 2 ;; esac
book_repo=${LIMEN_BOOK_REMOTE:-https://github.com/AlfonsoCampodonico/limen-book.git}
notes="$repo/dist-release/notes-$v.md"

die() { echo "book.sh: $*" >&2; exit 1; }

[ -s "$notes" ] || die "no release notes at $notes"
[ -x "$repo/_build/default/bin/main.exe" ] || die "build this repository first (dune build)"
command -v python3 >/dev/null || die "python3 is not installed"

d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
git clone --quiet --depth 1 "$book_repo" "$d/book"
b="$d/book"

# tools/releases.md: the notes, newest first, before the first release
if grep -q "^## $v · " "$b/tools/releases.md"; then
  echo "tools/releases.md already has $v"
else
  date=$(LC_ALL=C date '+%-d %B %Y')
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
make -C "$b" book c LIMEN_REPO="$repo" LIMEN="$repo/_build/default/bin/main.exe" \
  || die "the book does not build with $v; see above"

if git -C "$b" diff --quiet && [ -z "$(git -C "$b" ls-files --others --exclude-standard)" ]; then
  echo "the book is already at $v"
  exit 0
fi
git -C "$b" --no-pager diff --stat
git -C "$b" --no-pager diff -- tools/

if [ -n "$dry" ]; then
  echo "dry run: would commit \"$v\" and push it to the book's main branch"
  exit 0
fi
git -C "$b" add -A
git -C "$b" commit -q -m "$v"
git -C "$b" push -q origin HEAD:main
echo "the book is at $v"
