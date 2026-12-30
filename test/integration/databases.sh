#!/bin/sh
# The postgres, mysql and redis modules, and the stores of the session
# and schedule modules, against real servers: Postgres 17
# (with SCRAM-SHA-256, MD5 and cleartext logins), MySQL 8.4, MariaDB 11.4
# and Redis 7, in Docker, plain and over TLS (a throwaway CA, trusted
# through SSL_CERT_FILE).
#   sh test/integration/databases.sh
# The containers listen on 127.0.0.1 only and are removed at the end.
# PGPORT, REDISPORT, PGTLSPORT, REDISTLSPORT, MYSQLPORT and MARIAPORT choose
# the ports (55433, 56380, 55434, 56381, 53306 and 53307 by default).
set -e
cd "$(dirname "$0")/../.."
sh bootstrap/build.sh
limen=$PWD/_build/limen
pg=${PGPORT:-55433}
rd=${REDISPORT:-56380}
pgt=${PGTLSPORT:-55434}
rdt=${REDISTLSPORT:-56381}
my=${MYSQLPORT:-53306}
maria=${MARIAPORT:-53307}
out=$(mktemp -d)
all="limen-it-pg limen-it-redis limen-it-pg-tls limen-it-redis-tls limen-it-mysql limen-it-mariadb"
cleanup() {
  docker rm -f $all >/dev/null 2>&1 || true
  rm -rf "$out"
}
trap cleanup EXIT
docker rm -f $all >/dev/null 2>&1 || true
# a CA and a certificate for localhost, which the servers read as users of
# their own
chmod 755 "$out"
(cd "$out" &&
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 1 -subj "/CN=limen test ca" 2>/dev/null &&
  openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=localhost" 2>/dev/null &&
  printf "subjectAltName=DNS:localhost,IP:127.0.0.1\n" > ext.cnf &&
  openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.crt -days 1 -extfile ext.cnf 2>/dev/null &&
  chmod 644 server.key)
docker run -d --name limen-it-pg -e POSTGRES_USER=app -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=app -p "127.0.0.1:$pg:5432" postgres:17 >/dev/null
docker run -d --name limen-it-redis -p "127.0.0.1:$rd:6379" redis:7 >/dev/null
docker run -d --name limen-it-pg-tls -e POSTGRES_USER=app -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=app -v "$out:/certs:ro" -p "127.0.0.1:$pgt:5432" postgres:17 \
  sh -c 'cp /certs/server.crt /certs/server.key /tmp/ && chown postgres /tmp/server.* && chmod 600 /tmp/server.key && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/server.crt -c ssl_key_file=/tmp/server.key' >/dev/null
docker run -d --name limen-it-redis-tls -v "$out:/certs:ro" -p "127.0.0.1:$rdt:6380" redis:7 \
  redis-server --port 0 --tls-port 6380 --tls-cert-file /certs/server.crt --tls-key-file /certs/server.key --tls-ca-cert-file /certs/ca.pem --tls-auth-clients no >/dev/null
# $4: more options. Started with room for a statement of more than one packet (16 MB)
mysql() {
  docker run -d --name "$1" -e MYSQL_ROOT_PASSWORD=root -e MYSQL_USER=app -e MYSQL_PASSWORD=secret -e MYSQL_DATABASE=app -v "$out:/certs:ro" -p "127.0.0.1:$2:3306" "$3" \
    --ssl-ca=/certs/ca.pem --ssl-cert=/certs/server.crt --ssl-key=/certs/server.key --max-allowed-packet=64M $4 >/dev/null
}
mysql limen-it-mysql "$my" mysql:8.4 ""
mysql limen-it-mariadb "$maria" mariadb:11.4 --plugin-load-add=auth_ed25519
for c in limen-it-pg limen-it-pg-tls; do
  i=0
  until docker exec $c pg_isready -U app -h 127.0.0.1 >/dev/null 2>&1; do
    i=$((i + 1))
    [ $i -lt 60 ] || { echo "$c did not start"; exit 1; }
    sleep 1
  done
done
# while they set themselves up they listen on no port
for c in "limen-it-mysql mysql" "limen-it-mariadb mariadb"; do
  i=0
  until docker exec ${c% *} ${c#* } -h 127.0.0.1 -uapp -psecret -e "SELECT 1" app >/dev/null 2>&1; do
    i=$((i + 1))
    [ $i -lt 90 ] || { echo "${c% *} did not start"; exit 1; }
    sleep 1
  done
done
sleep 2
# an MD5 user and a cleartext one, besides app's SCRAM-SHA-256
docker exec limen-it-pg sh -c "sed -i '1i host all mduser all md5\nhost all plain all password' /var/lib/postgresql/data/pg_hba.conf"
docker exec limen-it-pg psql -U app -q -c "SET password_encryption='md5'; CREATE USER mduser PASSWORD 'mdpw'; CREATE USER plain PASSWORD 'plainpw'; GRANT ALL ON SCHEMA public TO mduser, plain;" -c "SELECT pg_reload_conf();" >/dev/null

failed=0
run() {
  name=$1
  host=$2
  extra=$3
  # each in a directory of its own, so `use postgres` finds the standard
  # library, not a test named postgres.lmn next to it
  mkdir -p "$out/$name"
  sed -e "s/PGTLSPORT/$pgt/g" -e "s/REDISTLSPORT/$rdt/g" -e "s/PGPORT/$pg/g" -e "s/REDISPORT/$rd/g" -e "s/MYSQLPORT/$my/g" -e "s/MARIAPORT/$maria/g" "test/integration/$name.lmn" > "$out/$name/main.lmn"
  if [ -n "$extra" ]; then cp "$out/$extra" "$out/$name/"; fi
  (cd "$out/$name" && "$limen" build main.lmn -o test && SSL_CERT_FILE="$out/ca.pem" ./test --grant "net=$host" --grant fs=.) > "$out/$name.got" 2>&1 || true
  if diff -u "test/integration/$name.expected" "$out/$name.got"; then
    echo "ok    $name"
  else
    echo "FAIL  $name"
    failed=1
  fi
}
run postgres 127.0.0.1
run mysql localhost
run redis 127.0.0.1
run tls localhost
run sessions 127.0.0.1
<<<<<<< HEAD
run schedule 127.0.0.1
# `postgres.scratch`, and `migrate` in databases of its own, from `limen test`
for name in scratch migrate; do
=======
# `postgres.scratch`, `migrate`, COPY and notifications, from `limen test`
for name in scratch migrate copy notify; do
>>>>>>> 62609bbd (postgres: COPY in and out, LISTEN and NOTIFY)
  mkdir -p "$out/$name" && cp "test/integration/$name.lmn" "$out/$name/main.lmn"
  if (cd "$out/$name" && TEST_POSTGRES="postgres://app:secret@127.0.0.1:$pg/app?sslmode=disable" "$limen" test main.lmn --grant "net=127.0.0.1:$pg" --grant env=TEST_POSTGRES) > "$out/$name.got" 2>&1; then
    echo "ok    $name"
  else
    cat "$out/$name.got"
    echo "FAIL  $name"
    failed=1
  fi
done
# the package `workflow`: its tests on Postgres, and copies of a program
# killed while they work
if TEST_POSTGRES="postgres://app:secret@127.0.0.1:$pg/app?sslmode=disable" "$limen" test packages/workflow/check_pg.lmn --grant "net=127.0.0.1:$pg" --grant env=TEST_POSTGRES > "$out/workflow.got" 2>&1 &&
  LIMEN=$limen TEST_POSTGRES="postgres://app:secret@127.0.0.1:$pg/app?sslmode=disable" test/integration/workflow/kill.sh >> "$out/workflow.got" 2>&1; then
  echo "ok    workflow"
else
  cat "$out/workflow.got"
  echo "FAIL  workflow"
  failed=1
fi
# copies of a program that share jobs, killed while they run them
if LIMEN=$limen TEST_POSTGRES="postgres://app:secret@127.0.0.1:$pg/app?sslmode=disable" test/integration/schedule/kill.sh > "$out/schedule-kill.got" 2>&1; then
  echo "ok    schedule-kill"
else
  cat "$out/schedule-kill.got"
  echo "FAIL  schedule-kill"
  failed=1
fi
# 0.7's test: a gzipped log, read line by line, written to Postgres (over
# TLS); 300,000 lines in two gzip members, the same every time
python3 -I -c "
import random
random.seed(7)
with open('$out/big.log', 'w') as f:
    for i in range(300000):
        f.write('2026-11-19T12:00:00 %s request %d took %d ms\\n' % (random.choice(['INFO', 'INFO', 'WARN', 'ERROR']), i, random.randint(1, 900)))
"
head -c 8000000 "$out/big.log" | gzip -c > "$out/big.log.gz"
tail -c +8000001 "$out/big.log" | gzip -c >> "$out/big.log.gz"
run gzip_to_postgres localhost big.log.gz
exit $failed
