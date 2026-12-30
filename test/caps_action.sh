#!/bin/sh
# The action that shows permission changes on a pull request
# (actions/caps/caps.sh), run as GitHub runs it: on a shallow checkout of a
# pull request's merge, with a `gh` that only writes down what it is asked.
#   sh test/caps_action.sh LIMEN
set -eu
limen=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
script=$(cd "$(dirname "$0")/.." && pwd)/actions/caps/caps.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
git config --global user.name t
git config --global user.email t@example.com
git config --global init.defaultBranch main
git config --global uploadpack.allowAnySHA1InWant true

mkdir "$work/bin" "$work/src"
ln -s "$limen" "$work/bin/limen"
cat > "$work/bin/gh" <<'GH'
#!/bin/sh
echo "$*" >> "$WORK/gh"
case "$*" in
  *paginate*) cat "$WORK/existing" ;;
  *) while [ "$1" != --input ]; do shift; done; jq -j .body "$2" > "$WORK/comment" ;;
esac
GH
chmod +x "$work/bin/gh"

cd "$work/src"
git init -q
printf '[package]\nname = "demo"\n\n[grants]\nfs = "data:ro"\n' > limen.toml
printf 'fn main(root: Root) {\n    root.stdout.print("hi")\n}\n' > main.lmn
git add -A && git commit -qm one
git checkout -qb change
printf 'fn main(root: Root) {\n    let _ = root.net.only("a.com").get("https://a.com/`|@x")\n}\n' > main.lmn
git commit -qam change
git checkout -q main
# main goes on meanwhile, which is not the pull request's doing
printf 'fn main(root: Root) {\n    root.stdout.print(root.env.get("A") ?? "")\n}\n' > other.lmn
git add -A && git commit -qm other
git merge -q --no-ff -m merge change
sha=$(git rev-parse HEAD)

fail() { echo "caps action: $1" >&2; cat "$work/log" "$work/summary" >&2; exit 1; }
# run STRICT: the action on a new checkout; its status is in $status
run() {
  cd "$work"; rm -rf checkout; git init -q "$work/checkout"; cd "$work/checkout"
  git remote add origin "file://$work/src"
  git fetch -q --depth=1 origin "$sha" && git checkout -q FETCH_HEAD
  : > "$work/gh"; : > "$work/summary"; : > "$work/output"; rm -f "$work/comment"
  status=0
  env WORK="$work" PATH="$work/bin:$PATH" GITHUB_REF=refs/pull/1/merge GITHUB_SHA="$sha" GITHUB_OUTPUT="$work/output" GITHUB_STEP_SUMMARY="$work/summary" GITHUB_REPOSITORY=o/r FILES= STRICT="$1" COMMENT=true PR=1 BASE= sh "$script" > "$work/log" 2>&1 || status=$?
}

: > "$work/existing"
run false
[ "$status" = 0 ] || fail "exit $status"
grep -q '^gains=true$' "$work/output" || fail "no output"
grep -qF '::warning file=main.lmn,line=2,title=Permission added::network: root.net.only("a.com")' "$work/log" || fail "no warning"
grep -qF 'This change lets `main.lmn` connect to the network.' "$work/summary" || fail "no summary"
if grep -q other.lmn "$work/summary"; then fail "main's own change is in it"; fi
grep -q 'method POST repos/o/r/issues/1/comments' "$work/gh" || fail "no comment"
cmp -s "$work/comment" "$work/summary" || fail "the comment differs"

echo 77 > "$work/existing"
run true
[ "$status" = 1 ] || fail "strict: exit $status"
grep -q 'method PATCH repos/o/r/issues/comments/77' "$work/gh" || fail "the comment is not changed"

# a change of no permission says so only where there is a comment already
cd "$work/src"
echo '// said' >> main.lmn
git commit -qam said --quiet && git commit -q --allow-empty -m next
sha=$(git rev-parse HEAD)
: > "$work/existing"
run true
[ "$status" = 0 ] || fail "no change: exit $status"
if grep -q POST "$work/gh"; then fail "a comment about nothing"; fi
echo "caps action: ok"
