#!/bin/sh
# An operator (test/integration/cluster) in a real cluster, a managed one too:
# its lease, webhooks and a conversion between two versions, first with a
# certificate of its own and then with cert-manager's, while writes go on from
# outside through the kubeconfig's login and all of its pods are replaced.
#
#   KUBECONFIG=FILE IMAGE=REGISTRY/NAME:TAG sh test/integration/cluster.sh
#
# FILE must have one context alone, for a cluster that KUBECTL (kubectl) is
# allowed to change: it makes the namespace limen-probe, a definition, two
# webhook configurations that ask about that namespace only, and a
# ClusterRole, and takes them all away at the end. It asks before it starts,
# unless YES=1.
#   IMAGE   is pushed there, for ARCH ("amd64 arm64"), unless LOAD is set
#   LOAD    a command that loads an image into the cluster instead
#   CERTS   "own files": which certificates to try. `files` needs
#           cert-manager in the cluster, and is left out without it
#   PORT    where the pods answer webhooks. A private GKE cluster lets its
#           control plane reach 443 and 10250 of the nodes only: use 10250,
#           or add a firewall rule for 9443
#   GRANTS  more grants for the program outside the cluster, for a login by a
#           program: "exec=aws env=HOME folder=aws=$HOME/.aws ..."
set -e
cd "$(dirname "$0")/../.."
dir=test/integration/cluster
KUBECTL=${KUBECTL:-kubectl}
IMAGE=${IMAGE:-limen-cluster-probe:dev}
ARCH=${ARCH:-amd64 arm64}
PORT=${PORT:-9443}
KUBECONFIG=${KUBECONFIG:-$HOME/.kube/config}
export KUBECONFIG
ns=limen-probe
tmp=$(mktemp -d)
kc() { $KUBECTL "$@"; }
say() { echo "cluster: $1"; }
fail() {
  say "$1"
  echo "--- the operator"
  kc -n $ns get pods -o wide 2>&1 || true
  kc -n $ns logs -l app.kubernetes.io/name=cluster-probe --prefix --tail=30 2>&1 || true
  kc -n $ns get events --sort-by=.lastTimestamp 2>&1 | tail -n 15 || true
  exit 1
}
clean() {
  # while the definition is there without its webhook, nothing can be deleted
  # from it: it goes first
  kc delete crd probes.limen.dev --ignore-not-found --timeout=60s
  kc delete mutatingwebhookconfiguration,validatingwebhookconfiguration cluster-probe --ignore-not-found
  kc delete clusterrole,clusterrolebinding limen-cluster-probe --ignore-not-found
  kc delete namespace $ns --ignore-not-found --timeout=120s
}
started=
finish() {
  code=$?
  trap - EXIT
  [ -z "$started" ] || [ -n "$KEEP" ] || clean >/dev/null 2>&1 || say "could not take everything away"
  rm -rf "$tmp"
  exit $code
}
trap finish EXIT
trap 'exit 1' INT TERM
# until_ok SECONDS WHAT COMMAND...: the command succeeds within SECONDS
until_ok() {
  end=$(($(date +%s) + $1))
  what=$2
  shift 2
  until "$@" >/dev/null 2>&1; do
    [ "$(date +%s)" -lt $end ] || fail "not in time: $what"
    sleep 1
  done
  say "$what"
}
# the program outside the cluster, signed in as the kubeconfig says
outside() {
  "$tmp/probe" --grant "net=$server" $more --grant "fs=$(dirname "$KUBECONFIG"):ro" "$@"
}

kc config view --minify >"$tmp/view"
server=$(sed -n 's|^ *server: *https://||p' "$tmp/view" | sed 's|/.*||')
case $server in *:*) ;; *) server=$server:443 ;; esac
say "the cluster at $server, $(kc version | tail -n 1), $(kc get nodes --no-headers | wc -l | tr -d ' ') nodes"
kc get nodes -L kubernetes.io/arch,node.kubernetes.io/instance-type --no-headers
if [ -z "$YES" ]; then
  printf 'cluster: run the test there? [y/N] '
  read -r answer
  [ "$answer" = y ] || exit 1
fi
more=
for g in $GRANTS; do more="$more --grant $g"; done

LIMEN=${LIMEN:-limen}
"$LIMEN" build "$dir/main.lmn" -o "$tmp/probe"
cp "$dir/Dockerfile" "$tmp"
for a in $ARCH; do "$LIMEN" build --target "linux-$a" "$dir/main.lmn" -o "$tmp/operator-$a"; done
if [ -n "$LOAD" ]; then
  docker build -q -t "$IMAGE" --build-arg "TARGETARCH=${ARCH%% *}" "$tmp"
  $LOAD "$IMAGE"
else
  docker buildx build -q --push -t "$IMAGE" --platform "$(for a in $ARCH; do printf 'linux/%s,' "$a"; done | sed 's/,$//')" "$tmp"
fi

started=yes
clean >/dev/null
kc create namespace $ns
# the program outside works in this namespace: a kubeconfig of its own
kc config view --minify --flatten --raw >"$tmp/config"
KUBECONFIG=$tmp/config
kc config set-context --current --namespace=$ns >/dev/null
say "outside: $(outside -- sizes)"

leader() { kc -n $ns get lease cluster-probe -o jsonpath='{.spec.holderIdentity}'; }
apply_probe() {
  printf 'apiVersion: limen.dev/%s\nkind: Probe\nmetadata: { name: %s, namespace: %s }\nspec: { %s }\n' "$1" "$2" "$ns" "$3" | kc apply -f - 2>&1
}
hosts() { [ "$(kc -n $ns get configmap "$1" -o jsonpath='{.data.hosts}')" = "$2" ]; }
restarts() {
  kc -n $ns get pods -l app.kubernetes.io/name=cluster-probe -o jsonpath='{range .items[*]}{.status.containerStatuses[*].restartCount}{"\n"}{end}' | grep -v '^0$' | wc -l | tr -d ' '
}

# cert-manager renews the certificate, and the pods use it with no restart and
# no failed write. The kubelet takes up to two minutes to bring it to them.
renew() {
  secret() { kc -n $ns get secret cluster-probe-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial; }
  before=$(secret)
  # as `cmctl renew` does
  kc -n $ns patch certificate cluster-probe --subresource=status --type=merge -p "{\"status\":{\"conditions\":[{\"type\":\"Issuing\",\"status\":\"True\",\"reason\":\"ManuallyTriggered\",\"message\":\"renewed by cluster.sh\",\"lastTransitionTime\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}]}}" >/dev/null
  renewed() { [ "$(secret)" != "$before" ]; }
  until_ok 60 "cert-manager renewed the certificate" renewed
  outside -- write 170 >"$tmp/writes" 2>&1 &
  writes=$!
  kc -n $ns port-forward deploy/cluster-probe 19443:$PORT >/dev/null 2>&1 &
  forward=$!
  served() { [ "$(openssl s_client -connect 127.0.0.1:19443 </dev/null 2>/dev/null | openssl x509 -noout -serial)" = "$(secret)" ]; }
  until_ok 170 "a pod answers with it, with no restart" served
  kill $forward
  wait $writes || fail "writes failed while the certificate changed: $(sort "$tmp/writes" | uniq -c | sort -rn | head -n 5)"
  say "meanwhile: $(tail -n 1 "$tmp/writes")"
}

try() {
  certificate=$1
  say "----- the certificate: $certificate"
  kc apply -f "$dir/crd.yaml"
  optional=true
  if [ "$certificate" = files ]; then
    optional=false
    kc apply -f "$dir/certificate.yaml"
  fi
  sed -e "s|@IMAGE@|$IMAGE|" -e "s|@PORT@|$PORT|" -e "s|@CERTIFICATE@|$certificate|" -e "s|@OPTIONAL@|$optional|" "$dir/operator.yaml" | kc apply -f - >/dev/null
  if [ "$certificate" = files ]; then
    for x in crd/probes.limen.dev validatingwebhookconfiguration/cluster-probe mutatingwebhookconfiguration/cluster-probe; do
      kc annotate $x cert-manager.io/inject-ca-from=$ns/cluster-probe >/dev/null
    done
  fi
  kc -n $ns rollout status deploy/cluster-probe --timeout=180s >/dev/null || fail "the operator's pods are not ready"
  until_ok 60 "the API server asks the webhooks" apply_probe v2 first 'size: 1'
  until_ok 30 "a change by the webhook reached the ConfigMap" hosts first first.example.com
  apply_probe v2 huge 'size: 51' >"$tmp/said" && fail "a Probe that is too large was taken"
  grep -q 'spec.size: at most 50' "$tmp/said" || fail "refused for another reason: $(cat "$tmp/said")"
  say "a Probe that is too large is refused"
  apply_probe v2 many 'size: 2, hosts: [a, b]' >/dev/null
  [ "$(kc -n $ns get probes.v1.limen.dev many -o jsonpath='{.spec.host}')" = a ] || fail "v1 does not have the first host"
  apply_probe v1 old 'size: 3, host: old.example.com' >/dev/null || fail "v1 was not taken"
  until_ok 30 "a Probe written in v1 is read in v2" hosts old old.example.com
  say "$(leader) leads"

  # writes from outside while all pods are replaced, twice
  outside -- write 60 >"$tmp/writes" 2>&1 &
  writes=$!
  sleep 3
  kc -n $ns rollout restart deploy/cluster-probe >/dev/null
  kc -n $ns rollout status deploy/cluster-probe --timeout=120s >/dev/null || fail "the restart did not end"
  kc -n $ns rollout restart deploy/cluster-probe >/dev/null
  kc -n $ns rollout status deploy/cluster-probe --timeout=120s >/dev/null || fail "the second restart did not end"
  wait $writes || fail "writes failed while the pods were replaced: $(sort "$tmp/writes" | uniq -c | sort -rn | head -n 5)"
  say "during two restarts: $(tail -n 1 "$tmp/writes")"

  # the leader dies without a word
  was=$(leader)
  kc -n $ns delete pod "$was" --grace-period=0 --force >/dev/null 2>&1
  other_leads() { now=$(leader) && [ -n "$now" ] && [ "$now" != "$was" ]; }
  until_ok 60 "another replica leads" other_leads
  until_ok 30 "and it works" apply_probe v2 after 'size: 5, hosts: [after]'
  until_ok 30 "on what is new" hosts after after
  [ "$certificate" != files ] || renew
  [ "$(restarts)" = 0 ] || fail "a container of the operator restarted"
  kc -n $ns logs -l app.kubernetes.io/name=cluster-probe --tail=-1 >"$tmp/log"
  if grep -i -e ' 403 ' -e panic "$tmp/log"; then fail "the operator's log has a refusal or a panic"; fi
  kc delete crd probes.limen.dev --timeout=60s >/dev/null
  kc -n $ns delete deploy cluster-probe >/dev/null
}

if [ -z "$CERTS" ]; then
  CERTS=own
  if kc get crd certificates.cert-manager.io >/dev/null 2>&1; then CERTS="own files"; else say "no cert-manager here: its certificates are left out"; fi
fi
for c in $CERTS; do try "$c"; done
say "all of it passed"
