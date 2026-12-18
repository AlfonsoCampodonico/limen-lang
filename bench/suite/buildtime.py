#!/usr/bin/env python3
"""Build times of the same programs in Limen, Go and Rust.

For each project and language, in a debug and a release profile:
  cold   every cache empty: Limen's build cache, GOCACHE (so Go compiles
         its standard library too), Cargo's target directory (crates are
         fetched first and not timed)
  clean  the toolchain's own part already built, the project's not:
         Limen's runtime object and precompiled header, Go's standard
         library, Rust's dependency crates
  noop   build again with nothing changed
  incr   change one number in one function and build again

Limen's build is split into its front end (`limen build --emit-c`: parse,
check, lower, write C) and the C compiler (the rest).

Profiles: Limen `build --dev` (cc -O0 -g) and `build` (cc -O3); Go
`-gcflags=all=-N -l` and the default; Cargo's dev and release profiles.

Usage: python3 bench/suite/buildtime.py [--runs N] [--projects a,b] [--langs a,b]
Writes _build/bench/buildtime.json and prints a table.
"""
import argparse, json, os, platform, re, shutil, statistics, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
OUT = os.path.join(ROOT, "_build", "bench")
LIMEN = os.environ.get("LIMEN") or os.path.join(ROOT, "_build", "default", "bin", "main.exe")

# where each language's sources are inside a project, its entry, and the
# file whose `// edit-here` line an incremental build changes
PROJECTS = {
    "json": {"src": "json", "limen": ("json.lmn", "json.lmn"), "go": ("go", "go/main.go"), "rust": ("rust", "rust/src/main.rs")},
    "http": {"src": "http", "limen": ("http.lmn", "http.lmn"), "go": ("go", "go/main.go"), "rust": ("rust", "rust/src/main.rs")},
    "gen50": {"gen": (50, 20), "limen": ("limen/main.lmn", "limen/m000.lmn"), "go": ("go", "go/m000/m.go"), "rust": ("rust", "rust/src/m000.rs")},
    "gen200": {"gen": (200, 20), "limen": ("limen/main.lmn", "limen/m000.lmn"), "go": ("go", "go/m000/m.go"), "rust": ("rust", "rust/src/m000.rs")},
}
SCENARIOS = ["cold", "clean", "noop", "incr"]
PROFILES = ["debug", "release"]


def run(cmd, cwd=None, env=None):
    t = time.perf_counter()
    p = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    dt = time.perf_counter() - t
    if p.returncode != 0:
        sys.exit(f"failed: {' '.join(cmd)} (in {cwd})\n{p.stdout}{p.stderr}")
    return dt, p


EDIT = re.compile(r"(\d+)([^\d\n]*// edit-here)")
counter = [0]


def edit(path):
    """Change the last number before `// edit-here`: a new value every time,
    so no cache has seen it."""
    counter[0] += 1
    with open(path) as f:
        s = f.read()
    s, n = EDIT.subn(lambda m: str(counter[0] + 1000) + m.group(2), s, count=1)
    assert n == 1, path
    with open(path, "w") as f:
        f.write(s)


def fresh(tmp, name):
    d = os.path.join(tmp, name)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    return d


class Limen:
    name = "limen"

    def __init__(self, tmp):
        self.tmp = tmp
        # a cache with the runtime's object and precompiled header in it,
        # made by building a program that uses none of the project's code
        self.warm = fresh(tmp, "limen-warm")
        hello = os.path.join(tmp, "hello.lmn")
        with open(hello, "w") as f:
            f.write('fn main(root: Root) {\n    root.stdout.print("hi")\n}\n')
        for flags in (["--dev"], []):
            run([LIMEN, "build", hello, "-o", os.path.join(tmp, "hello"), *flags], env=self.env(self.warm))

    def env(self, cache):
        return dict(os.environ, LIMEN_CACHE=cache)

    def prepare(self, proj, profile, scenario):
        self.cache = fresh(self.tmp, "limen-cache")
        if scenario != "cold":
            shutil.rmtree(self.cache)
            shutil.copytree(self.warm, self.cache)

    def build(self, proj, profile):
        entry = os.path.join(proj, self.entry)
        flags = ["--dev"] if profile == "debug" else []
        return run([LIMEN, "build", entry, "-o", os.path.join(self.tmp, "out"), *flags], env=self.env(self.cache))[0]

    def frontend(self, proj, profile):
        entry = os.path.join(proj, self.entry)
        flags = ["--dev"] if profile == "debug" else []
        return run([LIMEN, "build", entry, "--emit-c", "-o", os.path.join(self.tmp, "out"), *flags], env=self.env(self.cache))[0]


class Go:
    name = "go"

    def __init__(self, tmp):
        self.tmp = tmp
        # GOCACHEs with the standard library built, for each profile
        self.warm = {}
        for p in PROFILES:
            d = fresh(tmp, "go-warm-" + p)
            run(["go", "build", *self.flags(p), "std"], env=self.env(d))
            self.warm[p] = d

    def flags(self, profile):
        return ["-gcflags=all=-N -l"] if profile == "debug" else []

    def env(self, cache):
        return dict(os.environ, GOCACHE=cache, GOFLAGS="-mod=mod", GOTOOLCHAIN="local")

    def prepare(self, proj, profile, scenario):
        self.cache = fresh(self.tmp, "go-cache")
        if scenario != "cold":
            shutil.rmtree(self.cache)
            shutil.copytree(self.warm[profile], self.cache)

    def build(self, proj, profile):
        return run(["go", "build", *self.flags(profile), "-o", os.path.join(self.tmp, "out"), "."], cwd=os.path.join(proj, self.entry), env=self.env(self.cache))[0]


class Rust:
    name = "rust"

    def __init__(self, tmp):
        self.tmp = tmp

    def env(self):
        return dict(os.environ, CARGO_TARGET_DIR=os.path.join(self.tmp, "cargo-target"), CARGO_NET_OFFLINE="true")

    def args(self, profile):
        return ["--release"] if profile == "release" else []

    def prepare(self, proj, profile, scenario):
        d = os.path.join(proj, self.entry)
        run(["cargo", "fetch"], cwd=d, env=dict(self.env(), CARGO_NET_OFFLINE="false"))
        shutil.rmtree(os.path.join(self.tmp, "cargo-target"), ignore_errors=True)
        if scenario != "cold":
            # everything built, then the project's own crate removed
            run(["cargo", "build", *self.args(profile)], cwd=d, env=self.env())
            pkg = re.search(r'name = "([^"]+)"', open(os.path.join(d, "Cargo.toml")).read()).group(1)
            run(["cargo", "clean", "-p", pkg, *self.args(profile)], cwd=d, env=self.env())

    def build(self, proj, profile):
        return run(["cargo", "build", *self.args(profile)], cwd=os.path.join(proj, self.entry), env=self.env())[0]


def project_dir(tmp, name):
    spec = PROJECTS[name]
    d = os.path.join(tmp, "src-" + name)
    shutil.rmtree(d, ignore_errors=True)
    if "gen" in spec:
        n, f = spec["gen"]
        run([sys.executable, os.path.join(HERE, "gen.py"), d, str(n), str(f)])
    else:
        shutil.copytree(os.path.join(HERE, spec["src"]), d, ignore=shutil.ignore_patterns("target"))
    return d


def lines(proj, lang):
    """Source lines the project has in [lang] (dependencies not counted)."""
    ext = {"limen": ".lmn", "go": ".go", "rust": ".rs"}[lang]
    total = 0
    for dp, dns, fns in os.walk(proj):
        dns[:] = [x for x in dns if x != "target" and (lang != "limen" or x not in ("go", "rust"))]
        total += sum(sum(1 for _ in open(os.path.join(dp, fn))) for fn in fns if fn.endswith(ext))
    return total


def measure(tool, proj, spec, profile, runs):
    tool.entry = spec[tool.name][0]
    edit_file = os.path.join(proj, spec[tool.name][1])
    res = {}
    for sc in SCENARIOS:
        times, fronts = [], []
        for _ in range(runs):
            if sc in ("cold", "clean"):
                tool.prepare(proj, profile, sc)
                # go build skips a link whose output is already up to date
                if os.path.exists(os.path.join(tool.tmp, "out")):
                    os.remove(os.path.join(tool.tmp, "out"))
            elif not times:
                tool.prepare(proj, profile, "clean")
                tool.build(proj, profile)
            if sc == "incr":
                edit(edit_file)
            if isinstance(tool, Limen):
                fronts.append(tool.frontend(proj, profile))
            times.append(tool.build(proj, profile))
        res[sc] = statistics.median(times)
        if fronts:
            res[sc + "_frontend"] = statistics.median(fronts)
    return res


def version(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True).stdout.strip().splitlines()[0]
    except (OSError, IndexError):
        return "?"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--projects", default=",".join(PROJECTS))
    ap.add_argument("--langs", default="limen,go,rust")
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="limen-buildtime-")
    langs = a.langs.split(",")
    tools = {"limen": Limen, "go": Go, "rust": Rust}
    tools = {l: tools[l](tmp) for l in langs}
    results = {}
    for name in a.projects.split(","):
        spec = PROJECTS[name]
        proj = project_dir(tmp, name)
        results[name] = {"lines": {l: lines(proj, l) for l in langs}}
        for l in langs:
            for p in PROFILES:
                r = measure(tools[l], proj, spec, p, a.runs)
                results[name][f"{l}/{p}"] = r
                cells = "  ".join(f"{sc} {r[sc]:7.2f}s" + (f" (front end {r[sc + '_frontend']:.2f}s)" if sc + "_frontend" in r else "") for sc in SCENARIOS)
                print(f"{name:<7} {l:<6} {p:<8} {cells}", flush=True)
    info = {
        "machine": f"{platform.machine()} {platform.system()} {platform.release()}, {os.cpu_count()} cores",
        "cpu": next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), platform.processor()) if os.path.exists("/proc/cpuinfo") else platform.processor(),
        "cc": version(["cc", "--version"]),
        "go": version(["go", "version"]),
        "rust": version(["rustc", "--version"]),
        "runs": a.runs,
    }
    with open(os.path.join(OUT, "buildtime.json"), "w") as f:
        json.dump({"info": info, "results": results}, f, indent=2)
    shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
