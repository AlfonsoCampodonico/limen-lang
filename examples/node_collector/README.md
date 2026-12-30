# A log and metrics collector in Limen

One small program on each node of a Kubernetes cluster. It reads what the
node's containers write to their logs and what they use, and sends both to an
[OpenTelemetry](https://opentelemetry.io) endpoint, as OTLP over HTTP.

- **Logs.** Each line with its time to the nanosecond, its stream, and its
  namespace, pod, container and node. Long lines the runtime has cut in parts
  are joined. Lines come within a second or two.
- **Nothing waits in memory.** The log files on the node are the queue. The
  collector remembers how far each is read only once the endpoint has taken
  the lines, and goes on from there after an outage or a restart, through the
  files the kubelet has moved and compressed meanwhile. How long an outage may
  last is how long the kubelet keeps them: five files of 10 MB for each
  container, unless you set `containerLogMaxFiles` and `containerLogMaxSize`.
- **Metrics.** CPU, memory, disk and limits of each container, how long its
  CPU limit held it back, and how many processes the kernel killed for their
  pod's memory. Of the node: CPU, load, memory and network.
- **What it can reach.** One address to send to. It reads the folders of the
  logs, the control groups and the network devices, and writes one folder of
  its own. It has no role and no token, and never asks the API server or the
  kubelet for anything. These are its grants, in `deploy/collector.yaml`, and
  the operating system holds it to them.

## How much it takes

50 containers that write 10,000 lines a second together, for 12 seconds, and
then the same containers with 750,000 lines (120 MB) already waiting. Each
collector runs in Docker on the same machine (4 cores, Linux 6.18) and sends
gzipped OTLP to the same server:

| | memory, highest | CPU time | catching up: memory, highest |
| --- | --- | --- | --- |
| this one | 11 MB | 0.5 s | 14 MB |
| Fluent Bit 5.2.2 | 39 MB | 0.8 s | 44 MB |
| OpenTelemetry Collector 0.167.0 (`k8s`) | 139 MB | 1.9 s | 271 MB |

Memory is the resident memory of the process, with its program. All three keep
their places on disk; the other two read logs only here, and this one sends
the metrics too. Fluent Bit had sent 400,000 of the waiting lines when the
measuring ended after 15 seconds. The others do far more than this one: parse, filter and
change records, and send them to many kinds of servers.

## What it does not do

- **No labels.** Pods' labels and owners are known to the API server alone.
  An OpenTelemetry Collector behind it can add them by the pod's uid
  (`k8sattributes`).
- **No parsing.** A line is sent as it was written, JSON or not, and lines of a
  stack trace stay apart.
- **No scraping** of the `/metrics` pages of your programs.
- **A line can come twice,** when the collector is killed: at most those of
  its last second, or the batch whose answer it did not hear.
- **The last lines of a pod** that is deleted with its log files within a
  second of writing them can be missed.
- Container metrics need version 2 of control groups. Log files have to be in
  `/var/log/pods` itself, as containerd and CRI-O have them.

## Run it

To build it you need `zig` on the PATH.

```sh
limen build --target linux-amd64 main.lmn -o deploy/collector-amd64
docker build -t limen-node-collector:dev deploy      # and push or load it
# with your endpoint in ENDPOINT, and your image:
kubectl apply -f deploy/collector.yaml
```

`deploy/collector.yaml` lists the other settings. For an endpoint with TLS, set
`OTEL_EXPORTER_OTLP_ENDPOINT` to its `https://` address.

Its own numbers are on `/metrics`, port 8080: `node_collector_lines_total`,
`node_collector_unread_bytes` for what is not sent yet, and
`node_collector_lost_files_total` for files the kubelet deleted before they
were read. When the endpoint answers that what it was sent is wrong (400, 413,
415 or 422), those lines are dropped and counted in
`node_collector_refused_lines_total`. Any other answer, a wrong password too,
makes it wait and try again.

`limen test main.lmn` and the tests of the other files need no cluster.
