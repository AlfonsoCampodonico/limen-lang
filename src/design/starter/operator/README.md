# __NAME__

A Kubernetes operator, in Limen. It runs each `App` you make as a Deployment
and a Service, keeps them as the `App` says, and shows in its status how many
pods are ready.

```
limen test     # needs no cluster
```

One of the tests runs `sync` on an API server in memory that lets the operator
do what `deploy.yaml` does, so a rule you forget there fails the test.

- `crd.yaml` describes your resource. `app.lmn` has its types, which
  `limen gen crd.yaml > app.lmn` writes again after a change.
- `main.lmn` is the operator. `plan` says what should exist for an `App`, and
  `sync` brings one in step. `k.operate` calls it for each `App` that changed
  and for each whose Deployment or Service did, tries again what failed, and
  lets one replica work at a time. The watches are `cached`, so what `sync`
  reads of those kinds comes from memory; `k.live()` asks the API server.
- `deploy.yaml` runs it in a cluster with the permissions it needs. A new kind
  goes in three places: `plan` and `sync`, `watches` in `main`, and the rules
  in `deploy.yaml`.

## Say no, or fill in

The schema in `crd.yaml` refuses what is wrong in itself, a `port` of 0, and a
validation rule there (`x-kubernetes-validations`) compares fields. For a rule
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
renews it. `deploy.yaml` then needs:

- a Service `__NAME__` with port 9443, and `--grant`, `listen=0.0.0.0:9443`
  among the container's `args`;
- a `readinessProbe` of `httpGet: { path: /ready, port: 9443, scheme: HTTPS }`;
- in the Role, `create` of secrets, and `get` and `update` of the secret
  `__NAME__-certificate`;
- in the ClusterRole, `get` and `patch` of the
  `validatingwebhookconfigurations` (group `admissionregistration.k8s.io`)
  named `__NAME__`;
- a ValidatingWebhookConfiguration `__NAME__`, whose webhook asks the Service
  at `/check/example.com/v1/apps`.

`kube.change` fills in or corrects an object the same way, through a
MutatingWebhookConfiguration. In a test, `kube.fake(..., webhooks: hooks())`
refuses what the cluster would.

When `crd.yaml` gets a second version, `kube.convert` among the hooks converts
between the two: `limen gen crd.yaml --version v1` writes the types of each.
The definition then needs a `spec.conversion` that asks the Service at
`/convert/example.com/apps`, and the ClusterRole `get` and `patch` of it.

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

The image has the program and nothing else, for amd64 and arm64. Building for
both needs [Zig](https://ziglang.org) (`brew install zig`).

```
limen build --target linux-amd64 main.lmn -o __NAME__-amd64
limen build --target linux-arm64 main.lmn -o __NAME__-arm64
docker build -t __NAME__:dev .
kind load docker-image __NAME__:dev     # or push it, and name it in deploy.yaml
kubectl apply -f crd.yaml -f deploy.yaml
kubectl -n __NAME__ logs -l app.kubernetes.io/name=__NAME__
```
