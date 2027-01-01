#!/bin/sh
# The kafka module against three real brokers in Docker: every login with and
# without TLS, and then sending and consuming while two of the brokers and one
# of the consumers are killed, after which no message may be lost, be there
# twice or be out of order, and every one must have been handled.
#   sh test/integration/kafka.sh [IMAGE]
# IMAGE is apache/kafka:4.1.1 by default. It takes about two minutes. The
# brokers listen on 127.0.0.1, ports 21092 to 23094, and are removed at the
# end.
set -e
cd "$(dirname "$0")/../.."
sh bootstrap/build.sh
limen=$PWD/_build/limen
image=${1:-apache/kafka:4.1.1}
here=$PWD/test/integration/kafka
out=$(mktemp -d)
net=limen-it-kafka
sent= one= two= three=
cleanup() {
  kill $sent $one $two $three >/dev/null 2>&1 || true
  docker rm -f $net-1 $net-2 $net-3 >/dev/null 2>&1 || true
  docker network rm $net >/dev/null 2>&1 || true
  rm -rf "$out"
}
trap cleanup EXIT
docker rm -f $net-1 $net-2 $net-3 >/dev/null 2>&1 || true
docker network rm $net >/dev/null 2>&1 || true
chmod 755 "$out"
(cd "$out" &&
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 1 -subj "/CN=limen test ca" 2>/dev/null &&
  openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=localhost" 2>/dev/null &&
  printf "subjectAltName=DNS:localhost\n" > ext.cnf &&
  openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.crt -days 1 -extfile ext.cnf 2>/dev/null &&
  cat server.key server.crt > store.pem && chmod 644 store.pem)
docker network create $net >/dev/null
plain=org.apache.kafka.common.security.plain.PlainLoginModule
scram=org.apache.kafka.common.security.scram.ScramLoginModule
token=org.apache.kafka.common.security.oauthbearer.OAuthBearerLoginModule
for n in 1 2 3; do
  cat > "$out/$n.properties" <<EOF
process.roles=broker,controller
node.id=$n
controller.quorum.voters=1@$net-1:9095,2@$net-2:9095,3@$net-3:9095
listeners=INSIDE://:9091,PLAINTEXT://:9092,LOGIN://:9093,LOGINTLS://:9094,CONTROLLER://:9095
advertised.listeners=INSIDE://$net-$n:9091,PLAINTEXT://127.0.0.1:2${n}092,LOGIN://localhost:2${n}093,LOGINTLS://localhost:2${n}094
listener.security.protocol.map=INSIDE:PLAINTEXT,PLAINTEXT:PLAINTEXT,LOGIN:SASL_PLAINTEXT,LOGINTLS:SASL_SSL,CONTROLLER:PLAINTEXT
controller.listener.names=CONTROLLER
inter.broker.listener.name=INSIDE
offsets.topic.replication.factor=3
offsets.topic.num.partitions=6
default.replication.factor=3
min.insync.replicas=2
num.partitions=6
connections.max.reauth.ms=6000
log.dirs=/tmp/data
ssl.keystore.type=PEM
ssl.keystore.location=/conf/store.pem
sasl.enabled.mechanisms=PLAIN,SCRAM-SHA-256,SCRAM-SHA-512,OAUTHBEARER
EOF
  for l in login logintls; do
    cat >> "$out/$n.properties" <<EOF
listener.name.$l.plain.sasl.jaas.config=$plain required user_ana="pw1";
listener.name.$l.scram-sha-256.sasl.jaas.config=$scram required;
listener.name.$l.scram-sha-512.sasl.jaas.config=$scram required;
listener.name.$l.oauthbearer.sasl.jaas.config=$token required unsecuredLoginStringClaim_sub="x";
EOF
  done
  docker run -d --name $net-$n --network $net -p "127.0.0.1:2${n}092:9092" -p "127.0.0.1:2${n}093:9093" -p "127.0.0.1:2${n}094:9094" \
    -e KAFKA_HEAP_OPTS="-Xmx512m" -v "$out:/conf:ro" --entrypoint sh "$image" -c "
      [ -d /tmp/data ] || /opt/kafka/bin/kafka-storage.sh format -t MkU3OEVBNTcwNTJENDM2Qk -c /conf/$n.properties \
        --add-scram 'SCRAM-SHA-256=[name=bo,password=pw2]' --add-scram 'SCRAM-SHA-512=[name=cy,password=pw3]'
      exec /opt/kafka/bin/kafka-server-start.sh /conf/$n.properties" >/dev/null
done
"$limen" build "$here/kafka.lmn" --grant net=127.0.0.1 --grant net=localhost --grant "fs=$out" -o "$out/kafka" >/dev/null
run=$out/kafka
i=0
until $run topic >/dev/null 2>&1; do
  i=$((i + 1))
  [ $i -lt 60 ] || { echo "the brokers did not start"; docker logs $net-1 | tail -20; exit 1; }
  sleep 1
done
$run logins > "$out/logins"
diff "$here/logins.expected" "$out/logins"
echo "logins: ok"

$run send 30 > "$out/sent" &
sent=$!
$run eat > "$out/eat1" 2> "$out/say1" & one=$!
$run eat > "$out/eat2" 2> "$out/say2" & two=$!
sleep 6
docker kill $net-2 >/dev/null
sleep 5
$run eat > "$out/eat3" 2> "$out/say3" & three=$!
sleep 4
kill -9 $one
docker start $net-2 >/dev/null
sleep 8
docker kill $net-3 >/dev/null
sleep 3
kill $two
wait $sent
docker start $net-3 >/dev/null
sleep 5
kill $three
wait $two
wait $three
$run all > "$out/all"
cat "$out/sent"
python3 "$here/check.py" "$out" || { cat "$out/say1" "$out/say2" "$out/say3"; exit 1; }
