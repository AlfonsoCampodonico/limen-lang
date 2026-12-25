# drawn

Windows whose every pixel the program draws on the GPU, with its own layout,
springs and text. It follows the design of [Rune](https://github.com/anomalyco/rune)
(MIT, see `NOTICE`). For the platform's own widgets, use the std `ui` module.

A prototype for macOS and Linux, and it will change.

```sh
sh build.sh
LIBRARY_PATH=build limen build demo.lmn -o build/demo
build/demo --grant ui=window --grant foreign=drawn
```

`build.sh` says what it needs on Linux. The window there is X11's, with OpenGL 3.3; under Wayland it is
XWayland's.

`limen run`, `--dev` and `--quick` open the window too in a Limen newer than 0.9.20. Up to 0.9.20 they
can't.

- `signin.lmn`: fields to type in.
- `note.lmn`: a field of several lines.
- `edit.lmn`: the text of a field while it is edited.
- `drawn.lmn`: elements, layout, springs, and what a frame draws. It needs no window, which is how its tests run.
- `window.lmn` and `lib/`: the window, the GPU and text, through `foreign`.
- `demo.lmn`: three switches on cards, and a button that throws them all.
- `grid.lmn`: Rune's benchmark of 13,000 cells.

Not there yet: Windows, screen readers on Linux, and right-to-left text.
