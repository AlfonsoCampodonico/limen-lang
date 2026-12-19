#!/bin/sh
# Check the grammar against every program in the test suite: programs that
# parse must be accepted, programs the parser rejects must be rejected.
#   sh grammar/check-suite.sh [DUMP_DIR]
# DUMP_DIR is what a run of the suite with LIMEN_DUMP_DIR=DUMP_DIR wrote
# (CI's runtest step does this, so the suite runs once); without it, or
# when it holds nothing, the suite runs here to write one.
set -e
cd "$(dirname "$0")/.."
dir=${1:-}
if [ -z "$dir" ] || ! ls "$dir"/accept/*.lmn > /dev/null 2>&1; then
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  dune build --root .
  LIMEN_SKIP_NATIVE=1 LIMEN_DUMP_DIR="$dir" ./_build/default/test/test_limen.exe > /dev/null
fi
python3 grammar/gbnf_check.py grammar/limen.gbnf "$dir"/accept/*.lmn --reject "$dir"/reject/*.lmn
