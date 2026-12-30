# __NAME__

An API in Limen, and its page in TypeScript, which end up in one program.

While you work on it, run the two in two terminals:

```
limen run --watch main.lmn                  # the API, again on each change
cd web && npm install && npm run dev        # the page, on http://localhost:5173
```

- `todos.lmn` has the API: its types, its queries and its routes.
- `web/src/api.ts` is the page's client of it, with the same types. The program
  writes it: `npm run dev` has it written again each time you save a `.lmn`
  file (`npm run client` does it once), and your editor and the TypeScript
  compiler show what in the page no longer fits.
- `main.lmn` serves the API and the built page.
- `web/` is an ordinary [Vite](https://vite.dev) project with no framework in
  it. Add React, Vue or Svelte as Vite's own documentation says.
- `migrations/` has the tables, as SQL files that are inside the program. It
  runs those that the database has not had yet when it starts. To change a
  table add a file, `0002_due.sql`; a file that ran is not changed any more.
- `data/` has the database, `app.db`, made when the program first runs. It is
  SQLite; on Linux that needs the packages `libsqlite3-dev` and `libssl-dev`
  (Debian and Ubuntu's names).

`limen test` runs the tests. One of them fails while `web/src/api.ts` is not
what the routes say.

## As one program

```
(cd web && npm run build)                   # checks the types, fills page/
limen build main.lmn
```

The program has the page in it, so it needs only `data/` beside it.

## In a container

Build the page first, as above. `limen deploy` builds the program for amd64 and arm64, puts it in an image with
nothing else, and writes the YAML that runs it in Kubernetes in `deploy/`, from
what limen.toml says. SQLite is in the program. Building for both needs
[Zig](https://ziglang.org) (`brew install zig`).

```
limen deploy
docker load -i deploy/__NAME__.oci.tar
docker run --rm -p 8080:8080 -v __NAME__-data:/data --user 0:0 --cap-drop ALL -e ADDRESS=0.0.0.0:8080 \
  __NAME__:dev --grant listen=0.0.0.0:8080 --grant env=ADDRESS --grant fs=/data
```

The todos are in the volume, `__NAME__-data`, which is root's when Docker makes it: so
`--user 0:0`, without any of root's rights.

In a cluster they are on a disk of 1 GiB (`storage` in limen.toml):

```
kind load image-archive deploy/__NAME__.oci.tar     # or name a registry in limen.toml, and `limen deploy --push`
limen deploy --apply
```

That shows what would change in the cluster your kubeconfig names, and asks
before it does it. `deploy/kustomization.yaml` is yours to change; the files in
`deploy/base/` are written again each time.

SQLite is for one copy of the program at a time: to run several, use Postgres or
MySQL instead.

## Before it goes on the internet

- Whoever reaches it can read and change every todo: it has no logins.
- It speaks plain HTTP, so put a proxy with a certificate in front of it.
