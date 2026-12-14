# Package Dependencies Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A program uses packages that have dependencies of their own, at versions chosen by one rule, with every capability still granted by the program's limen.toml.

**Architecture:** The loaders stop keying modules by bare name and key them by file. Resolution turns the program's limen.toml and those of its packages into one flat list of packages (one version each) plus who declares what; the loader, the capability checks and the commands read that list. Version logic is a small pure module in each compiler.

**Tech stack:** OCaml (`src/`, `bin/`), Limen (`selfhost/`), `git` through `Package.git` and `gitdeps.git`.

**Spec:** docs/superpowers/specs/2026-12-13-package-dependencies-design.md

## Global constraints

- Every change goes into both compilers with the same output, but for `update`, `remove` and `deps`, which are Limen only.
- `dune build`, `dune exec ./test/test_limen.exe`, `sh selfhost/check.sh` and `sh selfhost/bootstrap.sh` pass before each PR.
- Tests use `file://` repositories, never the network.
- `limen lsp` and `limen mcp` never run git.
- New codes: E0325, E0326, W0005. Compatible: same first number, or while it is 0 the same second.
- Only the program's limen.toml grants. No command writes `[trust]`.
- No attribution to Claude anywhere. Three PRs, squash-merged in order.

## Review focus

- Two path dependencies that share a directory and its private modules: still one module per file, not two sets of types (Task 1).
- An editor buffer that is not saved yet used as a module: found by path although `realpath` fails (Task 1).
- A limen.lock from 0.9.1 whose program's packages have no dependencies: not a byte changes (Task 4).
- A program opened offline with the lock written and the cache warm, where limen.toml asks for a lower version than the one locked: no git call (Task 4).
- limen.toml with comments and odd spacing around a line that `update` or `remove` edits: everything else stays byte for byte (Task 7).

---

## PR 1: a module belongs to its package

### Task 1: Modules keyed by file, in both loaders

**Files:**
- Modify: `src/modules.ml` (`load`), `src/lower.ml` (`c_name`), `src/package.ml` (`parse`)
- Modify: `selfhost/loader.lmn` (`Loading`, `visit`, `view`, naming), `selfhost/lower.lmn` (`c_name`), `selfhost/package.lmn`
- Create: `selfhost/tests/load/two-private/`, `selfhost/tests/load/shared-dir/`, `selfhost/tests/load/toml-std-name/`, `selfhost/tests/c/two-private/`
- Test: `test/test_limen.ml`, next to `modules-std-shadowed`

**Interfaces:**
- Produces: a module's key is its real path and name (`<std>NAME` for the standard library's); what a `use` means is found per file that says it. Display names: when several modules share a name, the plain one goes to the program's own file, else the package of that name, else the only one that is not the standard library's; the others are `PKG/NAME` and `std/NAME`. `module_pkg` and `packages` hold display names, as now.

- [ ] **Step 1: Tests that fail.** `modules-two-private`: packages `a` and `b`, each with `util.lmn`; the program prints `util of a util of b`. Function names include `a/util.name` and `b/util.name`; `module_pkg` maps each to its own package. `modules-private-caps`: `b`'s `util.say` takes `Stdout`, only `a` has `caps = ["stdout"]`: E0320 names `b`. `modules-private-std`: the program's own `json.lmn` and a package whose `use json` means the standard library's. `modules-shared-dir`: two dependencies in one directory share `util.T`, and a value of it made by one passes to the other. `toml-std-name`: a dependency named `std` is E0321, "`std` names the standard library; a dependency needs another name".
- [ ] **Step 2: Run them, see them fail.** `LIMEN_TEST_ONLY=modules- ../_build/default/test/test_limen.exe` from `test/`.
- [ ] **Step 3: Implement in `src/`.** C names: `wpN_M_...` for `PKG/M`, where the `/` of the module becomes `__` and N is the length of `PKG/M` followed by that of PKG (`wp6_1_a__util_name`), so no two meet.
- [ ] **Step 4: Run; they pass, and the whole suite passes.**
- [ ] **Step 5: Implement the same in `selfhost/`.** Real paths through `fs.full_path`; each `Same`/`Beside` question still goes to `inputs`.
- [ ] **Step 6: Run `sh selfhost/check.sh` and `sh selfhost/bootstrap.sh`.**
- [ ] **Step 7: SPEC.md section 18 "Modules", commit, push, PR.**

## PR 2: dependencies of dependencies

### Task 2: Versions

**Files:** Create `src/versions.ml`, `selfhost/versions.lmn`. Modify `src/registry.ml`, `selfhost/registry.lmn` to compare with them. Test: `test/test_limen.ml`, `test "..."` blocks in `selfhost/versions.lmn`.

**Interfaces (Limen; OCaml the same names):**
- `parse(tag: Str) -> Option[Version]`, `compare(a: Str, b: Str) -> Int` (tags; one that is no version comes before any that is), `compatible(asked: Str, got: Str) -> Bool`, `prerelease(tag: Str) -> Bool`, `repository(url: Str) -> Str` (host lowercased, then path; no scheme, user, `.git`, final `/`).

- [ ] **Step 1: Tests.** `v1.10.0 > v1.2.0`; `1.2 = v1.2.0`; `v1.0.0-rc.1 < v1.0.0`; `rc.2 < rc.10`; `v1.2.0` accepts `v1.9.0`, not `v2.0.0` nor `v1.1.0`; `v0.3.0` accepts `v0.3.4`, not `v0.4.0`; `stable` accepts only `stable`; `git@H:me/x.git`, `ssh://git@h/me/x` and `https://h/me/x/` are one repository.
- [ ] **Step 2 to 4: fail, implement in both, pass, commit.**

### Task 3: Manifests

**Files:** `src/package.ml`, `selfhost/package.lmn`.

**Interfaces:**
- `Package.t` gains `unlisted : (string * string list * Span.t) list`, the `[caps]` table.
- `parse_package file src` reads a dependency's limen.toml: name and `[dependencies]` only, other tables skipped, `[embed]` E0321 as now, syntax errors E0321 at their place.

- [ ] **Step 1: Tests.** `[caps] x = ["net"]` parses; `["foreign"]`, an unknown capability, a name also in `[dependencies]`, and one listed twice are E0321. A package's limen.toml with `[future] x = "y"` parses; one with `color = { tag = 1` is E0321 in that file.
- [ ] **Step 2 to 4: fail, implement in both, pass, commit.**

### Task 4: Choosing and locking

**Files:** `src/package.ml` (`resolve`), `selfhost/gitdeps.lmn` (`resolve`), `src/modules.ml` and `selfhost/loader.lmn` (who may use what), `src/lsp.ml`, `src/mcp.ml`, `src/diag.ml`, `selfhost/explain.lmn`, `selfhost/stamp.lmn`.

**Interfaces:**
- `Package.t.packages : package list`, each `{ name; dir; version; source; caps; span; listed; brought_by : (string * string) list; declares : string list }`, program's order then by name. `brought_by` is who asks and what they ask for; `span` is the program's line that leads there.
- `Modules.load ~deps` takes every package's (name, dir); new `~declares` gives each package's names and `""`'s.

- [ ] **Step 1: Tests (`pkgs-*`, file:// repositories):** three levels deep runs; the higher of two versions wins; a raised version that no longer asks for a package drops it; E0325 for incompatible versions, two repositories, two commits, with every chain in the notes; the program's `commit` and `path` decide for all; E0326 for a circle; a `path` outside a git package and a `file://` asked for by one that is not are E0321; `use` of an unlisted package from the program is E0401 with the note; W0005; old lock byte-identical; lock with unlisted lines written by build and not by check; lock kept when still right with the old commits gone from the cache; a package that changed repository is E0323; offline with an empty cache is E0322 and runs no git (`PATH` empty).
- [ ] **Step 2 to 4: fail, implement in both, pass, commit.**
- [ ] **Step 5: The same cases through `check.sh`'s git section, comparing output and limen.lock.**

### Task 5: Capabilities, `caps`, `add`, `index entry`

**Files:** `src/package.ml` (`enforce`, `check_foreign_lock`), `selfhost/caps.lmn`, `bin/main.ml`, `selfhost/limen.lmn`, `src/registry.ml`, `selfhost/registry.lmn`.

- [ ] **Step 1: Tests.** An unlisted package taking Net with no line is E0320 with the note `[caps] NAME = ["net"]`, naming who brings it; with the line it builds; its private modules count as its own; the same for `[trust]`, E0324 and `foreign=LIB`; a stale name in `[caps]` or `[trust]` is E0321; a dependency's own `caps`, `[trust]` and `[grants]` grant nothing. `limen caps` and `--json` list packages. `limen add` writes `[caps]` lines and prints what it brings, never `[trust]`; a failed add writes nothing. An index with an unknown field is read. `index entry` refuses an outside `path` and a W0005.
- [ ] **Step 2 to 4: fail, implement in both, pass, commit.**

### Task 6: SPEC.md (9, 15, 17, 18), ROADMAP.md, the four gates, PR

## PR 3: the commands

### Task 7: `limen update`, `limen remove`, `limen deps`

**Files:** Create `selfhost/pkgcmds.lmn`. Modify `selfhost/limen.lmn`, `bin/main.ml` (usage text), `selfhost/check.sh`, `test/test_limen.ml`, SPEC.md section 17 and 18, ROADMAP.md.

- [ ] **Step 1: Tests on local repositories.** `update` takes the newest compatible tag, skips a pre-release and names a newer incompatible one; `update NAME@VERSION` crosses; a new capability is printed and not written; `commit` and `path` lines are left; an unlisted NAME becomes listed with its `[caps]`; limen.toml keeps its comments. `remove` takes the line, and the `[trust]`, `[caps]` and lock lines nothing needs; still brought by another says so. `deps` and `deps NAME` print the tree and the chains. A failed command changes no file.
- [ ] **Step 2 to 4: fail, implement, pass, the four gates, PR.**
