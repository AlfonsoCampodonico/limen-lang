"""`limen check` with the compiler written in Limen against the OCaml one.

    python3 bench/checkspeed/compare.py LIMEN_SELF [FILE...] [--runs N]

LIMEN_SELF is a build of selfhost/limen.lmn (`LIMEN_COMPILER=ocaml
_build/default/bin/main.exe build selfhost/limen.lmn -o LIMEN_SELF`). Each
file is checked through _build/default/bin/main.exe, routed as
selfhost/check.sh routes it (LIMEN_COMPILER=ocaml, or LIMEN_COMPILER=the
build), N times each, alternating; the table gives the median CPU time
(user + sys, which the rest of the machine does not inflate as it does wall
time) and the median instructions retired (macOS `/usr/bin/time -l`), the
steadier of the two. Then the time of each phase (LIMEN_PHASES=1, wall
time), the median of the same runs. With no files:
selfhost/limen.lmn and two examples. Every run also compares the two
compilers' `check --json`.
"""
import os
import re
import statistics
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
LIMEN = os.environ.get("LIMEN_OCAML") or os.path.join(ROOT, "_build", "default", "bin", "main.exe")
FILES = ["selfhost/limen.lmn", "examples/site_operator.lmn", "examples/todo_api.lmn"]


def once(compiler, file):
    env = dict(os.environ, LIMEN_COMPILER=compiler, LIMEN_PHASES="1", LIMEN_STAMP="off")
    flag = "-l" if sys.platform == "darwin" else "-v"
    r = subprocess.run(["/usr/bin/time", flag, LIMEN, "check", file], cwd=ROOT, env=env, capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.startswith("ok"):
        sys.exit(f"{compiler} check {file} failed:\n{r.stdout}{r.stderr}")
    err = r.stderr
    if sys.platform == "darwin":
        user = float(re.search(r"([\d.]+) user", err).group(1))
        sys_ = float(re.search(r"([\d.]+) sys", err).group(1))
        m = re.search(r"(\d+)\s+instructions retired", err)
    else:
        user = float(re.search(r"User time \(seconds\): ([\d.]+)", err).group(1))
        sys_ = float(re.search(r"System time \(seconds\): ([\d.]+)", err).group(1))
        m = None
    phases = {}
    for name, ms in re.findall(r"phase (.+?) ([\d.]+) ms", err):
        phases[name] = phases.get(name, 0) + float(ms)
    return user + sys_, int(m.group(1)) if m else 0, phases


def json_of(compiler, file):
    env = dict(os.environ, LIMEN_COMPILER=compiler, LIMEN_STAMP="off")
    r = subprocess.run([LIMEN, "check", "--json", file], cwd=ROOT, env=env, capture_output=True)
    return r.returncode, r.stdout, r.stderr


def phase_table(runs):
    names = []
    for r in runs:
        names += [n for n in r[2] if n not in names]
    return {n: statistics.median(r[2].get(n, 0) for r in runs) for n in names}


def main():
    args = sys.argv[1:]
    runs = 7
    if "--runs" in args:
        i = args.index("--runs")
        runs = int(args[i + 1])
        del args[i : i + 2]
    if not args:
        sys.exit(__doc__)
    self_ = os.path.abspath(args[0])
    files = args[1:] or FILES
    print(f"{'file':32} {'OCaml':>8} {'Limen':>8} {'ratio':>6} {'OCaml Minstr':>13} {'Limen Minstr':>13} {'ratio':>6}")
    for f in files:
        o, s = [], []
        for _ in range(runs):
            o.append(once("ocaml", f))
            s.append(once(self_, f))
        ot = statistics.median(x[0] for x in o)
        st = statistics.median(x[0] for x in s)
        oi = statistics.median(x[1] for x in o) / 1e6
        si = statistics.median(x[1] for x in s) / 1e6
        print(f"{f:32} {ot:7.3f}s {st:7.3f}s {st / max(ot, 0.001):5.2f}x {oi:13.0f} {si:13.0f} {si / oi if oi else 0:5.2f}x")
        op, sp = phase_table(o), phase_table(s)
        for n in list(dict.fromkeys([*op, *sp])):
            print(f"  {n:30} {op.get(n, 0):5.0f} ms {sp.get(n, 0):5.0f} ms")
        if json_of("ocaml", f) != json_of(self_, f):
            sys.exit(f"check --json {f}: the compilers differ")


main()
