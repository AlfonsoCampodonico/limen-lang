#!/usr/bin/env python3
"""The same work in Limen, Rust, Go, Blood, .NET, PHP, Ruby and Python: builds everything, checks that
every language gives the same answer, and times it.

  python3 bench/languages/run.py                  # programs, then web servers
  python3 bench/languages/run.py programs [runs]
  python3 bench/languages/run.py web [rounds] [seconds] [names]

names is a comma-separated list: limen-raw,limen,rust,go,blood,dotnet,php,ruby,python.

Tools come from PATH, or from LIMEN, BLOOD, DOTNET, PHP, PHP_FPM, RUBY, PUMA,
PYTHON, UVICORN, NGINX and WRK.
Rust and Go are whatever cargo, rustc and go are. Linux only, with 4 cores or
more: a server gets CPU 0, wrk gets 1 to 3.
Results go to _build/bench/languages/*.json."""
import json, os, re, shlex, shutil, statistics as st, subprocess as sp, sys, tempfile, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.path.dirname(HERE)
OUT = os.path.join(os.path.dirname(BENCH), "_build", "bench", "languages")
os.makedirs(OUT, exist_ok=True)


def tool(name, default):
    return shlex.split(os.environ.get(name, default))


LIMEN, PHP, FPM, RUBY = tool("LIMEN", "limen"), tool("PHP", "php"), tool("PHP_FPM", "php-fpm"), tool("RUBY", "ruby")
BLOOD, DOTNET, PYTHON, UVICORN = tool("BLOOD", "blood"), tool("DOTNET", "dotnet"), tool("PYTHON", "python3"), tool("UVICORN", "uvicorn")
PUMA, NGINX, WRK = tool("PUMA", "puma"), tool("NGINX", "nginx"), tool("WRK", "wrk")
JIT = ["-d", "opcache.enable=1", "-d", "opcache.jit=tracing", "-d", "opcache.jit_buffer_size=128M"]
SLOW = ("php", "ruby", "python", "python (jit)")  # 3 runs at most


def run(cmd, cwd=None, **env):
    p = sp.run(cmd, cwd=cwd, env=dict(os.environ, **env), stdout=sp.PIPE, stderr=sp.STDOUT, text=True)
    if p.returncode:
        sys.exit(f"{' '.join(cmd)}\n{p.stdout}")


def limen(src, exe, cc):
    run(LIMEN + ["build", src, "-o", exe], CC=cc)
    return exe


def cargo(directory, name, exe):
    target = os.path.join(OUT, "target-" + name)
    run(["cargo", "build", "--release", "--locked", "--target-dir", target], cwd=directory)
    shutil.copy(os.path.join(target, "release", name), exe)
    return exe


def go(directory, exe, *files):
    run(["go", "build", "-o", exe, *(files or ["."])], cwd=directory)
    return exe


def blood(name, exe):
    run(BLOOD + ["build", "--release", "-o", exe], cwd=os.path.join(HERE, "blood", name))
    return exe


def dotnet(name):
    # the runtime goes with the program, so none has to be installed
    d = os.path.join(OUT, "dotnet-" + name)
    run(DOTNET + ["publish", "-c", "Release", "-r", "linux-x64", "--self-contained", "-o", d,
                  os.path.join(HERE, "dotnet", name)])
    return os.path.join(d, name)


def out(name):
    return os.path.join(OUT, name)


# --- programs ---------------------------------------------------------------

def programs(runs):
    commands = {}
    for name in ["json", "sieve", "nbody", "fib"]:
        here = os.path.join(BENCH if name == "fib" else HERE, "")
        suite = os.path.join(BENCH, "suite", "json")
        lmn = os.path.join(suite, "json.lmn") if name == "json" else here + name + ".lmn"
        c = commands[name] = {
            "limen (clang)": [limen(lmn, out(name + "-limen-clang"), "clang")],
            "limen (gcc)": [limen(lmn, out(name + "-limen-gcc"), "gcc")],
        }
        if name == "json":
            c["rust"] = [cargo(os.path.join(suite, "rust"), "benchjson", out("json-rust"))]
            c["go"] = [go(os.path.join(HERE, "json-go"), out("json-go"))]
        else:
            rs, gs = ("rust/", "go/") if name == "fib" else ("", "")
            run(["rustc", "--edition", "2021", "-C", "opt-level=3", "-o", out(name + "-rust"), here + rs + name + ".rs"])
            c["rust"] = [out(name + "-rust")]
            c["go"] = [go(here, out(name + "-go"), gs + name + ".go")]
        c["blood"] = [blood(name, out(name + "-blood"))]
        c["dotnet"] = [dotnet(name)]
        c["php"] = PHP + ["-d", "opcache.enable_cli=1", *JIT, "-d", "memory_limit=2G", os.path.join(HERE, name + ".php")]
        c["ruby"] = RUBY + ["--yjit", os.path.join(HERE, name + ".rb")]
        py = os.path.join(HERE, "json_.py" if name == "json" else name + ".py")
        c["python"] = ["env", "PYTHON_JIT=0", *PYTHON, py]
        c["python (jit)"] = ["env", "PYTHON_JIT=1", *PYTHON, py]

    times = {n: {l: [] for l in c} for n, c in commands.items()}
    answers = {n: {} for n in commands}
    for r in range(runs):
        for n, c in commands.items():
            for lang, cmd in c.items():
                if lang in SLOW and r >= 3:
                    continue
                t = time.perf_counter()
                p = sp.run(cmd, stdout=sp.PIPE, text=True, check=True)
                times[n][lang].append(time.perf_counter() - t)
                answers[n][lang] = p.stdout.split()
    json.dump(times, open(out("programs.json"), "w"), indent=1)

    print(f"\nseconds, the median of {runs} runs ({min(runs, 3)} for PHP, Ruby and Python)")
    langs = list(next(iter(commands.values())))
    print("| |" + "|".join(f" {l} " for l in langs) + "| same answer |\n|" + "---|" * (len(langs) + 2))
    for n in commands:
        same = all(close(a, answers[n]["rust"]) for a in answers[n].values())
        print(f"| {n} |" + "|".join(f" {st.median(times[n][l]):.2f} " for l in langs) + f"| {'yes' if same else 'NO'} |")


def close(a, b):
    # languages print decimals with a different number of digits
    def eq(x, y):
        return x == y or abs(float(x) - float(y)) <= 1e-9 * abs(float(y))
    return len(a) == len(b) and all(map(eq, a, b))


# --- web servers ------------------------------------------------------------

ADDR = "127.0.0.1:8080"
# with as many CPUs for wrk as for the server, wrk is what limits the fast ones
SERVER_CPUS, CLIENT_CPUS = ["taskset", "-c", "0"], ["taskset", "-c", "1-3"]


def web(rounds, seconds, names):
    http = os.path.join(BENCH, "suite", "http")
    tmp = tempfile.mkdtemp(prefix="limen-bench-")
    os.chmod(tmp, 0o755)
    shutil.copy(os.path.join(HERE, "http", "index.php"), tmp)
    root = os.getuid() == 0
    owner = "user = nobody\ngroup = nogroup\n" if root else ""
    open(tmp + "/fpm.conf", "w").write(
        f"[global]\ndaemonize = no\nerror_log = {tmp}/fpm.log\n[www]\n{owner}listen = {tmp}/fpm.sock\n"
        "listen.mode = 0666\nlisten.backlog = 1024\npm = static\npm.max_children = 8\n")
    open(tmp + "/nginx.conf", "w").write(
        f"worker_processes 1; daemon off; pid {tmp}/nginx.pid; error_log {tmp}/nginx.log; {'user root;' if root else ''}\n"
        "events { worker_connections 1024; }\nhttp { access_log off; keepalive_requests 1000000;\n"
        f" upstream fpm {{ server unix:{tmp}/fpm.sock; }}\n"
        f" server {{ listen {ADDR} backlog=1024; location / {{ fastcgi_pass fpm;\n"
        f"  fastcgi_param SCRIPT_FILENAME {tmp}/index.php; fastcgi_param REQUEST_URI $request_uri;"
        " fastcgi_param REQUEST_METHOD $request_method; } } }\n")
    grant = ["--grant", "listen=" + ADDR, "--", ADDR]
    make = {
        "limen-raw": lambda: [[limen(http + "/raw/raw.lmn", out("http-limen-raw"), "clang"), *grant]],
        "limen": lambda: [[limen(http + "/http.lmn", out("http-limen"), "clang"), *grant]],
        "rust": lambda: [[cargo(http + "/rust", "benchhttp", out("http-rust")), ADDR]],
        "go": lambda: [[go(http + "/go", out("http-go")), ADDR]],
        "blood": lambda: [[blood("http", out("http-blood"))]],
        "dotnet": lambda: [[dotnet("web"), ADDR]],
        "php": lambda: [FPM + (["-R"] if root else []) + ["-y", tmp + "/fpm.conf", *JIT, "-d", "opcache.validate_timestamps=0"],
                        NGINX + ["-c", tmp + "/nginx.conf"]],
        "ruby": lambda: [PUMA + ["-w", "1", "-t", "5:5", "-b", "tcp://" + ADDR, "-e", "production", "--quiet",
                                 os.path.join(HERE, "http", "config.ru")]],
        "python": lambda: [UVICORN + ["app:app", "--app-dir", os.path.join(HERE, "http"), "--host", ADDR.split(":")[0],
                                      "--port", ADDR.split(":")[1], "--workers", "1", "--loop", "uvloop", "--http", "httptools",
                                      "--no-access-log", "--log-level", "warning"]],
    }
    servers = {n: make[n]() for n in names}
    env = dict(os.environ, LIMEN_THREADS="1", GOMAXPROCS="1", TOKIO_WORKER_THREADS="1", RUBYOPT="--yjit")
    env.pop("NGINX", None)  # nginx reads one of its own
    result = {n: {"/": [], "/json": [], "memory_mb": []} for n in names}
    first = None
    for r in range(rounds):
        turn = r % len(names)
        for n in names[turn:] + names[:turn]:  # another one starts each round
            log = open(f"{tmp}/{n}.log", "w")
            ps = [sp.Popen(SERVER_CPUS + c, env=env, stdout=sp.DEVNULL, stderr=log) for c in servers[n]]
            body = wait()
            first = first or body
            if body != first:
                sys.exit(f"{n} answered {body!r}, not {first!r}; see {tmp}/{n}.log")
            for path in ("/", "/json"):
                load(path, 4)  # warm up: a JIT needs a few seconds under load to settle
            for path in ("/", "/json"):
                result[n][path].append(load(path, seconds))
            result[n]["memory_mb"].append(memory([p.pid for p in ps]))
            for p in ps:
                p.terminate()
            for p in ps:
                p.wait()
            time.sleep(0.5)
    json.dump(result, open(out("web.json"), "w"), indent=1)

    print(f"\nthe median of {rounds} rounds of {seconds} s; p99 in ms, memory in MB, cores busy on GET /json")
    print("| | GET /json, req/s | lowest to highest | p99 | GET /, req/s | p99 | memory | server cores | wrk cores |\n|---|---|---|---|---|---|---|---|---|")
    for n in names:
        a, b, m = result[n]["/json"], result[n]["/"], result[n]["memory_mb"]
        rps = [x["rps"] for x in a]
        print(f"| {n} | {st.median(rps):,.0f} | {min(rps):,.0f} to {max(rps):,.0f} | {st.median(x['p99_ms'] for x in a):.2f} "
              f"| {st.median(x['rps'] for x in b):,.0f} | {st.median(x['p99_ms'] for x in b):.2f} | {st.median(m):.0f} "
              f"| {st.median(x['server_cores'] for x in a):.2f} | {st.median(x['wrk_cores'] for x in a):.2f} |"
              + (" ERRORS" if any(x["errors"] for x in a + b) else ""))


def wait():
    direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for _ in range(100):
        try:
            return direct.open(f"http://{ADDR}/json").read()
        except Exception:
            time.sleep(0.1)
    return None


def busy():
    """Seconds each CPU has worked since the start, and the time now."""
    cpus = [[int(x) for x in l.split()[1:9]] for l in open("/proc/stat") if re.match(r"cpu\d", l)]
    return [(sum(c) - c[3] - c[4]) / os.sysconf("SC_CLK_TCK") for c in cpus], time.time()


def load(path, seconds):
    before, start = busy()
    o = sp.run(CLIENT_CPUS + WRK + ["-t3", "-c64", f"-d{seconds}s", "--latency", f"http://{ADDR}{path}"],
               capture_output=True, text=True, check=True).stdout
    value, unit = re.search(r"99%\s+([\d.]+)(us|ms|s)", o).groups()
    after, end = busy()
    cores = [(b - a) / (end - start) for a, b in zip(before, after)]
    return {"server_cores": cores[0], "wrk_cores": sum(cores[1:4]),
            "rps": float(re.search(r"Requests/sec:\s+([\d.]+)", o)[1]),
            "p99_ms": float(value) * {"us": 1e-3, "ms": 1, "s": 1e3}[unit],
            "errors": "Non-2xx" in o or "Socket errors" in o}


def memory(pids):
    """Proportional memory (PSS) of the processes and their children, in MB."""
    seen, queue, kb = set(), list(pids), 0
    while queue:
        p = queue.pop()
        seen.add(p)
        try:
            for t in os.listdir(f"/proc/{p}/task"):
                queue += [int(x) for x in open(f"/proc/{p}/task/{t}/children").read().split()]
            kb += int(re.search(r"Pss:\s+(\d+)", open(f"/proc/{p}/smaps_rollup").read())[1])
        except OSError:
            pass
    return kb / 1024


if __name__ == "__main__":
    a = sys.argv[1:]
    what = a[0] if a else "all"
    if what not in ("all", "programs", "web"):
        sys.exit(__doc__)
    if what != "web":
        programs(int(a[1]) if len(a) > 1 else 7)
    if what != "programs":
        web(int(a[1]) if len(a) > 1 else 5, int(a[2]) if len(a) > 2 else 4,
            a[3].split(",") if len(a) > 3 else ["limen-raw", "limen", "rust", "go", "blood", "dotnet", "php", "ruby", "python"])
