#!/bin/sh
# The site operator (examples/site_operator.lmn) in a real cluster, with no
# kubectl proxy: it reads its service account and speaks TLS to the API
# server itself. Creates a kind cluster, builds the image
# (examples/k8s/Dockerfile) and loads it into the cluster, applies the CRD,
# the operator and a site, and waits for the site's objects and status.
# The operator runs as two replicas: one holds the Lease and acts, the other
# waits, and takes over when the leader's pod is deleted.
# Then, from the host, examples/kube_list.lmn lists the sites and the
# operator makes one pass with the cluster's kubeconfig (kube.from_config),
# each granted that file's directory and the API server's address alone.
# Needs Docker, kind, kubectl and dune (it builds bin/main.exe). The cluster is deleted at the end.
#   sh test/integration/kind.sh
set -e
cd "$(dirname "$0")/../.."
cluster=limen-kind
image=limen-site-operator:dev
ctx=kind-$cluster
kc() { kubectl --context "$ctx" "$@"; }
tmp=$(mktemp -d)
cleanup() {
  kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
fail() {
  echo "kind: $1"
  echo "--- the operator's pods"
  kc -n limen-system get pods -o wide 2>&1 || true
  echo "--- the lease"
  kc -n limen-system get lease site-operator -o yaml 2>&1 || true
  echo "--- the operators' logs"
  kc -n limen-system logs -l app.kubernetes.io/name=site-operator --prefix --tail=50 2>&1 || true
  echo "--- the site"
  kc get staticsite hello -o yaml 2>&1 || true
  exit 1
}
kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
dune build ./bin/main.exe
limen=$PWD/_build/default/bin/main.exe
kind create cluster --name "$cluster" --wait 120s
docker build -f examples/k8s/Dockerfile -t "$image" .
kind load docker-image "$image" --name "$cluster"
kc apply -f examples/k8s/staticsite-crd.yaml
kc wait --for condition=established --timeout=60s crd/staticsites.limen.dev
kc apply -f examples/k8s/operator.yaml
kc apply -f examples/k8s/hello-site.yaml
# the ConfigMap, the Deployment, the Service and the status, within 120 s
i=0
until kc get configmap hello-html >/dev/null 2>&1 &&
  kc get deployment hello >/dev/null 2>&1 &&
  kc get service hello >/dev/null 2>&1 &&
  [ -n "$(kc get staticsite hello -o jsonpath='{.status.message}' 2>/dev/null)" ]; do
  i=$((i + 1))
  [ $i -lt 120 ] || fail "the operator did not reconcile hello within 120 s"
  sleep 1
done
if pgrep -f "kubectl.* proxy" >/dev/null 2>&1; then
  fail "a kubectl proxy is running"
fi
# one replica leads: the Lease names one of the operator's pods
pods=$(kc -n limen-system get pods -l app.kubernetes.io/name=site-operator -o jsonpath='{.items[*].metadata.name}')
leader=$(kc -n limen-system get lease site-operator -o jsonpath='{.spec.holderIdentity}' 2>/dev/null) ||
  fail "no lease site-operator"
case " $pods " in
*" $leader "*) ;;
*) fail "the lease's holder \`$leader\` is not one of the operator's pods ($pods)" ;;
esac
# and the other waits, seeing who leads, within 60 s
follower=
for p in $pods; do [ "$p" = "$leader" ] || follower=$p; done
[ -n "$follower" ] || fail "only one operator pod: $pods"
i=0
until kc -n limen-system logs "$follower" 2>/dev/null | grep -q " $leader leads$"; do
  i=$((i + 1))
  [ $i -lt 60 ] || fail "the follower $follower did not see $leader lead within 60 s"
  sleep 1
done
echo "kind: $leader leads and $follower waits"
# a status alone could hide a refused request or a restart: the log must
# show none, and the pod must not have restarted
log=$(kc -n limen-system logs "$leader" 2>&1) || fail "cannot read the operator's log"
if printf '%s\n' "$log" | grep -q -e '403' -e 'failed, retry'; then
  fail "the operator's log shows a 403 or a failed sync"
fi
restarts=$(kc -n limen-system get pods -l app.kubernetes.io/name=site-operator \
  -o jsonpath='{range .items[*]}{.status.containerStatuses[*].restartCount}{"\n"}{end}')
[ -n "$restarts" ] || fail "no operator pod"
for r in $restarts; do
  [ "$r" -eq 0 ] || fail "the operator restarted ($r times)"
done
echo "--- the operator's log"
printf '%s\n' "$log"
echo "--- restarts: $restarts"
echo "--- status: $(kc get staticsite hello -o jsonpath='{.status.message}')"
echo "kind: the operator reconciled hello without a proxy"
# told to stop, the leader ends by itself (Kubernetes would kill it after
# 30 s) and gives up the lease, which the follower takes at once
pod=$leader
kc -n limen-system logs -f "$pod" >"$tmp/last.log" 2>&1 &
logs=$!
sleep 1
start=$(date +%s)
kc -n limen-system delete pod "$pod" --timeout=60s
took=$(($(date +%s) - start))
wait $logs || true
tail -n 1 "$tmp/last.log" | grep -q ' stopped$' || fail "the operator did not stop by itself: $(tail -n 3 "$tmp/last.log")"
[ "$took" -lt 15 ] || fail "the operator's pod took $took s to stop"
echo "kind: the operator's pod stopped in $took s"
grep -q 'gave up the lease$' "$tmp/last.log" || fail "the leader did not give up the lease: $(tail -n 3 "$tmp/last.log")"
i=0
until holder=$(kc -n limen-system get lease site-operator -o jsonpath='{.spec.holderIdentity}' 2>/dev/null) &&
  [ -n "$holder" ] && [ "$holder" != "$leader" ]; do
  i=$((i + 1))
  [ $i -lt 15 ] || fail "no replica took over the lease within 15 s of $leader stopping"
  sleep 1
done
echo "kind: $holder took over the lease"
# outside the cluster: the kubeconfig kind writes, whose server is
# https://127.0.0.1:PORT, read through a grant to its directory
kind get kubeconfig --name "$cluster" >"$tmp/config"
server=$(sed -n 's/^ *server: *//p' "$tmp/config" | head -n 1)
case $server in
https://127.0.0.1:*) ;;
*) fail "the kubeconfig's server is $server, not https://127.0.0.1:PORT" ;;
esac
sites=$("$limen" run examples/kube_list.lmn --grant "fs=$tmp:ro" --grant "net=${server#https://}" \
  -- /apis/limen.dev/v1/staticsites 2>&1) || fail "kube_list failed: $sites"
echo "--- the sites, from the host through $server"
printf '%s\n' "$sites"
printf '%s\n' "$sites" | grep -qx 'default/hello' || fail "kube_list did not list default/hello"
echo "kind: a client from the kubeconfig listed hello from the host"
# the operator itself, outside the cluster: one pass from the kubeconfig
pass=$("$limen" run examples/site_operator.lmn --grant "fs=$tmp:ro" --grant "net=${server#https://}" \
  -- once 2>&1) || fail "the operator's pass from the host failed: $pass"
echo "--- the operator's pass from the host"
printf '%s\n' "$pass"
echo "kind: the operator made a pass from the kubeconfig"
