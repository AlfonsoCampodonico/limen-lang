# __NAME__

A small website with a login, in Limen, in the design of limen-lang.org.

```
limen run main.lmn      # serve it on http://127.0.0.1:8080
limen test main.lmn     # run its tests
limen build main.lmn    # build one binary that serves the whole site
```

- `main.lmn` has the routes and the tests. A new page is a file in `pages/`
  and a route in `routes`.
- `pages/` holds the pages, plain HTML. `layout.html` wraps each one:
  `pages.lmn` fills in its `$title`, `$content` and `$account` (the link in
  the corner: "Sign in", or the visitor's name).
- `accounts.lmn` is the login: making an account, signing in and out, and a
  page only for who is signed in. Passwords are kept hashed (`password`), and
  who is signed in is in the database (`session`). Another site's page cannot
  post these forms for a visitor.
- `assets/` is served under `/assets/`: `style.css` (the design's tokens and
  components; change it freely), `forms.css`, the logo, the fonts and the
  theme switch.
- `migrations/` has the tables, as SQL files that are inside the program. It
  runs those that the database has not had yet when it starts. To change a
  table add a file, `0002_email.sql`; a file that ran is not changed any more.
- `data/` has the database, `site.db`, made when the site first runs. It is
  SQLite; on Linux that needs the packages `libsqlite3-dev` and `libssl-dev`
  (Debian and Ubuntu's names).
- Pages and assets are read into the program when it is built, so the binary
  needs only `data/` beside it. Rebuild after changing them.
- A path with no route answers 404: browsers get an error page in the same
  design, other clients plain text.

## In a container

`limen deploy` builds the program for amd64 and arm64, puts it in an image with
nothing else, and writes the YAML that runs it in Kubernetes in `deploy/`, from
what limen.toml says. SQLite is in the program. Building for both needs
[Zig](https://ziglang.org) (`brew install zig`).

```
limen deploy
docker load -i deploy/__NAME__.oci.tar
docker run --rm -p 8080:8080 -v __NAME__-data:/data --user 0:0 --cap-drop ALL -e ADDRESS=0.0.0.0:8080 \
  __NAME__:dev --grant listen=0.0.0.0:8080 --grant env=ADDRESS --grant fs=/data
```

The accounts are in the volume, `__NAME__-data`, which is root's when Docker makes it: so
`--user 0:0`, without any of root's rights.

In a cluster they are on a disk of 1 GiB (`storage` in limen.toml):

```
kind load image-archive deploy/__NAME__.oci.tar     # or name a registry in limen.toml, and `limen deploy --push`
limen deploy --apply
```

That shows what would change in the cluster your kubeconfig names, and asks
before it does it. `deploy/kustomization.yaml` is yours to change; the files in
`deploy/base/` are written again each time.

SQLite is for one copy of the site at a time: to run several, keep the accounts
in Postgres or MySQL instead (`session` can use either).

## Before it goes on the internet

- Serve it over HTTPS, and change `https` in main.lmn to `true`: the login's
  cookie is then never sent without it.
- Anyone can make an account. Take the `/signup` routes out if the accounts
  are only yours.
- A name can be tried five times a minute (`may_try` in accounts.lmn). Nothing
  limits how many names one visitor tries, or how many accounts they make: a
  proxy in front of the site can.
- To serve on another address, set `ADDRESS` and change `listen` in limen.toml.
