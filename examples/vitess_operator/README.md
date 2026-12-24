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
| `commerce-x-80`, `commerce-80-x` | the shards: three MySQL servers each, a primary and two replicas, with a vttablet beside each. Each has a half of the keyspace ids, which Vitess calls `-80` and `80-` |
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
- **More shards, or fewer.** Change `shards` (1, 2, 4, 8 or 16), and the rows
  move while the database serves: see [Resharding](#resharding).
- **An empty disk** is filled from the shard's primary, with MySQL's clone.
  When no primary answers for a minute, as when all of a shard's disks are
  lost, it is filled from the last backup. Without backups it waits.
- **Backups.** With `backup` in the resource, each shard is copied to an S3
  bucket on a schedule, from a replica that stays up meanwhile, and once at
  the start.
- **A server that does not come back.** The operator starts no other server of
  its shard again meanwhile, so that no second one is away. After five minutes
  the `VitessCluster` names the pod in its status, with the command that gives
  it an empty disk.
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

## Resharding

```sh
kubectl -n shop patch vtc commerce --type=merge -p '{"spec":{"shards":4}}'
kubectl -n shop get vtc commerce -w
```

The operator makes the new shards beside the old and gives them the tables.
Vitess copies the rows from replicas and then follows what is written. Once
it has, all rows are compared, and when every vtgate reaches the new primaries,
those shards serve and the servers of the old ones go. The database is `Ready` meanwhile, with `Resharding` as the
reason. Until the comparison is done, setting `shards` back takes it back.

- The last step holds writes back for a moment, up to 5 s in our tests.
- Old and new servers run beside each other, so there have to be the CPU,
  memory and disks for both.
- **Every table needs a rule in the VSchema** for which shard its rows go to.
  Without one the operator names the table and does nothing (`ReshardRefused`).
- **Do not make or change tables meanwhile.** When shards are split, an
  `ALTER TABLE` is made in the new ones too. When they are merged it stops
  the copy. A table that is made meanwhile is not copied. The operator
  compares the tables before the last step and refuses it when they differ,
  but one made in the very second of that step is lost.
- **The old disks stay**, unless `deletionPolicy` is `Delete`. They hold rows
  that are out of date, so a change back to the same shards is refused until
  you delete them: `kubectl -n shop delete pvc data-commerce-x-80-0 …`.
- **Backups of before** stay in the bucket, and the new shards get their own
  at once. A database made again from backups needs the number of shards they
  were made with.
- For up to a few seconds, just after a new shard gets its primary, a vtgate
  may take the list of tables from it before it has them. An `INSERT` that
  does not name its columns can fail then.
- When vtctld dies in the last step, the operator finishes the step or takes
  it back and starts it again. Writes can stand still for a minute or more.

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

Each shard has a CronJob, `commerce-x-80-backup`, and its `lastBackup` is in
the status. To make one now:

```sh
kubectl -n shop create job --from=cronjob/commerce-x-80-backup before-the-upgrade
```

They are in the bucket under `NAMESPACE/NAME`, or `prefix`. A `VitessCluster`
that starts with no disks and finds backups there starts with their rows: so
a lost database is made again by applying its resource again, and a copy
elsewhere by one with the same `keyspace`, `shards` and `prefix`. Take
`backup` out of the copy once it is up, or it writes to the same place.

Turning backups on starts every MySQL server again, one of a shard at a time,
and one that is gone for good holds that up until it has a new disk. Each
shard gets its first backup right after.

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
