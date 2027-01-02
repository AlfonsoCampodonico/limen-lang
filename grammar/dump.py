#!/usr/bin/env python3
"""Sort the test programs for grammar/check-suite.sh: each program of
test/run (NAME/NAME.lmn) goes to OUT/accept when `limen fmt` parses it and
to OUT/reject when the lexer or parser rejects it.

  python3 grammar/dump.py LIMEN OUT

A literal out of range (E0005), or nesting or a chain past the parser's
limits (E0010, E0011), is valid syntax, so it is neither. Some rejections
are inside the grammar's documented superset (below), and chains of
thousands of links (chain-*) test the compiler's limits while the grammar
checker would take minutes on them: those are left out too.
"""
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
RUN = os.path.join(HERE, "..", "test", "run")
# the codes of the lexer and the parser (selfhost/lexer.lmn, parser.lmn)
SYNTAX = {"E0001", "E0002", "E0003", "E0004", "E0006", "E0007", "E0008", "E0009",
          "E0123", "E0125", "E0126", "E0127", "E0128", "E0130", "E0131", "E0150"}

# Rejected by the parser but within the grammar's documented superset
# (keywords are not excluded from identifiers).
SUPERSET = {
    "select-bad-arm", "group-until-bad", "group-until-other", "pipe-not-callable", "pipe-binary-rhs",
    "trailing-in-if", "trailing-in-while", "trailing-in-for", "trailing-in-match",
    "pattern-two-rests", "pattern-tuple-named-rest", "pattern-variant-named-rest", "pattern-list-two-rests",
    # nor tell a number from a variable in a product
    "bytes-pattern-product",
    # a grammar does not count the names of a `@derive`
    "derive-name-twice",
    # nor a field's `@tag`s, or compare their words
    "attr-tag-given-twice", "attr-tag-twice",
    # a grammar cannot compare a multi-line string's lines with its closing line
    "multiline-string-less-indented", "multiline-string-less-says", "multiline-string-join-last",
}

# also given by later passes, so a case that wants one is no sign of a
# syntax error (`limen fmt` refusing the program still is)
LATER = {"E0123", "E0126", "E0128", "E0150"}

# Refused with one of those codes, but by a later pass: the syntax is fine.
SEMANTIC = {"default-generic", "select-after-and-default", "select-only-default"}


def sort(limen, name):
    src = os.path.join(RUN, name, name + ".lmn")
    if not os.path.isfile(src) or name.startswith("chain-"):
        return name, None
    with open(os.path.join(RUN, name, "want.json"), encoding="utf-8", errors="surrogateescape") as f:
        want = json.load(f)
    codes = want.get("codes") or [want.get("code")]
    if want.get("kind") in ("errs", "says") and codes[0] and codes[0] in SYNTAX - LATER and name not in SUPERSET | SEMANTIC:
        return name, "reject"
    p = subprocess.run([limen, "fmt", src], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=120)
    err = p.stderr.decode("utf-8", "replace")
    if p.returncode == 0:
        return name, "accept"
    m = re.match(r"error\[(E\d{4})\]", err)
    if m and m.group(1) in SYNTAX and name not in SUPERSET:
        return name, "reject"
    return name, None


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: python3 grammar/dump.py LIMEN OUT")
    limen = os.path.abspath(sys.argv[1]) if os.sep in sys.argv[1] else sys.argv[1]
    out = sys.argv[2]
    for sub in ("accept", "reject"):
        os.makedirs(os.path.join(out, sub), exist_ok=True)
    names = sorted(os.listdir(RUN))
    counts = {"accept": 0, "reject": 0}
    with concurrent.futures.ThreadPoolExecutor(os.cpu_count() or 4) as ex:
        for name, where in ex.map(lambda n: sort(limen, n), names):
            if where:
                counts[where] += 1
                shutil.copyfile(os.path.join(RUN, name, name + ".lmn"), os.path.join(out, where, name + ".lmn"))
    print(f"grammar dump: {counts['accept']} accepted, {counts['reject']} rejected")


if __name__ == "__main__":
    main()
