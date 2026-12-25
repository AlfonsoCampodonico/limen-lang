# Releasing Limen

Tag the release commit, check the tag out, and write the notes to
`dist-release/notes-VERSION.md`. Then:

```bash
dev/release/release.sh --dry-run 0.9.0
dev/release/release.sh 0.9.0
```

It builds the Linux `.deb`s and tarballs (Docker), the macOS tarball and
the playground's wasm into `dist-release/`, writes one `SHA256SUMS` over
them and signs it (`SHA256SUMS.asc`), checks that the macOS binary runs and
builds a program, creates the GitHub release on the Homebrew tap, pushes
the formula bump and adds the `.deb`s to the signed apt repository
(`apt.sh`). `--dry-run` stops before uploading or pushing and
shows the formula change. It needs Docker running, a C compiler, `gh`
signed in, the wasm toolchain (`dev/wasm/build.sh`), and the
signing key in your GnuPG keyring with its fingerprint in `LIMEN_APT_KEY`.

The key is made once, with `apt-key.sh`, which prints how to
back it up and when to extend it. The apt repository is
[limen-apt](https://github.com/AlfonsoCampodonico/limen-apt), served by
GitHub Pages; each release replaces its one commit. Tools written in Limen
are published there too: `apt.sh --package limq 0.1.0`, with
`LIMEN_APT_DIST` naming the directory of their `.deb`s. `linux.sh`, `macos.sh` and
`wasm.sh` still build one platform each. The book's release page and
playground are updated by hand.

## npm

`limen-lang` on npm is the compiler and the Vite plugin in `npm/`, with a
package for each platform beside it. After a release, from the same archives:

```sh
node npm/pack.mjs dist-release     # writes dist-npm/, and prints what to publish
```

Run the `npm publish` commands it prints, in that order.
