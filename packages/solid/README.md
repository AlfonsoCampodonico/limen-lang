# solid

3D models from code: describe a part in Limen and get an STL file to print, or a GLB file (glTF in one
file) for a web page. Shapes are joined with `+` and cut with `-`, as in OpenSCAD. It is written in Limen
alone and needs no capability, so a server can make parts to order.

```limen
use solid

let plate = solid.box(60.0, 40.0, 4.0)
let hole = solid.cylinder(2.5, 10.0).move(z: -3.0)
let part = plate - hole.move(10.0, 10.0) - hole.move(50.0, 30.0)
fs.write("part.stl", part.stl().to_str())?
```

`example.lmn` makes a case for a circuit board, with its lid: `limen run example.lmn --grant fs=.`

Add it to your program, with Limen 0.9.31 or later:

```sh
limen add solid
```

It builds with Limen 0.9.29 too: copy this folder into your project, and write `solid = { path = "solid" }`
under `[dependencies]` in `limen.toml`.

Lengths are in millimetres, angles in degrees, and z is up. A solid is a value: each function gives a new
one and leaves the old as it was.

## Shapes

| | |
|---|---|
| `box(x, y, z)` | with a corner at 0, 0, 0 |
| `rounded_box(x, y, z, radius)` | its edges and corners round |
| `sphere(radius)`, `torus(radius, tube)` | around 0, 0, 0 |
| `cylinder(radius, height)`, `cone(radius, height, top: 0.0)` | standing on 0, 0, 0 |
| `extrude(outline, height, twist: 0.0, top: 1.0)` | an outline pulled up, turning by `twist` and ending `top` times as large |
| `revolve(outline, degrees: 360.0)` | an outline turned around z; its x is the distance from z, its y the height |
| `hull(solids)` | the tightest solid without a dent around others |
| `from_triangles(points, triangles)` | a surface made elsewhere, an `Err` unless it is closed |

Round shapes are made of flat sides, 64 around (32 for `rounded_box`) unless `segments` says otherwise.
Their corners lie on the circle, so a hole is a little narrower between them. A twisted shape is made of
`slices`, and comes out a little large with few of them: about 2% for a full turn in 100.

An outline is `polygon(points)`, `rect(x, y)` or `circle(radius)`, with `.hole(outline)`, `.move`, `.turn`
and `.scale`. `polar(radius, degrees)` gives a point for stars and gears. `outline(points)` is `polygon`
with an `Err` instead of a panic, for points that come from a file or a request.

## Joining and moving

| | |
|---|---|
| `a + b`, `a - b`, `a.intersect(b)` | in either, in `a` but not in `b`, in both |
| `union(solids)` | all of them; much faster than `+` one after another |
| `move(x, y, z)`, `turn(x, y, z)` | each can be left out: `turn(z: 45.0)`. It turns around x, then y, then z |
| `scale(by)`, `stretch(x, y, z)`, `mirror_x()`, `mirror_y()`, `mirror_z()` | |
| `center()` | its middle at 0, 0, 0 |
| `color(0x3b82f6)` | each part keeps its color when joined, and a cut has the color of what cut it |
| `volume()`, `area()`, `bounds()`, `triangles()`, `surface()` | mm³, mm², two corners, how many, and all of them |

A surface is always closed: every edge has a triangle on each side, however often a part is cut and however
its faces meet. That is what the programs that prepare a print need. Faces that lie on each other need no
care either: two boxes side by side become one, and a hole as deep as its plate goes through.

A number that makes no shape, such as a radius below 0, is a mistake in the program and panics. Check
numbers from a request first, or call `catch`. Limit `segments` too, as time and memory grow with it.

## Files

`part.stl()` is a binary STL file. STL holds no colors and no units; other programs read millimetres.

`part.glb()` is a GLB file with colors, in metres and with y up, as glTF has it. Edges sharper than 30
degrees show and flatter ones look round; `crease` changes that. `solid.glb([("case", a), ("lid", b)])` puts
several solids in one file under their names. On a page, `<model-viewer>` or three.js shows it.

## How well it works

120,000 random models of up to eight shapes, most of them with faces and edges that meet exactly, were made
here and with [Manifold](https://github.com/elalish/manifold), the library that OpenSCAD uses. All had
Manifold's volume and a closed surface. About one in 750 kept a wall without thickness that Manifold's did
not have; it adds area and triangles but no volume.

Time on one core of a cloud machine, with the number of triangles in the result:

| | | |
|---|---|---|
| the case and the lid of `example.lmn`, with their files | 4,964 | 40 ms |
| a plate with 900 holes, cut at once | 118,812 | 2.8 s |
| one sphere of 261,000 triangles cut from another | 264,726 | 1.2 s |

Manifold takes 0.1 to 0.3 seconds for the last two, on four cores.

There is no text, no rounding of any edge you like, no STEP and no 3MF, and the package reads no files.

`limen test check.lmn` runs the tests. The method that joins solids is Julian Smith's, as Manifold uses it;
see `NOTICE`.
