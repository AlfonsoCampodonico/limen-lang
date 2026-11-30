# Typed Kubernetes objects: design

Kubernetes objects as Limen structs, generated from the API's OpenAPI
description, so a manifest is checked by the compiler instead of built as a
`json.Value` by hand. The first item of the roadmap's "Kubernetes, next".
Decided in conversation on 2026-11-30: a package in this repository, `None`
fields left out of `encode` everywhere, `intOrString` as `json.Value` for
now, and generated helpers plus public `json.to_value`/`json.from_value` to
reach `kube.Client`.

## Why

`examples/site_operator.lmn` builds its ConfigMap, Deployment and Service
with `obj([("apiVersion", str("apps/v1")), ...])`. A misspelt key
(`"contianers"`), a number where a string goes, or a list where an object
goes is found by the API server, at run time, in a cluster. With typed
objects the compiler finds it, and reading an object back from the server
is `let d: k8s.Deployment = json.from_value(v)?` instead of walking paths
of keys.

## Goals

- A package `k8s` holding every type of the core/v1 and apps/v1 API groups
  and the meta/v1 (and other) types they refer to, generated from
  Kubernetes v1.36.0's OpenAPI v3 description.
- A generator that can be run again for the next Kubernetes version.
- `examples/site_operator.lmn` builds its three objects from these types,
  and reads the Deployment the server returns into `k8s.Deployment`.

## Non-goals

- Other API groups (batch, networking, rbac, apiextensions...). The
  generator takes a list of groups, so adding one later is a regeneration,
  not a design change; a clash of type names between groups is an error
  the generator reports.
- A typed client (`k8s.apply(mut k, d)`): the package stays free of
  capabilities. `kube` is unchanged.
- Typing the operator's own StaticSite custom resource from its CRD.
- A fully typed `intOrString` (see below), and a conversion hook in the
  compiler.
- `yaml.to_node`/`yaml.from_node`, and `yaml.encode` of these types (it
  needs `json.Value` support in the yaml derive, which is not there yet).
- Publishing the package to the index, or to its own repository.

## Anti-goals

- A package that takes any capability. Types and pure functions only, so a
  program can depend on it with `caps = []`.
- Sending `null` for fields the program never set. Under server-side apply
  that would claim those fields, and makes every request many times larger.

## Where it lives

`packages/k8s/k8s.lmn`, one generated module `k8s`, committed. Kubernetes
kinds are unique across core/v1 and apps/v1 (281 schemas, no clashes), so
types take their kind's name: `k8s.Deployment`, `k8s.ObjectMeta`,
`k8s.Container`. `packages/k8s/limen.toml` names the package; its header
comment names the Kubernetes version and the files it was generated from.

`examples/limen.toml` makes it a path dependency of the examples:

```
[package]
name = "examples"

[dependencies]
k8s = { path = "../packages/k8s" }
```

so `limen test examples/site_operator.lmn` and the Dockerfile's
`limen build examples/site_operator.lmn` (which copies the whole
repository) find it. It is versioned with Kubernetes, not with Limen; when
the index takes packages it can move there or to its own repository.

## The generator

A Limen program, `dev/k8s/gen.lmn`, so the work dogfoods `http`, `json`
and `Fs`:

```
limen run dev/k8s/gen.lmn --grant net=raw.githubusercontent.com --grant fs=packages/k8s -- v1.36.0
```

It fetches `api/openapi-spec/v3/api__v1_openapi.json` and
`apis__apps__v1_openapi.json` at that tag from github.com/kubernetes/kubernetes,
merges their `components.schemas` (a schema in both files is taken once;
the only two that differ, meta/v1 `DeleteOptions` and `WatchEvent`, differ
only in their `x-kubernetes-group-version-kind` lists, which are joined),
and writes `k8s.lmn` through the `Fs`
it is given. The output is deterministic (schemas sorted by short name,
fields in the schema's order), so regenerating at the same tag gives the
same file, and a test can check that the committed file still checks.
The OpenAPI files are not committed (3 MB); the tag pins them.

## How OpenAPI maps onto Limen

| OpenAPI | Limen |
|---|---|
| `type: string` (any format but those below, `byte` included) | `Str` |
| `integer` (`int32`, `int64`) | `Int` |
| `number` | `Float` |
| `boolean` | `Bool` |
| `array` of T | `List[T]` |
| `object` with `additionalProperties: T` | `Map[Str, T]` |
| `$ref` / `allOf: [$ref]` | the named struct |
| `meta/v1.Time`, `MicroTime` (`date-time`) | `Str` (RFC 3339, as sent) |
| `resource.Quantity` | `Str` (`"500m"`, `"1Gi"`; the server always writes the string form) |
| `intstr.IntOrString` | `json.Value`, built with `k8s.port(80)` or `k8s.port_name("http")` |
| `object` with no properties (`FieldsV1`, `RawExtension`) | `json.Value` |

- **Optional fields.** A property not in the schema's `required` is
  `Option[T]`; a required one is `T`. With `None` left out by `encode`
  (below), an object carries exactly the fields the program set.
- **Names.** camelCase becomes snake_case with the JSON name as the field
  key: `resource_version: Option[Str] as "resourceVersion"`, `pod_ip ... as
  "podIP"`, `host_ipc ... as "hostIPC"`. A field whose name needs no change
  has no `as`. A name that is a Limen keyword (`group`, `continue`) gets a
  trailing `_`: `continue_: Option[Str] as "continue"`. `type` is not a
  keyword in field position and stays `type`. Two properties that would map
  to one field name stop the generator.
- **`x-kubernetes-group-version-kind`** with exactly one entry marks a
  kind. Its constructor sets `api_version` and `kind`, and it gets a
  `path()` method (below). A schema with several entries (`DeleteOptions`,
  `WatchEvent`, used by many groups) is an ordinary struct: its
  constructor sets nothing and it has no `path()`. (My call.)
- **`x-kubernetes-list-type`, `-list-map-keys`, `-patch-strategy`,
  `-patch-merge-key`, `-map-type`, `-unions`** are how the server merges;
  they change nothing in the types and are dropped.
  (`x-kubernetes-preserve-unknown-fields` and `-embedded-resource` do not
  occur in these groups; the generator stops on an extension it does not
  know, so a later group forces a decision.)
- **Descriptions** become a `//` comment above each struct and field: the
  first sentence, so the file stays readable and `limen doc` has something.

## Building objects

Every struct field is required in a Limen literal, so each struct gets a
constructor taking its required fields positionally and every optional
field as a parameter with the default `None`, filled by name:

```
k8s.container("nginx",
    image: Some("nginx:1.27-alpine"),
    ports: Some([k8s.container_port(80)]),
)
```

The constructor's name is the type's in snake_case (`object_meta`,
`label_selector`). A kind's constructor leaves out `api_version` and
`kind` and fills them in (`"apps/v1"`, `"Deployment"`). `{ c with image:
Some("...") }` changes one field of a value. The `Some(...)` around set
optional fields is the cost of honest types; an implicit `T` to
`Option[T]` conversion is out of scope.

## Leaving `None` out (compiler, both compilers)

`json.encode` and `yaml.encode` leave out a struct field whose value is
`None`. `None` anywhere else (a list item, a map value, a tuple item, an
enum payload, the top-level value) is still `null`. `Some(None)` in an
`Option[Option[T]]` field writes the key with `null`. `decode` is
unchanged: a missing key already reads as `None`, so every value
`encode` writes still reads back equal. This is a behaviour change for a
program that relied on `"field": null` in output; SPEC and the release
notes say so. It applies to both encodings the derive writes: the `Value`
path (`of_fields`) and the pieces path for types that hold themselves
(`put_fields`).

## Reaching `kube.Client` (compiler, both compilers)

`json.to_value(x: T) -> json.Value` and `json.from_value(v: json.Value) ->
Result[T, Str]` become public, written by the compiler like
`encode`/`decode` (they are the `to$N`/`from$N` it already writes, minus
the text step), with the same E0212 rules. For a type that holds itself
the compiler writes no `to$N` (it encodes in pieces, to keep the stack
small), so `to_value` of such a type encodes to text and parses it back:
correct at any depth, slower, and rare; no k8s type holds itself. (My
call.) Then, with `kube` unchanged:

```
let d = deployment(s)                                     // a k8s.Deployment
let (code, got) = k.apply(d.path(), "limen-site-operator", json.to_value(d))?
let now: k8s.Deployment = json.from_value(got)?
```

Each kind gets `pub fn path(self: Kind) -> Str`, its object's URL path
from the OpenAPI `paths`: `/apis/apps/v1/namespaces/{ns}/deployments/{name}`
for a namespaced kind (`ns` the metadata's namespace, "default" when
`None`), `/api/v1/namespaces/{name}` for a cluster-scoped one. The
single-object path is the one in the description whose last segment is
`{name}` (not a subresource such as `/status`); a kind with none (Scale,
Eviction, Binding) gets no `path()`. A missing metadata or name gives an
empty name, so the path ends in `/`; the server answers that with an error
status, which the caller already handles, so `path()` never panics and
stays a plain `Str`. (My call.)

## The site operator

`config_map`, `deployment` and `service` return `k8s.ConfigMap`,
`k8s.Deployment` and `k8s.Service`; `Object` keeps `kind`, `name`, `path`
and holds the body as `json.to_value(...)` of the typed object, so the
apply loop is unchanged. `status_for` and `version` read the applied
object back through `json.from_value` into the typed struct. The tests
read fields (`d.spec.replicas`, `d.spec.template.spec.volumes`) instead of
paths of keys. The StaticSite resource, the watch and the status patch
stay as they are.

## Tests and gates

- `test/test_limen.ml`: `None` fields left out by `json.encode` and
  `yaml.encode` (values and the pieces path), `Some(None)`, `None` in a
  list; `json.to_value`/`json.from_value` round trips and their E0212;
  each in both compilers.
- `limen test examples/site_operator.lmn`; `sh test/integration/kind.sh`,
  which applies the typed objects to a real API server and decodes what it
  returns.
- A test that `packages/k8s/k8s.lmn` checks, so the committed output stays
  valid as the compiler changes.
- `dune build`, `dune exec ./test/test_limen.exe`, `sh selfhost/check.sh`,
  `sh selfhost/bootstrap.sh`.
- `SPEC.md` (encode, `to_value`/`from_value`), `ROADMAP.md`.

## Left to the builder

- The exact snake_case rule for acronym runs, as long as it is
  deterministic and checked for collisions.
- How constructors order their required parameters (schema order is
  fine).
- Whether the description comments are trimmed further if the file is
  too large to check quickly; measure the check time of `k8s.lmn` (281
  structs) early and say if it is slow.
