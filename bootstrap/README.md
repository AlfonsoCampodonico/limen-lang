# Building Limen from the C seed

Limen's compiler is written in Limen (`selfhost/`), so building it takes a
Limen compiler. That compiler is the **seed**: `selfhost/limen.lmn` from an
earlier commit, as one C file, attached to a GitHub release of this
repository (`seed-N`). `bootstrap/seed.txt` names it, with its sha256 and
the commit it was made from. A C compiler is all a build needs:

```sh
sh bootstrap/build.sh          # _build/limen, and _build/limen.c, its C
```

`build.sh` downloads the seed once (or takes `LIMEN_SEED=FILE`), checks the
sha256 of its C, and builds it at `-O0` into `_build/seed/`. The seed then emits
`selfhost/limen.lmn` as C. When that is the C it was built from, the
compiler reproduces itself (the fixed point) and `_build/limen` is built
from it at `-O3` with `-DLIMEN_TOOL` (`dev/compiler-c.sh bin`, which also
compiles the runtime and puts its object in `limen`). When it is
not (the code generator changed since the seed), that C is built and asked
again: two rounds then, and more than three is an error. The result must
emit its own C once more. A `_build/limen` that already emits
`_build/limen.c` from `selfhost/` as it is counts as up to date, and
`build.sh` builds nothing.

It takes about a minute for the seed and five for `limen` at `-O3` on a
laptop, nearly all of it the C compiler; a run with nothing to do takes
seconds.

## A new seed

The seed only has to compile `selfhost/` as it is. When `selfhost/` starts
using something the seed's compiler does not know, make a new seed from a
commit that the current seed still builds, and only then use the new
thing:

```sh
sh bootstrap/new-seed.sh       # _build/seed/limen-seed-N.c.gz, seed.txt
```

and merge the change to `bootstrap/seed.txt`. On main, the seed workflow
(`.github/workflows/seed.yml`) publishes it: it checks out the commit
`from=` names, builds `limen` there from the seed that commit names (the
first seed, from the OCaml compiler), checks the C against `sha256=` and
attaches it to the release `seed-N` (a prerelease, never the latest). It
does nothing when that release is out, and it can be started by hand from
the Actions tab. The sha256 is the C's, not the `.gz`'s, so any gzip
packs it.

A seed is never replaced or deleted: an old commit builds from the seed
its own `seed.txt` names.
