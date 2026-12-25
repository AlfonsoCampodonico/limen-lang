# `limen run --target BOARD` ends as this: `sh -c TEXT sh DIR EMULATOR ARGS`.
# DIR has the program's file, and goes when the emulator ends, however it ends.
dir=$1
shift
trap 'kill "$emulator" 2> /dev/null' INT TERM

# (what runs with a `&` has nothing to read, but for what it is given)
exec 3<&0

# QEMU opens the console by its name. Of a file that is a second place to
# write at, its start: what is in it already, or comes from others, would be
# written over. So a file is written by `cat`.
if [ -f /dev/stdout ] || [ -f /dev/stderr ]; then
  mkfifo "$dir/out" "$dir/err"
  cat "$dir/out" &
  if [ /dev/stdout -ef /dev/stderr ]; then
    "$@" <&3 > "$dir/out" 2>&1 &
  else
    cat "$dir/err" >&2 &
    "$@" <&3 > "$dir/out" 2> "$dir/err" &
  fi
else
  "$@" <&3 &
fi
emulator=$!

# a signal ends a `wait` before the emulator has ended
while wait "$emulator"; code=$?; kill -0 "$emulator" 2> /dev/null; do :; done
wait
rm -rf "$dir"
exit $code
