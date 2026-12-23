# A Postgres operator in Limen

You ask for a database with a `Database` resource:

```yaml
apiVersion: limen.dev/v1
kind: Database
metadata: { name: orders, namespace: shop }
spec:
  connectionLimit: 20
  extensions: [pg_trgm]
  deletionPolicy: Delete      # the default, Retain, leaves the data
```

and on the Postgres server the operator manages there is then a database
`shop_orders`, owned by a role of the same name and closed to other roles,
and in the namespace a Secret `orders-db` with `host`, `port`,
`database`, `username`, `password` and `url`.

- **Passwords.** The operator makes one and stores it in the Secret alone:
  Postgres is given its SCRAM verifier, so the password is in none of its
  logs. Delete the Secret, or edit its `password`, and the role's password
  is changed to match.
- **Whose is it.** The role carries the namespace, name and uid of its
  Database as its comment. The operator touches no role without the right
  one, and no database such a role does not own, so a `Database` that names
  one that exists already gets `Refused` in its status and nothing happens to
  the database. One kept by `Retain` can be taken up again by a `Database` of
  the same namespace and name.
- **Deleting.** A finalizer holds the `Database` until its database is
  dropped or left, however long the server is away.
- **What you see.** A `Ready` condition (`kubectl wait
  --for=condition=Ready pgdb/orders`), an Event for each change of it, and
  `/metrics` and `/healthz` on port 8080.
- **Replicas.** Two run and one leads, through a Lease. A leader cut off
  from the API server stops within 10 s, and the other takes over 15 s after
  the last renewal.
- **What it can reach.** The API server and the Postgres server, nothing
  else: they are the two `net` grants in `deploy/operator.yaml`, and the
  image holds one static program.

It does not run Postgres itself, nor back it up, and an extension taken off
the list stays installed.

## Run it

It takes a Postgres 13 or later, and a role on it that may create roles and
databases: a superuser, or `CREATEROLE CREATEDB`. An extension that is not
`trusted` needs a superuser. To build it you need `zig` on the PATH.

```sh
limen build --target linux-amd64 main.lmn -o deploy/operator-amd64
docker build -t limen-database-operator:dev deploy      # and push or load it
kubectl create namespace limen-databases
kubectl -n limen-databases create secret generic postgres \
  --from-literal=url='postgres://admin:PASSWORD@postgres.pg:5432/postgres'
# with the server's address in the net grant, and your image:
kubectl apply -f deploy/crd.yaml -f deploy/operator.yaml
kubectl apply -f deploy/example.yaml
```

After a change to `deploy/crd.yaml`, write the types again:
`limen gen deploy/crd.yaml -o database.lmn`.

`limen test reconcile.lmn` needs no cluster, and
`sh test/integration/database-operator.sh`, from the repository's root,
tries it all in a cluster of its own.
