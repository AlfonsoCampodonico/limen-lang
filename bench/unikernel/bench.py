#!/usr/bin/env python3
"""One Limen API, the same static program each time, as a container, as a
unikernel (Nanos, Unikraft and Limen's own kernel, on QEMU and on Firecracker)
and in a small Linux VM on Firecracker: time to its first answer, memory on the host, requests per second.

  sudo python3 bench.py DIR [--boots N] [--rounds N] [--secs N] [--mem MB] [--cpus 1|2] [--conns N]
                               [--min-mem] [--no-kvm]

DIR holds what setup.sh puts there. The server gets CPU 0, or 0 and 1 (as many
virtual CPUs in a VM), wrk gets CPUs 2-3. --min-mem only finds the least memory
each one answers with. Every kind is reached by its own address over a
bridge or a tap device, so no port forwarding is measured."""
import argparse, json, os, socket, statistics as st, subprocess as sp, sys, time, shutil

ap = argparse.ArgumentParser()
ap.add_argument("dir"); ap.add_argument("--boots", type=int, default=20)
ap.add_argument("--rounds", type=int, default=5); ap.add_argument("--secs", type=int, default=5)
ap.add_argument("--mem", type=int, default=256); ap.add_argument("--cpus", type=int, default=2); ap.add_argument("--min-mem", action="store_true")
ap.add_argument("--conns", type=int, default=64)
ap.add_argument("--no-kvm", action="store_true")
ap.add_argument("--only", default=""); ap.add_argument("--apps", default="hello,reads")
ap.add_argument("--out", default="results.json")
A = ap.parse_args()
D = os.path.abspath(A.dir); os.chdir(D)
KVM = not A.no_kvm
CPUS, WRK = "0" if A.cpus == 1 else "0-1", "2-3"
PATH = {"hello": "/json", "reads": "/items/7"}
WANT = {"hello": b'"hello, world"', "reads": b'"item 7"'}
HOST, GUEST, MAC, TAP = "10.77.0.1", "10.77.0.2", "02:00:00:00:00:02", "tapuni"

def run(*c, **k): return sp.run(c, check=True, stdout=sp.PIPE, stderr=sp.STDOUT, text=True, **k).stdout
def quiet(*c): sp.run(c, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
ADDR = "0.0.0.0:8080"

def tap():
    quiet("ip", "link", "del", TAP)
    run("ip", "tuntap", "add", "dev", TAP, "mode", "tap")
    run("ip", "addr", "add", HOST + "/24", "dev", TAP)
    run("ip", "link", "set", TAP, "up")
    # a fixed neighbour: a lost ARP request would add a second to a boot
    run("ip", "neigh", "replace", GUEST, "lladdr", MAC, "dev", TAP, "nud", "permanent")

def ask(ip, app, timeout):
    """one GET on a new connection; None when it did not work in time"""
    s = socket.socket(); s.settimeout(timeout)
    try:
        s.connect((ip, 8080))
        s.settimeout(2)
        s.sendall(b"GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" % PATH[app].encode())
        b = b""
        while (d := s.recv(65536)): b += d
        return WANT[app] in b
    except OSError: return None
    finally: s.close()

def first_answer(ip, app, t0, limit=8):
    # each try is short: a SYN sent before the guest listens is lost, and its
    # own retry would only come a second later
    while time.monotonic() - t0 < limit:
        if ask(ip, app, 0.004 if KVM else 0.2): return (time.monotonic() - t0) * 1000
        time.sleep(0.001)
    raise RuntimeError("no answer")

def pss(pid):
    for l in open(f"/proc/{pid}/smaps_rollup"):
        if l.startswith("Pss:"): return int(l.split()[1]) / 1024

class Container:
    def __init__(s, app): s.app = app; s.name = "uni-" + app
    def start(s):
        s.id = run("docker", "run", "-d", "--rm", "--cpuset-cpus", CPUS, "-m", f"{A.mem}m", "--name", s.name, "uni-" + s.app, ADDR).strip()
        s.ip = run("docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", s.id).strip()
    def boot(s):
        t0 = time.monotonic(); s.start(); return first_answer(s.ip, s.app, t0)
    def mem(s):
        pid = run("docker", "inspect", "-f", "{{.State.Pid}}", s.id).strip()
        shim = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[1]
        return {"program": pss(pid), "beside it": pss(shim)}
    def stop(s): quiet("docker", "rm", "-f", s.name)

class Vm:
    def boot(s):
        tap(); shutil.copyfile(s.image, "run.img") if s.image else None
        s.log = open(f"log-{s.kind}-{s.app}.txt", "w")
        s.ip = GUEST; t0 = time.monotonic()
        s.p = sp.Popen(["taskset", "-c", CPUS] + s.cmd(), stdin=sp.DEVNULL, stdout=s.log, stderr=sp.STDOUT)
        return first_answer(GUEST, s.app, t0)
    def mem(s): return {"program": pss(s.p.pid)}
    def stop(s):
        if getattr(s, "p", None): s.p.kill(); s.p.wait(); s.p = None
        quiet("ip", "link", "del", TAP)

class NanosQemu(Vm):
    kind = "nanos-qemu"
    def __init__(s, app): s.app = app; s.image = f"nanos-{app}.img"
    def cmd(s):
        return ["qemu-system-x86_64", "-machine", "q35" + (",accel=kvm" if KVM else ""), "-cpu", "host" if KVM else "max",
            "-smp", str(A.cpus), "-m", f"{A.mem}M", "-display", "none", "-vga", "none", "-serial", "stdio", "-no-reboot", "-nodefaults",
            "-device", "virtio-scsi-pci,id=scsi0", "-device", "scsi-hd,bus=scsi0.0,drive=hd0",
            "-drive", "file=run.img,format=raw,if=none,id=hd0",
            "-device", f"virtio-net-pci,netdev=n0,mac={MAC}",
            "-netdev", f"tap,id=n0,ifname={TAP},script=no,downscript=no" + (",vhost=on" if os.path.exists("/dev/vhost-net") else "")]

class Firecracker(Vm):
    def cmd(s):
        c = {"boot-source": s.source(), "machine-config": {"vcpu_count": A.cpus, "mem_size_mib": A.mem},
             "drives": [{"drive_id": "rootfs", "path_on_host": "run.img", "is_root_device": False, "is_read_only": False}] if s.image else [],
             "network-interfaces": [{"iface_id": "eth0", "host_dev_name": TAP, "guest_mac": MAC}]}
        json.dump(c, open("fc.json", "w"))
        return ["./firecracker", "--no-api", "--config-file", "fc.json"]

class NanosFc(Firecracker):
    kind = "nanos-firecracker"
    def __init__(s, app): s.app = app; s.image = f"nanos-{app}.img"
    def source(s): return {"kernel_image_path": "nanos/kernel.img"}
class LinuxFc(Firecracker):
    kind = "linux-firecracker"
    def __init__(s, app): s.app = app; s.image = None
    def source(s):
        # the program is the VM's first process: no init, no shell, no files
        return {"kernel_image_path": "vmlinux", "initrd_path": f"initrd-{s.app}",
            "boot_args": "reboot=k panic=1 quiet loglevel=1 8250.nr_uarts=0 random.trust_cpu=on i8042.noaux i8042.nomux i8042.dumbkbd "
                         f"rdinit=/api ip={GUEST}::{HOST}:255.255.255.0::eth0:off -- " + ADDR}

UK = f'vfs.fstab=[ "initrd0:/:extract:::" ] netdev.ip={GUEST}/24:{HOST}::: -- /api {ADDR}'
class UnikraftFc(Firecracker):
    kind = "unikraft-firecracker"
    def __init__(s, app): s.app = app; s.image = None
    def source(s): return {"kernel_image_path": "uk-fc/unikraft/bin/kernel", "initrd_path": f"initrd-uk-{s.app}", "boot_args": "api " + UK}
class UnikraftQemu(Vm):
    kind = "unikraft-qemu"
    def __init__(s, app): s.app = app; s.image = None
    def cmd(s):       # as kraft starts it, with a tap device
        return ["qemu-system-x86_64", "-machine", "pc" + (",accel=kvm" if KVM else ""), "-cpu", "host,+x2apic,-pmu" if KVM else "max",
            "-smp", str(A.cpus), "-m", f"{A.mem}M", "-display", "none", "-vga", "none", "-parallel", "none", "-serial", "stdio", "-no-reboot",
            "-kernel", "uk-qemu/unikraft/bin/kernel", "-initrd", f"initrd-uk-{s.app}", "-append", UK,
            "-device", f"virtio-net-pci,mac={MAC},netdev=n0",
            "-netdev", f"tap,id=n0,ifname={TAP},script=no,downscript=no" + (",vhost=on" if os.path.exists("/dev/vhost-net") else "")]

class LimenVm:            # the program is the kernel (limen build --target vm-x86_64)
    apps = ["hello"]      # which has no files, so no SQLite
    line = f"ip={GUEST}::{HOST}:255.255.255.0::eth0:off"
class LimenFc(LimenVm, Firecracker):
    kind = "limen-firecracker"
    def __init__(s, app): s.app = app; s.image = None
    def source(s): return {"kernel_image_path": f"vm-{s.app}.elf", "boot_args": f"{s.line} -- {ADDR}"}
class LimenQemu(LimenVm, Vm):
    kind = "limen-qemu"
    def __init__(s, app): s.app = app; s.image = None
    def cmd(s):
        return ["qemu-system-x86_64", "-M", "microvm,acpi=off,pit=on,rtc=on,isa-serial=on" + (",accel=kvm" if KVM else ""), "-cpu", "host" if KVM else "max",
            "-smp", str(A.cpus), "-m", f"{A.mem}M", "-nodefaults", "-no-user-config", "-display", "none", "-serial", "stdio", "-no-reboot",
            "-global", "virtio-mmio.force-legacy=false", "-kernel", f"vm-{s.app}.elf", "-append", f"{s.line} -- {ADDR}",
            "-device", f"virtio-net-device,mac={MAC},netdev=n0",
            "-netdev", f"tap,id=n0,ifname={TAP},script=no,downscript=no" + (",vhost=on" if os.path.exists("/dev/vhost-net") else "")]

KINDS = {"container": Container, "nanos-qemu": NanosQemu, "nanos-firecracker": NanosFc, "unikraft-qemu": UnikraftQemu, "unikraft-firecracker": UnikraftFc, "linux-firecracker": LinuxFc,
         "limen-qemu": LimenQemu, "limen-firecracker": LimenFc}
if A.only: KINDS = {k: KINDS[k] for k in A.only.split(",")}
def kinds(app): return {k: K for k, K in KINDS.items() if app in getattr(K, "apps", [app])}

def wrk(ip, app, secs):
    o = run("taskset", "-c", WRK, "wrk", "-t2", f"-c{A.conns}", f"-d{secs}", "--latency", f"http://{ip}:8080{PATH[app]}")
    r = {}
    for l in o.splitlines():
        w = l.split()
        if l.startswith("Requests/sec"): r["rps"] = float(w[1])
        if w and w[0] == "99%": r["p99"] = w[1]
        if "Socket errors" in l or "Non-2xx" in l: r["errors"] = l.strip()
    return r

if A.min_mem:
    for app in A.apps.split(","):
        for k, K in kinds(app).items():
            least = None
            for A.mem in (256, 192, 128, 96, 64, 48, 32, 24, 16, 12, 8, 6):
                v = K(app)
                try: v.boot(); time.sleep(.2); wrk(v.ip, app, 1); assert ask(v.ip, app, 1); least = A.mem
                except Exception: break
                finally: v.stop()
            print(f"{app}/{k}: {least} MB", flush=True)
    sys.exit()

R = {}
for app in A.apps.split(","):
    for k in kinds(app): R[app + "/" + k] = {"boot": [], "rps": [], "p99": [], "errors": [], "dead boots": 0}
    for phase, n in (("boot", A.boots), ("load", A.rounds)):
        for i in range(n):
            for k, K in kinds(app).items():       # one of each in turn, so a slow minute hits all
                r = R[app + "/" + k]
                if "failed" in r: continue
                v = K(app)
                try:
                    ms = v.boot()
                    if phase == "boot":
                        r["boot"].append(ms)
                    else:
                        if i == 0: time.sleep(1); r["idle"] = v.mem()
                        wrk(v.ip, app, 1)
                        w = wrk(v.ip, app, A.secs); r["rps"].append(w["rps"]); r["p99"].append(w["p99"])
                        if "errors" in w: r["errors"].append(w["errors"])
                        if i == 0: r["loaded"] = v.mem()
                except Exception as e:
                    if phase == "boot" and r["boot"]: r["dead boots"] += 1; continue   # it boots, but not every time
                    r["failed"] = f"{phase} {i}: {e} {getattr(e, 'output', '')}"; print(app, k, r["failed"], flush=True)
                finally: v.stop()
json.dump(R, open(A.out, "w"), indent=1)
f = lambda m: "-" if not m else " + ".join(f"{x:.1f}" for x in m.values())
print(f"{'':28}{'boot ms (min-max)':>26}{'idle MB':>14}{'loaded MB':>14}{'req/s (min-max)':>30}{'p99':>10}")
for k, r in R.items():
    b, q = r["boot"], r["rps"]
    print(f"{k:28}" + (f"{st.median(b):8.1f} ({min(b):.0f}-{max(b):.0f})" if b else "-").rjust(26) + f(r.get("idle")).rjust(14) + f(r.get("loaded")).rjust(14)
        + (f"{st.median(q):,.0f} ({min(q):,.0f}-{max(q):,.0f})" if q else "-").rjust(30) + (sorted(r["p99"])[len(r["p99"]) // 2] if q else "-").rjust(10) + (f"  {r['dead boots']} of {A.boots} boots never answered" if r["dead boots"] else "") + ("  ERRORS " + r["errors"][0] if r["errors"] else ""))
