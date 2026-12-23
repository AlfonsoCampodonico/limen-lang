#!/usr/bin/env python3
"""Run-time comparison of the JSON and HTTP programs in Limen, Go and Rust,
each built with its release settings.

json  parse and re-serialise a 2,000-record document 100 times (two
      documents, alternated, so a compiler can't hoist the parse): the best of
      N runs' wall time and peak memory (outputs must agree)
http  load the server with wrk (2 threads, 64 connections, 10 s) on GET /
      and GET /json: requests per second, p99 latency, and the server's
      peak memory. Server and wrk are pinned to separate cores (taskset)
      and every server runs on 2 threads (LIMEN_THREADS, GOMAXPROCS,
      TOKIO_WORKER_THREADS), so the client never competes with it.

The compute benchmarks (fib, sieve, nbody, ...) are bench/compare.py.

Usage: python3 bench/suite/runtime.py [--runs N] [--duration S]
Writes _build/bench/runtime.json and prints a table. Needs wrk, taskset and GNU time.
"""
import argparse, json, os, platform, shutil, socket, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
OUT = os.path.join(ROOT, "_build", "bench")
LIMEN = os.environ.get("LIMEN") or os.path.join(ROOT, "_build", "default", "bin", "main.exe")
LANGS = ["limen", "go", "rust"]
HTTP = ["limen", "limen raw", "go", "rust"]   # limen raw: the same server with http.serve_raw
SERVER_CPUS, CLIENT_CPUS, THREADS = "0,1", "2,3", "2"


def build(lang, name, tmp):
    exe = os.path.join(tmp, f"{name}-{lang}".replace(" ", "-"))
    src = os.path.join(HERE, name)
    if lang.startswith("limen"):
        cmd, cwd = [LIMEN, "build", os.path.join(src, "raw/raw.lmn" if lang == "limen raw" else name + ".lmn"), "-o", exe], None
    elif lang == "go":
        cmd, cwd = ["go", "build", "-o", exe, "."], os.path.join(src, "go")
    else:
        target = os.path.join(tmp, "cargo-target")
        subprocess.run(["cargo", "build", "--release", "--target-dir", target], cwd=os.path.join(src, "rust"), check=True, capture_output=True)
        pkg = {"json": "benchjson", "http": "benchhttp"}[name]
        shutil.copy(os.path.join(target, "release", pkg), exe)
        return exe
    subprocess.run(cmd, cwd=cwd, check=True, capture_output=True)
    return exe


def run_json(exe, runs):
    best, out = None, None
    for _ in range(runs):
        t = time.perf_counter()
        out = subprocess.run([exe], capture_output=True, text=True, check=True).stdout.strip()
        dt = time.perf_counter() - t
        best = dt if best is None else min(best, dt)
    return best, out, max_rss([exe])


def max_rss(cmd):
    """Peak resident memory of [cmd] in MB, from GNU time (a fork of this
    Python would count Python's own pages)."""
    err = subprocess.run(["/usr/bin/time", "-f", "%M", *cmd], capture_output=True, text=True, check=True).stderr
    return int(err.strip().splitlines()[-1]) / 1024


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def wait_port(port, timeout=10):
    end = time.time() + timeout
    while time.time() < end:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            return
        except OSError:
            time.sleep(0.05)
    sys.exit(f"server on {port} never answered")


def wrk(url, duration):
    out = subprocess.run(["taskset", "-c", CLIENT_CPUS, "wrk", "-t2", "-c64", f"-d{duration}s", "--latency", url],
                         capture_output=True, text=True, check=True).stdout
    rps = float(next(l for l in out.splitlines() if l.startswith("Requests/sec")).split()[1])
    p99 = next(l for l in out.splitlines() if l.strip().startswith("99%")).split()[1]
    errors = next((l.strip() for l in out.splitlines() if "Non-2xx" in l or "Socket errors" in l), "")
    return rps, p99, errors


def run_http(lang, exe, duration):
    port = free_port()
    addr = f"127.0.0.1:{port}"
    args = [exe, "--grant", f"listen={addr}", "--", addr] if lang.startswith("limen") else [exe, addr]
    env = dict(os.environ, LIMEN_THREADS=THREADS, GOMAXPROCS=THREADS, TOKIO_WORKER_THREADS=THREADS)
    srv = subprocess.Popen(["taskset", "-c", SERVER_CPUS, *args], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_port(port)
        res = {}
        for path in ["/", "/json"]:
            wrk(f"http://{addr}{path}", 2)  # warm up
            res[path] = wrk(f"http://{addr}{path}", duration)
        with open(f"/proc/{srv.pid}/status") as f:
            hwm = next(l for l in f if l.startswith("VmHWM")).split()[1]
        res["peak_mb"] = int(hwm) / 1024
        return res
    finally:
        srv.terminate()
        srv.wait()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--duration", type=int, default=10)
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="limen-runtime-")
    results = {"json": {}, "http": {}}
    outs = {}
    print(f"{'json':<6} {'lang':<6} {'best (s)':>9} {'peak MB':>8} {'binary MB':>10}")
    for l in LANGS:
        exe = build(l, "json", tmp)
        t, o, peak = run_json(exe, a.runs)
        outs[l] = o
        results["json"][l] = {"seconds": t, "peak_mb": peak, "binary_mb": os.path.getsize(exe) / 1e6, "output": o}
        print(f"{'':<6} {l:<6} {t:>9.3f} {peak:>8.1f} {os.path.getsize(exe) / 1e6:>10.2f}", flush=True)
    if len(set(outs.values())) != 1:
        print("json outputs differ:", outs)
    print(f"\n{'http':<6} {'lang':<9} {'GET / req/s':>12} {'p99':>8} {'GET /json req/s':>16} {'p99':>8} {'peak MB':>8} {'binary MB':>10}")
    for l in HTTP:
        exe = build(l, "http", tmp)
        r = run_http(l, exe, a.duration)
        results["http"][l] = {"root": r["/"], "json": r["/json"], "peak_mb": r["peak_mb"], "binary_mb": os.path.getsize(exe) / 1e6}
        print(f"{'':<6} {l:<9} {r['/'][0]:>12.0f} {r['/'][1]:>8} {r['/json'][0]:>16.0f} {r['/json'][1]:>8} {r['peak_mb']:>8.1f} {os.path.getsize(exe) / 1e6:>10.2f}"
              + (f"  {r['/'][2]} {r['/json'][2]}" if r['/'][2] or r['/json'][2] else ""), flush=True)
    info = {
        "machine": f"{platform.machine()} {platform.system()} {platform.release()}, {os.cpu_count()} cores",
        "server_cpus": SERVER_CPUS, "client_cpus": CLIENT_CPUS, "threads": THREADS,
        "runs": a.runs, "duration": a.duration,
    }
    with open(os.path.join(OUT, "runtime.json"), "w") as f:
        json.dump({"info": info, "results": results}, f, indent=2)
    shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
