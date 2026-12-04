# The compiler as one C file (PR 1) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The self-hosted compiler's generated C becomes a build product: written by one script, built with only a C compiler, checked in CI on a machine without OCaml, shipped in every release as `limen-VERSION.c.gz` and as `bin/limen-compiler` beside `bin/limen`. No change to what `limen` does.

**Architecture:** `dev/compiler-c.sh` has two commands: `c OUT.c` (the OCaml compiler's `build --emit-c selfhost/limen.lmn`) and `bin C_FILE EXE` (the C compiler alone, with `Native.command`'s flags). CI's test job writes the C and uploads it; a new `from-c` job on Linux and macOS, with no OCaml, builds it, makes it emit its own C (must equal the input: the fixed point) and builds and runs hello. The release scripts write the C once and build `limen-compiler` from it on each platform.

**Tech Stack:** POSIX sh, GitHub Actions, Docker (Linux release), Homebrew formula (Ruby).

**Spec:** `docs/superpowers/specs/2026-12-04-selfhost-default-design.md` (decisions A "built at release" and B.1 "OCaml in front", PR split item 1).

## Global Constraints

- Building the compiler from the C needs `cc` and libm only: `${CC:-cc} -O3 -fwrapv -ffp-contract=off -fstack-clash-protection -fexceptions -w -o EXE C_FILE -lm` (Native.command's flags).
- The C is not committed.
- `limen` behaves exactly as before; `limen-compiler` is shipped but nothing calls it yet.
- Release assets go from 7 to 8 files (plus SHA256SUMS: 9 on the release).

## Review Focus

- `CC` set to something else (clang, gcc): the script honours it, as Native does.
- macOS and Linux both: the C is the same file on both (it is generated once, on the release machine); the `from-c` job builds it on both.
- A release run where the C is missing: linux.sh and macos.sh stop with a plain message, not an empty binary.
- The `.deb` and the tarballs both carry `limen-compiler`, executable and stripped.
- Homebrew installs both binaries from new tarballs and still installs old ones.

---

### Task 1: `dev/compiler-c.sh`

**Files:** Create `dev/compiler-c.sh`.

- [ ] `sh dev/compiler-c.sh c OUT.c`: `dune build ./bin/main.exe`, then `main.exe build --emit-c selfhost/limen.lmn -o OUT` (writes OUT.c; OUT.c given with or without `.c`).
- [ ] `sh dev/compiler-c.sh bin C_FILE EXE`: accepts `.c` or `.c.gz`, runs only the C compiler with the flags above.
- [ ] Verify: `c` then `bin` then `EXE --no-sandbox --grant fs=$PWD … -- build --emit-c selfhost/limen.lmn -o X` gives X.c identical to the input; `check examples/hello.lmn` prints `ok`.
- [ ] Commit.

### Task 2: CI

**Files:** Modify `.github/workflows/ci.yml`.

- [ ] In `test`, on `ubuntu-24.04` only, after Bootstrap: `sh dev/compiler-c.sh c limen-compiler.c`, upload it as artifact `compiler-c`.
- [ ] New job `from-c`, `needs: test`, matrix `ubuntu-24.04`, `macos-15`, no opam: checkout, download the artifact, `sh dev/compiler-c.sh bin limen-compiler.c limen-compiler` (the script's `bin` path must not need dune), then the fixed-point and hello checks from Task 1.
- [ ] Commit.

### Task 3: Release

**Files:** Modify `dev/release/release.sh`, `dev/release/macos.sh`, `dev/release/deb.sh`, `dev/release/linux.sh`.

- [ ] release.sh: a "compiler C" step before Linux writes `dist-release/limen-$v.c.gz` (`gzip -9 -n`); add it to `assets`; SHA256SUMS 8 lines; release 9 assets; the macOS check also runs `bin/limen-compiler` `check` on hello.
- [ ] macos.sh and linux.sh: stop with "run dev/compiler-c.sh c first" style message if `dist-release/limen-$v.c.gz` is missing; macos.sh builds `limen-compiler` into the tarball's `bin/`.
- [ ] deb.sh: builds `/out/limen-$v.c.gz` with `dev/compiler-c.sh bin` into `/usr/bin/limen-compiler` and the tarball's `bin/`.
- [ ] Verify: `sh -n` on each; run the macOS build part locally with a scratch version.
- [ ] Commit.

### Task 4: Homebrew

**Files:** `homebrew-limen` worktree, `Formula/limen.rb`.

- [ ] `bin.install Dir["bin/*"]` in place of `bin.install "bin/limen"` (installs `limen-compiler` from 0.9 tarballs, still works with 0.8.x ones).
- [ ] Commit, PR on the tap.

### Task 5: Docs and PR

- [ ] `selfhost/README.md`: a paragraph on `dev/compiler-c.sh` and the release asset.
- [ ] Four checks pass; open the PR on main.
