# Set up Limen in GitHub Actions

Installs a release of [Limen](https://limen-lang.org), checks it against its
checksum, puts `limen` on the PATH, and keeps the build cache between runs.

`.github/workflows/ci.yml`:

```yaml
name: ci
on:
  push:
    branches: [main]
  pull_request:
permissions:
  contents: read
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: AlfonsoCampodonico/limen-lang/actions/setup@main
        with:
          version: 0.9.29
      - run: limen fmt --check $(git ls-files '*.lmn')
      - run: limen check
      - run: limen test
```

| Input | |
| --- | --- |
| `version` | the release to install, `0.9.29`; the latest without it |
| `cache` | `false` keeps no build cache between runs |

| Output | |
| --- | --- |
| `version` | the version that was installed |
| `cache-hit` | `true` when the cache is of exactly these sources |

It runs on Linux (x64 and arm64) and on macOS with Apple silicon, so on
`ubuntu-22.04` and later, `ubuntu-24.04-arm` and `macos-14` and later. In a
job with a `container`, the image needs glibc 2.35 or later, `curl`,
`tar` and a C compiler.

`@main` is the newest version of this action. To keep one, name a commit in
its place.

[actions/caps](../caps) shows on a pull request which permissions it adds.
