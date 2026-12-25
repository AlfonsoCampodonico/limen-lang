#!/bin/sh
# Test apt.sh, apt_index.py and apt-key.sh --check, with a throwaway key in
# a throwaway GnuPG home, made-up .debs and a local git remote: nothing here
# touches your keyring or the real repository.
#   sh dev/release/test-apt.sh
#
# Everywhere: publishing, pruning, the signatures, refusals. Where apt-get
# is (Debian, Ubuntu, CI's Linux runners), also what users do: apt update
# from the repository, install candidate, download, and apt refusing a
# tampered index or an unknown key. Needs gpg, python3 and git.
set -e
cd "$(dirname "$0")/../.."
repo=$PWD

d=$(mktemp -d "${TMPDIR:-/tmp}/limen-apt.XXXXXX")
trap 'gpgconf --kill all >/dev/null 2>&1 || true; rm -rf "$d"' EXIT
GNUPGHOME="$d/gnupg"
export GNUPGHOME
# apt.sh commits; CI's runners have no git identity of their own
GIT_AUTHOR_NAME=test-apt GIT_AUTHOR_EMAIL=test-apt@example.invalid
GIT_COMMITTER_NAME=test-apt GIT_COMMITTER_EMAIL=test-apt@example.invalid
export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
mkdir -m 700 "$GNUPGHOME"

n=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { n=$((n + 1)); echo "ok $n - $*"; }

# A .deb: an ar archive of debian-binary, control.tar.xz and data.tar.xz.
mkdeb() { # version arch out [package]
  python3 - "$1" "$2" "$3" "${4:-limen}" <<'PY'
import io, sys, tarfile
v, arch, out, name = sys.argv[1:]
def tar(files):
    b = io.BytesIO()
    with tarfile.open(fileobj=b, mode="w:xz") as t:
        for name, data, mode in files:
            i = tarfile.TarInfo(name); i.size = len(data); i.mode = mode; i.mtime = 0
            t.addfile(i, io.BytesIO(data))
    return b.getvalue()
control = (f"Package: {name}\nVersion: {v}\nArchitecture: {arch}\n"
           "Maintainer: Limen <hello@limen-lang.org>\nSection: devel\nPriority: optional\n"
           "Description: test package\n made by test-apt.sh\n").encode()
members = [("debian-binary", b"2.0\n"),
           ("control.tar.xz", tar([("./control", control, 0o644)])),
           ("data.tar.xz", tar([(f"./usr/bin/{name}", f"#!/bin/sh\necho {v}\n".encode(), 0o755)]))]
with open(out, "wb") as f:
    f.write(b"!<arch>\n")
    for name, data in members:
        f.write(f"{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(data):<10}`\n".encode())
        f.write(data + (b"\n" if len(data) % 2 else b""))
PY
}

newkey() { # uid -> fingerprint
  gpg --batch --quiet --passphrase '' --quick-generate-key "$1" ed25519 sign 1y 2>/dev/null
  gpg --batch --with-colons --list-secret-keys "=$1" | awk -F: '$1 == "fpr" { print $10; exit }'
}

key=$(newkey "Test apt key <test@example.invalid>")
[ -n "$key" ] || fail "no test key"
git init --quiet --bare --initial-branch=main "$d/remote.git"
mkdir "$d/dist"
for v in 0.0.1 0.0.2 0.0.3; do
  for a in amd64 arm64; do mkdeb "$v" "$a" "$d/dist/limen_${v}_$a.deb"; done
done

LIMEN_APT_KEY=$key
LIMEN_APT_REMOTE="file://$d/remote.git"
LIMEN_APT_DIST="$d/dist"
LIMEN_APT_URL="https://apt.example.invalid"
LIMEN_APT_KEEP=2
export LIMEN_APT_KEY LIMEN_APT_REMOTE LIMEN_APT_DIST LIMEN_APT_URL LIMEN_APT_KEEP
apt() { sh "$repo/dev/release/apt.sh" "$@" > "$d/out" 2>&1; }
show() { git clone --quiet "$LIMEN_APT_REMOTE" "$d/show" 2>/dev/null; }
reshow() { rm -rf "$d/show"; show; }

# --check
sh dev/release/apt-key.sh --check "$key" || fail "--check refuses a good key"
ok "apt-key.sh --check takes a key that can sign"
gpg --batch --quiet --passphrase '' --quick-generate-key "Short <short@example.invalid>" ed25519 sign 10d 2>/dev/null
if sh dev/release/apt-key.sh --check "=Short <short@example.invalid>" 2>"$d/err"; then fail "--check takes a key expiring in 10 days"; fi
grep -q "expires within 30 days" "$d/err" || fail "--check said: $(cat "$d/err")"
ok "apt-key.sh --check refuses a key expiring within 30 days"
if sh dev/release/apt-key.sh --check DEADBEEFDEADBEEF 2>/dev/null; then fail "--check takes a missing key"; fi
ok "apt-key.sh --check refuses a missing key"

# a dry run pushes nothing
apt --dry-run 0.0.1 || { cat "$d/out"; fail "dry run failed"; }
grep -q "would force-push" "$d/out" || fail "the dry run did not say what it would push"
[ -z "$(git --git-dir="$d/remote.git" for-each-ref)" ] || fail "the dry run pushed"
ok "--dry-run signs and pushes nothing"

# three releases, keeping two
for v in 0.0.1 0.0.2 0.0.3; do apt "$v" || { cat "$d/out"; fail "publishing $v"; }; done
show
pool="$d/show/pool/main/l/limen"
[ "$(cd "$pool" && printf '%s ' *.deb)" = "limen_0.0.2_amd64.deb limen_0.0.2_arm64.deb limen_0.0.3_amd64.deb limen_0.0.3_arm64.deb " ] \
  || fail "the pool has: $(ls "$pool")"
ok "the pool keeps the newest LIMEN_APT_KEEP versions"
[ "$(git -C "$d/show" rev-list --count HEAD)" = 1 ] || fail "the remote has more than one commit"
ok "the remote holds one commit, so dropped packages leave its history"
for a in amd64 arm64; do
  p="$d/show/dists/stable/main/binary-$a/Packages"
  [ "$(grep -c '^Package: limen$' "$p")" = 2 ] || fail "$a Packages lists $(grep -c '^Package:' "$p") packages"
  grep -q "^Filename: pool/main/l/limen/limen_0.0.3_$a.deb$" "$p" || fail "$a Packages has no 0.0.3"
  grep -q "^Architecture: $a$" "$p" || fail "$a Packages lists another architecture"
  gzip -dc "$p.gz" | cmp -s - "$p" || fail "$a Packages.gz is not Packages"
done
ok "Packages lists each architecture's packages, and Packages.gz is the same"
python3 - "$d/show/dists/stable" <<'PY' || fail "Release's hashes do not match"
import hashlib, os, sys
dist = sys.argv[1]
seen = 0
algo = None
for line in open(os.path.join(dist, "Release")):
    if not line.startswith(" "):
        algo = line.split(":")[0]
        continue
    h, size, rel = line.split()
    data = open(os.path.join(dist, rel), "rb").read()
    assert len(data) == int(size), rel
    assert hashlib.new(algo.lower(), data).hexdigest() == h, (algo, rel)
    seen += 1
assert seen == 8, seen
PY
ok "Release lists every index with its size, SHA256 and SHA512"
gpgv --quiet --keyring "$d/show/limen.gpg" "$d/show/dists/stable/InRelease" 2>/dev/null || fail "InRelease does not verify"
gpgv --quiet --keyring "$d/show/limen.gpg" "$d/show/dists/stable/Release.gpg" "$d/show/dists/stable/Release" 2>/dev/null \
  || fail "Release.gpg does not verify"
ok "InRelease and Release.gpg verify against the published limen.gpg"
sed 's/^Suite: stable$/Suite: tampered/' "$d/show/dists/stable/InRelease" > "$d/bad"
if gpgv --quiet --keyring "$d/show/limen.gpg" "$d/bad" 2>/dev/null; then fail "a changed InRelease verifies"; fi
ok "a changed InRelease does not verify"
grep -q "signed-by=/etc/apt/keyrings/limen.gpg] https://apt.example.invalid stable main" "$d/show/index.html" \
  || fail "index.html has no sources line"
[ -e "$d/show/.nojekyll" ] && [ ! -e "$d/show/CNAME" ] || fail ".nojekyll or CNAME"
ok "index.html says how to add it"

# publishing a version again
apt 0.0.3 || { cat "$d/out"; fail "publishing 0.0.3 again"; }
grep -q "already published" "$d/out" || fail "publishing again said: $(cat "$d/out")"
ok "publishing the same files again changes nothing it shouldn't"
mkdeb 0.0.3 amd64 "$d/other.deb"
printf 'x' >> "$d/other.deb"
cp "$d/dist/limen_0.0.3_amd64.deb" "$d/keep.deb"
cp "$d/other.deb" "$d/dist/limen_0.0.3_amd64.deb"
if apt 0.0.3; then fail "a different file under a published name was taken"; fi
grep -q "already published, and differs" "$d/out" || fail "it said: $(cat "$d/out")"
cp "$d/keep.deb" "$d/dist/limen_0.0.3_amd64.deb"
ok "a different file under a published version is refused"

# another package: Limen's versions, all above its, don't push it out
v=0.0.0
for a in amd64 arm64; do mkdeb "$v" "$a" "$d/dist/tool_${v}_$a.deb" tool; done
apt --package tool "$v" || { cat "$d/out"; fail "publishing tool $v"; }
apt 0.0.3 || { cat "$d/out"; fail "publishing limen after another package"; }
reshow
[ "$(cd "$d/show/pool/main" && printf '%s ' */*/*_amd64.deb)" = "l/limen/limen_0.0.2_amd64.deb l/limen/limen_0.0.3_amd64.deb t/tool/tool_0.0.0_amd64.deb " ] \
  || fail "the pool has: $(cd "$d/show/pool/main" && ls -R)"
grep -q "Limen 0.0.3 for Debian" "$d/show/index.html" && grep -q "by name: tool\." "$d/show/index.html" || fail "index.html does not name both"
ok "another package lives beside Limen's, with its own versions"
if apt --package ../x 0.0.0; then fail "a package named ../x was taken"; fi
ok "a name that is not a package's is refused"

# another key
other=$(newkey "Other key <other@example.invalid>")
if LIMEN_APT_KEY=$other apt 0.0.3; then fail "signed with a key users don't have"; fi
grep -q "the published key is" "$d/out" || fail "it said: $(cat "$d/out")"
ok "a key other than the published one is refused"
LIMEN_APT_KEY=$other LIMEN_APT_ROTATE=1 LIMEN_APT_DOMAIN=apt.example.invalid apt 0.0.3 \
  || { cat "$d/out"; fail "rotating the key"; }
reshow
gpgv --quiet --keyring "$d/show/limen.gpg" "$d/show/dists/stable/InRelease" 2>/dev/null || fail "the rotated key does not verify"
[ "$(cat "$d/show/CNAME")" = apt.example.invalid ] || fail "no CNAME"
ok "LIMEN_APT_ROTATE=1 replaces the key; LIMEN_APT_DOMAIN writes CNAME"
LIMEN_APT_KEY=$key LIMEN_APT_ROTATE=1 apt 0.0.3 || { cat "$d/out"; fail "rotating back"; }
reshow

# what users do, where apt is
if ! command -v apt-get >/dev/null; then
  echo "skip: no apt-get here, so apt itself is not run"
  echo "all $n passed"
  exit 0
fi
a="$d/apt"
mkdir -p "$a/lists/partial" "$a/cache/archives/partial" "$a/etc/preferences.d" "$a/etc/apt.conf.d" "$a/get"
: > "$a/status"
arch=$(dpkg --print-architecture)
cp "$d/show/limen.gpg" "$a/limen.gpg"
echo "deb [arch=$arch signed-by=$a/limen.gpg] file:$d/show stable main" > "$a/sources.list"
aptget() {
  apt-get -q -o Dir::Etc::SourceList="$a/sources.list" -o Dir::Etc::SourceParts=/nonexistent \
    -o Dir::Etc::PreferencesParts="$a/etc/preferences.d" -o Dir::Etc::Parts="$a/etc/apt.conf.d" \
    -o Dir::State::Lists="$a/lists" -o Dir::State::status="$a/status" -o Dir::Cache="$a/cache" \
    -o Debug::NoLocking=1 -o APT::Sandbox::User="$(id -un)" "$@"
}
aptcache() {
  apt-cache -o Dir::Etc::SourceList="$a/sources.list" -o Dir::Etc::SourceParts=/nonexistent \
    -o Dir::Etc::PreferencesParts="$a/etc/preferences.d" -o Dir::Etc::Parts="$a/etc/apt.conf.d" \
    -o Dir::State::Lists="$a/lists" -o Dir::State::status="$a/status" -o Dir::Cache="$a/cache" "$@"
}
aptget update > "$d/upd" 2>&1 || { cat "$d/upd"; fail "apt-get update"; }
grep -qiE "^(W|E):" "$d/upd" && { cat "$d/upd"; fail "apt-get update warned"; }
ok "apt-get update takes the signed repository"
aptcache policy limen | grep -q "Candidate: 0.0.3" || { aptcache policy limen; fail "the candidate is not 0.0.3"; }
ok "apt's candidate is the newest release"
(cd "$a/get" && aptget download limen >/dev/null 2>&1) || fail "apt-get download"
cmp -s "$a/get/limen_0.0.3_$arch.deb" "$d/dist/limen_0.0.3_$arch.deb" || fail "apt downloaded another file"
ok "apt downloads the published package"
aptcache policy tool | grep -q "Candidate: 0.0.0" || { aptcache policy tool; fail "apt does not see the other package"; }
ok "apt sees the other package"

# a tampered index: apt refuses it
cp -R "$d/show" "$d/bad-repo"
sed -i 's/^Version: 0.0.3$/Version: 9.9.9/' "$d/bad-repo/dists/stable/main/binary-$arch/Packages"
rm -f "$d/bad-repo/dists/stable/main/binary-$arch/Packages.gz"
sed -i "s|file:$d/show|file:$d/bad-repo|" "$a/sources.list"
rm -rf "$a/lists" && mkdir -p "$a/lists/partial"
if aptget update > "$d/upd" 2>&1 && ! grep -qE "^(W|E):" "$d/upd"; then cat "$d/upd"; fail "apt took a tampered Packages"; fi
grep -qi "hash sum mismatch\|File has unexpected size\|Hashes of expected file" "$d/upd" || { cat "$d/upd"; fail "apt refused it for another reason"; }
ok "apt refuses a Packages that Release does not list"

# an unknown key: apt refuses it
sed -i "s|file:$d/bad-repo|file:$d/show|" "$a/sources.list"
gpg --batch --yes --export "$other" > "$a/limen.gpg"
rm -rf "$a/lists" && mkdir -p "$a/lists/partial"
if aptget update > "$d/upd" 2>&1 && ! grep -qE "^(W|E):" "$d/upd"; then cat "$d/upd"; fail "apt took a repository signed by another key"; fi
grep -qi "NO_PUBKEY\|not signed\|signatures couldn't be verified" "$d/upd" || { cat "$d/upd"; fail "apt refused it for another reason"; }
ok "apt refuses the repository with a key that did not sign it"
echo "all $n passed"
