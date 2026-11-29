# Kubeconfig: design

The `kube` module gets a client from a kubeconfig, so a Limen program reaches a cluster from outside it with the same narrow grants it has inside (`kube.in_cluster`). Part of the roadmap's "Kubernetes without a proxy". Approved in conversation on 2026-11-29, exec plugins included.

## Why

Today a program outside a cluster goes through `kubectl proxy`, which holds the credentials. With a kubeconfig the program speaks TLS to the API server itself, its `Net` narrowed to that one server, so `limen caps` shows exactly what it can reach.

## API

- `kube.from_config(fs: Fs, path: Str, context: Str, net: Net) -> Result[Client, IoError]`: reads the kubeconfig at `path` through `fs` (a grant to its directory, e.g. `--grant fs=$HOME/.kube:ro` and `path` "config"). `context` "" means the file's `current-context`.
- `kube.from_config_exec(fs: Fs, path: Str, context: Str, net: Net, exec: Exec, clock: Clock) -> Result[ExecClient, IoError]`: the same, and a user with an `exec` plugin runs it through `exec` (granted for that program only, e.g. `--grant exec=aws`). `clock` tells when the plugin's credential has expired (added in Task 2: `Exec` gives no time).
- `from_config` gives the existing `Client`; `from_config_exec` a `kube.ExecClient` with the same methods, which holds a `Client` and the plugin (ruled in Task 2's review: a `Client` holding `Exec` and `Clock` would make every dependency taking one need `exec` and `clock`). `namespace()` is the context's namespace, "default" when it has none.

## What it reads

Through `yaml.decode` into private structs, with field keys for hyphenated names (`current-context`, `certificate-authority-data`, `client-certificate-data`, `client-key-data`, `insecure-skip-tls-verify`, `token-file` is `tokenFile`):

- cluster: `server` (https URL, host and port; IPv6 in brackets), `certificate-authority-data` (base64 PEM) or `certificate-authority` (a file relative to the config's directory). With neither, the system's trust.
- user: `client-certificate-data`/`client-key-data` or the file forms (both or neither), presented; and a token from, in this order of precedence, `token`, `tokenFile` (relative), `exec`. A user with both a client certificate and a token presents the certificate and sends the token, as kubectl does.
- context: `cluster`, `user`, `namespace`.

The client holds `net.only(host:port)`, with `trusting(ca)` when a CA is given and `presenting(cert, key)` when a client certificate is.

## Refused, each with an error that says what to do

- An absolute path in the file (an `Fs` takes none): "kube: the kubeconfig names an absolute path (`...`); write it inline with `kubectl config view --raw --flatten --minify`".
- `insecure-skip-tls-verify: true`.
- `auth-provider` (removed from Kubernetes).
- An `exec` user through `from_config` (no `Exec`): "kube: user `x` gets its token from `aws`; use kube.from_config_exec with an Exec granted for it".
- `exec.env` entries (Limen's `Exec.run` passes no environment of its own): named in the error; a later change can add it.
- A missing context, cluster or user; a server that isn't `https://`.

## Exec plugins

`exec: { command, args, apiVersion }` (client.authentication.k8s.io v1 or v1beta1). The plugin is run with `exec.run(command, args)`; its stdout is an `ExecCredential` whose `status.token` is the bearer token (`status.clientCertificateData`/`clientKeyData` are also accepted and presented). `status.expirationTimestamp`, when present, is kept: the client runs the plugin again before sending once that time is past (within 60 s), and after a 401, once. The `ExecClient` holds what it needs for that (the `Exec`, the `Clock`, the command and args, the expiry, and the `Net` as the kubeconfig made it, from which each fresh credential's `Net` is built), and before each request hands the inner `Client` the fresh token and `Net`. The request methods take `mut self` (a breaking change, ruled in Task 2), so the fresh credential, and the service account's re-read token, are kept in the client and reused until they expire or a 401 comes: `let mut k = kube.from_config_exec(...)?`.

A non-zero exit, or stdout that isn't an ExecCredential, is `Err(Failed("kube: the exec plugin `aws` ..."))` with its stderr's first line.

## Tests

Unit tests in both backends with kubeconfigs written to a temp grant: inline data; file forms; token; tokenFile; context selection and namespace; each refusal; an exec plugin played by a small script granted through `Exec` that prints an ExecCredential (token, expiry, a second run after expiry, a 401 retry against a local HTTPS test server if the suite has one, otherwise the expiry path only). The kind integration test runs examples/kube_list.lmn, not the operator, from outside the cluster through `kind get kubeconfig` (inline data).

## Left out

Proxies in the kubeconfig (`proxy-url`), `tls-server-name`, impersonation, OIDC, interactive exec plugins, `exec.env`.
