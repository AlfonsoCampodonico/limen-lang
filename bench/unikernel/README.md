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
QEMU 8.2.2, `--conns 32 --boots 3 --rounds 3`. Each table is one runner, and
they are different machines, so compare within a table.

One CPU for the server (Intel Xeon 6975P-C):

| | first answer | memory, idle | requests/s | p99 |
|---|---|---|---|---|
| **Limen, Firecracker** | 18 ms | 5 MB | 102,600 | 0.53 ms |
| **Limen, QEMU** | 29 ms | 41 MB | 113,200 | 0.47 ms |
| container (Docker) | 110 ms | 12 MB | 169,500 | 0.22 ms |
| Nanos, Firecracker | 65 ms | 10 MB | 29,100 | 2.88 ms |
| Nanos, QEMU | 152 ms | 111 MB | 37,600 | 1.64 ms |
| Linux 6.1, Firecracker | 196 ms | 46 MB | 40,100 | 3.23 ms |

Two CPUs (Intel Xeon 8573C):

| | first answer | memory, idle | requests/s | p99 |
|---|---|---|---|---|
| **Limen, Firecracker** | 15 ms | 5 MB | 84,900 | 0.60 ms |
| **Limen, QEMU** | 29 ms | 41 MB | 96,200 | 0.56 ms |
| container (Docker) | 134 ms | 12 MB | 243,100 | 0.15 ms |
| Nanos, Firecracker | 68 ms | 12 MB | 73,400 | 0.50 ms |
| Nanos, QEMU | 161 ms | 111 MB | 97,800 | 0.63 ms |
| Linux 6.1, Firecracker | 173 ms | 46 MB | 22,000 | 5.48 ms |

**A second CPU does not help answers this small.** On one machine, with two of
the host's CPUs for the virtual machine, a kernel with one processor gave
150,000 requests/s and one with two gave 118,000. The host's half of the
network card already keeps the second CPU busy, and each request then crosses
between processors. A container has no such half and gains nearly all of it.

It helps answers that take work. With a loop of 15,000 steps in each answer
(about 70 µs), one CPU (AMD EPYC 9V74) and two (Intel Xeon 6975P-C):

| | requests/s, one CPU | requests/s, two CPUs |
|---|---|---|
| **Limen, Firecracker** | 7,700 | 21,600 |
| **Limen, QEMU** | 9,800 | 23,800 |
| container (Docker) | 10,200 | 29,200 |
| Nanos, Firecracker | 5,700 | 20,800 |
| Nanos, QEMU | 7,000 | 24,400 |
| Linux 6.1, Firecracker | 4,700 | 21,600 |

The two columns are different machines too: compare down a column, not across.

It answered after each of 80 starts on both, with two processors and with four
(Firecracker 16 to 27 ms), and needs a VM of 24 MB; Nanos 32 MB (`--min-mem`).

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
