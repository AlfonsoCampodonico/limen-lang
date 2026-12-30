# A Limen API as a unikernel

A static Limen program (`limen build --target linux-x86_64`) boots as a
virtual machine of its own on [Nanos](https://github.com/nanovms/nanos) and
[Unikraft](https://unikraft.org), without a change to its source. These
scripts build two small APIs and compare them as a container, on both
unikernels, and in a small Linux VM. The same program built with
`limen build --target vm-x86_64` is a kernel itself, and is measured beside them.

- `hello.lmn` answers `GET /json` with a small object.
- `reads.lmn` answers `GET /items/ID` with a row of a SQLite database.

```
sh bench/unikernel/setup.sh DIR            # needs limen, zig, docker, curl, cpio, kraft
sudo python3 bench/unikernel/bench.py DIR  # needs /dev/kvm, qemu-system-x86_64, wrk, 4 CPUs
```

`--no-kvm` with `--only container,nanos-qemu` shows that it works on a machine
without virtualization; its numbers mean nothing.

## Results

2026-12-30, Limen 0.9.29, Nanos 0.1.54, Unikraft 0.21, Firecracker 1.11.0,
QEMU 8.2.2, on a GitHub runner (Intel Xeon 6973P-C). Two CPUs for the server
and two for wrk, 32 connections, 256 MB for each VM. Medians: 5 boots, 3 rounds
of 5 s (`--conns 32 --boots 5 --rounds 3`).

**The runner is a virtual machine itself**, so each VM here runs inside another
one, which makes leaving it dearer than on real hardware. The VMs' requests per
second should be better there; that has not been measured.

`hello`:

| | first answer | memory, idle | requests/s | p99 |
|---|---|---|---|---|
| container (Docker) | 129 ms | 12 MB | 265,900 | 0.16 ms |
| Nanos, Firecracker | 69 ms | 12 MB | 78,700 | 0.51 ms |
| Nanos, QEMU | 149 ms | 112 MB | 109,500 | 0.42 ms |
| Unikraft, Firecracker | 140 ms | 12 MB | 43,900 | 1.57 ms |
| Unikraft, QEMU | 196 ms | 74 MB | 49,900 | 1.14 ms |
| Linux 6.1, Firecracker | 169 ms | 46 MB | 43,900 | 6.87 ms |

`reads`:

| | first answer | memory, idle | requests/s | p99 |
|---|---|---|---|---|
| container (Docker) | 127 ms | 14 MB | 53,500 | 14.0 ms |
| Nanos, Firecracker | 90 ms | 20 MB | 18,700 | 5.6 ms |
| Nanos, QEMU | 158 ms | 117 MB | 22,300 | 3.4 ms |
| Unikraft, Firecracker | 160 ms | 18 MB | 10,700 | 5.0 ms |
| Unikraft, QEMU | 202 ms | 82 MB | 11,500 | 4.6 ms |
| Linux 6.1, Firecracker | 174 ms | 49 MB | 13,700 | 8.7 ms |

- The first answer is timed from the start of `docker run`, or of the virtual
  machine, to the first whole HTTP answer.
- Memory is what the host gives up: the program and Docker's process beside
  it, or the whole virtual machine.
- With one CPU the gap to a container is wider for `hello` (Nanos on
  Firecracker 34,200 requests/s, a container 92,900), and Nanos falls further
  behind with 64 connections (19,400 against 142,800, on another machine).

### Limen's own kernel

2026-12-30, `hello` only (it has no files, so no SQLite), Firecracker 1.11.0,
QEMU 8.2.2, `--conns 32 --boots 5 --rounds 3`. Each table is one runner, and
the two are different machines, so compare within a table.

One CPU for the server (AMD EPYC 9V45):

| | first answer | memory, idle | requests/s | p99 |
|---|---|---|---|---|
| **Limen, Firecracker** | 13 ms | 5 MB | 112,000 | 0.42 ms |
| **Limen, QEMU** | 25 ms | 41 MB | 121,600 | 0.54 ms |
| container (Docker) | 137 ms | 12 MB | 126,300 | 0.40 ms |
| Nanos, Firecracker | 45 ms | 10 MB | 23,600 | 3.69 ms |
| Nanos, QEMU | 97 ms | 111 MB | 29,700 | 2.24 ms |
| Linux 6.1, Firecracker | 159 ms | 46 MB | 93,100 | 1.10 ms |

Two CPUs (AMD EPYC 7763), of which Limen's kernel uses one:

| | first answer | memory, idle | requests/s | p99 |
|---|---|---|---|---|
| **Limen, Firecracker** | 18 ms | 5 MB | 49,700 | 1.18 ms |
| **Limen, QEMU** | 34 ms | 41 MB | 47,400 | 1.15 ms |
| container (Docker) | 164 ms | 12 MB | 133,400 | 0.29 ms |
| Nanos, Firecracker | 70 ms | 12 MB | 55,300 | 0.78 ms |
| Nanos, QEMU | 172 ms | 113 MB | 66,400 | 0.62 ms |
| Linux 6.1, Firecracker | 225 ms | 46 MB | 38,300 | 1.69 ms |

It answered after each of 80 starts on both (Firecracker 13 to 17 ms), and
needs a VM of 24 MB; Nanos 32 MB (`--min-mem`).

## What to know before using one

- **Nanos: 0.1.54.** 0.1.55 and 0.1.56 lose the first part of a `writev` to the
  console, so a program built with musl prints nothing, or never ends.
- **Firecracker: 1.11.** Nanos 0.1.54 and 0.1.56 stop at once on 1.19.0.
- **Nanos with two CPUs on Firecracker did not always boot**: its kernel
  crashed starting the second CPU in 1 of 80 boots of one run and 1 of 13 of
  another. With one CPU, 80 of 80 answered.
- **Unikraft needs a position-independent program.** Limen doesn't build one
  by itself: `pie/zig` stands in for `zig` and does. It also ran out of
  sockets at 64 connections, which ended the server (Limen 0.9.29 and
  earlier end when `accept` finds no descriptor left).
- **Limen's sandbox does nothing on Nanos.** Nanos has no Landlock, and accepts a
  seccomp filter without applying it (Unikraft was not checked). The language
  still holds a program to its grants, and the virtual machine is what holds
  its machine code.
- SQLite needs room on the disk image: `"BaseVolumeSz": "32m"` in the
  configuration of `ops`.
