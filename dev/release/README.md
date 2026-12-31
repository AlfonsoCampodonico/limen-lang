# Releasing Limen

A release is prepared ahead of time, and published when it is wanted:

```bash
dev/release/release.sh --prepare 0.9.0   # build and check everything
dev/release/test.sh --release 0.9.0      # test the limen it built
git tag v0.9.0
dev/release/release.sh 0.9.0             # publish those files
```

Both steps of `release.sh` run from a clean checkout of the release commit,
whose `selfhost/release.lmn` has the version, with the notes in
`dist-release/notes-VERSION.md`. Run the tests after preparing, not beside
it: each uses every core.

`--prepare` uploads and pushes nothing. It writes the compiler as one C
file, builds the Linux `.deb`s and tarballs (Docker) and the macOS tarball
from it at the same time, then the playground's wasm and the book, all into
`dist-release/`. It writes one `SHA256SUMS` over the files and signs it
(`SHA256SUMS.asc`), checks that the macOS binary runs and builds a program,
indexes and signs the apt repository, and shows the formula change. What
each build printed is in `dist-release/log-NAME`.

The files can be built on GitHub's machines instead, which leaves no work for
Docker here and compiles no limen here:

```bash
git push origin HEAD:refs/heads/next    # any branch: the commit that sets the version
dev/release/release.sh --prepare 0.9.0 --run RUN   # when its `packages` run has passed
```

The workflow `packages` runs for each push that changes
`selfhost/release.lmn`. It builds the same files with the same scripts,
tests the packages on all three platforms, and publishes nothing. `--run`
refuses a run of another commit or one that failed, and checks that the
macOS limen emits the run's C from this checkout.

Without `--prepare` it creates the GitHub release on the Homebrew tap,
pushes the formula bump, adds the `.deb`s to the signed apt repository
(`apt.sh`) and pushes the book (`book.sh`). It takes the prepared files when
they are of this commit and match their signed sums, and prepares them first
otherwise. The book is built again when its date, the notes or its main
branch changed since.

`test.sh` runs every test mode, or the ones it is given, and writes what
passed into `dist-release/tested`, which `release.sh` prints: it warns about
a mode that has not passed, and does not stop. The tests count for every
commit with the same files, but for the version and the documents, so main
can be tested before the version is set. `dist-release/` belongs to one
clone, so prepare, test and publish in the same one.

It needs a C compiler, `gh` signed in, for a build here Docker running and
the wasm toolchain (`dev/wasm/build.sh`), and the signing key in your GnuPG keyring with its
fingerprint in `LIMEN_APT_KEY`.

The key is made once, with `apt-key.sh`, which prints how to
back it up and when to extend it. The apt repository is
[limen-apt](https://github.com/AlfonsoCampodonico/limen-apt), served by
GitHub Pages; each release replaces its one commit. Tools written in Limen
are published there too: `apt.sh --package limq 0.1.0`, with
`LIMEN_APT_DIST` naming the directory of their `.deb`s. `linux.sh`, `macos.sh` and
`wasm.sh` still build one platform each.

## The packages

`packages/` is in the [package index](https://github.com/AlfonsoCampodonico/limen-index)
as `limen add` finds it: a package is a directory here at a release's tag. After a release:

```sh
dev/release/index.sh 0.9.31 ../limen-index   # an entry for each package that changed
```

It writes into that checkout and prints the commands that publish it. A
package with no `description` in its limen.toml stays out.

## npm

`limen-lang` on npm is the compiler and the Vite plugin in `npm/`, with a
package for each platform beside it. After a release, signed in with
`npm login`:

```sh
sh npm/publish.sh 0.9.0      # --dry-run after the version publishes nothing
```

It makes them (`npm/pack.mjs`) from the release's archives and from `npm/` as
it is in the release's tag.

## VS Code

The extension in `editors/vscode` has a version of its own, in its
`package.json`. `npm ci && npm run package` there writes `limen.vsix`, which
is uploaded at https://marketplace.visualstudio.com/manage/publishers/limen-lang.
