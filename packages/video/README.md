# video

Reads the pictures of a video, one after the other, as RGBA pixels, with seeking. A prototype, for Linux,
and it will change. It has no sound, no writing of videos, and no use of the graphics card's decoder.

```sh
sh build.sh
LIBRARY_PATH=build limen build count.lmn -o build/count
build/count --grant fs=DIR:ro --grant foreign=video -- clip.mp4
```

- `video.lmn`: `open`, `blank`, `next`, `seek`, `close`.
- `lib/video_ffmpeg.c`: FFmpeg's libraries, on a thread of their own. They open no file and no address: they
  ask for bytes, which `video.lmn` reads through the program's `Fs`. Only the usual kinds of file and decoder are on.
- `count.lmn`: decodes all of a video and says how long it took.
- `examples/video_player`: a player in a window, with `drawn`.

C code runs with everything the program may do, and decoders have had flaws that a video made for it can
use. Give a program that plays videos from strangers no more grants than it needs.

A phone's video that was held upright shows on its side: its turn is not read yet.
