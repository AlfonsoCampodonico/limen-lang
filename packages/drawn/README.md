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
- `bidi.lmn`: which way the letters of a text go, by Unicode's rules. `bidi_check.lmn` runs Unicode's own tests.
- `drawn.lmn`: elements, layout, springs, and what a frame draws. It needs no window, which is how its tests run.
- `window.lmn` and `lib/`: the window, the GPU and text, through `foreign`.
- `demo.lmn`: three switches on cards, and a button that throws them all.
- `grid.lmn`: Rune's benchmark of 13,000 cells.

Text can go from right to left, also in one line with text that doesn't. Its first letter that has a
direction decides where a paragraph starts. The arrow keys go where they point. A layout is not mirrored:
`row()` starts at the left in every language.

Screen readers read and use the window: VoiceOver on macOS, and Orca, over AT-SPI, on Linux. On Linux a
process of its own (`lib/drawn_reader.c`) talks with them, because whoever is on their bus can read and use every
other window. The program, in its sandbox, only tells it what the window shows.

Not there yet: Windows.
