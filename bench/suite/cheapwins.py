#!/usr/bin/env python3
"""Where Limen's build time goes, and what cheap changes save, before
writing a code generator of our own.

For each project: the front end alone (`limen build --emit-c`), then a
build of the project in each way below, from a cache that already holds the
runtime's object (as after any earlier build) but none of the project:

  release        limen build            gcc/cc -O3, split into pieces
  dev            limen build --dev      cc -O0 -g, split into pieces
  dev clang      CC=clang               clang can use a precompiled header
  dev tcc        CC=bench/suite/tcc/tcc-cc  TinyCC (needs TCC or tcc on PATH)
  dev as -O0/-Og/-O1  the same split build with cc at that level, no -g
                 (bench/suite/cc-opt)
  dev 1 core     taskset -c 0           what compiling the pieces in parallel buys
  dev no cache   LIMEN_CACHE=off        runtime compiled too, nothing reused

and the C from --emit-c compiled by hand as one file, to separate the cost
of -g and of each optimisation level. Then the JSON program's run time
when built each way, since a debug build is only useful if it runs.

Usage: python3 bench/suite/cheapwins.py [--runs N] [--projects a,b]
Writes _build/bench/cheapwins.json and prints a table.
"""
import argparse, json, os, shutil, statistics, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
OUT = os.path.join(ROOT, "_build", "bench")
LIMEN = os.environ.get("LIMEN") or os.path.join(ROOT, "_build", "default", "bin", "main.exe")
TCC_CC = os.path.join(HERE, "tcc", "tcc-cc")
C_FLAGS = ["-fwrapv", "-ffp-contract=off", "-fstack-clash-protection", "-fexceptions", "-w"]
ENTRIES = {"json": os.path.join(HERE, "json/json.lmn"), "http": os.path.join(HERE, "http/http.lmn"), "gen200": "limen/main.lmn",
           "selfhost": os.path.join(ROOT, "selfhost/limen.lmn")}  # the compiler written in Limen

VARIANTS = [
    ("release", [], {}, None),
    ("dev", ["--dev"], {}, None),
    ("dev clang", ["--dev"], {"CC": "clang"}, None),
    ("dev tcc", ["--dev"], {"CC": TCC_CC}, None),
    ("dev as -O0", ["--dev"], {"CC": os.path.join(HERE, "cc-opt"), "OPT": "-O0"}, None),
    ("dev as -Og", ["--dev"], {"CC": os.path.join(HERE, "cc-opt"), "OPT": "-Og"}, None),
    ("dev as -O1", ["--dev"], {"CC": os.path.join(HERE, "cc-opt"), "OPT": "-O1"}, None),
    ("dev 1 core", ["--dev"], {}, ["taskset", "-c", "0"]),
    ("dev no cache", ["--dev"], {"LIMEN_CACHE": "off"}, None),
]
BY_HAND = [("cc -O0", ["-O0"]), ("cc -O0 -g", ["-O0", "-g"]), ("cc -Og", ["-Og"]), ("cc -O1", ["-O1"]), ("cc -O2", ["-O2"]), ("cc -O3", ["-O3"])]


def timed(cmd, env=None):
    t = time.perf_counter()
    p = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if p.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)}\n{p.stdout}{p.stderr}")
    return time.perf_counter() - t


def have_tcc():
    return shutil.which(os.environ.get("TCC", "tcc")) is not None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--projects", default="json,http,gen200,selfhost")
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="limen-cheapwins-")
    hello = os.path.join(tmp, "hello.lmn")
    with open(hello, "w") as f:
        f.write('fn main(root: Root) {\n    root.stdout.print("hi")\n}\n')
    results = {}
    for name in a.projects.split(","):
        if name.startswith("gen"):
            src = os.path.join(tmp, name)
            subprocess.run([sys.executable, os.path.join(HERE, "gen.py"), src, name[3:], "20"], check=True)
            entry = os.path.join(src, ENTRIES[name])
        else:
            entry = ENTRIES[name]
        res = {}
        c_out = os.path.join(tmp, "prog")
        res["frontend"] = statistics.median(timed([LIMEN, "build", entry, "--emit-c", "-o", c_out]) for _ in range(a.runs))
        c_file = c_out + ".c"
        res["c_lines"] = sum(1 for _ in open(c_file))
        print(f"{name}: front end {res['frontend']:.2f}s, {res['c_lines']} lines of C", flush=True)
        for label, flags, env_extra, prefix in VARIANTS:
            if label == "dev tcc" and not have_tcc():
                continue
            times = []
            for _ in range(a.runs):
                cache = os.path.join(tmp, "cache")
                shutil.rmtree(cache, ignore_errors=True)
                env = dict(os.environ, LIMEN_CACHE=cache)
                env.update(env_extra)
                if env.get("LIMEN_CACHE") != "off":
                    timed([LIMEN, "build", hello, "-o", os.path.join(tmp, "hello"), *flags], env=env)
                exe = os.path.join(tmp, "out-" + label.replace(" ", "-"))
                times.append(timed([*(prefix or []), LIMEN, "build", entry, "-o", exe, *flags], env=env))
            res[label] = statistics.median(times)
            print(f"  {label:<14} {res[label]:7.2f}s  (C compiler {res[label] - res['frontend']:.2f}s)", flush=True)
        for label, flags in BY_HAND:
            t = statistics.median(timed(["cc", *flags, *C_FLAGS, "-o", os.path.join(tmp, "byhand"), c_file, "-lm", "-lpthread"]) for _ in range(a.runs))
            res["one file " + label] = t
            print(f"  one file {label:<10} {t:7.2f}s", flush=True)
        results[name] = res
    # what each build's program costs to run
    if "json" in results:
        print("json program's run time, built each way:")
        entry = ENTRIES["json"]
        runs = {}
        for label, flags, env_extra, _ in VARIANTS[:4]:
            if label == "dev tcc" and not have_tcc():
                continue
            env = dict(os.environ, LIMEN_CACHE=os.path.join(tmp, "cache"))
            env.update(env_extra)
            exe = os.path.join(tmp, "run-" + label.replace(" ", "-"))
            timed([LIMEN, "build", entry, "-o", exe, *flags], env=env)
            runs[label] = min(timed([exe]) for _ in range(5))
            print(f"  {label:<14} {runs[label]:7.3f}s", flush=True)
        results["json_run"] = runs
    with open(os.path.join(OUT, "cheapwins.json"), "w") as f:
        json.dump(results, f, indent=2)
    shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
