#!/bin/bash
# Three copies of main.lmn run two jobs by the table of the `schedule` module
# on the Postgres of TEST_POSTGRES, and every 200 ms or so one is killed with
# -9 and started again. No job may ever run beside itself, or be left undone.
#   LIMEN=_build/limen TEST_POSTGRES=... test/integration/schedule/kill.sh [KILLS]
# It makes its tables in that database, and drops the ones it finds.
set -u
rounds=${1:-100}
limen=$(realpath "${LIMEN:-limen}")
cd "$(dirname "$0")"
dir=$(mktemp -d)
declare -a pid
trap 'kill -9 "${pid[@]}" 2>/dev/null; rm -rf "$dir"' EXIT
"$limen" build main.lmn -o "$dir/kill" || exit 1
host=${TEST_POSTGRES#*@}
host=${host%%/*}
kill="$dir/kill --grant net=$host --grant env=TEST_POSTGRES --"
start() { $kill work >> "$dir/log" 2>&1 & pid[$1]=$!; }
$kill setup || exit 1
for i in 0 1 2; do start $i; done
for _ in $(seq "$rounds"); do
  i=$((RANDOM % 3))
  kill -9 "${pid[$i]}" 2>/dev/null
  wait "${pid[$i]}" 2>/dev/null
  start $i
  sleep 0.$((RANDOM % 30 + 10))
done
sleep 5
kill -TERM "${pid[@]}"
for p in "${pid[@]}"; do wait "$p"; done
$kill result > "$dir/got"
printf 'beside themselves: 0\ndone twice: 0\nleft undone: 0\n' > "$dir/want"
diff "$dir/want" "$dir/got" || exit 1
[ "$(grep -c "stopped cleanly" "$dir/log")" = 3 ] || { tail "$dir/log"; exit 1; }
