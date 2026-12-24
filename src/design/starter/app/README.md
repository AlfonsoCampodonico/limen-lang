# __NAME__

An API in Limen, and its page in TypeScript, which end up in one program.

While you work on it, run the two in two terminals:

```
limen run --watch main.lmn                  # the API, again on each change
cd web && npm install && npm run dev        # the page, on http://localhost:5173
```

- `todos.lmn` has the API: its types, its queries and its routes.
- `web/src/api.ts` is the page's client of it, with the same types. The program
  writes it: after a change to the routes run `npm run client` in `web/`, and
  the TypeScript compiler shows what in the page no longer fits.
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

The program has the page in it, so it needs only `data/` beside it. As an image
for amd64 and arm64, which needs [Zig](https://ziglang.org) (`brew install zig`):

```
limen build --target linux-amd64 main.lmn -o __NAME__-amd64
limen build --target linux-arm64 main.lmn -o __NAME__-arm64
docker build -t __NAME__ .
docker run --rm -p 8080:8080 -v __NAME__-data:/data __NAME__
```

The todos are in the volume, `__NAME__-data`. SQLite is for one copy of the
program at a time: to run several, use Postgres or MySQL instead.

## Before it goes on the internet

- Whoever reaches it can read and change every todo: it has no logins.
- It speaks plain HTTP, so put a proxy with a certificate in front of it.
