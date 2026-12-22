#!/bin/sh
# cc, noting each C file it compiles
for a in "$@"; do
    case $a in
    *.c) echo "$a" >> "$CC_LOG" ;;
    esac
done
exec cc "$@"
