# Kubeconfig Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development. Steps use checkbox (`- [ ]`) syntax.

**Goal:** `kube.from_config` and `kube.from_config_exec` build a `kube.Client` from a kubeconfig.

**Architecture:** All in `src/std/kube.lmn` (a std module both compilers embed and both backends run), reading the file with `yaml.decode` into private structs with field keys, building the `Net` with `only`, `trusting` and `presenting`.

**Tech Stack:** Limen std library, OCaml test harness.

**Spec:** `docs/superpowers/specs/2026-11-29-kubeconfig-design.md`

## Global Constraints

- Branch `kubeconfig`, worktree `/Users/alfonso/Github/Personal/limen-kubeconfig`.
- Per task: `dune build`, the focused tests (`LIMEN_TEST_ONLY=kube dune exec ./test/test_limen.exe`), and if a compiler file changes, build the self-hosted compiler. The full suite, `selfhost/check.sh`, the bootstrap and the kind test run once at the end (Task 3).
- Commit messages plain, no Co-Authored-By, no "Generated with", no attribution. British spelling, no em dashes, no emojis. Never push.
- Error texts exactly as the spec gives them, prefixed `kube: `.
- SPEC.md (the kube module's section) and the module's header comment describe both functions.

## Review Focus

1. A kubeconfig with Windows line ends or a BOM: read the same.
2. A server written `https://[::1]:6443`: the `Net` is narrowed to `[::1]:6443`.
3. Two contexts naming the same cluster with different users: the chosen context's user is used.
4. An exec plugin whose credential has no expiry: run once, then again only after a 401.
5. A client certificate given as data and the key as a file (mixed forms): accepted, each read its own way.

---

### Task 1: `kube.from_config` (certificates and tokens)

**Files:** `src/std/kube.lmn`, `SPEC.md` (kube section), `test/test_limen.ml` (beside the existing kube tests).

- [ ] **Step 1: Tests** (both backends, a temp directory granted as `Fs`, kubeconfigs written by the test; the client is only built, plus `namespace()` and an assertion on what it would reach, using whatever the existing kube tests use to inspect a `Client` or a local server): `kube-config-inline` (CA, client cert and key as base64 data; a CA and certificate made the way the existing TLS tests make theirs), `kube-config-files` (relative file forms), `kube-config-token`, `kube-config-token-file`, `kube-config-context` (a non-current context chosen by name; namespace from it; "default" without one), `kube-config-refusals` (absolute path, insecure-skip-tls-verify, auth-provider, exec without Exec, missing context, http server; each its exact message), plus the five Review Focus cases. If the suite has a local HTTPS server helper, add one end-to-end test that lists a path through a client built from a kubeconfig.
- [ ] **Step 2:** Implement `from_config` per the spec.
- [ ] **Step 3:** Run the focused tests; commit `kube: a client from a kubeconfig`.

### Task 2: `kube.from_config_exec` (exec plugins)

**Files:** `src/std/kube.lmn` (the `Client` gains the exec fields; `send` and `current_token` run the plugin when needed), `SPEC.md`, `test/test_limen.ml`.

- [ ] **Step 1: Tests:** a plugin played by a shell script in the temp grant, granted through `Exec` (`exec=sh` or the script itself, as other Exec tests do), printing an ExecCredential: `kube-exec-token` (token used), `kube-exec-expiry` (expired credential runs the plugin again before the next request; count runs through a file the script appends to), `kube-exec-fail` (non-zero exit: the error names the command and stderr's first line), `kube-exec-bad-json`, `kube-exec-env-refused`, `kube-exec-cert` (status.clientCertificateData/clientKeyData presented). A 401 retry test if a local HTTPS server helper exists.
- [ ] **Step 2:** Implement per the spec.
- [ ] **Step 3:** Run the focused tests; commit `kube: exec plugins in a kubeconfig`.

### Task 3: kind, docs, full pass

- [ ] **Step 1:** `test/integration/kind.sh`: after the in-cluster run, run `examples/site_operator.lmn` (or a short list program) from the host with `kind get kubeconfig --name limen-kind` written to a temp grant, through `from_config`, and check it lists the site. `examples/site_operator.lmn` takes a `--kubeconfig`-style choice if that is small (read its argument handling first), otherwise a separate small example `examples/kube_list.lmn`.
- [ ] **Step 2:** ROADMAP.md: the kubeconfig item done. The book's chapter 14 kube paragraph (`../limen-book/tools/chapters/ch14-the-world.md`, commit there, never push) gains two sentences on `from_config`.
- [ ] **Step 3:** Full pass: `dune build && dune exec ./test/test_limen.exe && sh selfhost/check.sh && sh selfhost/bootstrap.sh`, and `sh test/integration/kind.sh`.
- [ ] **Step 4:** Commit `kube: from a kubeconfig outside the cluster, in the kind test and the roadmap`.
