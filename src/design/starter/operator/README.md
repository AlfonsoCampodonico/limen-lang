# __NAME__

A Kubernetes operator, in Limen. It runs each `App` you make as a Deployment
and a Service, keeps them as the `App` says, and shows in its status how many
pods are ready.

```
limen test     # needs no cluster
```

One of the tests runs `sync` on an API server in memory that lets the operator
do what `deploy/base/rbac.yaml` says, so a role that is out of date fails the
test. `limen deploy` writes it again.

- `app.lmn` has the types of your resource. `crd.yaml` is its definition, for
  the cluster, which `limen gen app.lmn -o crd.yaml` writes again after a
  change. What a type does not say is in a `@tag`: a default
  (`crd.default=1`), a column of `kubectl get` (`crd.column`), a validation
  rule (`crd.rule=self >= oldSelf // replicas can only grow`).
  In CI, `limen gen app.lmn | cmp - crd.yaml` fails when it is out of date.
- `main.lmn` is the operator. `plan` says what should exist for an `App`, and
  `sync` brings one in step. `k.operate` calls it for each `App` that changed
  and for each whose Deployment or Service did, tries again what failed, and
  lets one replica work at a time. The watches are `cached`, so what `sync`
  reads of those kinds comes from memory; `k.live()` asks the API server.
- `deploy/` runs it in a cluster. `limen deploy` writes `deploy/base/`, with the
  role: it finds the kinds that the program reads and writes in its code. So a
  new kind goes in two places, `plan` and `sync`, and `watches` in `main`.
  `deploy/kustomization.yaml` is yours to change.

## Say no, or fill in

The types in `app.lmn` refuse what is wrong in itself, a `port` of 0, and a
validation rule there (`crd.rule`) compares fields. For a rule
that needs code, or the cluster, the API server can ask the operator before it
keeps an object:

```
fn hooks() -> List[kube.Hook] {
    [kube.check(app.apps(), |ask| if ask.object.spec.image.ends_with(":latest") { Err("spec.image: name a version") } else { Ok(()) })]
}
```

In `main`, take the port with
`kube.webhooks(root.listen, "0.0.0.0:9443", "__NAME__", hooks())` and give it to
`k.operate` as `webhooks: Some(...)`. The operator makes its certificate and
renews it. In limen.toml, `[deploy.grants]` then has `listen = "0.0.0.0:9443"`,
and `limen deploy` writes the Service, the readiness probe and the rules for the
certificate. The API server has to be told what to ask, in a file that goes in
`include` beside `crd.yaml`:

```
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: { name: __NAME__ }
webhooks:
  - name: apps.example.com
    admissionReviewVersions: [v1]
    sideEffects: None
    clientConfig: { service: { namespace: __NAME__, name: __NAME__, port: 9443, path: /check/example.com/v1/apps } }
    rules: [{ apiGroups: [example.com], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [apps] }]
```

`kube.change` fills in or corrects an object the same way, through a
MutatingWebhookConfiguration. In a test, `kube.fake(..., webhooks: hooks())`
refuses what the cluster would.

For a second version, give each a file of types, and both to `limen gen`:
`limen gen app_v1.lmn app_v2.lmn --version v1 -o crd.yaml` keeps objects in
`v1`. `kube.convert` among the hooks converts between the two, and
`@tag("crd.convert=__NAME__/__NAME__:9443")` on the struct has the API server ask
for it.

## Run it from here

With a cluster in your kubeconfig, such as one from `kind create cluster`:

```
kubectl apply -f crd.yaml
kubectl config view --minify | grep server     # its HOST:PORT, for `net`
limen run main.lmn --grant fs=$HOME/.kube:ro --grant net=127.0.0.1:PORT --grant env=KUBERNETES_SERVICE_HOST
```

Then, in another terminal:

```
kubectl apply -f example.yaml
kubectl get apps
kubectl delete service hello     # it comes back
```

A kubeconfig that signs in by running a program, as EKS's and GKE's do, needs
that program granted, and what it reads. For EKS, and then for GKE:

```
limen run main.lmn --grant fs=$HOME/.kube:ro --grant net=HOST:443 --grant env=KUBERNETES_SERVICE_HOST \
  --grant exec=aws --grant folder=aws=$HOME/.aws --grant env=HOME --grant env=AWS_PROFILE
limen run main.lmn --grant fs=$HOME/.kube:ro --grant net=HOST:443 --grant env=KUBERNETES_SERVICE_HOST \
  --grant exec=gke-gcloud-auth-plugin --grant folder=gcloud=$HOME/.config/gcloud --grant env=HOME
```

When the kubeconfig names an AWS profile, start it with `AWS_PROFILE` set to
that one.

Only signing in runs a program: `sync` gets a `kube.Client`, which can't.

## Run it in the cluster

`limen deploy` builds the program for amd64 and arm64, puts it in an image with
nothing else, and writes the YAML. Building for both needs
[Zig](https://ziglang.org) (`brew install zig`).

```
limen deploy
kind load image-archive deploy/__NAME__.oci.tar     # or name a registry in limen.toml, and `limen deploy --push`
limen deploy --apply
kubectl -n __NAME__ logs -l app.kubernetes.io/name=__NAME__
```

`--apply` shows what would change in the cluster your kubeconfig names, and asks
before it does it. In CI, `limen deploy --check` fails when `deploy/base/` is not
what the program needs now.
