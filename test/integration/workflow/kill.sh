#!/bin/bash
# Three copies of main.lmn work through N workflows of the package `workflow`
# on the Postgres of TEST_POSTGRES. Every 100 ms or so one is killed with -9
# and started again, or frozen for longer than its lease. In the end each run
# must be done, with every item of stock taken once.
#   LIMEN=_build/limen TEST_POSTGRES=... test/integration/workflow/kill.sh [N] [KILLS]
# It makes its tables in that database, and drops the ones it finds.
set -u
n=${1:-300}
rounds=${2:-100}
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
$kill setup "$n" || exit 1
for i in 0 1 2; do start $i; done
froze=0
for r in $(seq "$rounds"); do
  i=$((RANDOM % 3))
  if [ $((r % 10)) = 0 ]; then
    p=${pid[$i]}
    kill -STOP "$p" 2>/dev/null
    (sleep 2.5; kill -CONT "$p") 2>/dev/null &
    froze=$((froze + 1))
  else
    kill -9 "${pid[$i]}" 2>/dev/null
    wait "${pid[$i]}" 2>/dev/null
    start $i
  fi
  [ "$r" = $((rounds / 3)) ] && $kill deliver "$n"
  sleep 0.0$((RANDOM % 9 + 5))
done
for _ in $(seq 120); do
  [ "$($kill left)" = 0 ] && break
  sleep 0.5
done
sleep 3
kill -TERM "${pid[@]}"
for p in "${pid[@]}"; do wait "$p"; done
echo "kills: $((rounds - froze)), freezes: $froze" >&2
$kill result "$n" > "$dir/got"
{
  echo "runs done: $n"
  echo "stock taken: $n"
  echo "boxes taken: $((n * 3))"
  echo "keys charged: $n"
  echo "keys labelled: $((n * 3))"
  echo "keys thanked: $n"
} > "$dir/want"
diff "$dir/want" "$dir/got" || exit 1
[ "$(grep -c "stopped cleanly" "$dir/log")" = 3 ] || { tail "$dir/log"; exit 1; }
