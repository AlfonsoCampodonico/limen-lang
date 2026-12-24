# A Vitess operator in Limen

You ask for a MySQL database split over shards with a `VitessCluster`:

```yaml
apiVersion: limen.dev/v1
kind: VitessCluster
metadata: { name: commerce, namespace: shop }
spec:
  keyspace: commerce
  shards: 2
  vschema:                      # which shard a row goes to
    sharded: true
    vindexes:
      hash: { type: xxhash }
    tables:
      customer:
        column_vindexes: [{ column: customer_id, name: hash }]
```

and about a minute later there is a MySQL address `commerce.shop.svc:3306`,
with its password in the Secret `commerce-app`. Behind it are
[Vitess](https://vitess.io)'s own programs, which the operator starts and
looks after:

| | |
| --- | --- |
| `commerce` | the vtgates applications connect to, which send each statement to the shards that have its rows |
| `commerce-s0`, `commerce-s1` | the shards: three MySQL servers each, a primary and two replicas, with a vttablet beside each |
| `commerce-vtorc` | makes a replica the primary when a primary dies |
| `commerce-vtctld` | Vitess's control server, which the operator talks to over gRPC |
| `commerce-etcd` | the topology store: which shards there are and which server is primary |

- **A primary dies.** `vtorc` promotes a replica. A write is confirmed only
  once a second server has it (`semi_sync`), so none that was is lost.
  `kubectl get vtc commerce -o yaml` shows each shard's primary, and an Event
  says when it moved.
- **A change.** Another image or other `mysqlResources` start one MySQL
  server of a shard again at a time, and wait until it is back. The primary
  comes last, after another server has taken its place. The vtgates follow
  once the shards are done.
- **Statements while a primary moves** wait in the vtgate, up to 15 s, and
  then go on. One in a transaction that is open fails, as does one a server
  was at when it died: an application has to try those again.
- **Whose is it.** The operator changes nothing it did not make: if a name it
  needs is taken, the `VitessCluster` says `Refused` and why.
- **Deleting.** The disks stay, unless `deletionPolicy` is `Delete`. A
  `VitessCluster` of the same name and shape takes them up again.
- **Replicas.** Two operators run and one leads, through a Lease. Clusters go
  on without it.

## What it does not do

- **No backups.** Take them another way. A server whose disk is lost fills
  itself again from its primary's binary logs while those go back to the
  start, and Vitess keeps them for 3 days. After that it stays not
  ready, and the `VitessCluster` says `ShardsDegraded`: it needs a copy made
  by hand.
- **No resharding.** `shards` cannot change, and rows are not moved.
- **One zone.** All servers are in one Vitess cell, on different nodes where
  there are enough.
- **No TLS and no login inside.** Vitess's programs trust the cluster's
  network, vtctld and etcd included, so keep other pods from them with a
  NetworkPolicy. Applications log in to the vtgates with a password, also
  without TLS.
- **No tables.** Make them through the vtgate; `CREATE TABLE` goes to all the
  shards. Without `vschema` in the resource, `ALTER VSCHEMA` works there too.

[PlanetScale's operator](https://github.com/planetscale/vitess-operator) has
backups, several cells and years of use behind it, and is the one for data
that matters.

## Run it

To build it you need `zig` on the PATH.

```sh
limen build --target linux-amd64 main.lmn -o deploy/operator-amd64
docker build -t limen-vitess-operator:dev deploy      # and push or load it
kubectl apply -f deploy/crd.yaml -f deploy/operator.yaml
kubectl apply -f deploy/example.yaml
kubectl -n shop wait --for=condition=Ready vtc/commerce --timeout=5m
```

After a change to `deploy/crd.yaml`, write the types again:
`limen gen deploy/crd.yaml -o cluster.lmn`.

`limen test` in this directory needs no cluster, and
`sh test/integration/vitess-operator.sh`, from the repository's root, tries
it all in a cluster of its own, with rows being written while primaries die.
