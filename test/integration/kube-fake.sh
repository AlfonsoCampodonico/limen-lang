#!/bin/sh
# Whether `kube.fake` answers as a real API server does: the calls of
# test/cli/kube-fake/calls.lmn on the cluster kubectl points at, whose answers
# must be calls.txt, which the test in that directory holds the fake one to.
# Makes and deletes the namespace limen-fake. Needs kubectl, a cluster and
# `limen` (or LIMEN=PATH).
#   sh test/integration/kube-fake.sh
set -e
cd "$(dirname "$0")/../cli/kube-fake"
limen=${LIMEN:-limen}
tmp=$(mktemp -d)
kubectl create namespace limen-fake >/dev/null
kubectl proxy --port=8001 >/dev/null 2>&1 &
proxy=$!
cleanup() {
  kill "$proxy" 2>/dev/null || true
  kubectl delete namespace limen-fake --wait=false >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
sleep 2
"$limen" run real.lmn --grant net=127.0.0.1:8001 >"$tmp/answers"
diff calls.txt "$tmp/answers"
echo "kube-fake: ok"
