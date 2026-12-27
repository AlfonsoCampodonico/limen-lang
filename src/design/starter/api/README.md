# __NAME__

A small JSON API over Postgres, in Limen: todos that you add, read, list,
change and delete.

Start a Postgres, and the API:

```
docker run --rm -d --name __NAME__-db -p 5432:5432 -e POSTGRES_PASSWORD=dev postgres:17
export DATABASE_URL='postgres://postgres:dev@127.0.0.1:5432/postgres?sslmode=disable'
limen run main.lmn
```

Then, in another terminal:

```
curl -d '{"title": "buy tea"}' localhost:8080/v1/todos
curl localhost:8080/v1/todos
curl -X PATCH -d '{"done": true}' localhost:8080/v1/todos/1
curl -X DELETE localhost:8080/v1/todos/1
```

- `main.lmn` has the settings, the logs (JSON, a line for each request), the
  metrics (`/metrics`) and the start and stop.
- `api.lmn` has the routes: what a request may say, and the answers.
- `store.lmn` has the queries.
- `migrations/` has the tables, as SQL files that are inside the program. It
  runs those that the database has not had yet when it starts. To change a
  table add a file, `0002_due.sql`; a file that ran is not changed any more.

## Tests

```
limen test
```

The tests of the queries are skipped until you take the comments off `[test]`
in limen.toml. Then each runs on an empty database of its own, which it makes
and drops on the Postgres that `DATABASE_URL` names.

## In a cluster

`limen deploy` builds the program for amd64 and arm64, puts it in an image with
nothing else, and writes the YAML that runs it in `deploy/`, from what
limen.toml says. Building for both needs [Zig](https://ziglang.org)
(`brew install zig`).

```
limen deploy
kind load image-archive deploy/__NAME__.oci.tar     # or name a registry in limen.toml, and `limen deploy --push`
kubectl create secret generic __NAME__ --from-literal=DATABASE_URL='postgres://USER:PASSWORD@postgres:5432/DATABASE'
limen deploy --apply
```

The last one shows what would change in the cluster your kubeconfig names, and
asks before it does it. `deploy/kustomization.yaml` is yours to change, as with a
patch for the annotations your Prometheus looks for; the files in `deploy/base/`
are written again each time.

limen.toml lets the API reach `postgres:5432` and nothing else. Change it there
if your database is elsewhere.

## Before it goes on the internet

- Whoever reaches it can read and change every todo. It has no logins or
  tokens, so add yours in `routes`, or keep it inside the cluster.
- It speaks plain HTTP, so put an ingress with a certificate in front of it.
