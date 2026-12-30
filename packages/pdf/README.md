# pdf

PDFs such as invoices and reports, made from blocks: texts, tables, pictures, boxes. The package breaks
lines and pages, repeats a table's header on each page, and numbers them. It is pure Limen: a program that
uses it needs no grant, no browser and no C library.

```limen
use pdf
use pdf/sans

fn invoice(lines: List[(Str, Str)]) -> Result[Bytes, Str] {
    pdf.document(sans.family())
        .title("Invoice 1042")
        .footer(|p| [pdf.text("Page {p.number} of {p.count}").center().size(8.0)])
        .write([
            pdf.heading("Invoice 1042"),
            pdf.text("Due 29 January 2027").color(0x6b7280),
            pdf.table([pdf.column("Work"), pdf.column("Price").right()], lines.map(|l| pdf.row([l.0, l.1]))),
        ])
}
```

`example.lmn` is a whole invoice: `limen run example.lmn --grant fs=.` writes `invoice.pdf`.

Add it to your program, with Limen 0.9.31 or later:

```sh
limen add pdf
```

It builds with Limen 0.9.28 too: copy this folder into your project, and write `pdf = { path = "pdf" }`
under `[dependencies]` in `limen.toml`.

An HTTP handler sends one like this:

```limen
http.respond(200, [http.Header { name: "Content-Type", value: "application/pdf" }], file.to_str())
```

## Blocks

| | |
|---|---|
| `text(s)`, `rich([span(s), link(s, url)])` | a text, or one of parts that look different |
| `heading(s, level: 1)` | a title, which stays with what follows it and is in the reader's sidebar |
| `table(columns, rows, line: color, stripe: color, pad: 5.0)` | see below |
| `image(data, width: 0.0, alt: "")` | a JPEG or PNG file; `Err` for what can't be used |
| `pixels(across, down, rgba, width: 0.0, alt: "")` | a picture from its pixels, transparent ones too |
| `drawing(width, height, shapes, alt: "")` | `path`, `rect`, `circle` and `label`, for logos and charts |
| `beside([part(blocks, share: 1.0)], gap: 16.0)` | blocks side by side |
| `box(blocks, fill: color, line: color, pad: 10.0)` | blocks on a color, with a line around them, or both |
| `bullets(texts)`, `numbered(texts)`, `items(lists of blocks)` | lists |
| `stack(blocks)` | blocks as one, to say how they all look |
| `keep(blocks)` | blocks that stay on one page |
| `space(points)`, `rule()`, `page_break()` | |

`.size`, `.color`, `.bold`, `.italic`, `.align`, `.right` and `.center` say how a block looks, and all that is
in it. `align(pdf.Both)` makes both edges even. Lengths are in points, 72 to an inch (`pdf.mm(20.0)` for
millimetres), and colors are numbers as on the web, `0x1d4ed8`.

A document is A4 with margins of 56 points and text of 10. `.letter()`, `.paper(width, height)`,
`.landscape()`, `.margin`, `.size`, `.leading`, `.color` and `.gap` change that. `.header` and `.footer` take
a function from the page's number and the count of pages to blocks.

## Tables

A column is as wide as what is in it needs. Where that is too much, the wide ones break their lines.
`.width(points)` and `.share(parts)` say otherwise. A row stays on one page unless it is higher than one. A
cell can hold any blocks and go over several columns:

```limen
pdf.cells([pdf.cell([pdf.text("Total").right()], span: 3), pdf.cell([pdf.text("$20.00")])]).bold()
```

## Fonts

`use pdf/sans` puts Noto Sans in the program: Latin, Greek and Cyrillic letters in four styles, 1 MB. For
other scripts or another look, use any `.ttf`, `.otf` or `.ttc` file:

```limen
let arabic = pdf.font(embed_bytes("fonts/NotoNaskhArabic-Regular.ttf"))?
let family = sans.family().or(arabic)
```

Only the glyphs that are used go in the file. A bold or italic that a family lacks is made from the regular
one. Kerning, ligatures, accents, the joined letters of Arabic and text from right to left work. The glyphs
were compared with HarfBuzz's for Latin, Greek, Cyrillic, Arabic, Hebrew, Thai and Japanese.

- **Work:** Latin, Greek, Cyrillic, Armenian, Georgian, Hebrew, Arabic, Thai, Lao, Chinese, Japanese, Korean.
- **Refused with an `Err`:** scripts whose letters change places, such as Devanagari, Bengali, Tamil, Burmese
  and Khmer; color emoji; web fonts (WOFF); fonts whose licence forbids embedding.
- Thai and Lao are written without spaces. A line breaks at a space, or in a word that is too long.

A character that no font has is an `Err` that names it, since an invoice with holes is worse than none.
`.missing("?")` writes something in its place.

## Pictures

A JPEG goes in as it is, turned upright if the camera says so. So does a PNG without transparency. For
others, decode the file and hand over its pixels: `pdf.pixels(img.width, img.height, rgba)`.

## The file

- Text can be selected, searched and copied, links open, and headings are in the sidebar.
- It is tagged: screen readers know the headings, tables, lists and what pictures show. `.tagged(false)`
  leaves that out, which makes long tables half as large.
- The same document gives the same bytes. The date is only there if `.created(at)` gives it.
- An invoice takes about 6 ms and 14 KB, and a table of 4,000 rows half a second.

There are no forms, signatures, passwords or PDF/A, and the package doesn't read PDFs.

`limen test check.lmn` runs the tests. `bidi.lmn` is the same file as in `packages/drawn`.
