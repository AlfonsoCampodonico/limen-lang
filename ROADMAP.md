# Roadmap

Where Limen goes from 0.3.3 to 1.0, one release at a time. Each release has
one goal and a test for when it's done; the items under it are what stands
between here and that test. There are no dates: this is a one-person
project, and the order matters more than the calendar.

The short version: a Limen server is safe to run on the internet, and the
language is less tedious to write, pleasant to debug and hardened. Left
before the promise not to break it: what is listed first below.

This file is the plan. The design doc keeps the reasons and the history of
what was done; its older lists of what was missing point here.

Updated 2027-01-01, after 0.9.32.

## What is next

Chosen on 2026-12-30 and 2027-01-01. The goal it is ranked by: the best
language for web, Kubernetes and small APIs. The sections after this one
keep what was done and why, release by release.

### Under way

The language, the library and the tools:

- Distinct types that need no range (`type UserId = Int` is an alias today).

### Waiting

- `limen-lang` on npm, with its Vite plugin, and the VS Code extension on
  the Marketplace: built, to be published.
- Operators and `limen deploy` run on a real EKS or GKE cluster.
- Sign-in with Google, GitHub and OpenID Connect, and sending mail.

### Before 1.0

- The outside security review of the sandbox and the capability checks.
- One commit with every test passing on Linux x86-64, Linux arm64 and macOS.

What the promise of 1.0 leaves out is decided: `quic`, `--quick` and
microcontrollers (SPEC.md section 20). `ui` is in it on macOS and Linux, and
out on iOS.

### Later

- For programs that are a virtual machine's kernel (`--target vm-x86_64`):
  arm64 and IPv6.
- Windows.
- Android, and builds for a real iPhone.

### Done since 2026-12-30

- After 0.9.34: `pubsub`, topics that any part of a program publishes on and
  listens to, joined between copies of it over Postgres or a broker.
- After 0.9.32: a client for NATS and JetStream (`nats`), and one for Kafka
  (`kafka`), which shares a topic with a group's other consumers, Java's and
  Go's among them.
- After 0.9.32: SQL checked against the database's tables when the program
  builds (`[sql]` in limen.toml), TOML read in one pass, into structs more
  than twice as fast, children added to a supervisor while it runs,
  `limen audit`, which finds packages with known security problems,
  requests to an API that are carried out once however often they are sent
  (`once` in `api`, and `idempotency`), an `http` client that asks a
  failing server again and leaves one alone that keeps failing
  (`http.guard`), and contracts proven when the program builds (`@proven`,
  `limen check --prove`), which a release build then does not check.
  A Kubernetes operator builds again in 0.2 to 0.5 s after most edits, where
  it took 1.6 to 3 s. `xs.par_map(f)` is a `map` on every core, and tests can
  try every order of their tasks (`for all orders`).
- After 0.9.32 too: `todo()` for code still to be written. The program builds,
  and a warning says what type goes there.
- After 0.9.32, for operators: a CustomResourceDefinition written from its
  Limen types (`limen gen app.lmn -o crd.yaml`).
- After 0.9.32: unions, `Card | Transfer` and `Int | Str`: what error sets
  were, for any struct, enum, number, `Bool`, `Str` or `Bytes`. And variants
  that fix a type, `Num(Int) -> Expr[Int]` (GADTs). And effects: a function
  asks (`effect Confirm`), and whoever called it answers or stops the work
  (`handle`, `stop`).
- 0.9.31 and 0.9.32: folders, rate limits and zstd in `http`, compressed
  WebSockets, jobs on a schedule, a page of `workflow` runs, Postgres `COPY`,
  `LISTEN` and `NOTIFY`, limits in API descriptions, React and Vue helpers,
  gRPC health checks, reflection, gzip and load balancing, `kube` into pods,
  Helm charts from `limen deploy`, `[modules]` limits for a program's own
  modules, proxies, programs that are a virtual machine's kernel, and faster
  builds after an edit to a type.
- On main, for the next release: more lazy methods on `Iter` (`skip`,
  `flat_map`, `chunks`, ...), and the ones that read it to an answer (`fold`,
  `find`, `group_by`, ...).
- `edit`, `image`, `mcp`, `pdf`, `solid` and `workflow` through `limen add`.
- A GitHub action that installs Limen (`actions/setup`).

## 0.4: a server you can leave running (done, 0.4.0)

A Limen web service, exposed to the internet, that stays up and keeps its
memory flat. `examples/todo_api.lmn`, run natively: 500 slowloris clients
each got 408 at 10 s while normal requests answered in under 8 ms, and 11.5
hours of load (136 million requests, no errors) held the server at 4 MB. The
run was meant to be 24 hours; the machine restarted first. Deployed on Cloud
it served the API, and Cloud's proxy dropped slow clients at 15 s without
slowing anyone else.

What made it: HTTP server time limits (`http.server(clock)`), each SQL
statement as one blocking call, finished tasks freed at once so
`serve_forever` stays flat, `json.Int`, fuzzers for the HTTP server and JSON,
and CI on x86-64 and arm64 Linux and on macOS.

## 0.5: less to write (done, 0.5.0)

The things newcomers hit in their first hour.

- Converting a struct to and from JSON and SQL rows without writing every
  field by hand: `json.encode(x)` and `json.decode(s)` (shipped early in
  0.4.0), and `db.all(text, params)`, `db.one(text, params)`,
  `sql.decode(row)` and `sql.values(x)`. The compiler writes the
  conversion for each type they are used with.
- Closure parameter types inferred inside a list or tuple literal, so
  `[("GET /", |r, p| ...)]` checks where the type is known.
- Hex and binary literals (`0xff`, `0b1010`) and a `\u{...}` string escape.
- Default parameter values, constants only: `fn join(xs: List[Str], sep:
  Str = ", ")`. The standard library uses them where callers passed the
  same thing every time (`db.exec("CREATE TABLE ...")`).
- Struct patterns in `let` and `for`: `for Todo { id, title, .. } in todos`.

`todo_api.lmn` went from 394 lines in 0.4.0 to 351, with no JSON or row
code written by hand.

## 0.6: debugging

Build speed is done. The runtime is compiled once and cached, with its
declarations precompiled; a program's C is cut into pieces that compile in
parallel; development builds (`limen build --dev`, `limen run --native`,
`limen test --native`) skip optimisation. Hello world builds in 0.05 s and
`todo_api.lmn` in 0.65 s optimised (it took 4 s), 0.2 s with `--dev`.

- `#line` directives in the generated C, so lldb, gdb, the sanitizers and
  crash traces point at Limen lines. Done: development builds mark every
  Limen statement and compile with `-g`; under lldb a crash in C called
  from Limen shows the Limen calls that led to it. Variables are named
  after their Limen names in the C (`total_15`), so a debugger shows them.
- Incremental checking for the language server. Done in part: diagnostics
  go out before the reference index is built (on demand now), of edits
  that arrive faster than a check only the newest is checked, files whose
  text didn't change aren't parsed again, and a change rechecks the other
  open files that use it. A change checked the whole program: 68 ms
  for the self-hosted compiler (85 ms before the parse cache), 10 ms for
  `todo_api.lmn`. Since 1.x a change checks again only the function bodies
  of the modules that changed (see incremental checking under 1.x).
- A profiler and test coverage. Done: `limen build --profile` (own CPU
  time and calls per function, sampled) and `limen test --coverage`.
  A running server says where its CPU time and memory go and which tasks
  are stuck with the std module `inspect`, which `go tool pprof` reads.

Done when a crash in a native build shows the Limen line that caused it
(it does, in a development build).

## 0.7: streams and the libraries people ask for

- Lazy sequences, so a large file goes through a pipeline line by line
  instead of being read whole. Decided: folds, as `http.request_fold`
  already does, since Limen has neither mutable iterators nor generators
  and a fold needs neither. Done: `fs.read_at` and the `stream` module.
- Streaming decompression. Done: `compress.fold_gunzip` and
  `stream.fold_gzip_lines`.
- A Postgres client. Done early, with Redis: `postgres` and `redis` in
  the standard library, written in Limen, with pools and TLS (Postgres
  through `Conn.start_tls`, verified by default).
- WebSockets. Done: the `websocket` module, server and client.
- Encryption and public-key signatures beyond TLS. Done: the `crypto`
  module, ChaCha20-Poly1305, Ed25519 and X25519 on OpenSSL, with no
  algorithm to choose.
- Sign-in tokens for APIs. Done: the `jwt` module signs JSON Web Tokens
  and checks them, a provider's against the keys it publishes too.
- Integer types besides `Int` outside FFI (bytes, `u32`) and a character
  type with Unicode beyond `chars()` (case folding, normalisation). Done:
  `UInt8` to `UInt64`, wrapping, never mixed with `Int`. Decided: no
  character type; a character stays a one-character `Str` and its number
  an `Int`, and the `unicode` module (Unicode 17.0) folds case, maps it in
  full and normalises to NFC and NFD. A long `match` on integer literals
  now compiles to a C `switch`, which its tables needed.
- C callbacks that C can keep and call later, for libraries that call back
  on their own schedule. Done: `Kept[fn(...)]`, whose argument is a
  channel. Each call from C, from any thread, sends its arguments on it
  without waiting, so no Limen code runs on C's threads.

Done when a program can read a gzipped log larger than memory, line by
line, and write rows to Postgres.

## 0.8: hardening, and the breaking decisions (done, 0.8.0, without the outside review)

The items marked done below shipped early, in 0.7.3 and 0.7.4.

Everything that would break programs has to be decided before 1.0, so it
happens here.

- The design questions, decided: Limen never gets references that can be
  stored; functions in fields (done, shipped early in 0.7.3; E0304 is no longer
  reported); a group
  keeps its list of results, so a group that runs for ever uses tasks that
  return nothing and a channel (documented).
- One definition of each built-in. Each is written twice, in the
  interpreter and the C runtime, and only the tests keep them in step: the
  NUL-path difference came from this (done: the built-ins whose answer
  depends on bytes, Unicode, parsing, float formatting, scalar order, random
  numbers or a panic message are written once, in `src/runtime/limen_core.h`,
  and called by both backends; the rest are checked against each other on
  every test run by generated programs, `LIMEN_CROSSCHECK_SEED` for more
  inputs. Behaviour changes for the release notes: natively `"\r".lines()` is
  `[]` and `"a\n\r".lines()` is `["a"]`, as SPEC.md says; in the interpreter
  `UInt64.to_float()` rounds once, so 2^63 + 1025 gives
  9223372036854777856).
- Bound authority through bounds of bounds, not just an interface's own
  methods (done: the `dyn` interfaces a bound's methods take or return are
  followed to any depth, outermost first, each interface entered once
  whatever its arguments, and `limen caps` and E0320 name the path,
  `Outer.get, Inner.give`).
- `share`, `==`, printing and dropping `dyn` values without recursion, so a
  deep value can't overflow a task's stack (done: each recurses a few dozen
  levels and keeps the rest on a work stack, natively; the interpreter's
  printing no longer takes quadratic time on a deep value).
- The same for the walks still left recursive: ordering (`<`, `sort`) and
  hashing a deep map key, natively and in the interpreter, and a check of
  `json.encode` on a deep value (done: natively ordering and hashing keep the
  rest on a work stack as `==` does, with the same answers and hashes; `json.stringify`
  writes a couple of dozen levels by recursion and the rest with a list, and
  no longer takes quadratic time on a deep value; the conversions `json.encode` and `json.decode`
  write for a type that holds itself encode in pieces left for later and
  decode a step at a time, so they no longer recurse once per level).
- The JSON edges: a lone `\ud800`, duplicate keys, a nesting limit, numbers
  over 400 characters (done: each is a parse error, and the parser reads
  nesting without recursion, so it can't overflow a task's stack).
- Fuzz the lexer, parser, checker and the rest of the runtime (done:
  `fuzz/front` runs mutated programs through both compilers' front ends,
  and `fuzz/formats.lmn`, `regexes.lmn`, `inflate.lmn` and `ws/frames.lmn`
  the readers of URLs, CSV, base64, hex, UUIDs, times, Unicode, regexes,
  gzip, TZif and WebSocket frames; what they found is fixed, and
  expressions, types and patterns now nest at most 256 deep, E0010, and
  a chain of operators, calls or `else if`s has at most 50,000 links,
  E0011).
- `full_path` hands SQLite a path string that another process with write
  access to the granted directory could race with a symlink swap after the
  check. The OS sandbox (Landlock, the macOS profile) refuses what such a
  swap would reach (decided: SQLite already refuses links in place of its
  side files and a moved database; the one case left needs write access
  outside the grant, which the OS sandbox refuses, so no VFS).
- An outside security review of the sandbox and the capability checks.
  Two reviews in two days found ten holes, so there are more. Not done: 0.8.0
  shipped without it, and it moves to 0.9.

Done when the review's findings are fixed and nothing on the list of
breaking changes is still open.

## `mut` parameters (done, in 0.8)

A function changes its caller's value through a `mut` parameter, without a
stored reference: `fn roll(mut seed: Int) -> Int` is called `roll(mut seed)`,
and a `mut self` method is called `buf.add(1)`, as `push` is. The argument is
a place whose root is `mut`, of exactly the parameter's type, and a `mut`
parameter takes no default. Three new errors: E0213 when an argument's `mut`
does not match its parameter (with a fix), E0214 when the `mut` places of one
call overlap or another argument changes one of them, and E0215 when a
function with a `mut` parameter is used as a value. Both compilers check it,
and both backends run it: the interpreter passes the caller's variable, or
a cell it writes back to a field or element however the call ends, and the C
backend a pointer to the caller's place, so a value held once is still
changed in place. Limen still never gets references that can be stored:
storing, returning, capturing or sending a `mut` parameter takes a copy.

Since then (done, unreleased) a parameter can be `mut` wherever one is
declared: interface methods, `mut self` included, so bounded and `dyn` values
change in place (a shared `dyn` is copied first); closures, `|mut a: Acc|`;
function types, `fn(mut Acc, Int)`, so a function with `mut` parameters is a
value and E0215 is left only for `mut self` method values; and foreign
functions, whose `mut` parameter crosses to C as `T *` that C reads and may
write.

The self-hosted compiler threads its state through `mut` parameters, the
proof that they are enough: the statements that take a result and a state
back out of a tuple, `let (x, st) = f(st, ...)`, went from 738 to 62 across
the checker, the lowering, renaming, numbering, ownership, C generation and
the loader. The parser and lexer keep threading their state by design.

## Kubernetes without a proxy (done, 0.8.5)

`examples/site_operator.lmn` is a working operator. It reached the API
server through `kubectl proxy`, which holds the credentials; now it runs in
a pod with a grant for the API server and nothing else, and outside one from
a kubeconfig with a grant for its directory and the server, and `limen caps`
shows that it can reach nothing more.

- A `yaml` module, reading and writing the YAML that manifests are written
  in, with `yaml.encode` and `yaml.decode` written by the compiler as
  `json`'s are (done).
  - A kubeconfig's hyphenated keys (`current-context`,
    `certificate-authority-data`) decode into struct fields with field
    keys, `current_context: Str @key("current-context")` (done, 0.8.4), so
    kubeconfig support is no longer blocked on them.
- TLS with a custom CA and client certificates (done): `Net.trusting(ca)`
  and `Net.presenting(cert, key)`.
- In-cluster authentication (done): the `kube` module reads the pod's
  service-account token and CA certificate through a granted `Fs`, and
  `examples/site_operator.lmn` runs in a kind cluster with no proxy
  (`test/integration/kind.sh`).
- The kubeconfig outside a cluster (done): `kube.from_config(fs, path,
  context, net)` reads it through a granted `Fs`, with its certificate
  authority, client certificate and token, and the kind test lists the
  sites from the host with it (`examples/kube_list.lmn`). A user whose
  token comes from an exec plugin needs `kube.from_config_exec`, which
  takes an `Exec` and a `Clock` and gives a `kube.ExecClient`, its own
  type, so a dependency handed a `Client` needs no `Exec`.
- Breaking (0.8.5): kube clients are `mut`. `Client`'s request methods take `mut
  self` (`let mut k = kube.in_cluster(...)?`), so a rotated service-account
  token is kept in the client instead of read again for every request.
  `kube.from_config_exec` gives a `kube.ExecClient` with the same `mut`
  methods, which keeps the exec plugin's fresh credential until it expires
  or a 401 comes; it holds the `Exec` and `Clock`, so a `Client` does not.
- A kubeconfig's `tokenFile` is read again when its modified time moves
  on and after a 401, as projected tokens rotate (done).
- `create`, which refuses a name that is taken, and `delete` with a uid,
  which refuses an object made since (done). The
  [sandbox operator](https://github.com/AlfonsoCampodonico/limen-sandbox-operator)
  uses both.

Done: `site_operator.lmn` runs as a Deployment with one grant for the API
server and no proxy (`test/integration/kind.sh`), and from the host with a
kubeconfig.

## Kubernetes, next

- Typed Kubernetes objects. Done: the `k8s` package ([limen-k8s](https://github.com/AlfonsoCampodonico/limen-k8s), a git
  dependency, with a copy in `packages/k8s` for the tests here) holds every core/v1, apps/v1,
  batch/v1, networking.k8s.io/v1, rbac.authorization.k8s.io/v1,
  apiextensions.k8s.io/v1, policy/v1, autoscaling/v2, certificates.k8s.io/v1,
  coordination.k8s.io/v1, node.k8s.io/v1, scheduling.k8s.io/v1,
  discovery.k8s.io/v1, admissionregistration.k8s.io/v1 and storage.k8s.io/v1
  type of Kubernetes v1.36.0, generated from
  the OpenAPI v3 description, with a constructor per type and `path()` per
  kind; `json.encode` leaves out `None` fields and `json.to_value` and
  `json.from_value` take them to and from `kube.Client`.
  `examples/site_operator.lmn` builds its ConfigMap, Deployment and Service
  with them. `intOrString` is a typed `k8s.IntOrString`, converted through its
  `@encode` and `@decode` functions (section 19 of SPEC.md). `yaml.encode`
  of an object is the manifest a person would write: no `null` for the
  fields left out, the API's names, an int-or-string as the int or the
  string (`test/k8s/use.lmn` encodes a Deployment and reads it back).
  Where two groups have a type of one name, the one the package had first
  keeps it and the other has its group in front (`DiscoveryEndpointPort`,
  `AdmissionServiceReference`, `AdmissionWebhookClientConfig`,
  `StorageTokenRequest`); the generator stops on a new clash until it is
  given a name.
- gRPC, for the APIs that speak it. Protobuf is done: `@field(n)` on struct
  fields and enum variants, and `protobuf.encode` and `protobuf.decode`
  written by the compiler, with every proto3 scalar and `oneof` (section 19 of SPEC.md). HTTP/2 is done: ALPN on
  TLS connections (`Net.offering`, `Listen.offering`, `Conn.protocol`), the
  `hpack` module, and the `http2` client, over TLS or h2c, with flow
  control, trailers and many concurrent streams on one connection, and its server, with
  limits, and handlers that read and write as they go. The
  gRPC client is done: the `grpc` module's unary calls, `c.call` and
  `c.call_within`, written by the compiler for each pair of message types,
  with status and message from the trailers and deadlines through `Clock`.
  Streaming calls and a server are done: `c.open` streams messages either
  way or both, on `http2`'s `Exchange`, and `grpc.serve_forever` serves a
  list of methods, unary or streaming. Typed streams are done: a
  `Stream`'s and a `ServerCall`'s `send_message` and `recv_message`,
  written by the compiler for each message type as `call` is, beside the
  bytes `send` and `recv`. What a cluster asks of it is done: `grpc.health`
  for probes and balancers, `grpc.reflection` for `grpcurl`, from the
  message types themselves, gzip both ways, and `grpc.balance`, a client
  over every address of a headless Service.
- Leader election, so an operator can run as several replicas and only one
  acts. Done: `kube.lease` and `k.lead`, which make, renew or take over a
  coordination.k8s.io/v1 Lease with `replace`, a `PUT` carrying the
  version read (a 409 when another replica wrote first), judging the
  holder's time on the caller's clock as client-go does, and `k.step_down`,
  which gives it up on the way out. `examples/site_operator.lmn` runs as two
  replicas (`examples/k8s/operator.yaml`, a Role for the one Lease), the
  leader renewing every 2 s and exiting after 10 s without a renewal, and
  `test/integration/kind.sh` checks that one leads and the other takes over
  when it stops.
- Listing and watching (done): `k.list_all`, a list read page by page
  (`limit` and `continue`, read again when a token expires), and
  `k.follow` with a `kube.cursor`, which lists, watches from the list's
  version, resumes each watch from the last version seen and lists again
  only at a 410, keeping its place across errors, as client-go's reflector
  does. `examples/site_operator.lmn` follows its four collections with it
  instead of starting each watch again from now.
  `k.keep_following` goes on after an error, with a backoff and jitter, and
  is what the three operators among the examples use.
- Typed calls (done): `k.read`, `k.all`, `k.put`, `k.add`, `k.put_status`,
  `k.remove`, `k.hold` and `k.release` take a `kube.Collection[T]`, which the
  `k8s` package has for each kind and `limen gen` writes for a custom
  resource, in place of a path and `json.Value`. `k.put` with an owner leaves
  an object that belongs to someone else alone, and `k.send_keys` watches a
  collection for `kube.work`. The three operators among the examples use
  them.
- A whole operator in one call (done): `k.operate` waits to lead, follows the
  collections, hands the work to `sync` and stops in the right order. The
  site and Vitess operators use it; the database operator keeps an
  arrangement of its own, for its metrics. `operate` says when it leads, for
  a gauge, and takes a longest backoff.
- A shared cache (done): a watch that is `cached` keeps its objects in memory,
  and in `sync` the typed reads are answered from there, with what `sync` has
  written itself. `k.live()` asks the API server. Kept as JSON text, 10,000
  pods of 3 KB take 35 MB; listed as structs, a program that holds them
  all takes 118 MB (it was 380 MB), and one written in Go 112 MB. With
  `kube.index`, `k.all_by` finds objects by a field of one's own choice, and
  `kube.metadata(c)` reads, watches and keeps the metadata alone.
- Admission webhooks (done): `kube.check` and `kube.change`, answered by every
  replica of an operator, with a certificate it makes, shares and renews
  itself, or cert-manager's files. `kube.fake` asks them in tests. For it,
  `Listener.replace_certificate`. `kube.convert` converts between the versions
  of a kind, for a definition that serves several.
- Projects to start from (done): `limen new DIR --operator` writes an operator
  with its resource, permissions and image, and `limen new DIR --api` a JSON
  API over Postgres, also with what runs it in a cluster.
- `limen deploy` (done): the image and the YAML of a program from its grants,
  with a network policy and, for an operator, the role its calls need; `--push`,
  `--apply` and `--check`. `--helm` adds a Helm chart (done), whose values have
  what an installation changes and not what the program may do. The host rules
  for Cilium, GKE and EKS Auto Mode were checked against their definitions, not
  yet on such a cluster.
- A work queue (done): `kube.work` takes the keys of what changed on a
  channel and hands them to worker tasks, a burst as one call, a key to one
  worker at a time, with exponential backoff for `Retry` and a delay for
  `RequeueAfter`, as client-go's rate-limited queue and controller-runtime's
  `Reconcile` do. `examples/site_operator.lmn` syncs one site per call with
  two workers, instead of a pass over every site for each change. A sync
  that panics is reported on stderr and tried again, as one that fails is.

- A second operator, `examples/database_operator`, to find out what the
  first did not (done): it keeps Postgres databases, so it has a finalizer,
  Secrets and something outside the cluster to keep in step. Run in a k3s
  cluster with its pods killed, its network cut and its Postgres stopped, it
  showed that a `kube` request to an API server that no longer answers
  waited for good. A leader so cut off never stopped leading, and a watch
  never ended. Now `k.wait_to_lead` and `k.keep_leading` are the leader's
  loops, with deadlines, in place of the ones each operator wrote, and every
  TCP connection has keep-alive probes. Also new for it: `k.patch`, the
  finalizer functions, `postgres.literal` and `postgres.password_verifier`.
  A client keeps its TLS connections open between requests (`http.Client`).
- A third, `examples/vitess_operator` (done): it runs MySQL
  split over shards with Vitess, so it makes many kinds of objects, waits for
  one before the next, asks another program over gRPC (`grpc` and `protobuf`
  against vtctld), and starts servers again in an order of its own, each
  shard's primary last. Tried in a k3s cluster with rows being written while
  a primary was killed and while every server started again. It backs the
  shards up to an S3 bucket on a schedule, and fills an empty disk, or a
  whole new database, from there. It moves the rows to more or fewer shards
  while they are written. Open in it: a chosen moment between two backups,
  TLS inside the cluster, and more than one cell.
- An API gateway, `examples/gateway` (done): the Gateway API's HTTP and
  gRPC routes, with sign-in and rate limits, as a controller and the proxies
  it makes. It speaks HTTP/1.1 and HTTP/2 to clients and to services, and TLS
  to both. All 99 conformance tests of v1.7.1 for the features it has pass on
  k3s. For it `http` got requests and answers in pieces on both sides
  (`serve_calls`, `upstream`), which work over HTTP/2 too, and a listener
  several certificates. Open in it: ListenerSets.
- A collector of logs and metrics, `examples/node_collector` (done): one
  program on each node that reads the log files and the kernel's numbers and
  sends them as OTLP, without any access to the API server. It takes about
  10 MB. On nodes that hand out memory 2 MB at a time (transparent huge pages
  set to `always`, as on Debian) it took 40 MB until it was told not to use
  them (`MIMALLOC_ALLOW_THP=0`). The images `limen deploy` makes say so too.
- In a pod (done): `k.exec` runs a command and gives its output and exit code,
  `k.start` gives it while it runs, in a terminal if need be, and `k.connect`
  and `k.forward` reach a pod's port, all over WebSockets, with the role that
  `limen deploy` writes for them. `kube.fake` answers the commands of a test.
  Tried on k3s 1.34.
- A `net` grant for a Service in any namespace. Done: `net=*.svc:15999` is
  every name that ends in `.svc`, and `net=*:15001` one port of any host, for
  pods, which are reached by address. The Vitess operator has these in place of
  `net=*`. The OS sandbox holds TCP to the ports the grants name, as it did
  UDP. `net=10.42.0.0/16:15001` is one port of a range of addresses, IPv4 or
  IPv6.
- Done: an `ExecClient` has `wait_to_lead`, `keep_leading` and `operate` too,
  for a program outside the cluster that signs in as EKS's and GKE's
  kubeconfigs do. Its copies share what the exec plugin gave, so an
  operator's workers don't each run it, and a leader runs it ahead of time,
  so a slow plugin doesn't cost it the lease. `k.lend` hands out a plain
  `Client` whose login it keeps fresh, so one operator runs in a pod and from
  any kubeconfig, and its `sync` can start no program. Tried on k3s with
  the real `aws` and `gke-gcloud-auth-plugin`: the variables a kubeconfig
  sets for its plugin (`AWS_PROFILE`) are compared with the program's, and
  `folder` grants go with `exec`, for `~/.aws` and `~/.config/gcloud`.
- cert-manager (done): an operator with its certificates, renewed while it
  runs, and an object moved to a new version by a server-side apply, for
  which the API server has parts of objects converted.
  `test/integration/cluster.sh` tries all of it on any cluster, with writes
  in two versions during rolling restarts. Open: a run of it on EKS and GKE.

## 0.9: installing and sharing

- The outside security review of the sandbox and the capability checks,
  carried over from 0.8. It should look at what the macOS sandbox trusts from the
  environment: `TMPDIR`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, and the developer
  directory `DEVELOPER_DIR` or `xcode-select` names (an app bundle or a
  directory under `/Library/Developer`).
- A signed apt repository, so `apt upgrade` updates Limen. Done:
  `dev/release/apt.sh`, which `release.sh` runs, adds a release's `.deb`s
  to a GitHub Pages repository (limen-apt), keeps the newest five
  versions, writes its indexes (`apt_index.py`, no dpkg needed), signs
  them (InRelease, Release.gpg) with an Ed25519 key made by
  `dev/release/apt-key.sh`, and checks them against the key it publishes
  before pushing. The same key signs each release's `SHA256SUMS`
  (`SHA256SUMS.asc`). `dev/release/test-apt.sh` publishes made-up packages
  with a throwaway key, and on Linux has apt itself install from them and
  refuse a tampered index or another key; CI runs it. 0.9.2 to 0.9.4
  shipped through it, and the book's install script adds the repository
  on Debian and Ubuntu and installs from it instead of the `.deb`.
- Homebrew core.
- One release script (done, 0.8.12): `dev/release/release.sh VERSION`
  builds all three, writes `SHA256SUMS`, checks the macOS binary, publishes
  and bumps the formula. It updates the book too (`dev/release/book.sh`):
  the notes on its releases page, the home page's version, and the book
  rebuilt with the release's compiler, checked before anything is published
  and pushed after.
- A hosted package index as the default. Done: `limen search` and
  `limen add` use github.com/AlfonsoCampodonico/limen-index unless
  `LIMEN_INDEX` names another, and publishing a version is a pull request
  there with what `limen index entry` prints.
- Packages that are one directory of their repository. Done: `dir` after
  `git` in limen.toml, limen.lock and the index, so this repository's own
  (`packages/image`, `pdf`, `mcp`, `workflow`, `edit` and `solid`) install
  with `limen add` from the first release that has it, 0.9.31.
- Packages with dependencies of their own. Done: a program lists what it
  uses, and what its packages need comes with them, each package at one
  version, the latest anyone asks for (E0325 when that does not fit).
  Only the program grants: `[caps]` in its limen.toml for the packages it
  does not list. `limen update` takes newer versions and never grants,
  `limen remove` takes a package out, `limen deps` shows them as a tree.
  A package that uses one it does not list is E0401 (done; it was
  warning W0005 before 1.0).
- Saying when a new version of a package breaks the programs that use it.
  Done: `limen compat` compares a package with its last version by its
  types, and `limen index entry` warns when a version that `limen update`
  would take without asking breaks one (SPEC 18).
- Limits on what each module of a program's own may reach, as `caps` does
  for dependencies. Done: `[modules]` in limen.toml, `pricing = []`,
  `"handlers/*" = ["net"]` or `"*" = []` for every module with no line of
  its own (SPEC 18). `limen caps --diff` says when a line lets one take more.
- The self-hosted compiler as the only one, so building Limen needs only a
  C compiler. Done: `limen` builds from a C seed (`bootstrap/`), a release
  ships the compiler as one C file (`limen-VERSION.c.gz`), every command and
  the language server are in `selfhost/`, and the compiler written in OCaml
  that Limen began with is gone. `run` and `test` build natively, and
  `limen eval` interprets the IR where there is no C compiler.
- A playground and short videos beside the book. The playground is done
  (shipped early, in 0.8.1, at book.limen-lang.org/play): the self-hosted compiler builds to WebAssembly
  (`dev/wasm/build.sh`, about 1.6 MB gzipped) and runs in node and in a
  browser through one WASI shim (`dev/wasm/wasi.mjs`), with the native
  compiler's `check --json` and `caps --json`; `limen eval` runs a program
  by interpreting its IR, with the native build's output, panics and
  exit status, or refuses it (tasks, channels, select, C, and the Net,
  Fs, Listen, Env, Exec and Foreign capabilities); `dev/release/wasm.sh`
  writes the two files a release adds. `eval` is only in the self-hosted
  compiler: the one deliberate exception to every change going into both
  compilers. The book's `/play` page runs it in a worker. The
  videos are six, drawn from the book's own examples (`make videos` there).

Done when someone can install Limen, add a package and publish their own
without reading anything but the book.

## 1.0

A stability promise: code that builds on 1.0 builds on every 1.x, what
counts as breaking, and how editions or deprecations work after it. The
book and SPEC.md describe 1.0 exactly.

- Attributes (done): `@key`, `@deprecated`, `@encode`, `@decode` and `@field(n)`; `as "key"` removed (done): it is E0130, with a fix, and `limen fmt --write` rewrites it.
- Private struct fields (done): a field is private to the file that
  declares its struct unless it is written `pub`, and a `..` at the end of
  a struct or an enum says it may gain more, so that other modules leave
  room. Breaking: a `pub struct`'s fields were all visible. `limen check`
  gives each use a fix that marks the field (`limen fmt --pub-fields`,
  which marked them all, is gone, done for 1.0). The standard library keeps
  private what a program should not depend on, and its requests, responses
  and levels may grow. SPEC.md 18 lists which changes to a `pub` type
  break the code that uses it, for this promise.
- Overflow (done): `+`, `-` and `*` on any integer type panic when the
  result does not fit, in release builds too, and `+%`, `-%` and `*%` wrap,
  for hashes and the like. Decided before 1.0 because programs could come to
  depend on wrapping. Measured on 56 benchmarks: about 4% slower with clang,
  2.5% with gcc; tight integer loops lose more (`fib` 1.9x, `collatz` 1.6x).
- Signed integer types (done): `Int8`, `Int16` and `Int32` beside the
  `UInt` types, wrapping as two's complement and never mixed with `Int`,
  with `Int64` another name for `Int`. json, yaml, sql and protobuf convert
  every fixed-size integer type, refusing a number out of range. Breaking:
  `Int32` in a foreign block is the real type now, not an `Int` checked
  for range when it crosses, so a call passes `n.to_int32()` and a result
  is converted with `.to_int()`; the standard library's declarations
  changed with it.
- Byte buffers that change in place (done): `Bytes` keeps its value
  semantics and changes a `mut` place in place, copying only when shared:
  `b[i] = x`, `push`, `push_all`, `truncate`, `clear`, `reserve`,
  `bytes_of(x, n)`, and fixed-size reads and writes (`u32_be`,
  `put_i16_le` and the rest). A foreign `mut b: Bytes` is a `void *` C
  writes into. hex, base64, uuid, hash, compress, websocket, postgres and
  redis build their bytes this way instead of through `List[Int]`.
- The stability promise and editions (written): SPEC.md section 20 and
  the book's appendix E say what 1.x keeps (the language, the standard
  library, capabilities, limen.toml and limen.lock, diagnostic codes, the
  commands and their `--json`, foreign blocks), what it does not (message
  wording, new warnings, the emitted C, performance, `limen eval`), its
  two exceptions (soundness and security fixes), how long a deprecation
  lasts, and what an edition may and may not change. The compiler reads
  `edition = "2027"` in limen.toml, 1.0's and the default, a package's
  own and a dependency's, and refuses a later one (E0327). A package's
  `limen = "1.2"` names the oldest release it builds with, and an older
  compiler refuses it (E0327); `limen --version` prints the release, which
  selfhost/release.lmn holds and release.sh checks against the tag. The
  built-in methods a release adds go in that file's table, so a file's own
  method of that name hides a newer one (W0006) instead of clashing
  (E0106). Left: `limen fmt --edition`, once there is a second edition to
  move to.

The syntax and the meaning of types are fixed by the promise, so these are
decided, and built, before it, though none breaks a program written today:

- Range and refinement types (done):
  `type Port = Int where 1..=65535` is a type of its own, a literal is
  checked at compile time (E0140), any other value through
  `Port.from(n) -> Result[Port, Str]`, and `json`, `yaml` and `toml`
  check what they decode. A failed check is an error value, never a
  panic; the checker does not reason about arithmetic or narrow after an
  `if` (SPEC.md section 4). A refined type has methods of its own, a
  struct holding one has a shape, and a literal inside a constructor
  (`Some(80)` as an `Option[Port]`) is checked too. A `Str` can be
  refined by a pattern of the `regex` module, `Str where matches "..."`,
  checked as literals are. `Port.from` is a value too, so a flag is
  checked by `p.int_as("port", Port.from)`, and the standard library
  takes refined types where a range was checked at run time:
  `compress.Level`, `url.Port`, and the sizes of pools, buffers, chunks
  and worker groups. `limen gen` writes a schema's `pattern` as one, beside
  its ranges and lengths.
- Distinct types (done): `type UserId = distinct Int` is a type that does not
  mix with `Int` or with another made from it, where a refined type goes
  wherever its base does. `UserId.from(n)` makes one and `id.value()` gives
  the number; literals, printing, comparing, map keys, JSON and `sql"..."`
  values need neither (SPEC.md section 4). Not built: type parameters
  (`type Id[T] = distinct Int`), and a distinct type's methods satisfying an
  interface.
- Units of measure (done): `Int[ms]`, `Float[MB/s]`,
  `5ms`, and `unit cpu = 1000 mcpu` for a program's own. Two units do not
  mix, `t.to(s)` converts, and the value is the plain number at run time
  (SPEC.md section 4). The standard library's times take them, before 1.0
  because it changes signatures: `clock.sleep(5000)` is now
  `clock.sleep(5s)`, and `limen check` offers the fix. Later: functions generic
  over a unit, and units on `BigInt` and `Decimal`.
- Formatting inside interpolation (done): `"{total:.2}"`, `"{n:>8}"`,
  `"{id:x}"`, `"{n:,}"`, `"{r:.1%}"`, checked against the value's type at
  compile time (E0150). In 1.0 because it fixes what `:` means inside a
  string's braces. A width or a precision can be code, `"{name:<{w}}"`,
  and `"{x:.3e}"` writes an exponent.
- Tagged strings (done): a string literal handed to a function in pieces,
  the text apart from the values, as JavaScript's tagged templates do, so
  `sql"select * from users where id = {id}"` makes a statement with a
  parameter and `html"<p>{name}</p>"` escapes `name` (the new `html`
  module). The `sql` functions take only a `sql.Query`, from a tagged
  string or from `sql.raw(text, params)` for SQL built at run time, so
  injection cannot be written by accident. `postgres` does the same with
  `postgres"..."` and `postgres.raw`.

## Less to write, and what a service needs

What Go, Rust, Ruby and .NET have that Limen still lacks, in order. None
of it breaks code, so it can land in a 1.x.

- Generators and iterators. A function that hands out values one at a
  time and that `for` reads, so a tree walk, a paginated API or a
  tokenizer needs no channel, task or callback; with lazy `map`,
  `filter`, `take` and `zip` over them, and `List`, `Map`, `Set` and
  `stream` readable the same way. Decide first: compiled to a state
  machine, or run on a fiber, which the runtime already has.
  Done: compiled to a state machine, so it needs no fiber and runs in
  `limen eval` as natively. A function whose body has a
  `yield` returns an `Iter[T]` (the prelude's `interface Iter[T]`, a
  `dyn` value), and `for` reads it; `map`, `filter`, `take`, `zip`,
  `skip`, `flat_map`, `chunks` and the other steps over an `Iter` are
  lazy, `fold`, `find`, `group_by` and others read one to an answer
  without a list, `.iter()` reads a `List`, `Map` or `Set`, and
  `stream.lines` and `stream.chunks` read a file. E0134 for a `yield`
  where no generator can take it.
- Derive, and macros only if derive is not enough. The compiler writes
  conversions only for JSON, YAML, TOML, protobuf and SQL rows; a type
  should be able to ask for the others the same way (`@derive(...)`:
  equality, hashing, ordering, printing, a default), and a library should be
  able to add its own. The generated code is shown by a command, not hidden.
  Done in part: `@derive(eq, ord, hash, show, default)` on a struct or
  an enum. Equality, ordering, map keys and printing were already
  structural on every type, so `eq`, `ord` and `hash` write nothing: they
  are promises checked where the type is declared (E0132). `show` writes
  `to_str`, and `default` the value `default()` makes where the type is
  expected (E0133). `limen derive FILE` prints what was written. A library
  adds its own conversion without a
  derive of its own: `@derive(shape)` writes the type's shape, a
  `shape.Of[T]` (its description, a function to a `shape.Value` and one
  back), `shape.of()` gives it where the type is expected, and the
  library is generic Limen over it (examples/table.lmn writes and reads
  CSV rows of any struct). A type that holds itself has a shape too:
  where its description reaches it inside itself it is
  `shape.Again("Tree")`, and its conversions make the shape again per
  level, so `Tree`, `Json` and `Dir`/`File` through each other all
  derive it (one that holds itself with other type arguments,
  `N[T]` holding `N[Int]`, is E0132; one whose arguments grow,
  `Nested[List[T]]`, is E0117 for every type, derived or not). A library's own words on a field are
  `@tag("table.skip", "table.width=12")`, plain strings the compiler
  gives no meaning, carried in `shape.Field.tags` and read with
  `shape.tag(f, "table.width")`. Macros are not done: derive and
  shapes have covered every case so far.
- `errdefer`, done. A `defer` that runs only when the function fails: it
  returns an `Err` or a `None`, panics, or its task is cancelled. It undoes
  half-finished work (a pod created, a stream opened) without the flag that
  `defer if !done { ... }` needs. Left out: handing the error to the cleanup
  (Zig's `errdefer |e|`), since a panic or a cancellation has none.
- Values that must be finished, done: `@must_finish` on a struct or an enum,
  and a program that can lose a value of it does not compile (SPEC.md section
  4). `db.begin()` of `sql`, `postgres` and `mysql` gives such a transaction,
  for steps that do not fit in `db.transaction`'s closure. Left for later: such
  values in lists and channels, and a closure that the compiler knows runs
  once.
- Error sets, done: `Result[T, IoError | ParseError]` names the errors a
  function returns, `?` puts each into the set, and a `match` is checked
  for all of them (SPEC.md section 4). After arms for some, a name holds
  only those left. Left for later: a set the compiler infers for a private
  function, errors that are only a name, and a set with a type parameter in
  it (`E | Timeout`), which a generic retry or timeout would return.
- What went wrong as a variant, done: `IoError` also has `NotFound`,
  `AlreadyExists`, `TimedOut`, `Refused` and `Closed`, and may gain more, so
  a `match` on it needs an arm for the rest (SPEC.md section 4). Before 1.0
  because programs had come to compare the texts of `Failed`, and adding the
  `..` later would break them.
- Durable workflows, done: the package `workflow` (`packages/workflow`) runs
  code of named steps that goes on where it stopped after a crash or a
  deploy, with sleeps of days, events, cancelling and steps side by side,
  kept in the program's own Postgres or SQLite. `workflow/page` is a web
  page to look at runs, cancel them and let stopped ones go on. Left for
  later: MySQL.
- Jobs on a schedule, done: the `schedule` module runs jobs at the times of
  a crontab line in a time zone, or each so often, in one copy of the
  program at a time, by a table in Postgres, MySQL or SQLite. When that copy
  dies another runs the job again. Left for later: metrics, such as when a
  job last went well.
- Pictures, done: the package `image` (`packages/image`) reads and writes
  PNG and JPEG, resizes, crops and converts, in Limen alone, with limits for
  files that strangers send. Left for later: WebP, GIF, and writing
  progressive JPEGs.
- MCP servers, done: the package `mcp` (`packages/mcp`) makes tools for AI
  agents of functions and of `api`'s routes, over HTTP or standard input and
  output, with resources, prompts and questions to the person. It passes the
  protocol's conformance suite for 2026-07-28. Left for later: news of
  changed lists and resources, the extension for tasks, and a client.
- PDFs, done: the package `pdf` (`packages/pdf`) writes invoices and reports
  from blocks, in pure Limen: tables over pages, any TrueType or OpenType
  font, Arabic and Hebrew, pictures, links, and tags for screen readers. Left
  for later: the scripts of India, Burmese and Khmer, and PDF/A with an
  electronic invoice inside.
- Live pages, done: the package `live` (`packages/live`) draws pages on the
  server and changes them over a WebSocket while people look at them, as
  Phoenix's LiveView does: a state, messages of the program's own type, and
  a view in HTML, of which only what changed is sent. Left for later: file
  uploads, and going from one live page to another without loading it.
- 3D models from code, done: the package `solid` (`packages/solid`)
  describes parts to print or show on a page, in pure Limen: shapes,
  outlines pulled up or turned, `+` and `-` between solids, and STL and GLB
  files. Its solids have the volume that Manifold's have on 120,000 random
  models. Left for later: text, rounding any edge, and 3MF.
- `bits` types, done: an integer whose bits have names, for registers,
  packet headers and flags (SPEC.md section 4). Fields say where they are,
  so there is no layout to guess, and bits without a name survive a change.
  One whose fields are all `Bool` is a set of flags as well. Left for later:
  a `bits` type inside another, repeated fields, and passing one to C as
  it is. `limen gen` makes them from a chip's SVD file. How a program
  reaches a device's registers is under Microcontrollers.
- `if let`, `while let` and `let ... else`, done. A pattern that can
  fail stands in a condition, joined to others by `&&`, or in a `let` whose
  `else` must leave (E0216): `if let Some((_, dep)) = deps.find(...) { ... }`,
  `while let Some(job) = jobs.pop() { ... }`, `let [name, url] =
  line.split(" ") else { return Err(...) }`. The compiler keeps them as
  written for `fmt` and the language server, and turn them into the
  `match` they stand for when the program loads, so nothing after the
  loader changed. `limen lint` reports a `match` one of them would say
  (L0006), with a fix. Counted on the repository before: 366 `match`es
  with a second arm that does nothing, 24 `let x = match ... { _ => { return } }`
  and 8 loops that end when a pattern fails.
- Byte patterns, done: `bytes[len: u16_be, body: bytes(len), ..rest]` takes
  binary data apart, as Elixir's `<<len::16, body::binary-size(len),
  rest::binary>>` does (SPEC.md section 7). A size that is negative, past
  the end or overflows does not match, so a length from the network can't
  make a program panic. Lowering turns them into the reads and compares a
  program would do by hand, so no backend knows of them. Not yet: making
  bytes the same way, floats, and numbers of varying length.
- `limen lint`. Checks the type checker does not make: results and
  variables never used, a capability passed and never used, copies that
  could be borrows, needless `clone`s, a `match` that a `?` would say,
  shadowed names. Each with a fix that `--fix` applies, run by
  `limen-compiler`, and reported through the MCP server and the language
  server. Done: `limen lint FILE... [--fix]
  [--all] [--json]` in the compiler written in Limen (`selfhost/lint.lmn`),
  with L0001 to L0006 for a variable, a `Result` and a capability
  parameter never used, a `match` that `?` says, a shadowed name and a
  `match` that `if let` or `let ... else` says;
  `--fix` checks the program again after each round and keeps no fix
  that breaks it, and the MCP server has `limen_lint`. Left out: needless
  `clone`s, since Limen has no `clone` (values are copied by the
  language, and the ownership pass decides what that costs), and copies
  that could be borrows, which only the ownership pass sees, in IR
  temporaries that have no place in the source to report. The language
  server has no linter of its own: it runs `limen lint --json` on
  a file as it is saved, after the checker's diagnostics are out, and
  publishes the lints with them, their fixes as quick fixes. An edit
  withdraws a file's lints until it is saved again.
- Incremental checking. `check`, `build` and the language server keep
  what they checked for each module, keyed by its source and the
  interfaces of what it uses, and check again only what changed.
  Done, the first step: with `LIMEN_PHASES=1` the compiler says how long
  each phase of a command took (SPEC.md section 17). Done, the second: a
  front-end stamp on disk
  for the whole program (`selfhost/stamp.lmn`), on by default
  (`LIMEN_STAMP=off` turns it off), so that `check`, `build` and `run`
  on an unchanged program neither parse nor check it: an unchanged
  rebuild of a 60,000-line program takes 0.01 s instead of 0.5 s.
  `limen test` without `--bench` still runs in full (since 2027-01-01 it
  skips the tests whose result can't have changed, SPEC 12). Done, the third:
  the language server checks each module's function bodies again only
  when the module's text or the program's declarations changed
  (`Check.check_incremental`). It keeps, for each file, the functions it
  last checked there and what checking each did (its diagnostics, and the
  calls and comparisons the whole-program passes after the bodies read),
  keyed by the file's text and every declaration of the program without
  bodies or positions; an unchanged module's checked functions take the
  place of the ones just loaded, so hover and references still see their
  types. An edit to a body of the self-hosted compiler's main file checks
  its bodies in 10 ms instead of 174 ms, and the whole check takes about
  half as long; what is left is loading (copying the cached parses and
  renaming), which a per-module cache in the loader would take next.
  Every program test also checks the program twice into one cache and
  expects the same diagnostics both times. Done, the fourth: a
  development build (`run`, `test`, `build --dev`) parses and checks only
  the modules that changed, and keeps the rest from the build cache. A
  one-line edit to a 200-module, 73,000-line program rebuilds in under
  0.8 s on a 4-core Linux VM (Faster builds, below). `check` and a
  release `build` keep the whole-program stamp.
- Time and numbers. Time zones, read from the system's database (the
  sandbox already allows reading it), with local dates, offsets and
  formatting. A `Decimal` for money, and integers that do not overflow.
  Done: time zones. `time.zone(clock, "Europe/Madrid")` and
  `time.local_zone(clock)` read the system's database through the
  `Clock`, so they need no grant and show in `limen caps`;
  `fixed_zone` and `utc` need no database, and a `TZ` that is a POSIX
  rule (`UTC0`, as containers often set it) is read as one. A local
  time that clocks skipped or repeated is told apart, not guessed
  (`local_in` gives `Once`, `Twice` or `Never`), and text carries its
  offset both ways (`iso_in`, `parse_iso_at`, `parse_iso_in`).
  Done, the numbers: `bigint`, integers of any size, and `decimal`,
  exact base-10 numbers with seven rounding modes, both in the standard
  library with methods for arithmetic and `==` and `<` by value, and
  strings in json, yaml, toml and sql.
- A `toml` module, reading and writing TOML into the same conversions
  `json` and `yaml` use (`@key`, `@encode`, `@decode`). Done: `toml`,
  all of TOML 1.0, checked against toml-test's cases in both backends.
- Observability. Structured logging with fields, and levels set at run
  time, in `log`; metrics (counters, gauges, histograms) with a
  Prometheus endpoint for the http server; traces with OpenTelemetry
  over OTLP, which `grpc` and `protobuf` can already speak, carried
  across tasks and through http and grpc calls.
  Done, logging: `log` has fields that are numbers and booleans
  (`l.int`, `l.float`, `l.bool`), JSON numbers and booleans in JSON
  lines, and a level tasks share, `log.level_var`, which every Logger
  made with `level_from` reads each time it logs, so an admin route
  changes the level of a running service. Done, metrics: the `metrics`
  module, counters, gauges and histograms with labels, updated without
  a lock, written in the Prometheus text format, with `reg.route()` for
  `/metrics` and `reg.instrument(clock, routes)` for request counts,
  durations and requests in flight by method, route pattern and status;
  none of it a capability (`examples/observed.lmn`). Done, traces: the
  `trace` module, spans with attributes, events and a status, ids from
  `Rand`, sampling by ratio, carried across tasks as values and across
  services as a W3C `traceparent` (`tr.routes` and `tr.instrument` for an
  http server, `tr.method` and `tr.unary` for a grpc one, `span.request`
  and `span.rpc` for calls out), kept up to a bound and sent in OTLP's
  protobuf over HTTP or gRPC (`otlp_http`, `otlp_grpc`, `export_until`),
  checked against a collector speaking opentelemetry-proto
  (`examples/traced.lmn`), span times in nanoseconds from
  `Clock.now_ns()`. Done, the rest: a Logger that writes elsewhere
  (`log.to` a function, which a test can make, `to_file`, `to_records`, and
  `tee` to a second destination); exemplars (`inc_exemplar`,
  `observe_exemplar`, `span.exemplar()`) and the OpenMetrics format, which
  `reg.route()` serves to a scraper that asks for it; links between spans
  (`span.link`, `start_linked`) and a span's ids on a log line
  (`span.logger`); metrics and logs over OTLP, HTTP or gRPC, from one
  endpoint for all three signals (the `otlp` module), checked against an
  OpenTelemetry collector; and metrics of the runtime itself
  (`reg.runtime()`: tasks, heap objects, threads, and the process's memory,
  CPU time and descriptors under the names Prometheus clients use), from a
  runtime helper.
- Clean shutdown: a server told to stop finishes what it is doing. Done:
  `root.signals.stop_requested()`, a channel that closes at the first
  SIGTERM or SIGINT, and `group g until ch.recv()`, which a channel stops
  as a deadline does (`examples/site_operator.lmn`); `serve_until` in
  `http`, which stops accepting and lets requests under way finish
  (`examples/todo_api.lmn`). The same for `http2` and `grpc` (done):
  `serve_until` and `serve_calls_until`, which send GOAWAY, refuse new
  streams and let those under way finish, and `grpc.serve_until`; and for
  `websocket` (done): `fold_messages_until`, which closes with 1001 when
  told to stop, under `http`'s `serve_stream_until`.
  Done, other signals: `root.signals.on("SIGHUP")` (or `SIGUSR1`,
  `SIGUSR2`), a channel that gets a `()` at each one, for reading the
  configuration again.
- Modules in directories. Done: `use util/strings` is
  `util/strings.lmn` from the package's root (the main file's directory,
  or a dependency's), used as `strings`; a module in a subdirectory finds
  the files beside it, then the root's, with a plain `use`. And a name of
  one's own for a module, `use json as j`, where two `use` lines giving
  one name to two modules are E0407.
- Code for one platform (done). `@os("linux")` and `@arch("arm64")` on a
  function, type, interface, foreign block, test or bench; `platform.os`
  and `platform.arch`, whose `if` and `match` narrow what the code inside
  may use (E0160 otherwise); one function declared per platform with the
  same signature (E0161). The compiler checks every platform's code
  wherever it runs, `limen caps` and `limen doc` say which platforms an
  item is for, a build keeps only its own platform's code, and `limen
  test` reports the tests for other platforms as skipped.
- Building for another platform (done). `limen build --target
  linux-arm64` (or `linux-x86_64`, both static, so they run in an empty
  image; `-gnu` for glibc; `macos-arm64`) makes that platform's program
  from any machine, with `zig cc` as the C compiler. A program that uses
  TLS gets an OpenSSL built for the target, which `limen` downloads and
  checks; `LIMEN_TARGET_LIBS` has the target's foreign libraries. The
  static programs allocate with mimalloc (src/runtime/mimalloc.c), as the
  C library's own allocator served a quarter of the HTTP requests per
  second glibc's did.
- Interfaces with default methods: a method written once over the others,
  which a type may still write for itself (done): an interface method with
  a body, reached through a bound or a `dyn` value.
- Operators on a program's own types. `bigint` and `decimal` add with a
  method today. Decided: yes, but only a fixed set (`+ - * / %`, unary
  `-`, `==`, `<`), each the call of a method with a fixed name (`add`,
  `sub`, `mul`, `div`, `rem`, `neg`, `eq`, `lt`), and only when that
  method is pure, so `a + b` can never use a capability. No new symbols.
  Done: `a + b` is `a.add(b)`, `-a` is `a.neg()`, `!=` is `!a.eq(b)`, and
  `>`, `<=` and `>=` go through `lt` (`b.lt(a)` with `a` still evaluated
  first); a method of the wrong shape, or one that is not pure (it takes a
  capability, a function, a channel or a `mut` parameter, or has an
  interface bound), is E0119 at the operator. `==` and `<` with no method
  stay structural, and with one, only the value itself uses it: lists,
  `sort()` and map keys still compare field by field. `bigint` gets
  `+ - * / %` and `-x`, `decimal` `+ - *` and `-x`.
- `break` and `continue` out of an outer loop, by a label (done):
  `outer: for ...`, `break outer`, `continue outer`.
- A command for the whole project. `limen test` takes one file and runs
  that file's tests, not those of the modules it uses, so testing a
  project means naming every file. `limen test` and `limen check` with no
  file would take everything under limen.toml, with one summary and one
  exit status. Done: `limen check` and `limen test` with no FILE take
  every `.lmn` file under the nearest limen.toml (not hidden directories
  or other packages), each as its own program, with one report, one
  summary and one status; `--run`, `--json` and `--bench` across them. A
  file with no `main` in a subdirectory is loaded as the package's module
  (from the root), so `limen test util/strings.lmn` works on its own too.
- Property tests: a test whose inputs the runner makes up, from the type's
  shape, and makes smaller when one fails, repeatable with a seed. Done:
  `test "rev" for all (xs: List[Int]) { ... }` runs 100 inputs made from
  their shapes, shrinks a failing one to the smallest that still fails and
  prints it as Limen; `limen test --seed N` picks other inputs, and a test
  can take a seeded `rand: Rand`. The standard library's `prop` does the
  work.
- Examples in doc comments that `limen test` checks and runs, so a
  library's documentation cannot fall behind its code. Done: a fenced
  block in a `//` comment is a test named for the item it documents
  (`example: join`), checked where it is written; `limen doc --html`
  shows it as code.
- Contracts: `requires` and `ensures` on a function, conditions on its
  arguments and its result (`fn get(xs: List[T], i: Int) -> T requires
  i < xs.len()`), built on the refinement types of 1.0. Checked when the
  function is called and when it returns, by default; where the
  compiler can show a condition holds from simple facts (a literal, a
  comparison just made, a refinement type), it drops the check, and the
  bounds check it makes unneeded with it. No proof assistant: a condition
  it cannot show stays a check at run time. The Rattle research language
  does the same with full proofs; only the light half is taken. Done in
  part: `requires` and `ensures` clauses between the signature and the
  body, `result` and `old(...)` (on `mut` parameters) in an `ensures`, a
  catchable panic naming the values (`requires failed: i < xs.len() (i =
  5, xs.len() = 3)`) at the caller's line or the function's; a direct
  call drops its `requires` check when an enclosing `if`, a `for i in
  a..<b`, the caller's own `requires` or a parameter's refined type shows
  it, and a `requires` drops the bounds checks it covers in the body.
  Interface methods and foreign functions take them too: an interface's
  hold around every call through it, the type's own as well, and a
  foreign function's are checked around the C call.
- A quick build and a strict one. Done: `limen build --dev`, `run` and
  `test` print no warnings, and `limen check --strict [FILE]`, for CI,
  runs the checker's warnings and `limen lint`'s rules over the file or
  the project and fails on any. A new lint, L0007, reports a call whose
  literal arguments break its `requires`. Types, ownership, capabilities
  and every error are checked in both: a program with an error is never
  built.
- Fuzzing in `limen test`: a `fuzz` item beside `test` and `bench`,
  whose inputs the runner makes and mutates, keeping a corpus of what
  found new paths, as Go's `go test -fuzz` does. It builds on the
  property tests above. Done: `fuzz "parse" for all (s: Str) from ["a=1"]
  { ... }` runs as a property test under `limen test`, and `limen test
  --fuzz [--fuzz-time 1m]` then changes inputs guided by the branches they
  run and the values the program compares, on every core. It shrinks a
  failing input and saves it in `testdata/fuzz`, where `limen test` tries
  it again. `fuzz/readers.lmn` is written this way; the other fuzzers in
  `fuzz/` are still programs of their own.
- Every order of a test's tasks, as OCaml's `dscheck` and Blood's model
  checker try them: a race or a deadlock that one run in a thousand hits
  is found each time. Done: `test "transfer" for all orders { ... }` runs
  its body in each order of its tasks that can make a difference (SPEC.md
  section 12), on virtual time, with files, network and a `kube.fake`
  cluster in memory, and prints the shortest one that fails, step by
  step; `limen test --orders` does it to tests already written.
- Code from a schema: a command that writes typed Limen structs from a
  CustomResourceDefinition or an OpenAPI description, as the `k8s`
  package was generated from Kubernetes's. An operator's own resources
  get the same typed objects as the built-in ones, and an HTTP API its
  client. Done for the types: `limen gen SCHEMA [-o OUT] [--version V]`
  (SPEC.md section 17) writes a file to keep with the program, with a
  struct, constructor, `path()` and list type per custom resource, a type
  per OpenAPI 3 or Swagger 2 schema, `k8s.IntOrString` for
  int-or-string, `Map[Str, T]` for `additionalProperties`, an enum with
  `@encode` and `@decode` for a `oneOf` of scalars, refined types for an
  integer's `minimum` and `maximum` (`Int where 1..=10`) and a string's
  lengths, and `json.Value` for the rest; with `--client`, an HTTP API's
  client from its paths, a method per operation, sending the
  credentials its `security` names (an `Auth` per security scheme:
  bearer, basic, API key) and decoding a documented error body into
  `ApiError.Failed`.
- Calling a C library without writing its declarations. Done: `limen gen
  zlib.h --lib z` (SPEC.md section 17) writes the `foreign` block, the
  constants and the layouts of structs from the C header, with a
  preprocessor and a reader of C declarations of its own, so it needs no C
  compiler. Its prototypes, constants and layouts were compared with
  gcc's over about a thousand headers of a Linux system. Left for later:
  a safe wrapper beside the declarations, reading documentation comments,
  and structs reached through a pointer as Limen values.
- Evaluation at compile time: done, with `@const` on a function without
  parameters (SPEC.md section 14). The compiler runs it, by interpreting
  its IR as `limen eval` does, and its value is data in the program; a
  panic is a compile error, so it checks configuration too. The limits
  are counts of steps, not time, so a program compiles everywhere or
  nowhere. A plain call of a pure function on constants is still made
  when the program runs.
- Arenas: memory for one request or one reconcile, kept together and
  reused as one when it ends, as Zig and Odin do. Done: `arena.run(|| ...)`
  (SPEC.md section 19), and `http` and `http2` run each request's handler
  in one. Values are still counted, so one that outlives its arena just
  stays, and no rule is needed to keep it inside. An http handler that
  rewrites a JSON body of 1,000 records takes 29% less CPU time; a small
  request takes as much as before.
- Secrets that stay out of logs. Done: `secret.Secret[T]` (SPEC.md section
  19) prints as `***` inside any value and cannot be put in a string by
  itself, so `reveal()` marks every place that sees one. `url.Url` keeps its
  password in one, `kube.Client` its token, and `redis.connect` takes one.
- Supervisors: tasks started again when they fail, as in Elixir. Done: the
  `supervisor` module (SPEC.md section 19), with Elixir's strategies,
  restart limits and order of stopping, checked against Elixir itself.
  `examples/site_operator.lmn` runs its watchers, its worker and its lease
  under them. Children can also be added and removed while it runs
  (`supervisor.crew()`), checked against Elixir's `DynamicSupervisor`.
- Actors: tasks that own a state and take messages one at a time. Done: the
  `actor` module (SPEC.md section 19), with questions that carry the type of
  their answer, actors found by key and started on demand, restarts that keep
  the messages that wait, timers, and an end for those that are idle.
  Not yet: actors that send to each other between programs.
- Topics to publish on and listen to, as Phoenix's PubSub. Done: the `pubsub`
  module (SPEC.md section 19). A listener that is behind hears where messages
  are missing, and `link` joins the copies of a program. Left for later: who
  is there (Phoenix's Presence), and `live` pages on it in place of their hub.
- SIMD: vector types of fixed width (`Vec[Float32, 8]`), with the
  arithmetic on them compiled to the machine's vector instructions, as
  Zig's `@Vector` does, for hashing, parsing and compression. Done:
  `Simd[T, N]` with the operators lane by lane, masks, `choose` and
  reductions, and a `Float32` type for its lanes (SPEC.md sections 3, 5
  and 11), loads with `simd(src, at)` from `Bytes` and lists, stores
  with `put_simd(at, v)` into `Bytes` and lists, `shuffle` and
  `shuffle_with`, conversions between lane types, a length generic over
  `N`, and `Float32` and `Simd` in `@derive(shape)` and in the json,
  yaml and toml codecs (a `Simd` as an array of its lanes).
- Microcontrollers. Programs build for the Raspberry Pi Pico 2 with
  `limen build --target rp2350`, for the Pico 2's RISC-V processors with
  `rp2350-riscv`, for the first Pico with `rp2040`, and for QEMU's
  boards of both kinds, with the whole language, tasks included (SPEC
  17). A chip's devices are capabilities, `root.chip.uart0`, with
  typed registers (`bits`) and no addresses or pointers; a register
  that takes an address needs `Foreign`; and a DMA transfer takes the
  `Bytes` it fills and gives it back (SPEC 4, Devices). Functions
  written in assembly go in a `foreign "asm"` block (SPEC 9). `limen
  gen` writes a chip's devices from its SVD file (SPEC 17). A task
  waits for an interrupt, or a handler runs in it, checked to take no
  memory (SPEC 4, Interrupts), and `limen run` and `limen test` play a
  board with `--target qemu-m33` or `qemu-rv32`; `limen flash` puts
  a program on a real one. Any other Cortex-M0+, M3, M4, M7 or
  M33 is a `[board.NAME]` table in limen.toml (SPEC 17). Next, a
  `[board.NAME]` for other RISC-V chips.
- Programs with no operating system under them. `limen build --target
  vm-x86_64` makes one that is a virtual machine's kernel, and `limen
  run` starts it in QEMU (SPEC 17, Virtual machines); Firecracker starts
  it too, and has its first answer in 13 ms (bench/unikernel). The runtime is
  Linux's, on 2,500 lines of C that give it memory, threads, a clock and
  sockets (src/runtime/limen_vm.c); the driver of the network card, IP
  and TCP are Limen (src/std/vmnet.lmn). It runs on all the machine's
  processors. Next: arm64, IPv6, and checksums and large segments left
  to the card.
- Maybe: a data-oriented compiler, as Zig's is: the program held in
  flat arrays indexed by integers instead of a tree of nodes, so a pass
  reads memory in order and allocates little. The compiler written in
  Limen checks about 4 times slower than the OCaml one it replaced did
  (0.44 s against 0.10 s on itself). Only if compile time becomes what
  holds Limen back: it is a rewrite of the compiler's front end.

## Faster builds

The goal is builds faster than Go's. bench/suite measures Limen, Go and
Rust building the same programs, and splits Limen's time into the front
end and the C compiler (bench/suite/RESULTS.md has the full run of
2026-12-18, from before the units and kept checks below). On 2026-12-22,
on a 4-core x86-64 Linux VM with gcc 13, the 200-module, 73,000-line
program took:

| | clean | one-line edit | nothing changed |
|---|---|---|---|
| Limen, development build | 13.3 s | 0.78 s | 0.54 s |
| Limen, release build | 25.1 s | 5.2 s | 0.02 s |
| Go 1.27, `-N -l` | 1.9 s | 0.27 s | 0.06 s |

So an edit is about 3x behind Go and a clean build about 7x. The front end
is about 3 s of a clean build, and the C compiler nearly all the rest.

Done:

- The list and map functions each type gets are `static inline`.
  They were plain `static`, and gcc at -O0 compiles every one of them in
  every piece, whether the piece uses it or not (clang skips the unused
  ones). The program's dev build on Linux went from 91 s to 11 s.
- A development build is made of units: each module is lowered and
  compiled on its own, and an edit inside its functions compiles that
  module alone (SPEC.md section 17).
- A development build keeps what it parsed and checked, so an edit checks
  only the module it is in.
- A debug backend of our own, the first stage: `LIMEN_BACKEND=native`
  writes a development build's functions as x86-64 machine code straight
  from the lowered IR, with no register allocator, on Linux only. What it
  cannot do yet goes through C, function by function. Panics and
  cancelled tasks unwind through its frames and drop what they hold. With
  it the same program's clean build takes 2.9 s, and an edit 0.48 s (one
  run each, on the machine above). It is off by default. Release builds stay on C at -O3.
- The front end uses every core in a development build: modules are
  parsed, renamed and checked beside each other, and what lowering reads
  of the program is prepared once for all units. A local that only reads
  part of a value kept elsewhere (a loop's item, a pattern's payload) no
  longer retains and releases it, in release builds and so in the
  compiler itself. With `LIMEN_BACKEND=native` the program above builds
  clean in about 1.65 s, and an edit in about 0.44 s.
- The debug backend makes arm64 code too, for Linux (ELF) and macOS
  (Mach-O), and writes debug information (DWARF 4): files, lines and
  variables, structs, enums, lists and strings included.
- An edit takes about 0.32 s with it. A development link on Linux uses
  mold, lld or gold when one is on the PATH; an enum of 128 bytes or more
  without type parameters is a pointer to a counted object, so the
  compiler's lists of declarations copy cheaply; and a loop over a local
  list reads its items in place.
- The debug backend writes closures, changes through `mut` arguments,
  boxed enums and most operations on lists and maps itself, so the
  generic instances no longer wait for the C compiler, and it writes them
  on every core. The program above builds clean in about 1.4 s, and an
  edit takes 0.31 s (Go: 1.9 to 2.5 s, and 0.27 to 0.35 s). The compiler's
  own development build went from 50 s to 7 s, and an edit to it from
  4.6 s to 0.95 s.
- The debug backend is the default for development builds on Linux and
  macOS; `LIMEN_BACKEND=c` goes back to C.
- What the debug backend leaves to the C compiler is kept across programs.
  Each piece is named by its text and by the definitions of its types, no
  longer by the program, and a library function left to C whole is an
  object of its own. A new program that uses `http` and `json` after
  others did compiles no C and builds in 0.31 s (0.50 s before), and a
  clean build of the compiler itself went from 7 s to 5.5 s.
- A release build is made of units too, still through C at -O3, so an
  edit compiles its module alone. What the optimiser needs of the whole
  program (which functions are pure, which parameters are borrowed) goes
  from unit to unit, and short functions are copied into the units that
  call them, so programs run as fast as before. A type's conversions are
  in json's own unit (yaml's, sql's), not in each unit that uses them:
  an operator with the `k8s` types went from 34 s to 3.3 s after an
  edit. An edit to the program
  above went from 3.8 s to 0.7 s; a clean build takes as long as it did
  with gcc, and about a quarter less with clang, which release builds on
  Linux now use when it is installed and `CC` is not set.
- After an edit to the bodies of functions a release build loads and
  checks only the edited modules and those they use, as a development
  build does. An edit to the program above went from 1.27 s to 0.46 s
  (Go: 0.27 s on the same machine). About 0.3 s of it is clang at -O3 on
  the edited module, and 0.07 s the link.
- `limen` holds the runtime already compiled, and writes the code that
  starts a program itself. The first build of a small program on a new
  machine runs the C compiler only to link: 0.13 s instead of 1.1 s for a
  development build, and 0.12 s instead of 2.1 s with `--quick`.
- `limen` links development and `--quick` builds itself
  (selfhost/link.lmn, and selfhost/maclink.lmn on macOS, which also
  signs), and writes or holds compiled what it once left to C, so they
  need no C compiler on the machine, nor do `limen run` and
  `limen test`. Programs that open windows still do.
- `limen run --watch` builds and runs the program again when a file it was
  built from is saved. A mistake leaves the program that was running up,
  and the new one starts once the old one has ended.
- After an edit inside functions, a development build loads and checks only
  the modules that changed and those they use, however many the program
  has, and links them with the rest; with nothing changed it does not even
  link. An edit to a module of the program above that uses no other takes
  0.12 s (0.39 s before; Go 1.27 takes 0.35 s), and nothing changed 0.02 s
  (0.42 s; Go 0.08 s). An edit to a declaration, or one that
  needs a generic instance no build has made, takes longer, and so does
  one in a module that converts json and the like, or where a
  file the program embeds changes.
- After an edit to a declaration, a development build checks and makes again
  only the modules that can reach it by their `use`s, and keeps the rest. A
  function added to a module of the program above that only the main file
  uses takes 0.55 s (1.5 s before).
- A function is of no matter to a module that does not name it. One that is
  new, gone or declared another way has a development build check and make
  again its own module and those that name it, as an edit inside a function
  does: a function added to a module of the program above takes 0.15 s
  (0.58 s before), and other parameters for one the main file calls 0.29 s
  (0.62 s). After an edit to a type the program is loaded once, not twice:
  0.47 s (0.59 s).
- A type, a method and a generic function are like any other declaration: an
  edit to one has a development build make again the modules whose names lead
  to it, and of the generic instances those made from it. A field added to a
  type in a module of the program above takes 0.13 s (0.33 s before, the two
  timed together), about as an edit inside a function does (0.11 s), and a
  generic function added 0.09 s (0.36 s).

Next:

- The rest of a build after another `use`, or after an edit to a declaration
  in a module that converts json and the like: it still loads every module
  (their declarations) and checks every declaration.

clang in place of gcc, and smaller C, for development builds were measured
and left: such builds write their machine code themselves, and the C
compiler has next to nothing to do. With `LIMEN_BACKEND=c`, where it does
it all, a program of 50 modules takes 2.5 s with clang and 2.6 s with gcc,
and 0.4 s without either.

tcc for dev builds was measured and left: it compiles this program 3 to 4x
faster than gcc (bench/suite/tcc), but a panic that unwinds through its
frames can hang or crash the program, and the debug backend does better.

## After 1.0

- Windows. Fibers, the poller and the sandbox are macOS and Linux only.
- WebAssembly: programs build with `--target wasi-wasm32`, with TypeScript
  bindings for `@export` functions, functions passed from JavaScript, HTTP
  through `fetch`, WebSockets, SQLite, and files the browser keeps between
  visits, in memory while the page is open or, from a worker, left on the
  disk for databases larger than memory (SPEC 17).
- Desktop windows: the std `ui` module (AppKit on macOS, GTK 4 on Linux
  under Wayland) is in, and under the promise of 1.0, with menus, toolbars, sidebars,
  images, drawings, canvases that hear the keys and the pointer, several windows, a search field in the
  toolbar, menus on any widget and line, buttons beside a line that is drawn
  aside, dialogs that grant the file or folder picked, the clipboard behind a grant, screen readers, the desktop's
  own style, and one set of measures for every platform. `limen build --target macos-app`
  makes a program an app, `NAME.app`, or a disk image to hand it out in.
  Left of the apps:
  the Mac App Store, whose sandbox takes the place of ours, and documents
  that the Finder opens with an app.
- Whole iPhone and iPad apps in Limen: the std `ui` module on UIKit
  (`src/runtime/limen_ui_ios.m`). It runs on a Mac, as a Mac Catalyst
  program (`dev/ui/ios.sh`), and `limen build --target ios-simulator`
  makes an app for Xcode's simulator, with its name, icon and grants from
  limen.toml. Left:
  - The target for a phone, and the app's signature for it.
  - Capabilities for what a phone grants with a permission prompt (camera,
    location, notifications, the photo library, the keychain, push).
  - Android the same way, with its own widgets, through JNI.
- After that, Limen inside iOS and Android apps, as the part under a native
  UI written in Swift or Kotlin (networking, storage, sync, protobuf and gRPC). The
  fibers already have arm64 code and the poller kqueue and epoll, so it
  runs on both once these are done:
  - Targets for the iOS SDK (`arm64-apple-ios` and its simulator) and the
    Android NDK, built on cross-compilation.
  - A static library instead of a program: no `main()` of Limen's own,
    exported functions with a generated C header, and a runtime that
    starts when Swift or Kotlin first calls in.
  - The runtime off the main thread, which UIKit and Android's views
    keep, with a way to run a call on it.
  - A mobile mode for the OS sandbox: iOS sandboxes every app itself and
    does not allow the macOS profile, and whether Android has Landlock
    depends on its kernel. The capability checks stay as they are.
  - TLS on both: OpenSSL built for each target, or the platform's own
    (Security.framework on iOS).
- HTTP/3 is done: UDP sockets as a capability (`Net.udp` and
  `Listen.udp`, under `/udp` grants), QUIC over them, written in Limen with
  the TLS handshake in OpenSSL (`quic`), and HTTP/3 with QPACK's static
  table (`http3`, `qpack`), whose handlers are `http2`'s. It keeps
  its speed on paths that lose packets by themselves (BBR), finds the
  datagram size a path takes and goes on when a client changes address.
- MySQL is done, with MariaDB: `mysql` in the standard library, used as
  `postgres` is, with a pool that replaces connections the server closed,
  statements that stay prepared between runs, and MariaDB's `ed25519`
  login.
- Lower-level code. Limen stays a reference-counted language without raw
  pointers: calling C, under the `Foreign` capability, stays the way to go
  lower, and a microcontroller's devices are capabilities, not addresses.

## Known and not planned

- Reference cycles through `Shared` or channels leak (SPEC.md section 8).
  They are rare and can only be built on purpose; a cycle collector would
  cost every program for them.
- Stack overflow can't be caught, and a task's buffered output is lost when
  it happens.

## Smaller, whenever

- Grant ports are parsed differently by the two backends (done: both
  accept only a decimal port from 0 to 65535 in a `net` or `listen` grant,
  refuse anything else before the program runs, from the CLI, a built
  program and `limen.toml`, and grant nothing for it in `only`).
- The interpreter starts a thread per blocking C call instead of using a
  pool (done: blocking calls share a pool of up to
  `LIMEN_BLOCKING_THREADS` threads, as they do natively).
- A program cut into pieces calls its own functions across pieces as
  ordinary external calls, so the C compiler can't change how they are
  called. One piece keeps everything static; a large program could keep
  static what no other piece calls (done: a function no other piece, the
  header or the variables name stays `static` in its piece).
- No cancellation checkpoints inside a single built-in operation (a sort) or
  in the fast path of fill loops (done: a cancelled sort leaves the list as
  it was, in both backends).
- `Fs` can't set the executable bit or file times, or read a link, so the
  build cache still runs `cp`, `touch` and `readlink` through `Exec` (done:
  `Fs.copy`, `touch`, `set_executable` and `read_link`, and the build cache
  no longer runs `cp` or `touch`. Decided: the self-hosted compiler keeps
  running `readlink` for Xcode's link, `/var/db/xcode_select_link`, when
  `DEVELOPER_DIR` is unset; reading it through `Fs` would need a grant on
  `/var/db` for every build, and an `Fs` holds one directory).

- A REPL (done: `limen repl` keeps variables and declarations between
  entries and runs each once, in the evaluator `limen eval` has, with
  files, the environment, programs and plain TCP and HTTP behind the same
  grants as `limen run`). Not there: tasks and channels, C calls, TLS and
  `Listen`, and stopping an entry that runs without ending the session.

## Before any change

`sh bootstrap/build.sh`, `python3 test/run.py --limen _build/limen` and
`sh selfhost/check.sh` must pass, and CI with them (the language server,
MCP, sandbox, package and grammar checks). There is one compiler,
`selfhost/`; the OCaml one is retired.
