#!/bin/sh
# The Vitess operator (examples/vitess_operator) in a real cluster, with
# real Vitess: a database over two shards, rows on both, a primary killed
# while rows are written, a change that starts every server again meanwhile,
# backups to an S3 server, a disk that is lost, two shards made four and two
# again while rows are written, with vtctld killed as it hands them over, a
# password reset, a name that is taken, the end of it all, and the database
# made again from its backups. Needs Docker, kubectl, zig, some 10 GB of
# memory, and kind, whose cluster it makes and deletes at the end:
#   sh test/integration/vitess-operator.sh
# or, with KUBECTL and LOAD set, a cluster that is there already, which has
# to be one to throw away. LOAD gets the name of an image to load:
#   KUBECTL="kubectl --context test" LOAD="minikube image load" sh ...
set -e
cd "$(dirname "$0")/../.."
op=examples/vitess_operator
cluster=limen-vitess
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
say() { echo "vitess-operator: $1"; }
fail() {
  say "$1"
  echo "--- the operator"
  kc -n limen-vitess logs -l app.kubernetes.io/name=vitess-operator --prefix --tail=60 2>&1 || true
  echo "--- the cluster"
  kc -n shop get vtc,pods -o wide 2>&1 || true
  kc -n shop get vtc -o yaml 2>&1 || true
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
reason() { [ "$(kc -n shop get vtc "$1" -o jsonpath='{.status.conditions[0].reason}')" = "$2" ]; }
primary() { kc -n shop get vtc commerce -o jsonpath="{.status.shards[$1].primary}"; }
password() { kc -n shop get secret commerce-app -o jsonpath='{.data.password}' | base64 -d; }
# As an application does: over the network, through a vtgate, from a pod of
# its own.
sql() {
  kc -n shop exec client -- mysql -h commerce -P 3306 -u commerce "-p$(password)" -NBe "$1" "${2:-commerce}" 2>"$tmp/sql.err" ||
    { cat "$tmp/sql.err" >&2; return 1; }
}
is() { got=$(sql "$1" "$3") && [ "$got" = "$2" ]; }
moved() { now=$(primary 0) && [ -n "$now" ] && [ "$now" != "$1" ]; }
updated() {
  kc -n shop get pods -l limen.dev/vitess=commerce -o jsonpath='{range .items[*]}{.metadata.name} {.spec.containers[0].resources.requests.memory}{"\n"}{end}' |
    grep -- '-x-80-\|-80-x-' | grep -vc 300Mi | grep -qx 0
}
gone() { [ -z "$(kc -n shop get pods -l "limen.dev/vitess=$1" -o name)" ]; }

if [ -z "$SKIP_BUILD" ]; then
  arch=$(uname -m | sed -e s/x86_64/amd64/ -e s/aarch64/arm64/)
  if [ -z "$LIMEN" ]; then
    sh bootstrap/build.sh
    LIMEN=$PWD/_build/limen
  fi
  "$LIMEN" build --target "linux-$arch" "$op/main.lmn" -o "$op/deploy/operator-$arch"
  docker build -q -t limen-vitess-operator:dev --build-arg "TARGETARCH=$arch" "$op/deploy"
  $LOAD limen-vitess-operator:dev
fi
kc apply -f "$op/deploy/crd.yaml"
kc wait --for condition=established --timeout=60s crd/vitessclusters.limen.dev
kc apply -f "$op/deploy/operator.yaml"
kc -n limen-vitess rollout restart deploy/vitess-operator
kc -n limen-vitess rollout status deploy/vitess-operator --timeout=120s

# --- made, and split
sed 's/10Gi/1Gi/' "$op/deploy/example.yaml" | kc apply -f -
kc -n shop run client --image=vitess/lite:v24.0.6 --restart=Never --command -- sleep infinity
until_ok 400 "a cluster of two shards is ready" reason commerce Ready
kc -n shop wait pod/client --for=condition=ready --timeout=60s
sql "CREATE TABLE customer (customer_id BIGINT PRIMARY KEY, name VARCHAR(64)); CREATE TABLE orders (order_id BIGINT PRIMARY KEY, customer_id BIGINT)"
sleep 6 # vtgate learns of new tables from the vttablets
sql "INSERT INTO customer VALUES (1,'a'),(2,'b'),(3,'c'),(4,'d'),(5,'e'),(6,'f'),(7,'g'),(8,'h')"
sql "INSERT INTO orders VALUES (1,1),(2,2),(3,3),(4,4),(5,5),(6,6),(7,7),(8,8)"
is "SELECT COUNT(*) FROM customer" 8 || fail "not 8 customers"
is "SELECT COUNT(*) FROM customer c JOIN orders o ON c.customer_id = o.customer_id" 8 || fail "the join is not 8 rows"
low=$(sql "SELECT COUNT(*) FROM customer" "commerce/-80")
high=$(sql "SELECT COUNT(*) FROM customer" "commerce/80-")
[ "$low" -gt 0 ] && [ "$high" -gt 0 ] && [ $((low + high)) = 8 ] || fail "8 rows are $low and $high on the shards"
say "8 rows are $low on one shard and $high on the other"

# --- a writer that goes on: every row whose INSERT was answered with OK has
# to be there at the end
cat >"$tmp/writer.sh" <<'IN'
i=1000
: >/tmp/ok; : >/tmp/failed; rm -f /tmp/stop
while [ ! -e /tmp/stop ]; do
  i=$((i + 1))
  s=$(date +%s%N)
  if timeout 60 mysql -h commerce -u commerce "-p$1" -e "INSERT INTO customer VALUES ($i,'w')" commerce 2>>/tmp/failed; then
    echo "$i $((($(date +%s%N) - s) / 1000000))" >>/tmp/ok
  fi
done
touch /tmp/done
IN
client() { kc -n shop exec client -- bash -c "$1"; }
start_writer() {
  client "rm -f /tmp/done; cat >/tmp/writer.sh <<'IN'
$(cat "$tmp/writer.sh")
IN
nohup bash /tmp/writer.sh '$(password)' >/dev/null 2>&1 &"
}
# WHAT: stop it, and compare what it was told with what is there
check_writer() {
  client "touch /tmp/stop; until [ -e /tmp/done ]; do sleep 0.1; done"
  n=$(client "wc -l </tmp/ok")
  slowest=$(client "sort -k2 -n /tmp/ok | tail -1 | cut -d' ' -f2")
  bad=$(client "grep -c ERROR /tmp/failed || true")
  client "cut -d' ' -f1 /tmp/ok" | sort >"$tmp/told"
  # Vitess returns 10,000 rows of a shard at most, and changes as many
  : >"$tmp/there"
  from=1000
  while [ "$from" -lt $((1000 + n + bad + 5000)) ]; do
    sql "SELECT customer_id FROM customer WHERE customer_id > $from AND customer_id <= $((from + 5000))" >>"$tmp/there"
    sql "DELETE FROM customer WHERE customer_id > $from AND customer_id <= $((from + 5000))"
    from=$((from + 5000))
  done
  sort -o "$tmp/there" "$tmp/there"
  lost=$(comm -23 "$tmp/told" "$tmp/there" | wc -l)
  [ "$n" -gt 0 ] || fail "$1: no row was written"
  say "$1: $n rows written, the slowest in $slowest ms; $bad failed; $lost lost"
  [ "$bad" = 0 ] || client "grep ERROR /tmp/failed | cut -c1-200 | sort | uniq -c | sort -rn | head -3"
  [ "$lost" = 0 ] || fail "$1: rows were lost"
}

# --- a primary dies, with no time to say goodbye
start_writer
sleep 3
was=$(primary 0)
kc -n shop delete pod "$was" --grace-period=0 --force 2>/dev/null
until_ok 60 "the primary $was was killed, and another took its place" moved "$was"
until_ok 180 "all servers are up again" reason commerce Ready
check_writer "a primary killed"

# --- every server starts again, for a change: backups are asked for too
kc apply -f - <<'IN'
apiVersion: v1
kind: Namespace
metadata: { name: s3 }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: s3, namespace: s3 }
spec:
  selector: { matchLabels: { app: s3 } }
  template:
    metadata: { labels: { app: s3 } }
    spec:
      containers:
        - name: s3
          image: versity/versitygw:v1.12.0
          command: [sh, -c, 'mkdir -p /data/backups && exec versitygw --port :7070 --access test --secret testsecret posix /data']
          readinessProbe: { tcpSocket: { port: 7070 }, periodSeconds: 1 }
          volumeMounts: [{ name: data, mountPath: /data }]
      volumes: [{ name: data, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: s3, namespace: s3 }
spec: { selector: { app: s3 }, ports: [{ port: 7070 }] }
IN
kc -n s3 rollout status deploy/s3 --timeout=120s
kc -n shop create secret generic backups --from-literal=accessKeyId=test --from-literal=secretAccessKey=testsecret
backup='"backup":{"bucket":"backups","endpoint":"http://s3.s3.svc:7070","forcePathStyle":true,"secretName":"backups","keep":1}'
start_writer
kc -n shop patch vtc commerce --type=merge -p "{\"spec\":{$backup,\"mysqlResources\":{\"requests\":{\"cpu\":\"50m\",\"memory\":\"300Mi\"}}}}"
until_ok 30 "a change is being made" reason commerce Updating
until_ok 400 "every MySQL server started again" updated
until_ok 180 "and the cluster is ready" reason commerce Ready
check_writer "every server started again"

# --- backups, while rows are written
back_up() {
  for i in x-80 80-x; do kc -n shop create job "--from=cronjob/commerce-$i-backup" "$1-$i"; done
  kc -n shop wait "job/$1-x-80" "job/$1-80-x" --for=condition=complete --timeout=180s || fail "no backup"
}
backed_up() { kc -n shop get vtc commerce -o jsonpath='{.status.shards[*].lastBackup}' | grep -q ' '; }
start_writer
back_up first
check_writer "both shards backed up"
until_ok 60 "the status says when" backed_up
back_up second
for i in -80 80-; do
  [ "$(client "/vt/bin/vtctldclient --server commerce-vtctld:15999 GetBackups commerce/$i" | grep -c .)" = 1 ] || fail "not 1 backup of $i"
done
say "the older backups are removed"

# --- a disk is lost, and the logs do not go back to the start
mysql_of() { kc -n shop exec "$1" -c mysqld -- sh -c 'mysql -S "$(ls /vt/vtdataroot/vt_*/mysql.sock)" -u vt_dba -NBe "$0"' "$2"; }
for i in 0 1 2; do mysql_of "commerce-x-80-$i" "FLUSH BINARY LOGS; PURGE BINARY LOGS BEFORE NOW() + INTERVAL 1 DAY"; done
hurt=commerce-x-80-0
[ "$(primary 0)" != "$hurt" ] || hurt=commerce-x-80-1
sql "INSERT INTO customer VALUES (9,'i'),(10,'j'),(11,'k'),(12,'l')"
kc -n shop delete pvc "data-$hurt" --wait=false
kc -n shop delete pod "$hurt" --grace-period=0 --force 2>/dev/null
count="SELECT COUNT(*) FROM vt_commerce.customer"
filled() { [ "$(mysql_of "$hurt" "$count")" = "$(mysql_of "$(primary 0)" "$count")" ]; }
until_ok 180 "$hurt lost its disk, and has all the rows again" filled
until_ok 60 "and is up" reason commerce Ready
sql "DELETE FROM customer WHERE customer_id > 8"

# --- the operator dies
leader=$(kc -n limen-vitess get lease vitess-operator -o jsonpath='{.spec.holderIdentity}')
kc -n limen-vitess delete pod "$leader" --grace-period=0 --force 2>/dev/null
other() { l=$(kc -n limen-vitess get lease vitess-operator -o jsonpath='{.spec.holderIdentity}') && [ -n "$l" ] && [ "$l" != "$leader" ]; }
until_ok 60 "another operator leads" other

# --- the VSchema is put back
client "/vt/bin/vtctldclient --server commerce-vtctld:15999 ApplyVSchema --vschema '{\"sharded\":true}' commerce" >/dev/null
back() { client "/vt/bin/vtctldclient --server commerce-vtctld:15999 GetVSchema commerce" | grep -q xxhash; }
until_ok 60 "a VSchema changed by hand is put back" back

# --- a new password
old=$(password)
kc -n shop patch secret commerce-app --type=json -p '[{"op":"remove","path":"/data/password"}]'
kc -n shop annotate vtc commerce "touched=$(date +%s)" --overwrite
# each vtgate reads it in its own time, and any of them may answer
new() {
  [ -n "$(password)" ] && [ "$(password)" != "$old" ] || return 1
  for _ in 1 2 3 4 5 6 7 8 9 10; do is "SELECT 1" 1 || return 1; done
}
until_ok 180 "a new password works" new

# --- someone else's objects are left alone
kc -n shop create service clusterip taken --tcp=80 2>/dev/null || true
kc apply -f - <<'IN'
apiVersion: limen.dev/v1
kind: VitessCluster
metadata: { name: taken, namespace: shop }
spec: { keyspace: other, topologyServers: 1 }
IN
until_ok 30 "a name that is taken is refused" reason taken Refused
kc -n shop delete vtc taken
[ "$(kc -n shop get service taken -o jsonpath='{.spec.ports[0].port}')" = 80 ] || fail "the other's Service was changed"

# --- more shards, and fewer
if kc -n shop patch vtc commerce --type=merge -p '{"spec":{"shards":3}}' 2>/dev/null; then fail "3 shards were not refused"; fi
split() { kc -n shop patch vtc commerce --type=merge -p "{\"spec\":{\"shards\":$1}}"; }
serve() { [ "$(kc -n shop get vtc commerce -o jsonpath='{.status.shards[*].name}')" = "$1" ] && reason commerce Ready; }
drop_disks() { for i in "$@"; do kc -n shop delete pvc "data-commerce-$i-0" "data-commerce-$i-1" "data-commerce-$i-2"; done; }
copying() { kc -n shop get vtc commerce -o jsonpath='{.status.conditions[0].message}' | grep -q "the rows"; }
sql "CREATE TABLE extra (id BIGINT PRIMARY KEY)"
split 4
until_ok 60 "a table the VSchema does not know holds up a change of shards" reason commerce ReshardRefused
sql "DROP TABLE extra"
start_writer
until_ok 240 "the rows go to four shards" copying
split 2
until_ok 120 "and stay where they were, as the change is taken back" serve "-80 80-"
split 4
until_ok 400 "four shards have the rows" serve "-40 40-80 80-c0 c0-"
check_writer "two shards made four"
is "SELECT COUNT(*) FROM customer c JOIN orders o ON c.customer_id = o.customer_id" 8 || fail "the join is not 8 rows"
split 2
until_ok 60 "the disks of the old shards are in the way" reason commerce ReshardRefused
drop_disks x-80 80-x
start_writer
control() { kc -n shop get pods -o name | grep commerce-vtctld; }
until_ok 240 "the rows go to two shards" copying
# it says so in its log
timeout 300 $KUBECTL -n shop logs -f --since=1s "$(control)" | {
  grep -q "Stopping source writes" || fail "not in time: the hand-over to two shards"
  kc -n shop delete "$(control)" --grace-period=0 --force 2>/dev/null
}
until_ok 400 "two shards have the rows, and vtctld was killed as it handed them over" serve "-80 80-"
check_writer "four shards made two"
drop_disks x-40 40-80 80-c0 c0-x
until_ok 180 "both are backed up" backed_up
back_up last

# --- deleted, and made again on the disks it left
kc -n shop delete vtc commerce
until_ok 180 "deleted, with its pods" gone commerce
[ "$(kc -n shop get pvc -o name | wc -l)" = 9 ] || fail "not all 9 disks were left"
sed 's/10Gi/1Gi/' "$op/deploy/example.yaml" | sed 's/^spec:/spec:\n  deletionPolicy: Delete/' | kc apply -f -
until_ok 400 "made again" reason commerce Ready
until_ok 60 "its rows are still there" is "SELECT COUNT(*) FROM customer" 8
kc -n shop delete vtc commerce
nodisk() { [ -z "$(kc -n shop get pvc -o name)" ]; }
until_ok 180 "deleted with its disks, as asked" nodisk

# --- made again from its backups, with no disk left
sed 's/10Gi/1Gi/' "$op/deploy/example.yaml" | sed "s|^spec:|spec:\n  deletionPolicy: Delete\n  backup: $(echo "$backup" | cut -d: -f2-)|" | kc apply -f -
until_ok 400 "made again from its backups" reason commerce Ready
until_ok 60 "with the rows it had then" is "SELECT COUNT(*) FROM customer" 8
kc -n shop delete vtc commerce
until_ok 180 "deleted" nodisk
say "all good"
