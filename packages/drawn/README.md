# drawn

Windows whose every pixel the program draws on the GPU, with its own layout,
springs and text. It follows the design of [Rune](https://github.com/anomalyco/rune)
(MIT, see `NOTICE`). For the platform's own widgets, use the std `ui` module.

A prototype: macOS only, and it will change.

```sh
sh build.sh
LIBRARY_PATH=build limen build demo.lmn -o build/demo
build/demo --grant ui=window --grant foreign=drawn
```

Not `limen run`, nor `--dev` or `--quick`: programs built that way have no export table on macOS,
so the library can't find the hook that gives it the window.

- `signin.lmn`: fields to type in.
- `edit.lmn`: the text of a field while it is edited.
- `drawn.lmn`: elements, layout, springs, and what a frame draws. It needs no window, which is how its tests run.
- `window.lmn` and `lib/`: the window, the GPU and text, through `foreign`.
- `demo.lmn`: three switches on cards, and a button that throws them all.
- `grid.lmn`: Rune's benchmark of 13,000 cells.

Not there yet: Linux and Windows, texts of several lines to type in, right-to-left text, pictures, and screen readers.
