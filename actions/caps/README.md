# Permission changes on a pull request

A Limen program reaches the network, files or other programs only through
what `main` hands out and what `limen.toml` grants. This action compares both
with the commit before the change, and says on the pull request what is new:

> **This change lets `main.lmn` connect to the network and reach more files.**
>
> | | Permission | Where |
> | --- | --- | --- |
> | added | network: `root.net.only("api.example.com:443")` | `main.lmn:8` |
> | added | files: `root.fs`, was `root.fs.under("data").read_only()` | `main.lmn:9` |
> | added | package `fetch`: `net` | `limen.toml:9` |

`.github/workflows/permissions.yml`:

```yaml
name: permissions
on: pull_request
permissions:
  contents: read
  pull-requests: write
jobs:
  permissions:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 2
      - uses: AlfonsoCampodonico/limen-lang/actions/caps@main
```

It writes one comment and keeps it up to date, and puts a warning on each line
that adds a permission. A pull request that changes no permission gets no
comment. One from a fork cannot be commented on, so it has the warnings and
the summary of the run.

| Input | |
| --- | --- |
| `files` | the programs to look at; without it, those of every `limen.toml` in the repository |
| `strict` | `true` fails the check when a permission is added, so that somebody has to approve it |
| `comment` | `false` for the warnings and the summary only |
| `version` | the release of Limen to install; the latest without it |

The output `gains` is `true` when a permission is added.

The same on your machine is `limen caps --diff main`. It needs git, and
Limen 0.9.29 or later.

To install Limen for the rest of your workflow, see [actions/setup](../setup).
