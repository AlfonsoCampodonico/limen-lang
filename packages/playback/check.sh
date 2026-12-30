#!/bin/sh
# Checks the player on macOS, with files that ffmpeg makes: which frame is seen
# when, what is black, and how loud the mix is.
#   sh check.sh LIMEN [--window]     --window plays 3 seconds in a window, aloud
set -e
limen=$1
cd "$(dirname "$0")"
sh build.sh
dir=$PWD/build/media
mkdir -p "$dir"
# each frame has its number, modulo 256, as eight bars
bars="geq=lum='if(bitand(N,pow(2,floor(X*8/W))),235,16)':cb=128:cr=128"
for f in a b; do
  [ -f "$dir/$f.mp4" ] || ffmpeg -loglevel error -y -f lavfi -i "color=black:s=640x360:r=30:d=4,format=yuv420p,$bars" \
    -f lavfi -i "sine=frequency=440:duration=4" -c:v libx264 -g 60 -bf 2 -pix_fmt yuv420p -c:a aac -shortest "$dir/$f.mp4"
done
[ -f "$dir/tone.wav" ] || ffmpeg -loglevel error -y -f lavfi -i "aevalsrc='0.5*sin(2*PI*440*t)':d=4:s=44100" "$dir/tone.wav"
echo "not a video" > "$dir/not.mp4"
LIBRARY_PATH=build "$limen" build check.lmn -o build/check
build/check --grant ui=window --grant foreign=playback --grant "fs=$dir:ro" -- "$dir" $2
