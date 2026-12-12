#!/bin/sh
# The key Limen's apt repository is signed with.
#   dev/release/apt-key.sh              make one, in your own GnuPG keyring
#   dev/release/apt-key.sh --check KEY  check KEY can sign a release
#
# Making one: an Ed25519 signing key, "Limen apt repository
# <hello@limen-lang.org>", valid 3 years (LIMEN_APT_KEY_EXPIRY changes it).
# gpg asks for a passphrase. The secret key stays in your keyring; nothing
# here prints, copies or uploads it. It prints the fingerprint to set as
# LIMEN_APT_KEY, and how to back the key up and extend it.
#
# --check fails when the secret key is missing, can't sign, is revoked or
# expired, or expires within 30 days: users' apt refuses a repository whose
# key expired, so a release must not go out with one about to.
set -e

die() { echo "apt-key.sh: $*" >&2; exit 1; }
command -v gpg >/dev/null || die "gpg is not installed"

if [ "$1" = --check ]; then
  key="${2:?usage: dev/release/apt-key.sh --check KEY}"
  now=$(date +%s)
  soon=$((now + 30 * 24 * 3600))
  gpg --batch --with-colons --list-secret-keys "$key" >/dev/null 2>&1 \
    || die "no secret key $key in this keyring (gpg --list-secret-keys)"
  # sec/ssb lines: 2 validity, 7 expiry, 12 capabilities, 15 "#" when only a
  # stub is here (the secret is elsewhere)
  gpg --batch --with-colons --list-secret-keys "$key" | awk -F: -v now="$now" -v soon="$soon" -v key="$key" '
    ($1 == "sec" || $1 == "ssb") && $12 ~ /s/ {
      if ($2 ~ /[erdi]/) { bad = "is revoked, expired or invalid"; next }
      if ($15 == "#") { bad = "has no secret here, only a stub"; next }
      if ($7 != "" && $7 < soon) { bad = "expires within 30 days"; next }
      ok = 1
    }
    END {
      if (ok) exit 0
      if (bad == "") bad = "cannot sign"
      printf "apt-key.sh: key %s %s; extend it: gpg --quick-set-expire FINGERPRINT 3y\n", key, bad > "/dev/stderr"
      exit 1
    }'
  exit
fi

[ $# -eq 0 ] || die "usage: dev/release/apt-key.sh [--check KEY]"
uid="Limen apt repository <hello@limen-lang.org>"
expiry=${LIMEN_APT_KEY_EXPIRY:-3y}
if gpg --batch --with-colons --list-secret-keys "=$uid" >/dev/null 2>&1; then
  gpg --list-secret-keys "=$uid"
  die "a key for \"$uid\" is already here; use it, or delete it first"
fi
gpg --quick-generate-key "$uid" ed25519 sign "$expiry"
fpr=$(gpg --batch --with-colons --list-secret-keys "=$uid" | awk -F: '$1 == "fpr" { print $10; exit }')
[ -n "$fpr" ] || die "gpg made no key"
cat <<EOF

Made $fpr, valid $expiry.

Sign releases with it:
  export LIMEN_APT_KEY=$fpr

Back the secret key up somewhere offline (a password manager or an
encrypted drive): without it, no release can be signed for the users who
trust this key.
  gpg --export-secret-keys --armor $fpr > limen-apt-secret.asc

Before it expires, extend it, and the next release publishes the new date:
  gpg --quick-set-expire $fpr 3y
EOF
