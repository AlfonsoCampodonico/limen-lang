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
- **Statements while a primary moves** for a change wait in the vtgate, up
  to 15 s, and then go on. When a primary dies, those sent before the vtgates
  notice, about a second, fail at once, and later ones wait. One in a
  transaction that is open fails either way. An application has to try
  those again.
- **Backups.** With `backup` in the resource, each shard is copied to an S3
  bucket on a schedule, from a replica that stays up meanwhile. A server
  whose disk is empty fills it from the last backup and catches up with its
  primary. Without backups it does so from the primary's binary logs alone,
  which Vitess keeps for 3 days: later than that it stays not ready, and the
  `VitessCluster` says `ShardsDegraded`.
- **Whose is it.** The operator changes nothing it did not make: if a name it
  needs is taken, the `VitessCluster` says `Refused` and why.
- **Deleting.** The disks stay, unless `deletionPolicy` is `Delete`. A
  `VitessCluster` of the same name and shape takes them up again.
- **Replicas.** Two operators run and one leads, through a Lease. Clusters go
  on without it.

## What it does not do

- **No moment in between.** A database made from a backup has the rows of
  that backup; it cannot be brought to a chosen time after it. Each shard's
  is of its own moment, so a transaction over two shards may be in one only.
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
several cells and years of use behind it, and is the one for data
that matters.

## Backups

```yaml
spec:
  backup:
    bucket: my-backups
    region: eu-west-1
    secretName: my-backups      # with accessKeyId and secretAccessKey
    schedule: 0 3 * * *         # as a CronJob's, in UTC
    keep: 7                     # of each shard
    # for a server that is not Amazon's
    # endpoint: http://minio.storage.svc:9000
    # forcePathStyle: true
```

Each shard has a CronJob, `commerce-s0-backup`, and its `lastBackup` is in
the status. To make one now:

```sh
kubectl -n shop create job --from=cronjob/commerce-s0-backup before-the-upgrade
```

They are in the bucket under `NAMESPACE/NAME`, or `prefix`. A `VitessCluster`
that starts with no disks and finds backups there starts with their rows: so
a lost database is made again by applying its resource again, and a copy
elsewhere by one with the same `keyspace`, `shards` and `prefix`. Take
`backup` out of the copy once it is up, or it writes to the same place.

Turning backups on starts every MySQL server again, one of a shard at a time,
so do it while they are all up. A server that is gone for good holds that up.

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
