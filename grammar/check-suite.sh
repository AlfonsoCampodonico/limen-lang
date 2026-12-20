#!/bin/sh
# Check the grammar against every program in the test suite: programs that
# parse must be accepted, programs the parser rejects must be rejected.
#   sh grammar/check-suite.sh [DUMP_DIR]
# DUMP_DIR is what grammar/dump.py wrote (accept/ and reject/); without it
# the programs of test/run are sorted here, with limen from the PATH or
# _build/limen (bootstrap/build.sh).
set -e
cd "$(dirname "$0")/.."
dir=${1:-}
if [ -z "$dir" ] || ! ls "$dir"/accept/*.lmn > /dev/null 2>&1; then
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  limen=$(command -v limen || echo _build/limen)
  python3 grammar/dump.py "$limen" "$dir"
fi
python3 grammar/gbnf_check.py grammar/limen.gbnf "$dir"/accept/*.lmn --reject "$dir"/reject/*.lmn
