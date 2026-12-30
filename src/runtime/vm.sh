# `limen run --target vm-x86_64` ends as this: `sh -c TEXT sh DIR QEMU ARGS`.
# DIR has the program's file, and goes when the machine ends, however it ends.
dir=$1
shift
trap 'kill "$machine" 2> /dev/null' INT TERM

# (what runs with a `&` has nothing to read, but for what it is given)
exec 3<&0

# Its second serial port is the program's stderr. The first is stdin, which
# on a serial port does not end, so how long it was goes to the second (limen_vm.c, stdin_over).
# (what is written to a pipe is gone when nobody has it open, so 4 and 5 do)
mkfifo "$dir/in" "$dir/err.in" "$dir/err.out" "$dir/count"
exec 4<> "$dir/in" 5<> "$dir/err.in"
cat "$dir/err.out" >&2 &
{ printf '        '; wc -c < "$dir/count"; } >&5 &
{ printf '\n\n\n\n\n\n\n\n\001'; exec tee "$dir/count" <&3; } >&4 2> /dev/null &
typed=$!
# as many processors as this machine has, but no more than 8
cpus=$(getconf _NPROCESSORS_ONLN 2> /dev/null) || cpus=1
[ "$cpus" -le 8 ] || cpus=8
set -- "$@" -smp "$cpus"
if [ -w /dev/kvm ]; then set -- "$@" -accel kvm; else set -- "$@" -accel tcg; fi
"$@" <&4 &
machine=$!

# a signal ends a `wait` before the machine has ended
while wait "$machine"; code=$?; kill -0 "$machine" 2> /dev/null; do :; done
# one that never started has not opened it
: 6<> "$dir/err.out"
kill "$typed" 2> /dev/null
: 6<> "$dir/count"
wait
rm -rf "$dir"
# the program's exit status comes as twice that and one (limen_vm.c, vm_exit)
[ $((code % 2)) = 1 ] && exit $((code / 2))
exit $code
