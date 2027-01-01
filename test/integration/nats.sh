#!/bin/sh
# The nats module against a real nats-server: publishing, queue groups,
# requests, JetStream's streams, consumers and buckets, every way to log in,
# TLS, a server that is killed and started again, and a cluster that loses
# one.
#   sh test/integration/nats.sh [nats-server]
# The server is the program named, or `nats-server` of the PATH (2.10 or
# later; `brew install nats-server`). LIMEN is the compiler, _build/limen by
# default. They listen on 127.0.0.1 only, on the ports after NATSPORT (54220
# by default). What is in nats/conf are keys made for this test alone.
set -e
server=$(command -v "${1:-nats-server}") || { echo "no nats-server" >&2; exit 2; }
cd "$(dirname "$0")/../.."
if [ -z "$LIMEN" ]; then
  sh bootstrap/build.sh
  LIMEN=$PWD/_build/limen
fi
p=${NATSPORT:-54220}
here=$PWD/test/integration/nats
out=$(mktemp -d)
pids=
builds=
cleanup() {
  [ -z "$pids" ] || kill $pids 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$out"
}
trap cleanup EXIT
(cd "$out" &&
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 1 -subj "/CN=limen test ca" 2>/dev/null &&
  openssl req -newkey rsa:2048 -nodes -keyout tls.key -out tls.csr -subj "/CN=localhost" 2>/dev/null &&
  printf "subjectAltName=DNS:localhost\n" > ext.cnf &&
  openssl x509 -req -in tls.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 -extfile ext.cnf -out tls.pem 2>/dev/null)

# start NAME [ARGS...], with the configuration on stdin; its pid in $pid
start() {
  name=$1
  shift
  cat > "$out/$name.conf"
  "$server" -c "$out/$name.conf" -a 127.0.0.1 -l "$out/$name.log" "$@" &
  pid=$!
  pids="$pids $pid"
}
start js -p $p <<EOF
jetstream { store_dir: "$out/js" }
EOF
start operator -p $((p + 1)) < "$here/conf/operator.conf"
start nkey -p $((p + 2)) <<EOF
authorization { users: [ { nkey: UBRJCMU5BXCYAOWN43RGG45B45D2SJGUFBWZF3E2ALBKLRN5CI66CPLC } ] }
EOF
start user -p $((p + 3)) <<EOF
authorization { users: [ { user: "al", password: "p@ss:w/d", permissions: {
  publish: { allow: ["ok.>", "_INBOX.>", "PRE.>"] }, subscribe: { allow: ["ok.>", "PRE.>"] } } } ] }
EOF
start token -p $((p + 4)) <<EOF
authorization { token: "s3cret" }
EOF
start tls -p $((p + 5)) <<EOF
tls { cert_file: "$out/tls.pem", key_file: "$out/tls.key" }
EOF
start a -p $((p + 6)) <<EOF
server_name: a
cluster { name: c, listen: 127.0.0.1:$((p + 8)), routes: [ "nats://127.0.0.1:$((p + 9))" ] }
EOF
first=$pid
start b -p $((p + 7)) <<EOF
server_name: b
cluster { name: c, listen: 127.0.0.1:$((p + 9)), routes: [ "nats://127.0.0.1:$((p + 8))" ] }
EOF

for t in client jetstream login restart cluster; do
  "$LIMEN" build "$here/$t.lmn" -o "$out/$t" &
  builds="$builds $!"
done
for b in $builds; do wait $b; done

# run NAME PORT: what it prints is NAME.expected
run() {
  SSL_CERT_FILE=$out/ca.pem "$out/$1" --grant "net=127.0.0.1" --grant "net=localhost" --grant "fs=$here/conf" -- $2 > "$out/$1.out" 2> "$out/$1.err" || { cat "$out/$1.err"; echo "$1: exit status"; return 1; }
  diff -u "$here/$1.expected" "$out/$1.out" && echo "ok: $1"
}
run client $p &
client=$!
run login $p &
login=$!
run cluster $((p + 6)) &
cluster=$!
sleep 1.5
kill $first
bad=0
for t in $client $login $cluster; do wait $t || bad=1; done
run jetstream $p || bad=1

# killed, and told to stop, while a program is at it
up() {
  start restart -p $((p + 10)) <<EOF
jetstream { store_dir: "$out/js2" }
EOF
}
up
sleep 1
run restart $((p + 10)) &
restart=$!
for s in KILL TERM KILL TERM; do
  sleep 2
  kill -$s $pid
  wait $pid 2>/dev/null || true
  sleep 0.7
  up
done
wait $restart || bad=1
exit $bad
