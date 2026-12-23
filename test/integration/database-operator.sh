#!/bin/sh
# The Postgres operator (examples/database_operator) in a real cluster, with
# a real Postgres: databases made, refused, kept and dropped, a deleted
# Secret, the leader killed, and Postgres away. Needs Docker, kubectl, zig
# and kind, whose cluster it makes and deletes at the end:
#   sh test/integration/database-operator.sh
# or, with KUBECTL and LOAD set, a cluster that is there already, which has
# to be one to throw away. LOAD gets the name of an image to load:
#   KUBECTL="kubectl --context test" LOAD="minikube image load" sh ...
set -e
cd "$(dirname "$0")/../.."
op=examples/database_operator
cluster=limen-databases
tmp=$(mktemp -d)
made=
cleanup() {
  [ -z "$made" ] || kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
if [ -z "$KUBECTL" ]; then
  kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  made=yes
  kind create cluster --name "$cluster" --wait 120s
  KUBECTL="kubectl --context kind-$cluster"
  LOAD="kind load docker-image --name $cluster"
fi
kc() { $KUBECTL "$@"; }
say() { echo "database-operator: $1"; }
fail() {
  say "$1"
  echo "--- the operator"
  kc -n limen-databases get pods 2>&1 || true
  kc -n limen-databases logs -l app.kubernetes.io/name=database-operator --prefix --tail=40 2>&1 || true
  echo "--- the Databases"
  kc get databases.limen.dev -A -o yaml 2>&1 || true
  exit 1
}
# until SECONDS WHAT COMMAND...: the command succeeds within SECONDS
until_ok() {
  left=$1
  what=$2
  shift 2
  until "$@" >/dev/null 2>&1; do
    left=$((left - 1))
    [ "$left" -gt 0 ] || fail "not in time: $what"
    sleep 1
  done
  say "$what"
}
sql() { kc -n pg exec statefulset/postgres -- psql -U postgres -Atc "$1"; }
is() { [ "$(sql "$1")" = "$2" ]; }
reason() { [ "$(kc -n shop get pgdb "$1" -o jsonpath='{.status.conditions[0].reason}')" = "$2" ]; }
gone() { ! kc -n shop get pgdb "$1"; }
# the Secret's url, tried from a pod's side of the network
login() {
  url=$(kc -n shop get secret "$1" -o jsonpath='{.data.url}' | base64 -d) && [ -n "$url" ] &&
    kc -n pg exec statefulset/postgres -- psql "$url" -Atc "SELECT 1"
}

arch=$(uname -m | sed -e s/x86_64/amd64/ -e s/aarch64/arm64/)
if [ -z "$LIMEN" ]; then
  sh bootstrap/build.sh
  LIMEN=$PWD/_build/limen
fi
"$LIMEN" build --target "linux-$arch" "$op/main.lmn" -o "$op/deploy/operator-$arch"
docker build -t limen-database-operator:dev --build-arg "TARGETARCH=$arch" "$op/deploy"
$LOAD limen-database-operator:dev

# Postgres, and on it a role that may make roles and databases and is no
# superuser, as a hosted Postgres gives you
kc apply -f - <<Y
apiVersion: v1
kind: Namespace
metadata: { name: pg }
---
apiVersion: v1
kind: Service
metadata: { name: postgres, namespace: pg }
spec: { selector: { app: postgres }, ports: [{ port: 5432 }] }
---
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: postgres, namespace: pg }
spec:
  serviceName: postgres
  selector: { matchLabels: { app: postgres } }
  template:
    metadata: { labels: { app: postgres } }
    spec:
      containers:
        - name: postgres
          image: postgres:17-alpine
          imagePullPolicy: IfNotPresent
          env: [{ name: POSTGRES_PASSWORD, value: root }, { name: PGDATA, value: /data/pg }]
          args: [-c, log_statement=all]
          volumeMounts: [{ name: data, mountPath: /data }]
  volumeClaimTemplates:
    - metadata: { name: data }
      spec: { accessModes: [ReadWriteOnce], resources: { requests: { storage: 1Gi } } }
Y
until_ok 180 "Postgres is up" sql "SELECT 1"
sleep 3
until_ok 30 "it has an admin" sql "CREATE ROLE admin LOGIN CREATEROLE CREATEDB PASSWORD 'admin'"
kc create namespace limen-databases
kc -n limen-databases create secret generic postgres \
  --from-literal=url='postgres://admin:admin@postgres.pg:5432/postgres?sslmode=disable'
kc apply -f "$op/deploy/crd.yaml"
kc wait --for condition=established --timeout=60s crd/databases.limen.dev
kc apply -f "$op/deploy/operator.yaml" -f "$op/deploy/example.yaml"

kc -n shop wait --for=condition=Ready --timeout=120s pgdb/orders || fail "orders is not ready"
until_ok 10 "the Secret logs in" login orders-db
password=$(kc -n shop get secret orders-db -o jsonpath='{.data.password}' | base64 -d)
kc -n pg logs statefulset/postgres >"$tmp/postgres.log" 2>&1
grep -q 'CREATE ROLE "shop_orders"' "$tmp/postgres.log" || fail "Postgres's log does not show what was run"
if grep -q "$password" "$tmp/postgres.log"; then
  fail "the password is in Postgres's log"
fi
until_ok 5 "the connection limit is set" is "SELECT datconnlimit FROM pg_database WHERE datname = 'shop_orders'" 20
until_ok 5 "other roles cannot connect" is "SELECT has_database_privilege('public', 'shop_orders', 'CONNECT')" f

kc -n shop delete secret orders-db
until_ok 15 "a deleted Secret comes back, with a password that works" login orders-db
[ "$(kc -n shop get secret orders-db -o jsonpath='{.data.password}' | base64 -d)" != "$password" ] || fail "the password is the old one"

kc apply -f - <<Y
apiVersion: limen.dev/v1
kind: Database
metadata: { name: thief, namespace: shop }
spec: { name: shop_orders, deletionPolicy: Delete }
---
apiVersion: limen.dev/v1
kind: Database
metadata: { name: kept, namespace: shop }
Y
until_ok 15 "a database that is taken is refused" reason thief Refused
until_ok 15 "one to be kept is made" reason kept Ready
kc -n shop delete pgdb thief kept --timeout=30s
until_ok 5 "both databases are still there" is "SELECT count(*) FROM pg_database WHERE datname IN ('shop_orders', 'shop_kept')" 2
kc -n shop create -f - <<Y
apiVersion: limen.dev/v1
kind: Database
metadata: { name: kept, namespace: shop }
spec: { deletionPolicy: Delete }
Y
until_ok 15 "a kept one is taken up again" reason kept Ready

leader=$(kc -n limen-databases get lease database-operator -o jsonpath='{.spec.holderIdentity}')
kc -n limen-databases delete pod "$leader" --force --grace-period=0
kc -n shop create -f - <<Y
apiVersion: limen.dev/v1
kind: Database
metadata: { name: after, namespace: shop }
spec: { deletionPolicy: Delete }
Y
until_ok 40 "the other replica took over from $leader" reason after Ready

kc -n pg scale statefulset postgres --replicas=0
kc -n pg wait --for=delete pod/postgres-0 --timeout=60s
kc -n shop delete pgdb orders kept after --wait=false
until_ok 30 "with Postgres away, a deleted Database waits" reason orders DeleteFailed
kc -n pg scale statefulset postgres --replicas=1
until_ok 90 "with Postgres back, it goes" gone orders
until_ok 60 "and the others" gone kept
until_ok 60 "and the last" gone after
until_ok 5 "no database and no role is left" is "SELECT (SELECT count(*) FROM pg_database WHERE datname LIKE 'shop%') + (SELECT count(*) FROM pg_roles WHERE rolname LIKE 'shop%')" 0
say "all well"
