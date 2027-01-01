#!/bin/sh
# What `limen update`, `limen remove`, `limen deps` and `limen audit` print and write, on
# git repositories made here. selfhost/check.sh compares it with expected.txt.
#   sh selfhost/tests/pkgcmds/run.sh LIMEN DIR
# LIMEN is the compiler written in Limen behind `limen`; DIR is a new
# directory to work in, shown as @ in what is printed.
set -e
limen=$1
w=$2
mkdir -p "$w"
w=$(cd "$w" && pwd -P)
LIMEN_CACHE="$w/cache" LIMEN_STAMP=off
export LIMEN_CACHE LIMEN_STAMP

# pkg NAME TAG LIMEN.TOML CODE: NAME released at TAG; @ in LIMEN.TOML is
# the directory of the repositories
pkg() {
  [ -d "$w/$1" ] || { mkdir -p "$w/$1" && git -C "$w/$1" init -q; }
  printf "$3" | sed "s|@|file://$w|g" > "$w/$1/limen.toml"
  printf "// $2\n$4" > "$w/$1/$1.lmn"
  git -C "$w/$1" add -A
  git -C "$w/$1" -c user.email=check@limen -c user.name=check commit -qm "$2"
  git -C "$w/$1" tag "$2"
}
# app LIMEN.TOML: the program
app() {
  rm -rf "$w/app"
  mkdir -p "$w/app"
  printf "$1" | sed "s|@|file://$w|g" > "$w/app/limen.toml"
  printf 'fn main(root: Root) {\n}\n' > "$w/app/main.lmn"
}
# run ARGS...: in the program, then its limen.toml, and the packages and C
# libraries in limen.lock, when the command changed them
shown() {
  cat "$w/app/limen.toml"
  echo "--- limen.lock"
  [ ! -f "$w/app/limen.lock" ] || grep -v '^#' "$w/app/limen.lock" | while read -r a b c _; do
    if [ "$a" = foreign ]; then echo "$a $b $c"; else echo "$a $c"; fi
  done
}
run() {
  echo "\$ limen $*"
  shown > "$w/before"
  (cd "$w/app" && "$limen" "$@") > "$w/said" 2>&1 && echo "exit 0" >> "$w/said" || echo "exit $?" >> "$w/said"
  shown > "$w/after"
  if ! cmp -s "$w/before" "$w/after"; then
    echo "--- limen.toml" >> "$w/said"
    cat "$w/after" >> "$w/said"
  fi
  # a commit is another one on every run, and the carets under a line are
  # as many as the directory is long
  sed -E -e "s|file://$w|@|g" -e "s|$w|@|g" -e 's/[0-9a-f]{40}/COMMIT/g' -e 's/\^+/^/g' -e "s/${short:-none}/COMMIT/g" "$w/said"
  echo
}

F='pub fn v() -> Int {\n    1\n}\n'
NET='\npub fn up(net: Net) -> Bool {\n    net.connect("localhost:1").is_ok()\n}\n'
FS='\npub fn there(fs: Fs) -> Bool {\n    fs.exists("x")\n}\n'
C='\nforeign "c" {\n    fn getpid() -> Int32\n}\n\npub fn pid(f: Foreign) -> Int {\n    getpid(f).to_int()\n}\n'
pkg color v1.0.0 '' "$F"
pkg color v1.2.0 '' "$F"
pkg color v1.10.0 '' "$F"
pkg color v1.11.0-rc.1 '' "$F"
pkg color v2.0.0 '' "$F"
pkg color nightly '' "$F"
pkg socket v0.1.0 '' "$F$NET"
pkg socket v0.1.5 '' "$F$NET$FS"
pkg socket v0.2.0 '' "$F$C"
pkg fetch v1.0.0 '[dependencies]\nsocket = { git = "@/socket", tag = "v0.1.0" }\ncolor = { git = "@/color", tag = "v1.2.0" }\n' "use socket\nuse color\n\n$F"
pkg fetch v1.1.0 '[dependencies]\nsocket = { git = "@/socket", tag = "v0.1.5" }\n' "use socket\n\n$F"
pkg fetch v2.0.0 '' "$F"

app '# the program
[dependencies]
fetch = { git = "@/fetch", tag = "v1.0.0" } # gets things
color = { tag = "v1.0.0", git = "@/color", caps = ["net"] }
here = { path = "here" }

[caps]
socket = ["net"]

[grants]
fs = "data:ro"
'
mkdir -p "$w/app/here"
printf "$F" > "$w/app/here/here.lmn"
run deps
run deps socket
run deps color
run deps nothing
run update color
run update
run update
run update color@1.2.0
run update color@v3.0.0
run update color@v1.11.0-rc.1
run update here
run update nothing
run update socket
run update socket@v0.2.0
run remove socket
run remove fetch
run remove color
run deps

app '[dependencies]
fetch = { git = "@/fetch", tag = "v1.0.0" }
color = { git = "@/color", tag = "nightly" }

[trust]
foreign = ["socket", "color"]
'
run update
run update color
run update color@v1.2.0
run remove color
run remove fetch

commit=$(git -C "$w/color" rev-parse v1.0.0)
short=$(echo "$commit" | cut -c1-12)
app '[dependencies]
fetch = { git = "@/fetch", tag = "v1.0.0" }
color = { git = "@/color", commit = "'"$commit"'" }
'
run update
run update color
run update color@v1.2.0
rm "$w/app/limen.toml" && touch "$w/app/limen.toml"
run deps
run remove color

# ---------- audit, with an index that knows `color` and `fetch` ----------

mkdir -p "$w/index/advisories"
LIMEN_INDEX="$w/index"
export LIMEN_INDEX
# entry NAME TAG: in the index, with an URL spelled otherwise
entry() {
  printf '[[package]]\nname = "%s"\ngit = "file://%s/"\ntag = "%s"\ncommit = "%s"\n\n' "$1" "$w/$1" "$2" "$(git -C "$w/$1" rev-parse "$2^{commit}")" >> "$w/index/$1.toml"
}
for t in v1.0.0 v1.2.0 v1.10.0 v2.0.0; do entry color $t; done
for t in v1.0.0 v1.1.0; do entry fetch $t; done
# advisory ID PACKAGE AFFECTED SEVERITY TITLE
advisory() {
  printf '[[advisory]]\nid = "%s"\npackage = "%s"\naffected = %s\nseverity = "%s"\ntitle = "%s"\nlater = "a field of a later version"\n' "$@" > "$w/index/advisories/$1.toml"
}
audited='[dependencies]
fetch = { git = "@/fetch", tag = "v1.0.0" }

[caps]
socket = ["net"]
'
app "$audited"
run audit
advisory T-1 color '["..<v1.10.0"]' medium 'Names keep escape codes'
echo 'url = "https://example.com/T-1"' >> "$w/index/advisories/T-1.toml"
run audit
advisory T-2 color '["v1.1.0..=v1.10.0"]' critical 'Any name runs as a command'
advisory T-3 fetch '["v1.0.0.."]' low 'Redirects are followed for ever'
advisory T-4 color '["v2.0.0.."]' high 'Not in the version used'
run audit
run audit --ignore T-3 --ignore T-4
run audit --ignore T-1 --ignore T-2 --ignore T-3
advisory T-4 color '["..<v2.0.1"]' high 'Fixed after all the index has'
run audit --ignore T-2 --ignore T-3
rm "$w/index/advisories/T-4.toml"
run audit --ignore T-3
run update color@v2.0.0
# by commit: one the index has, one it does not
app '[dependencies]
color = { git = "@/color", commit = "'"$commit"'" }
'
run audit
short=$(git -C "$w/color" rev-parse v1.11.0-rc.1 | cut -c1-12)
app '[dependencies]
color = { git = "@/color", commit = "'"$(git -C "$w/color" rev-parse v1.11.0-rc.1)"'" }
'
run audit
app '[dependencies]
color = { git = "@/color", tag = "nightly" }
'
run audit
# `add` warns; a file it cannot read stops `audit` and not `add`
app ''
run add color@v1.2.0
advisory T-5 color '["before v1.2"]' high 'No range'
run audit
app ''
run add color
app '[dependencies]
here = { path = "here" }
'
mkdir -p "$w/app/here"
printf "$F" > "$w/app/here/here.lmn"
run audit
