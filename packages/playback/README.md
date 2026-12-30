# playback

Plays clips of video and sound files as one film in a window of the std `ui` module, for an editor: where each
clip stands, what is over what, how loud it is and how it fades. A prototype, for macOS, and it will change.

- `playback.lmn`: `open`, `set` a `Plan`, `play`, `seek`, and what a file has in it: `probe`, `still`, `wave`.
- `lib/playback_mac.m`: AVFoundation, which decodes with the Mac's own hardware and keeps sound and picture
  together. Nothing of FFmpeg is in it.
- `lib/playback_none.c`: for Linux, where nothing plays yet, so that programs build and their tests run.
- `check.sh LIMEN`: whether cuts, layers and mixes are as planned, frame by frame, with files that `ffmpeg` makes.

A program needs `--grant foreign=playback`, an `fs` grant that reaches the files, and `--grant ui=window`.
