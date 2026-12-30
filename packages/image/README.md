# image

Pictures for web servers: read and write PNG and JPEG, resize, crop and convert. It is written in Limen
alone, so a broken upload can give an error but can't reach the server's memory, and it needs no
capability.

```limen
use image

// a copy of at most 400 by 400, for the page
let small = image.thumbnail(upload, 400, 400)?
fs.write("small.jpg", small.jpeg().to_str())?
```

`example.lmn` is a whole server that takes pictures and gives back two sizes of each.

Add it to your program, with Limen 0.9.31 or later:

```sh
limen add image
```

It builds with Limen 0.9.28 too: copy this folder into your project, and write `image = { path = "image" }`
under `[dependencies]` in `limen.toml`.

## Reading

| | |
|---|---|
| `image.read(data)` | the whole picture |
| `image.thumbnail(data, w, h)` | a copy that fits in `w` by `h`, in its own shape, never enlarged |
| `image.cover(data, w, h)` | a copy of exactly `w` by `h`, cut evenly at the sides that are too long |
| `image.info(data)` | its format and size, from the head of the file |

`thumbnail` and `cover` read a large JPEG at a half, a quarter or an eighth of its size, so they take much
less time and memory than `read` and then `resize`. They never go below twice the size asked for, so the
result looks the same.

A photo that a phone saved on its side is turned upright. The format is told by the file's first bytes,
never by its name.

An error is a value, and `message()` says it in words:

| | | HTTP |
|---|---|---|
| `NotAnImage` | neither PNG nor JPEG | 415 |
| `Unsupported(what)` | a valid file of a kind that is not read | 415 |
| `TooLarge(w, h)` | more than `max_pixels` | 413 |
| `Damaged(what)` | broken or cut off | 400 |

### Uploads

A file of a few hundred bytes can say that it holds a billion pixels. Every function that reads takes
`max_pixels`, 50 million unless you say otherwise, and looks at it before it makes room for any pixel. The
other limits are fixed: a file must have enough data for the size it gives, a JPEG may have at most 100
scans, and a color profile at most 1 MB.

What a picture may take while it is read, for each million pixels: 6 MB for a JPEG, 8 to 10 MB for a
progressive one, 8 MB for a PNG, and 17 MB for a PNG with 16 bits a part. For a server with little memory, pass a smaller `max_pixels` and
decode a few at a time.

Writing a picture anew leaves out all that was in the file but its pixels and its color profile: the place
where a photo was taken, comments, and anything hidden after the end.

## Changing

| | |
|---|---|
| `p.resize(w, h)` | exactly that size, in whatever shape |
| `p.fit(w, h)`, `p.fill(w, h)` | as `thumbnail` and `cover` do |
| `p.crop(x, y, w, h)` | a part of it |
| `p.turn_right()`, `turn_left()`, `turn_around()`, `mirror()` | |
| `p.rgba()`, `p.rgb()`, `p.gray()` | the same picture with other parts to a pixel |
| `p.over(r, g, b)` | put on a background where it is clear |

Each gives a new picture. Sizes that can't be, such as a crop outside the picture, are mistakes in the
program and panic, so check numbers that come from a request first.

Resizing uses the Lanczos filter, as Pillow does. The colors of clear pixels don't bleed into the edges.

## Writing

`p.jpeg()` writes quality 82; `p.jpeg(60)` is smaller, `p.jpeg(95)` better. Clear parts turn white: use
`over` first for another color. `p.png()` keeps every pixel; `p.png(1)` is several times faster and a
little larger, `p.png(9)` the smallest. `p.write(format)` takes the format as a value, and
`format.mime()` is its `Content-Type`.

## Pixels

`p.pixels` holds the rows from the top, with 1, 3 or 4 bytes a pixel, as `p.colors` says. Make a picture
of your own with `image.from_pixels(w, h, image.Colors.Rgb, bytes)`.

## What it reads

PNG: every kind, interlaced ones too. 16 bits a part become 8. JPEG: baseline and progressive, gray, color
and CMYK, any subsampling. Not read: JPEGs that are lossless, arithmetic coded or of 12 bits. GIF, WebP,
AVIF and HEIC are `NotAnImage`. Of an animated PNG the still picture is read.

CMYK is turned into RGB by plain arithmetic, without its profile, so its colors are only close.

## Speed

On one core of a cloud machine, in milliseconds, with Go 1.27's `image` and Pillow (libjpeg-turbo and
zlib) beside it:

| | Limen | Go | Pillow |
|---|---|---|---|
| 400 pixel thumbnail of a 12 megapixel JPEG | 82 | 576 | 56 |
| read that JPEG | 182 | 173 | 75 |
| write it at quality 82 | 360 | 289 | 96 |
| read a 1600 by 1200 PNG | 76 | 72 | 45 |

The Go thumbnail reads the whole picture, which is all that Go's standard library can do.
