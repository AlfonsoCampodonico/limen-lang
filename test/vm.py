#!/usr/bin/env python3
"""test/run.py's runner for --target vm-x86_64: vm.py EXE ARGS boots EXE in
QEMU, as `limen run --target vm-x86_64` does, with this environment's LIMEN_
variables and those VM_ENV names, and with a network card only if VM_NET is
set: most cases call themselves. The machine has VM_CPUS processors, 2 if not
given. It exits as the program did, or with 99 if the machine ended in any
other way."""

import ctypes
import os
import select
import subprocess
import sys
import tempfile
import threading


def escaped(word):
    return "".join(chr(b) if 32 < b < 127 and chr(b) not in '%"' else "%%%02x" % b for b in os.fsencode(word))


def give(pipe, to):
    """This program's stdin, and how long it was, which a serial port
    cannot say (src/runtime/limen_vm.c, stdin_over)."""
    n = 0
    try:
        pipe.write(b"\n" * 8 + b"\1")
        pipe.flush()
        while data := os.read(0, 65536):
            n += len(data)
            pipe.write(data)
            pipe.flush()
        os.write(to, b"        %d\n" % n)
    except OSError:
        pass  # the machine ended before


def main():
    exe, args = sys.argv[1], sys.argv[2:]
    given = [k for k in os.environ if k.startswith("LIMEN_") and k not in ("LIMEN_CACHE", "LIMEN_STAMP", "LIMEN_TARGET_LIBS")]
    given += [k for k in os.environ.get("VM_ENV", "").split() if k in os.environ]
    words = ["limen.exit=0xf4", "limen.stderr=ttyS1", "limen.stdin=ttyS1", "limen.escapes"]
    words += [escaped(k + "=" + os.environ[k]) for k in given] + ["--"] + [escaped(a) for a in args]
    with tempfile.TemporaryDirectory() as d:
        err = os.path.join(d, "err")
        argv = ["qemu-system-x86_64", "-M", "microvm,acpi=off,pit=on,rtc=on,isa-serial=off", "-accel", "kvm" if os.access("/dev/kvm", os.W_OK) else "tcg", "-cpu", "max", "-m", "1024", "-smp", os.environ.get("VM_CPUS", "2")]
        argv += ["-nodefaults", "-no-user-config", "-display", "none", "-no-reboot"]
        argv += ["-chardev", "stdio,id=out,signal=off", "-device", "isa-serial,iobase=0x3f8,irq=4,chardev=out"]
        argv += ["-chardev", "pipe,id=err,path=" + err, "-device", "isa-serial,iobase=0x2f8,irq=3,chardev=err"]
        argv += ["-device", "isa-debug-exit,iobase=0xf4,iosize=4", "-kernel", exe, "-append", " ".join(words)]
        if os.environ.get("VM_NET"):
            argv += ["-global", "virtio-mmio.force-legacy=false", "-netdev", "user,id=net", "-device", "virtio-net-device,netdev=net"]
        os.mkfifo(err + ".in")
        os.mkfifo(err + ".out")
        to, back = (os.open(err + end, os.O_RDWR) for end in (".in", ".out"))
        # (killed, as for taking too long, this takes QEMU with it: what is left would hold the pipes open)
        qemu = subprocess.Popen(argv, stdin=subprocess.PIPE, preexec_fn=lambda: ctypes.CDLL(None).prctl(1, 9))
        threading.Thread(target=give, args=(qemu.stdin, to), daemon=True).start()
        code = None
        while code is None or select.select([back], [], [], 0)[0]:
            if select.select([back], [], [], 0.02)[0]:
                os.write(2, os.read(back, 65536))
            else:
                code = qemu.poll()
    sys.stdout.flush()
    os._exit(code >> 1 if code & 1 else 99)


main()
