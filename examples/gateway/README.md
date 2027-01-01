# An API gateway in Limen

It lets clients outside a Kubernetes cluster reach the services inside. You
say how with the kinds of the
[Gateway API](https://gateway-api.sigs.k8s.io), which Kubernetes itself
defines, so what you write works with other gateways too:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: { name: web, namespace: shop }
spec:
  gatewayClassName: limen
  listeners:
    - { name: http, port: 80, protocol: HTTP }
    - name: https
      port: 443
      protocol: HTTPS
      tls: { certificateRefs: [{ name: shop-certificate }] }
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: orders, namespace: shop }
spec:
  parentRefs: [{ name: web }]
  hostnames: [shop.example.com]
  rules:
    - matches: [{ path: { type: PathPrefix, value: /orders } }]
      filters:
        - { type: ExtensionRef, extensionRef: { group: gateway.limen.dev, kind: SignIn, name: customers } }
        - { type: ExtensionRef, extensionRef: { group: gateway.limen.dev, kind: RateLimit, name: gentle } }
      backendRefs: [{ name: orders, port: 8080 }]
```

A service that speaks gRPC, over TLS:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata: { name: payments, namespace: shop }
spec:
  parentRefs: [{ name: web }]
  hostnames: [shop.example.com]
  rules:
    - matches: [{ method: { service: shop.Payments } }]
      backendRefs: [{ name: payments, port: 50051 }]
---
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata: { name: payments, namespace: shop }
spec:
  targetRefs: [{ group: "", kind: Service, name: payments }]
  validation:
    hostname: payments.shop.svc
    caCertificateRefs: [{ group: "", kind: ConfigMap, name: shop-authority }]   # its ca.crt
```

The two filters of the HTTPRoute are the gateway's own kinds, for what the Gateway
API leaves out:

```yaml
apiVersion: gateway.limen.dev/v1
kind: SignIn
metadata: { name: customers, namespace: shop }
spec:
  issuer: https://id.example.com      # its keys are found by OpenID Connect
  audiences: [shop]
  claims: [{ name: groups, values: [customers] }]
  headers: [{ name: X-User, claim: sub }]
---
apiVersion: gateway.limen.dev/v1
kind: RateLimit
metadata: { name: gentle, namespace: shop }
spec: { requests: 100, per: 1m, burst: 20, by: Claim, name: sub }
```

- **Routing.** By host, path, method, headers and query; weights between
  services; redirects, rewrites, changed headers, CORS, mirrors, timeouts and
  retries. It passes the Gateway API's own conformance tests: see below.
- **gRPC.** A GRPCRoute sends calls on by service, method, headers and host.
  Calls stream both ways, with their trailers, for as long as they take. What
  the gateway itself has to say (no route, no pod, too many requests) arrives
  as a gRPC status.
- **HTTP/2.** Clients may use it on every port: over TLS when they agree to
  it, and without TLS when they begin with it, as gRPC clients do. A service
  is asked over HTTP/2 when a GRPCRoute leads to it or its port has the
  `appProtocol` `kubernetes.io/h2c`, whatever the client speaks.
- **Balancing.** The pods of a service take turns, for each request and each
  gRPC call, also when they come over one connection. A change of pods or
  routes takes effect without a restart, and drops no connection.
- **TLS.** Several certificates on a port, chosen by the name a client asks
  for, and new ones taken up while it runs. cert-manager's Secrets will do.
- **TLS to services.** A BackendTLSPolicy says which name a service's
  certificate must have and who must have signed it: the authorities in a
  ConfigMap, or those everyone trusts. A service whose certificate does not
  fit gets no request.
- **Sign-in.** A request needs a token (a JWT) that the issuer signed. One
  without gets a 401, one that lacks a claim a 403. What the token says can go
  on to the service as headers, and those a client made up are taken out.
- **Rate limits.** By address, header, claim or for everyone together. A
  client over its limit gets a 429 with `Retry-After`. Each proxy counts by
  itself, so with two of them a client may get twice as much.
- **Bodies of any size.** Requests and answers pass through in pieces, so
  uploads, downloads, server-sent events and WebSockets need no more memory
  than small ones.
- **A mistake shuts a route, not the others.** A filter that names a SignIn
  or RateLimit which is not there answers 500, not the service without it, and
  the route's status says why.
- **What you see.** Conditions in the statuses of Gateways and routes, and
  `/metrics`, `/healthz` and `/ready` on port 60999 of each pod.

## How it works

One program runs as two parts. The *controller* (two pods, one of which
leads) makes a Deployment and a Service for each Gateway, in its own
namespace, and writes the statuses. The *proxies* in those Deployments follow
the cluster by themselves, so they go on, and learn of new pods, while the
controller is away. A proxy may read Gateways, routes, services, ConfigMaps
(for the authorities of BackendTLSPolicies) and its own Secret, which holds
copies of the certificates its Gateway names; it may read no other Secret and
write nothing.

A proxy that is told to stop lets its clients know, answers what is under way
and then ends, so replacing one fails no call. gRPC calls that are still open
25 seconds later are cut off.

`main.lmn` lists the files, and what each is for.

## Run it

```sh
limen build --target linux-amd64 main.lmn -o deploy/gateway-amd64
docker build -t limen-gateway deploy       # and push or load it
# the kinds of the Gateway API, once for each cluster
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.1/standard-install.yaml
kubectl apply -f deploy/install.yaml       # with your image in it, twice
kubectl apply -f deploy/example.yaml
kubectl get gateway web                    # its address, once it has one
curl http://ADDRESS/hello
```

The controller takes three settings from its environment: `IMAGE`, what the
proxies run; `SERVICE_TYPE`, `LoadBalancer` unless you say `ClusterIP` or
`NodePort`; and `PROXY_REPLICAS`, 2 unless you say otherwise.

## Test it

`limen test` on `gateway_test.lmn` and `controller_test.lmn` runs both parts
on a cluster in memory, and on `table.lmn`, `limit.lmn` and `api.lmn` the
parts of their own.

The Gateway API has conformance tests, which run on a real cluster. Of those
of v1.7.1, all 40 core tests for HTTP pass and all 40 of the extended features
that the GatewayClass lists in its status, and for gRPC all 17 core tests and
both extended ones (run on k3s 1.34). To run them:

```sh
git clone --branch v1.7.1 https://github.com/kubernetes-sigs/gateway-api
cd gateway-api/conformance
go test . -run '^TestConformance$' -args -gateway-class=limen \
  -conformance-profiles=GATEWAY-HTTP,GATEWAY-GRPC -supported-features="$(kubectl get gatewayclass limen \
  -o jsonpath='{.status.supportedFeatures[*].name}' | tr ' ' ',')"
```

## How fast it is

Requests a second through one core, against Envoy 1.36.2 with one worker, its
access log off and a route for everything. The client was wrk, on two other
cores of the same machine, and the service one on a fourth:

| | this gateway | Envoy |
| --- | --- | --- |
| 13 bytes, 64 connections | 35,700 | 20,300 |
| the same over TLS | 31,300 | 18,100 |
| 1 MB, 16 connections | 1,920 | 1,580 |
| the same over TLS | 1,600 | 1,120 |
| memory afterwards | 21 MB | 75 MB |

That was before HTTP/2 came to it, which made the first line 2 to 5% slower.
The table does not compare HTTP/2. On another, slower machine, where the
first line was 26,000, one core did this, with no Envoy beside it:

| | requests a second |
| --- | --- |
| HTTP/2 from the client, HTTP/1.1 to the service | 14,000 |
| the same over TLS from the client | 13,800 |
| HTTP/2 to the service too | 7,000 |
| HTTP/1.1 from the client, TLS to the service | 20,700 |
| gRPC calls with one message each way | 6,400 |

Envoy does more than this gateway does, so take it as a sign that the gateway
is not what holds a service up, and no more than that.

## What it does not do

- HTTP/3. Trailers go through where both sides speak HTTP/2, and are dropped
  where one speaks HTTP/1.1.
- Of the Gateway API's kinds: TLSRoute, TCPRoute, UDPRoute and ListenerSet.
- In a BackendTLSPolicy, `subjectAltNames`: a policy with them is not
  accepted, and its service gets no request. Nor does the gateway show a
  certificate of its own to services.
- Services of the type ExternalName, which could name any host at all.
- A request is mirrored when its whole body came at once, as small ones do.
  A large upload is not.
