#!/usr/bin/env python3
"""The program tests, run against a `limen`.

Each case is a directory of test/run/: the program NAME.lmn, the modules it
uses beside it, and want.json, what it must give:

  kind    errs    `limen check` reports exactly these codes, in order
          says    a problem with `code` whose message or notes contain `says`
          out     built and run: this stdout and stderr, exit 0
          exits   built and run: this stdout and exit status
          panics  built and run: no stdout, exit 1, stderr starts with
                  `stderr_prefix`
          tsan    as out, under ThreadSanitizer (with --tsan only)
          same    `limen eval` and the native build print the same
          steps   commands run one after another (below)
  grants, args, seed, stdin_cmd, env   how the program runs
  setup   a shell command run in the case directory first (links that
          point outside fixture/, a file's time), which must succeed
  native_only  true: not run through `limen eval` (too slow interpreted)
  board_stdout  what it prints on a microcontroller (--target qemu-m33 or qemu-rv32), where
          that is not `stdout`: a program with `@os("bare")` parts
  vm_stdout  the same for a virtual machine's kernel (--target vm-x86_64)
  blocks  true: a case about the memory the runtime keeps to use again, of
          which it keeps none under a sanitizer. So with --asan it is built
          without, and `tsan` checks the threads that share that memory
  server  a shell command started in the case directory first and stopped
          after: the first line it prints that ends in a port (`33419`,
          `ACCEPT 127.0.0.1:33419`) gives @PORT@ in args and env
  @FREE6@ in grants and args: a port free on ::1, for a program that
          must name its port before it listens (a grant can't say 0)

A `steps` case (test/cli/, written by hand, where test/run is exported) is
a directory of files and a list of steps, each one of:

  {"run": ["limen", ARGS...], "cwd": DIR, "env": {...}, "stdin_cmd": SH,
   then any of: "exit", "stdout", "stderr" (exact), "stdout_has",
   "stdout_lacks", "stderr_has", "stderr_lacks" (lists of substrings),
   "codes" (the codes of the `--json` diagnostics on stdout, in order),
   "diags_say" (substrings, each in some diagnostic's message or notes),
   "json" (a list of [PATH, VALUE], PATH dotted, with list indexes,
   or `FIELD=TEXT` for the item of a list whose FIELD is TEXT)}
  {"write": {PATH: TEXT, ...}}   {"remove": [PATH, ...]}
  {"fix": FILE, "cwd": DIR, "codes_after": [...]}   apply the fixes
      `limen check --json FILE` offers, then check again

A command, and a shell command a step runs, finds this `limen` first on
the PATH. A step may have a "name", used when it fails; "only" (a platform, as
sys.platform starts: "linux", "darwin") and "when" (a shell command run in
the case directory, which must succeed) skip it elsewhere.

What the test set up is in the case directory too (files a module embeds,
and fixture/, the directory an fs grant names). Each case runs in a fresh
copy of its directory, where @CASE@ and @FIXTURE@, in any file and in
want.json, become that copy's path and its fixture/, and @TEST@ this
directory (test/), for the repository's own test data.

`out`, `exits` and `panics` are also run through `limen eval`, unless it
refuses the program (tasks, C calls, capabilities the playground lacks).
Natively, the leak check runs (LIMEN_LEAKCHECK=1) and must find nothing
alive; --asan builds with AddressSanitizer and UBSan, as CI does, and --dev
makes development builds in place of release ones, --quick quick ones.

--target NAME builds the `out`, `exits`, `panics` and `same` programs for
another platform (`limen build --target NAME`), and --runner CMD runs them
(`qemu-aarch64`, for one this machine can't run itself); those that link a
foreign library are left out, and those that may use TLS when OpenSSL can't
be downloaded for the target. --target wasi-wasm32 runs what a WebAssembly program can do, under
wasmtime ($WASMTIME); it needs wasm-opt too. --target qemu-m33 runs what a
microcontroller's program can do, under qemu-system-arm, and qemu-rv32 the
same on a RISC-V one, under qemu-system-riscv32. --target vm-x86_64 runs what
a program with no operating system under it can do, under qemu-system-x86_64
(test/vm.py).

  python3 test/run.py [--limen PATH] [--asan] [--tsan] [--dev | --quick] [--target NAME [--runner CMD]] [--shard K/N] [-j N] [PREFIX...]

A new case is a new directory, written by hand.
"""

import argparse
import hashlib
import concurrent.futures
import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import queue
import re
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
LEAK_OK = "limen-leakcheck: 0 live\n"
REFUSAL = "not available in the playground: "
TIMEOUT = 120

PORT_LINE = re.compile(r"(?:^|[\s:])(\d{2,5})\s*$")


def cc_wrapper(tmp, flags):
    """A C compiler that adds [flags] to every command, given to limen as CC.
    limen's build cache keys on CC's path, size and time, so the wrapper
    lives at a path named by its text and keeps a fixed time: a later run
    (CI restores the cache) finds what an earlier one built."""
    real = os.environ.get("CC", "cc")
    text = '#!/bin/sh\nexec %s "$@" %s\n' % (real, " ".join(flags))
    d = os.path.join(tempfile.gettempdir(), "limen-test-cc")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "cc-" + hashlib.sha256(text.encode()).hexdigest()[:16])
    if not os.path.exists(path):
        part = "%s.%d" % (path, os.getpid())
        with open(part, "w") as f:
            f.write(text)
        os.chmod(part, 0o755)
        os.utime(part, (0, 0))
        os.replace(part, path)
    return path


class Runner:
    def __init__(self, opts, tmp):
        self.limen = opts.limen
        self.tmp = tmp
        self.opts = opts
        self.left_out = 0
        self.env = dict(os.environ, LIMEN_STAMP="off")
        # TLS programs trust only the test CA
        self.env["SSL_CERT_FILE"] = os.path.join(HERE, "tls", "ca.pem")
        # the C library the foreign function tests call (foreign "limentest")
        lib = os.path.join(tmp, "lib")
        os.makedirs(lib)
        so = os.path.join(lib, "liblimentest.dylib" if sys.platform == "darwin" else "liblimentest.so")
        argv = [os.environ.get("CC", "cc"), "-shared", "-fPIC", "-O1", "-o", so, os.path.join(HERE, "ffi_test.c")]
        if sys.platform == "darwin":
            argv += ["-install_name", so]
        subprocess.run(argv, check=True)
        for var in ("LIBRARY_PATH", "LD_LIBRARY_PATH"):
            self.env[var] = lib + (":" + self.env[var] if self.env.get(var) else "")
        self.env.setdefault("LIMEN_CACHE", os.path.join(tmp, "cache"))
        # steps run shell commands that say `limen`: this one
        bindir = os.path.join(tmp, "bin")
        os.makedirs(bindir)
        target = shutil.which(opts.limen) or opts.limen
        os.symlink(os.path.abspath(target), os.path.join(bindir, "limen"))
        self.steps_env = dict(self.env, PATH=bindir + os.pathsep + self.env.get("PATH", ""))
        self.wasmtime = os.environ.get("WASMTIME", "wasmtime")
        self.native_env = dict(self.env)
        self.target = ["--target", opts.target] if opts.target else []
        self.runner = shlex.split(opts.runner or "")
        if opts.target == VM and not self.runner:
            self.runner = [sys.executable, os.path.join(HERE, "vm.py")]
        if opts.asan:
            self.native_env["CC"] = cc_wrapper(tmp, ["-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all"])
        self.tsan_env = dict(self.env, CC=cc_wrapper(tmp, ["-O1", "-g", "-fsanitize=thread"]))
        self.tsan_blocks_env = dict(self.env, CC=cc_wrapper(tmp, ["-O1", "-g", "-fsanitize=thread", "-DW_POOL_ON=1"]))
        # OpenSSL (3.5 on) looks its algorithms up in a table that is read
        # without a lock (crypto/hashtable): an entry is written, then
        # published with an atomic store. ThreadSanitizer cannot see the
        # atomics of a libcrypto built without it, so an entry's writer and
        # its first reader look like a race, now and then. A libcrypto built
        # with -fsanitize=thread reports nothing. The function has no symbol
        # to name here, so this is every report with libcrypto in a stack.
        supp = os.path.join(tmp, "tsan.supp")
        with open(supp, "w") as f:
            f.write("race:libcrypto\n")
        self.tsan_options = "halt_on_error=1:print_suppressions=0:suppressions=" + supp

    def sh(self, argv, cwd, env, stdin_cmd=None, timeout=TIMEOUT):
        """Run argv in cwd: (exit status, stdout, stderr), stdin from the
        shell command stdin_cmd or empty."""
        stdin = subprocess.DEVNULL
        feeder = None
        if stdin_cmd is not None:
            feeder = subprocess.Popen(["sh", "-c", stdin_cmd], cwd=cwd, stdout=subprocess.PIPE)
            stdin = feeder.stdout
        try:
            p = subprocess.run(argv, cwd=cwd, env=env, stdin=stdin, capture_output=True, timeout=timeout)
            code, out, err = p.returncode, p.stdout, p.stderr
        except subprocess.TimeoutExpired as e:
            code, out, err = -999, e.stdout or b"", (e.stderr or b"") + b"timed out"
        if feeder is not None:
            feeder.stdout.close()
            feeder.wait()
        return code, out.decode("utf-8", "surrogateescape"), err.decode("utf-8", "surrogateescape")

    def diagnostics(self, case, want):
        code, out, err = self.sh([self.limen, "check", "--json", want["file"]], case, with_env(self.env, want))
        try:
            return json.loads(out)["diagnostics"], None
        except (ValueError, KeyError):
            return None, "check --json gave no JSON (exit %d): %s%s" % (code, out[:400], err[:400])

    def build(self, case, want, env, tag):
        exe = os.path.join(self.tmp, "%s.%s" % (os.path.basename(case), "elf" if self.opts.target == VM else tag))
        # a build from a cold cache, sanitized, beside other cases, can
        # take longer than a program may run
        code, out, err = self.sh([self.limen, "build"] + (["--dev"] if self.opts.dev else ["--quick"] if self.opts.quick else []) + [want["file"], "-o", exe] + self.target, case, env, timeout=3 * TIMEOUT)
        if code != 0:
            return None, "build failed (exit %d): %s%s" % (code, out[:400], err[:800])
        return exe, None

    def run_wasm(self, case, want):
        """The case as WebAssembly, as run_native gives it."""
        exe = os.path.join(self.tmp, os.path.basename(case) + ".wasm")
        code, out, err = self.sh([self.limen, "build", "--dev", "--target", WASM, want["file"], "-o", exe], case, self.env, timeout=3 * TIMEOUT)
        if code != 0:
            return None, "build failed (exit %d): %s%s" % (code, out[:400], err[:800])
        argv = [self.wasmtime, "run", "-W", "exceptions=y,max-wasm-stack=8000000", "--dir", "/"]
        for k, v in dict(want.get("env") or {}, LIMEN_LEAKCHECK="1").items():
            argv += ["--env", "%s=%s" % (k, v)]
        r = self.sh(argv + [exe] + grant_flags(want) + ["--"] + want.get("args", []), case, self.env, want.get("stdin_cmd"))
        os.remove(exe)
        return r, None

    def run_board(self, case, want):
        """The case on the microcontroller QEMU has, as run_native gives it."""
        exe = os.path.join(self.tmp, os.path.basename(case) + ".elf")
        code, out, err = self.sh([self.limen, "build"] + (["--dev"] if self.opts.dev else []) + ["--target", self.opts.target, want["file"], "-o", exe], case, self.env, timeout=3 * TIMEOUT)
        if code != 0:
            return None, "build failed (exit %d): %s%s" % (code, out[:400], err[:800])
        # its words, one string with spaces between them: the environment,
        # the program's name, its arguments
        words = ["%s=%s" % kv for kv in dict(want.get("env") or {}, LIMEN_LEAKCHECK="1").items()] + ["limen"] + grant_flags(want) + ["--"] + want.get("args", [])
        # (QEMU's options have commas of their own)
        said = " ".join("".join(chr(b) if 32 < b < 127 and chr(b) not in "%," else "%%%02x" % b for b in w.encode("utf-8", "surrogateescape")) for w in words)
        argv = BOARDS[self.opts.target] + ["-nographic", "-monitor", "none", "-serial", "none", "-semihosting-config", "enable=on,target=native,arg=" + said, "-kernel", exe]
        r = self.sh(argv, case, self.env, want.get("stdin_cmd"))
        os.remove(exe)
        return r, None

    def run_native(self, case, want, env, tag, extra_env=None):
        if self.opts.target == VM and any(g.startswith(("fs=", "exec=", "folder=")) for g in want.get("grants", [])):
            return None, NO_FILES
        exe, problem = self.build(case, want, env, tag)
        if problem:
            return None, problem
        argv = self.runner + [exe] + grant_flags(want) + ["--"] + want.get("args", [])
        # No fake stacks for use-after-return: tasks run on stacks of their
        # own that ASan is not told about, and on arm64 Linux the fake
        # stacks made deep programs 60 times slower (deep-walks: 224 s,
        # 3.7 s without).
        renv = dict(with_env(env, want), VM_ENV=" ".join(want.get("env") or {}), LIMEN_LEAKCHECK="1", ASAN_OPTIONS="detect_leaks=0:detect_stack_use_after_return=0")
        if extra_env:
            renv.update(extra_env)
        if "stdin_cmd" in want:
            renv["LIMEN_THREADS"] = renv.get("LIMEN_THREADS", "1")
        r = self.sh(argv, case, renv, want.get("stdin_cmd"))
        try:
            os.remove(exe)
        except OSError:
            pass
        return r, None

    def run_eval(self, case, want):
        # an installed limen takes no runtime flags of its own, so a
        # seeded program is checked natively only
        if "seed" in want or want.get("native_only"):
            return None
        argv = [self.limen, "eval", want["file"], "--"] + want.get("args", [])
        code, out, err = self.sh(argv, case, with_env(self.env, want), want.get("stdin_cmd"), timeout=600)
        if code == 2 and err.startswith("limen eval: ") and REFUSAL in err:
            return None
        return code, out, err

    def steps(self, case, want):
        return steps_of(self, case, want)

    def case(self, src):
        """The problems with one case, as strings (none: it passed)."""
        case = os.path.join(self.tmp, "cases", os.path.basename(src))
        shutil.copytree(src, case, symlinks=True)
        try:
            return self.case_in(case)
        finally:
            shutil.rmtree(case, ignore_errors=True)

    def case_in(self, case):
        fixture = os.path.join(case, "fixture")
        # an empty fixture/ is not in git, but a grant may name it
        if not os.path.lexists(fixture):
            os.mkdir(fixture)
        for d, _, fs in os.walk(case):
            for n in fs:
                p = os.path.join(d, n)
                if os.path.islink(p):
                    continue
                try:
                    with open(p, "rb") as f:
                        b = f.read()
                except OSError:
                    continue
                if b"@CASE@" in b or b"@FIXTURE@" in b or b"@TEST@" in b:
                    b = b.replace(b"@FIXTURE@", fixture.encode()).replace(b"@CASE@", case.encode()).replace(b"@TEST@", HERE.encode())
                    with open(p, "wb") as f:
                        f.write(b)
        with open(os.path.join(case, "want.json"), "rb") as f:
            want = json.loads(f.read().decode("utf-8", "surrogateescape"))
        if any("@FREE6@" in v for v in want.get("grants", []) + want.get("args", [])):
            try:
                port = free_port_v6()
            except OSError as e:
                return ["no free port on ::1: %s" % e]
            want["grants"] = [g.replace("@FREE6@", port) for g in want.get("grants", [])]
            want["args"] = [a.replace("@FREE6@", port) for a in want.get("args", [])]
        if "setup" in want:
            code, out, err = self.sh(["sh", "-c", want["setup"]], case, self.steps_env)
            if code != 0:
                return ["setup failed (exit %d): %s%s" % (code, out[:400], err[:400])]
        if "server" not in want:
            return self.case_run(case, want)
        if self.opts.target == VM:
            self.from_vm(case, want)
        server = subprocess.Popen(["sh", "-c", want["server"]], cwd=case, env=self.steps_env,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            port, said = server_port(server)
            if port is None:
                return ["the server gave no port: %s" % said[:800]]
            put = lambda v: v.replace("@PORT@", port)
            want["args"] = [put(a) for a in want.get("args", [])]
            if want.get("env"):
                want["env"] = {k: put(v) for k, v in want["env"].items()}
            return self.case_run(case, want)
        finally:
            server.kill()
            server.wait()

    def from_vm(self, case, want):
        """The case with its server where a program in QEMU finds this
        computer: at 10.0.2.2, through the machine's network card."""
        there = lambda v: v.replace("127.0.0.1", "10.0.2.2")
        for n in os.listdir(case):
            if n.endswith(".lmn"):
                with open(os.path.join(case, n), "r+", encoding="utf-8") as f:
                    text = there(f.read())
                    f.seek(0)
                    f.truncate()
                    f.write(text)
        for k in ("grants", "args"):
            want[k] = [there(v) for v in want.get(k, [])]
        if "stdout" in want:
            want["stdout"] = there(want["stdout"])
        want["env"] = dict(want.get("env") or {}, VM_NET="1")

    def case_run(self, case, want):
        kind = want["kind"]
        problems = []
        if kind == "steps":
            return self.steps(case, want)
        if kind in ("errs", "says"):
            ds, problem = self.diagnostics(case, want)
            if problem:
                return [problem]
            if kind == "errs":
                got = [d["code"] for d in ds]
                if got != want["codes"]:
                    problems.append("codes %s, want %s" % (got, want["codes"]))
            else:
                hit = any(d["code"] == want["code"] and want["says"] in "\n".join([d["message"]] + d["notes"]) for d in ds)
                if not hit:
                    problems.append("no %s saying %r in: %s" % (want["code"], want["says"], "; ".join(d["code"] + " " + d["message"] for d in ds)))
            return problems
        if kind == "tsan":
            if not self.opts.tsan:
                return []
            r, problem = self.run_native(case, want, self.tsan_blocks_env if want.get("blocks") else self.tsan_env, "tsan", {"TSAN_OPTIONS": self.tsan_options, "LIMEN_THREADS": "8"})
            if problem:
                return [problem]
            code, out, err = r
            if (code, out, err) != (0, want["stdout"], want["stderr"] + LEAK_OK):
                problems.append("tsan: exit %d, stdout %r, stderr %r" % (code, out[:400], err[:800]))
            return problems
        # built and run natively, and (but for refusals) through eval
        if self.opts.target == WASM:
            r, problem = self.run_wasm(case, want)
        elif self.opts.target in BOARDS:
            r, problem = self.run_board(case, want)
            want = dict(want, stdout=want.get("board_stdout", want.get("stdout")))
        else:
            r, problem = self.run_native(case, want, self.env if want.get("blocks") else self.native_env, "bin")
            if self.opts.target == VM:
                want = dict(want, stdout=want.get("vm_stdout", want.get("stdout")))
        if problem and self.target and ("links foreign libraries" in problem or "cannot download OpenSSL" in problem or "has no C libraries" in problem or "has no SQLite" in problem or "error[E0169]" in problem or problem == NO_FILES):
            self.left_out += 1
            return []
        if problem:
            return [problem]
        ncode, nout, nerr = r
        ev = self.run_eval(case, want) if not (self.opts.no_eval or self.opts.target in [WASM, *BOARDS]) else None
        if kind == "same":
            if ev is not None:
                ecode, eout, eerr = ev
                if (ecode, eerr) != (0, ""):
                    problems.append("eval: exit %d, stderr %r" % (ecode, eerr[:400]))
                elif eout != nout:
                    problems.append("eval and native differ: %s" % first_diff(eout, nout))
            if (ncode, nerr) != (0, LEAK_OK):
                problems.append("native: exit %d, stderr %r" % (ncode, nerr[:800]))
            return problems
        if kind == "out":
            if nout != want["stdout"]:
                if len(nout) > 400 or len(want["stdout"]) > 400:
                    problems.append("native stdout differs: %s (stderr %r)" % (first_line_diff(nout, want["stdout"]), nerr[:400]))
                else:
                    problems.append("native stdout %r, want %r (stderr %r)" % (nout, want["stdout"], nerr[:400]))
            if (ncode, nerr) != (0, want["stderr"] + LEAK_OK):
                problems.append("native exit %d, stderr %r" % (ncode, nerr[:800]))
            if ev is not None and ev != (0, want["stdout"], want["stderr"]):
                problems.append("eval exit %d, stdout %r, stderr %r" % (ev[0], ev[1][:400], ev[2][:400]))
        elif kind == "exits":
            if (nout, ncode) != (want["stdout"], want["exit"]) or not (nerr.endswith(LEAK_OK) or nerr.startswith("error: ")):
                problems.append("native stdout %r exit %d stderr %r" % (nout[:400], ncode, nerr[:400]))
            if ev is not None and (ev[1], ev[0]) != (want["stdout"], want["exit"]):
                problems.append("eval stdout %r exit %d" % (ev[1][:400], ev[0]))
        elif kind == "panics":
            if nout != "" or not nerr.startswith(want["stderr_prefix"]):
                problems.append("native stdout %r stderr %r" % (nout[:400], nerr[:400]))
            if ev is not None and (ev[0] != 1 or ev[1] != "" or not ev[2].startswith(want["stderr_prefix"])):
                problems.append("eval exit %d stdout %r stderr %r" % (ev[0], ev[1][:400], ev[2][:400]))
        else:
            problems.append("unknown kind " + kind)
        return problems


def json_at(v, path):
    for k in path.split(".") if path else []:
        if isinstance(v, list) and "=" in k:
            # `name=main`: the item whose `name` is "main"
            f, want = k.split("=", 1)
            v = next(x for x in v if str(x.get(f)) == want)
        elif isinstance(v, list):
            v = v[int(k)]
        else:
            v = v[k]
    return v


def steps_of(runner, case, want):
    problems = []
    for i, st in enumerate(want["steps"], 1):
        label = st.get("name", "step %d" % i)
        if "only" in st and not sys.platform.startswith(st["only"]):
            continue
        if "when" in st and subprocess.run(["sh", "-c", st["when"]], cwd=case, capture_output=True).returncode != 0:
            continue
        if "write" in st:
            for path, text in st["write"].items():
                full = os.path.join(case, path)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "w") as f:
                    f.write(text)
            continue
        if "remove" in st:
            for path in st["remove"]:
                full = os.path.join(case, path)
                if os.path.isdir(full) and not os.path.islink(full):
                    shutil.rmtree(full)
                elif os.path.lexists(full):
                    os.remove(full)
            continue
        cwd = os.path.join(case, st.get("cwd", "."))
        env = dict(runner.steps_env, **st.get("env", {}))
        if "fix" in st:
            before = fixes_applied(runner, cwd, env, st["fix"])
            if before is None:
                problems.append("%s: `limen check --json %s` gave no JSON" % (label, st["fix"]))
                continue
            if not before:
                problems.append("%s: no fix offered" % label)
                continue
            code, out, err = runner.sh([runner.limen, "check", "--json", st["fix"]], cwd, env)
            got = codes_of(out)
            if got != st.get("codes_after", []):
                problems.append("%s: after the fixes, codes %s, want %s" % (label, got, st.get("codes_after", [])))
            continue
        argv = [runner.limen if a == "limen" and n == 0 else a for n, a in enumerate(st["run"])]
        code, out, err = runner.sh(argv, cwd, env, st.get("stdin_cmd"))
        label += " (%s)" % " ".join(st["run"])
        def bad(m):
            problems.append("%s: %s\n      stdout %r\n      stderr %r" % (label, m, out[:600], err[:600]))
        if "exit" in st and code != st["exit"]:
            bad("exit %d, want %d" % (code, st["exit"]))
        for stream, text in (("stdout", out), ("stderr", err)):
            if stream in st and text != st[stream]:
                bad("%s differs: %s" % (stream, first_line_diff(text, st[stream])))
            for h in st.get(stream + "_has", []):
                if h not in text:
                    bad("%s lacks %r" % (stream, h))
            for h in st.get(stream + "_lacks", []):
                if h in text:
                    bad("%s has %r" % (stream, h))
        if "codes" in st and codes_of(out) != st["codes"]:
            bad("codes %s, want %s" % (codes_of(out), st["codes"]))
        if "diags_say" in st:
            try:
                texts = ["\n".join([d["message"]] + d["notes"]) for d in json.loads(out)["diagnostics"]]
            except (ValueError, KeyError, TypeError):
                texts = []
            for h in st["diags_say"]:
                if not any(h in t for t in texts):
                    bad("no diagnostic says %r" % h)
        if "json" in st:
            try:
                j = json.loads(out)
            except ValueError:
                bad("stdout is not JSON")
                continue
            for path, value in st["json"]:
                try:
                    got = json_at(j, path)
                except (KeyError, IndexError, ValueError, TypeError, StopIteration):
                    bad("no %s in the JSON" % path)
                    continue
                if got != value:
                    bad("%s is %s, want %s" % (path, json.dumps(got)[:300], json.dumps(value)[:300]))
    return problems


def codes_of(out):
    try:
        return [d["code"] for d in json.loads(out)["diagnostics"]]
    except (ValueError, KeyError, TypeError):
        return None


def fixes_applied(runner, cwd, env, file):
    """Apply the fixes `check --json` offers in file; the edits made, or
    None with no JSON."""
    code, out, err = runner.sh([runner.limen, "check", "--json", file], cwd, env)
    try:
        ds = json.loads(out)["diagnostics"]
    except (ValueError, KeyError):
        return None
    edits = [e for d in ds if d.get("fix") for e in d["fix"]["edits"] if os.path.basename(e["span"]["file"]) == os.path.basename(file)]
    path = os.path.join(cwd, file)
    with open(path, "rb") as f:
        b = f.read()
    for e in sorted(edits, key=lambda e: -e["span"]["start"]["offset"]):
        lo, hi = e["span"]["start"]["offset"], e["span"]["end"]["offset"]
        b = b[:lo] + e["replacement"].encode() + b[hi:]
    with open(path, "wb") as f:
        f.write(b)
    return edits


def first_line_diff(got, want):
    lg, lw = got.split("\n"), want.split("\n")
    for n, (x, y) in enumerate(zip(lg, lw), 1):
        if x != y:
            return "line %d: %r, want %r" % (n, x, y)
    return "%d lines, want %d" % (len(lg), len(lw))


def server_port(server, timeout=30):
    """The port a server started for a case prints (None, and what it said,
    when it prints none in time). Its output is drained to the end, so the
    server never blocks on a full pipe."""
    lines = queue.Queue()

    def drain():
        for raw in server.stdout:
            lines.put(raw.decode("utf-8", "replace"))
        lines.put(None)

    threading.Thread(target=drain, daemon=True).start()
    said = ""
    while True:
        try:
            line = lines.get(timeout=timeout)
        except queue.Empty:
            return None, said
        if line is None:
            return None, said
        said += line
        m = PORT_LINE.search(line.rstrip("\n"))
        if m:
            return m.group(1), said


def free_port_v6():
    """A port nothing listens on at ::1 now (the kernel picks it)."""
    with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as s:
        s.bind(("::1", 0))
        return str(s.getsockname()[1])


def with_env(env, want):
    """env, with the variables the test had set for the program."""
    return dict(env, **want.get("env", {})) if want.get("env") else env


def grant_flags(want):
    flags = []
    for g in want.get("grants", []):
        flags += ["--grant", g]
    if "seed" in want:
        flags += ["--seed", str(want["seed"])]
    return flags


# What a WebAssembly program does differently, so these cases say nothing of
# it: it has one thread, a read of stdin that stops every task, no OpenSSL,
# and no /etc/localtime; a WASI host does not follow an absolute link; and it
# has no file locks or shared memory, so SQLite has no WAL there, and two
# connections to a file do not wait for each other.
WASM = "wasi-wasm32"
VM = "vm-x86_64"
NO_FILES = "a virtual machine has no files"
NOT_WASM = ["cancel-checkpoints", "stdin-all", "stdin-cancel", "stdin-lines", "stdin-ready", "crypto-vectors", "password", "std-jwt", "time-zones-system", "fs-links", "sql-wal", "sql-busy-cancel"]


def for_wasm(path):
    """Whether the case in this directory runs as WebAssembly: a program that only computes, or
    uses the files, clock and streams WASI has."""
    if os.path.basename(path) in NOT_WASM:
        return False
    with open(os.path.join(path, "want.json"), "rb") as f:
        want = json.loads(f.read().decode("utf-8", "surrogateescape"))
    needs = [g.split("=")[0] for g in want.get("grants", [])]
    return want["kind"] in ("out", "exits", "panics", "same") and "server" not in want and not any(g in ("net", "listen", "exec", "foreign") for g in needs)


# And a microcontroller: it has no files either. A program that asks for
# what it has not does not build (E0169), so those leave themselves out. The
# first ones here use OpenSSL, which it has not either.
BOARDS = {
    "qemu-m33": ["qemu-system-arm", "-M", "mps2-an505"],
    "qemu-rv32": ["qemu-system-riscv32", "-M", "virt", "-bios", "none", "-cpu", "rv32,smepmp=true"],
}
NOT_BOARD = ["blocking-left-at-exit", "cancel-checkpoints", "crypto-vectors", "password", "std-jwt"]
# These need more memory than its 520 KB, or a deeper stack than its 32.
NOT_BOARD += """
    bytes-build-linear bytes-mutable cell-in-place chan-many-tasks clock-sleep deep-json
    deep-values deep-walks drop-long-chain every-native-closure-in-place
    fill-cancel group-nested group-shared-captures group-until-stress http-rate-limit json-encode-direct
    json-reader json-texts-again json-to-value-deep
    kube-work-many map-places mut-native-in-place mut-native-in-place-path
    output-order-limit proto-recursive refined-value sort-cancel
    sort-cancel-keeps sort-leads sort-pairs split-long
    std-arena-escapes std-arena-stops std-compress std-compress-level-from
    std-compress-piece std-compress-zstd
    std-hash std-http-cors std-http-uploads std-otlp std-regex-depth std-supervisor std-actor std-pubsub std-cache std-trace-otlp
    std-inspect tagged-deep
    tasks-many-ways text-append-many text-find toml-keys-again toml-parse-errors xc-long
    yaml-large yaml-nested-collection-keys yaml-stringify-edge
    yaml-stringify-odd-tags
""".split()
# On a RISC-V one a task's stack is twice as large, so fewer tasks fit.
NOT_RISCV = ["output-order-many"]


# A virtual machine has no files, so none that say which certificates to trust
# or what the time zones are; no IPv6 or datagrams in pieces; and its console is
# a serial port, on which output-order-limit's 5 MB can take two minutes.
NOT_VM = ["output-order-limit", "tls-cut", "time-zones-system", "udp-dual", "udp-echo"]


def for_board(path, target):
    """Whether the case in this directory runs on this microcontroller."""
    left_out = NOT_BOARD + (NOT_RISCV if target == "qemu-rv32" else [])
    return for_wasm(path) and os.path.basename(path) not in left_out


def first_diff(a, b):
    la, lb = a.split("\n"), b.split("\n")
    for n, (x, y) in enumerate(zip(la, lb), 1):
        if x != y:
            return "line %d: eval %r, native %r" % (n, x, y)
    return "line %d: one has more lines" % (min(len(la), len(lb)) + 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("prefixes", nargs="*", help="only the cases whose names start with one of these")
    ap.add_argument("--limen", default=shutil.which("limen") or "limen")
    ap.add_argument("--dir", action="append", help="a directory of cases (default: test/run and test/cli)")
    ap.add_argument("--asan", action="store_true", help="build with AddressSanitizer and UBSan")
    ap.add_argument("--tsan", action="store_true", help="also run the ThreadSanitizer cases")
    ap.add_argument("--target", help="build the programs for this platform (limen build --target)")
    ap.add_argument("--runner", help="with --target: the command that runs a program built for it")
    ap.add_argument("--dev", action="store_true", help="build with --dev, as `limen run` and `limen test` do")
    ap.add_argument("--quick", action="store_true", help="build with --quick")
    ap.add_argument("--no-eval", action="store_true", help="skip limen eval")
    ap.add_argument("--shard", help="K/N: only every Nth case, from the Kth (CI splits a run across machines)")
    ap.add_argument("-j", type=int, default=os.cpu_count() or 4)
    opts = ap.parse_args()
    opts.limen = os.path.abspath(opts.limen) if os.sep in opts.limen else opts.limen
    dirs = opts.dir or [os.path.join(HERE, "run"), os.path.join(HERE, "cli")]
    where = {}
    for d in dirs:
        if os.path.isdir(d):
            for n in os.listdir(d):
                if os.path.isfile(os.path.join(d, n, "want.json")):
                    where[n] = os.path.join(d, n)
    names = sorted(where)
    if opts.prefixes:
        names = [n for n in names if any(n.startswith(p) for p in opts.prefixes)]
    if opts.target == WASM:
        names = [n for n in names if for_wasm(where[n])]
    if opts.target == VM:
        names = [n for n in names if n not in NOT_VM]
    if opts.target in BOARDS:
        names = [n for n in names if for_board(where[n], opts.target)]
    if opts.shard:
        k, n_ = (int(x) for x in opts.shard.split("/"))
        names = names[k - 1 :: n_]
    # resolved: on macOS /var is a link to /private/var, and limen reports
    # paths as the system resolves them
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="limen-run-"))
    try:
        runner = Runner(opts, tmp)
        failed = 0
        with concurrent.futures.ThreadPoolExecutor(opts.j) as pool:
            futures = {pool.submit(runner.case, where[n]): n for n in names}
            for fut in concurrent.futures.as_completed(futures):
                n = futures[fut]
                try:
                    problems = fut.result()
                except Exception as e:  # a bug in a case or in this script
                    problems = ["runner: %r" % e]
                if problems:
                    failed += 1
                    # (GitHub's log never gets over a line of megabytes, and the job with it)
                    short = [p if len(p) <= 4000 else p[:4000] + "... (%d characters)" % len(p) for p in problems]
                    print("FAIL %s: %s" % (n, "\n    ".join(short)), flush=True)
        print("%d cases, %d failed" % (len(names), failed) + (", %d left out (they need libraries or files it has not)" % runner.left_out if runner.left_out else ""))
        sys.exit(1 if failed else 0)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
