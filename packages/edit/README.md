# edit

Edits videos and sound. An edit is a JSON file that says what is shown and heard when, and `ffmpeg` renders it:
cuts, joins, resizing, pictures in pictures, fades, music that gets quieter under speech, titles and captions.
Sound alone works too.

```json
{
  "width": 1920, "height": 1080, "fps": 30,
  "pictures": [
    { "clips": [ { "file": "intro.mp4" }, { "file": "talk.mp4", "from": 12.5, "to": 40 } ] }
  ],
  "sounds": [
    { "duck": true, "volume": 0.4, "clips": [ { "file": "song.mp3", "to": 30, "sound": { "fade_out": 3 } } ] }
  ],
  "titles": [ { "text": "Hello", "at": 1, "length": 3 } ],
  "captions": { "file": "talk.srt" }
}
```

`example.json` has more of it.

## The edit

Times are seconds. What is left out has the value in brackets. A name that isn't here is an error.

| Edit | |
| --- | --- |
| `width`, `height` (1920, 1080) | of the output, even numbers |
| `fps` (30) | 23.976, 29.97 and 59.94 mean 24000/1001, 30000/1001 and 60000/1001 |
| `background` (`"#000000"`) | behind everything |
| `pictures` | tracks, from the back to the front |
| `sounds` | tracks, mixed with each other and with the sound of `pictures` |
| `titles` | in front of the pictures |
| `captions` | `file`: SRT, WebVTT or another file of subtitles, in the time of the edit; `burn` (true): drawn into the picture, or else a track the player can turn on; `size` (0.055) |

| Track | |
| --- | --- |
| `clips` | don't overlap; between them what is behind shows, and it is silent |
| `name` (`""`) | for people |
| `volume` (1), `mute` (false) | for all of its clips |
| `duck` (false) | gets quieter while the tracks without `duck` are heard |

| Clip | |
| --- | --- |
| `file` | absolute, or from the folder of the edit's file |
| `at` (where the clip before it ends) | when it begins in the edit |
| `from` (0), `to` (the end) | the part of the file; a still picture needs `to` |
| `picture` | `fit` (`"contain"`, or `"cover"`, `"stretch"`), `box` (all of the output) with `x`, `y`, `width` and `height` from 0 to 1, `opacity` (1), `fade_in` and `fade_out` (0) |
| `sound` | `volume` (1), `mute` (false), `fade_in` and `fade_out` (0) |

| Title | |
| --- | --- |
| `text`, `at` (0), `length` | |
| `x`, `y` (0.5) | the middle of the text, from 0 to 1 |
| `size` (0.08) | the height of a line, in parts of the output's height |
| `font` (the system's sans serif), `bold` (false) | the name of a family |
| `color` (`"#ffffff"`), `back` (none) | `#rrggbb` or `#rrggbbaa`; `back` is a box behind the text |
| `fade_in`, `fade_out` (0) | |

A cross-fade is two tracks: the clip in front overlaps the one behind, and has a `fade_in` for its picture and sound.

## The rules

For a program that shows an edit by other means and has to agree with the render. The functions are in `edit.lmn`.

- **Frames.** A moment `t` is at frame `floor(t * fps + 0.5)` (`edit.frame`). A clip is on the frames from
  `frame(at)` up to, but not including, `frame(at + to - from)` (`edit.frames`), so clips that touch in seconds touch
  in frames. The edit is as long as its last clip or title (`edit.length`); captions don't make it longer.
- **Which picture of the file.** At its frame `i`, counted from 0, a clip shows the last picture of its file that
  begins before `from + (i + 0.5) / fps`. When the file has no more pictures, the last one stays.
- **Place.** `edit.spot` gives the pixels. A side is scaled by `min(box width / width, box height / height)` for
  `contain` and by the `max` for `cover`, rounded to an even number, and put in the middle of the box. Width and height
  are the file's as shown, turned upright and with square pixels.
- **Opacity.** At its frame `i` of `n`, with fades of `a` and `b` frames (`frame(fade_in)` and `frame(fade_out)`), a
  picture has `opacity * min(1, i / a) * min(1, (n - i) / b)`. That is mixed with what is behind it, on the values as
  they are stored, not in linear light.
- **Sound.** 48,000 samples a second, in stereo; a mono file is as loud on both sides as it is. A clip's sound begins
  and ends with its frames. A sample is multiplied by `sound.volume * track.volume` and by both fades, which are
  straight lines from 0 to 1 and back. Then everything is added up. Only what would go past full scale is turned down, by a limiter.
- **Ducking.** The tracks with `duck` are mixed, and go through a compressor that listens to the mix of the others.
