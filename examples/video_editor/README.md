# A video editor

Cuts, trims, moves and joins the videos and sounds of a folder, on tracks for pictures (V1, V2, ...) and for
sound (A1, A2, ...), and exports them as an MP4. For macOS. It is a prototype.

```sh
sh ../../packages/playback/build.sh
LIBRARY_PATH=../../packages/playback/build limen build video_editor.lmn -o build/video_editor
build/video_editor --grant ui=window --grant foreign=playback --grant fs=DIR
```

It needs a Limen newer than 0.9.28. It sees the videos and sounds that lie in DIR, keeps the film in
`DIR/film.json` at every change, and exports to `DIR/Exports`. The videos themselves are never changed.
`film.json` is an edit of `packages/edit`, whose tool can render it too.

| | |
| --- | --- |
| Space, or a click on the picture | play and pause |
| Left, Right | a frame; with Shift a second |
| Home, End | the start and the end |
| S, or Command-B | split at the playhead |
| Backspace; with Shift | delete the clip; and close the gap |
| M | mute the clip |
| Command-Z, Command-Shift-Z | undo, redo |
| Command-+, Command--, Command-0 | zoom in, out, and to the whole film |

Drag a clip by its middle to move it, also to another track, and by its ends to trim it. The two yellow dots of
the chosen clip are its sound's fades. Its volume, and taking a video's sound off as a clip of its own, are in the
Clip menu, which the other button brings up too.

- `film.lmn`: the tracks and what is done with them, in frames.
- `editor.lmn`: the state, what the window shows, and what each key and drag does, with tests that need no window.
- `video_editor.lmn`: the tasks beside the window: the player, small pictures, saving, exports.

Not there yet: the titles, captions, ducking and background of an edit are kept, but not shown in the window or
in its export.
