#!/bin/sh
# Publish a release's .debs to Limen's signed apt repository:
#   dev/release/apt.sh 0.9.0            add, index, sign, push
#   dev/release/apt.sh --dry-run 0.9.0  add, index, sign, push nothing
#   dev/release/apt.sh --package limq 0.1.0
#                                       the same for another package: a tool
#                                       written in Limen, from limq_0.1.0_*.deb
#
# release.sh runs it after the GitHub release. It clones the repository's
# git remote (a GitHub Pages site) into a temporary directory, adds
# dist-release/limen_0.9.0_{amd64,arm64}.deb to pool/, keeps the newest
# $LIMEN_APT_KEEP versions of each package (5), writes the indexes (apt_index.py), signs
# Release with $LIMEN_APT_KEY (InRelease and Release.gpg), checks both
# signatures with gpgv against the public key it publishes (limen.gpg), and
# pushes the result as the remote's only commit, so old packages don't stay
# in its history. A version already in the pool must be the same file.
#
# Users add it once, with the commands on its index.html, and get each
# release with apt upgrade.
#
#   LIMEN_APT_KEY     the signing key's fingerprint (required; make one with
#                     dev/release/apt-key.sh)
#   LIMEN_APT_REMOTE  the repository's git remote
#                     (https://github.com/AlfonsoCampodonico/limen-apt.git)
#   LIMEN_APT_URL     where it is served
#                     (https://alfonsocampodonico.github.io/limen-apt)
#   LIMEN_APT_DOMAIN  a custom domain for Pages (apt.limen-lang.org): written
#                     to CNAME, and the URL becomes https://DOMAIN
#   LIMEN_APT_KEEP    how many versions of a package stay in the pool (5)
#   LIMEN_APT_DIST    where the .debs are (dist-release)
#   LIMEN_APT_ROTATE  1 to replace the published key with a different one;
#                     every user then has to fetch limen.gpg again
#
# Needs gpg (with the secret key), python3 and git push access to the remote.
set -e
cd "$(dirname "$0")/../.."
repo=$PWD

dry=
pkg=limen
while :; do
  case "$1" in
    --dry-run|-n) dry=1; shift ;;
    --package) pkg="${2:?--package takes a name}"; shift 2 ;;
    *) break ;;
  esac
done
v="${1:?usage: dev/release/apt.sh [--dry-run] [--package NAME] VERSION}"
case "$v" in v*) echo "apt.sh: give the version without the v ($v)" >&2; exit 2 ;; esac

die() { echo "apt.sh: $*" >&2; exit 1; }
case "$pkg" in ''|[!a-z0-9]*|*[!a-z0-9+.-]*) die "$pkg is not a package's name" ;; esac

key=${LIMEN_APT_KEY:-}
[ -n "$key" ] || die "set LIMEN_APT_KEY to the signing key's fingerprint (see dev/release/apt-key.sh)"
remote=${LIMEN_APT_REMOTE:-https://github.com/AlfonsoCampodonico/limen-apt.git}
domain=${LIMEN_APT_DOMAIN:-}
if [ -n "$domain" ]; then url="https://$domain"
else url=${LIMEN_APT_URL:-https://alfonsocampodonico.github.io/limen-apt}; fi
url=${url%/}
keep=${LIMEN_APT_KEEP:-5}
case "$keep" in ''|*[!0-9]*|0) die "LIMEN_APT_KEEP must be a number from 1 ($keep)" ;; esac

for t in gpg gpgv python3 git; do
  command -v "$t" >/dev/null || die "$t is not installed"
done
sh "$repo/dev/release/apt-key.sh" --check "$key" || exit 1
fpr=$(gpg --batch --with-colons --fingerprint "$key" | awk -F: '$1 == "fpr" { print $10; exit }')

debs=
for a in amd64 arm64; do
  f="${LIMEN_APT_DIST:-$repo/dist-release}/${pkg}_${v}_$a.deb"
  [ -s "$f" ] || die "missing $f; build it first"
  debs="$debs $f"
done

d=$(mktemp -d "${TMPDIR:-/tmp}/limen-apt.XXXXXX")
trap 'rm -rf "$d"' EXIT
r="$d/apt"
git clone --quiet --depth 1 "$remote" "$r" 2>"$d/clone.err" \
  || { cat "$d/clone.err" >&2; die "cannot clone $remote"; }

# The key users already trust must be the key this signs with.
if [ -s "$r/limen.gpg" ] && [ "${LIMEN_APT_ROTATE:-}" != 1 ]; then
  was=$(gpg --batch --with-colons --show-keys "$r/limen.gpg" | awk -F: '$1 == "fpr" { print $10; exit }')
  [ "$was" = "$fpr" ] || die "the published key is $was, not $fpr; set LIMEN_APT_ROTATE=1 to replace it"
fi

pool="$r/pool/main/$(printf %.1s "$pkg")/$pkg"
mkdir -p "$pool"
for f in $debs; do
  b=$(basename "$f")
  if [ -e "$pool/$b" ]; then
    cmp -s "$f" "$pool/$b" || die "$b is already published, and differs from $f"
    echo "$b is already published"
  else
    cp "$f" "$pool/$b"
  fi
done

python3 "$repo/dev/release/apt_index.py" "$r" --keep "$keep"
# What the pages say: the newest Limen, and the other packages. Packages is
# in order of name and version.
list="$r/dists/stable/main/binary-amd64/Packages"
limen=$(awk '$1 == "Package:" { p = $2 } $1 == "Version:" && p == "limen" { v = $2 } END { print v }' "$list")
[ -n "$limen" ] || die "the repository has no limen"
others=$(awk '$1 == "Package:" && $2 != "limen" && !seen[$2]++ { printf "%s%s", sep, $2; sep = ", " }' "$list")
also= ; also_html=
if [ -n "$others" ]; then
  also="
Tools written in Limen are here too, to \`apt install\` by name: $others.
"
  also_html="<p>Tools written in Limen are here too, to <code>apt install</code> by name: $others.</p>
"
fi

rel="$r/dists/stable"
rm -f "$rel/InRelease" "$rel/Release.gpg"
gpg --batch --yes --local-user "$fpr" --digest-algo SHA512 \
  --clearsign --output "$rel/InRelease" "$rel/Release"
gpg --batch --yes --local-user "$fpr" --digest-algo SHA512 \
  --armor --detach-sign --output "$rel/Release.gpg" "$rel/Release"
gpg --batch --yes --export "$fpr" > "$r/limen.gpg"
gpg --batch --yes --armor --export "$fpr" > "$r/limen.asc"
# What apt will do: check both against the published key alone.
gpgv --quiet --keyring "$r/limen.gpg" "$rel/InRelease" 2>/dev/null \
  || die "InRelease does not verify against limen.gpg"
gpgv --quiet --keyring "$r/limen.gpg" "$rel/Release.gpg" "$rel/Release" 2>/dev/null \
  || die "Release.gpg does not verify against limen.gpg"
echo "ok: signed by $fpr, checked against limen.gpg"

if [ -n "$domain" ]; then printf '%s\n' "$domain" > "$r/CNAME"; else rm -f "$r/CNAME"; fi
# Pages serves the files as they are, with no Jekyll in between.
: > "$r/.nojekyll"
install="sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL $url/limen.gpg | sudo tee /etc/apt/keyrings/limen.gpg >/dev/null
echo \"deb [signed-by=/etc/apt/keyrings/limen.gpg] $url stable main\" | sudo tee /etc/apt/sources.list.d/limen.list
sudo apt update && sudo apt install limen"
cat > "$r/README.md" <<EOF
# Limen's apt repository

Limen $limen for Debian 12+ and Ubuntu 22.04+, on amd64 and arm64. Generated
by \`dev/release/apt.sh\` in [limen-lang](https://github.com/AlfonsoCampodonico/limen-lang):
every push replaces this repository, so don't change it by hand.

\`\`\`sh
$install
\`\`\`

$also
Then \`sudo apt upgrade\` brings each new release. The indexes are signed
with the key in \`limen.gpg\` (also \`limen.asc\`), fingerprint \`$fpr\`.
EOF
esc=$(printf '%s' "$install" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
cat > "$r/index.html" <<EOF
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Limen's apt repository</title>
<style>body{font:16px/1.5 system-ui,sans-serif;max-width:46rem;margin:3rem auto;padding:0 1rem}pre{background:#f4f4f4;padding:1rem;overflow-x:auto}code{font-size:.9em}</style>
<h1>Limen's apt repository</h1>
<p>Limen $limen for Debian 12+ and Ubuntu 22.04+, on amd64 and arm64. To add it:</p>
<pre><code>$esc</code></pre>
${also_html}<p>Then <code>sudo apt upgrade</code> brings each new release. The indexes are signed with
<a href="limen.asc">this key</a>, fingerprint <code>$fpr</code>.</p>
<p><a href="https://book.limen-lang.org">The Limen Book</a></p>
</html>
EOF

# One commit, replacing whatever the remote had: the pool's old packages
# leave the repository instead of staying in its history.
git -C "$r" checkout --quiet --orphan publish
git -C "$r" add -A
git -C "$r" -c commit.gpgsign=false commit --quiet -m "$pkg $v"
git -C "$r" --no-pager show --stat --format='%s' HEAD | sed 's/^/  /'

if [ -n "$dry" ]; then
  echo "dry run: would force-push this as the only commit on $remote main"
  exit 0
fi
git -C "$r" push --quiet --force origin publish:main
echo "pushed: $url ($pkg $v)"
