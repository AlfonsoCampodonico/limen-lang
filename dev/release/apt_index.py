#!/usr/bin/env python3
"""Write the indexes of Limen's apt repository, unsigned:
    python3 dev/release/apt_index.py REPO [--keep N] [--date EPOCH]

REPO holds the packages under pool/ (pool/main/l/limen/limen_0.9.1_amd64.deb).
With --keep N, only the N newest versions of each package stay in the pool;
the others are deleted first. Then it writes, from what is left:

    dists/stable/main/binary-ARCH/Packages and Packages.gz, for amd64 and arm64
    dists/stable/Release, listing them with their sizes and hashes

apt.sh signs Release (InRelease, Release.gpg). The control data is read from
each .deb itself (an ar archive whose control.tar is gz, xz or, on Python
3.14+, zstd), so the indexes need no dpkg. The output depends only on the
pool and --date, so running it twice gives the same files.
"""

import argparse
import email.utils
import gzip
import hashlib
import io
import lzma
import os
import re
import sys
import tarfile
import time

ARCHS = ("amd64", "arm64")
SUITE = "stable"
COMPONENT = "main"
# Fields apt writes last in a stanza, after the ones the index adds.
LAST = ("Description",)


def die(msg):
    sys.exit(f"apt_index.py: {msg}")


def ar_members(data, path):
    """The members of an ar archive (a .deb), as {name: bytes}."""
    if not data.startswith(b"!<arch>\n"):
        die(f"{path} is not a .deb (no ar header)")
    out, i = {}, 8
    while i + 60 <= len(data):
        head = data[i : i + 60]
        name = head[0:16].decode("ascii").strip().rstrip("/")
        try:
            size = int(head[48:58].decode("ascii").strip())
        except ValueError:
            die(f"{path}: a bad ar member header")
        i += 60
        out[name] = data[i : i + size]
        i += size + (size & 1)
    return out


def decompress(name, blob, path):
    if name.endswith(".gz"):
        return gzip.decompress(blob)
    if name.endswith(".xz"):
        return lzma.decompress(blob)
    if name.endswith(".zst"):
        try:
            from compression import zstd  # Python 3.14+
        except ImportError:
            die(f"{path} has a zstd control.tar: run with Python 3.14+, or build it with dpkg-deb -Zxz")
        return zstd.decompress(blob)
    if name == "control.tar":
        return blob
    die(f"{path}: {name} is compressed in a way this script does not read")


def control_of(path):
    """The DEBIAN/control file of a .deb, as text."""
    with open(path, "rb") as f:
        members = ar_members(f.read(), path)
    names = [n for n in members if n.startswith("control.tar")]
    if len(names) != 1:
        die(f"{path} has no control.tar")
    tar = decompress(names[0], members[names[0]], path)
    with tarfile.open(fileobj=io.BytesIO(tar)) as t:
        for m in t.getmembers():
            if m.isfile() and m.name.lstrip("./") == "control":
                return t.extractfile(m).read().decode("utf-8")
    die(f"{path}: control.tar has no control file")


def fields(control):
    """A control file as an ordered list of (name, value), keeping the
    continuation lines of a multi-line value."""
    out = []
    for line in control.rstrip("\n").split("\n"):
        if line[:1] in (" ", "\t") and out:
            out[-1] = (out[-1][0], out[-1][1] + "\n" + line)
        elif ":" in line:
            k, v = line.split(":", 1)
            out.append((k.strip(), v.strip()))
        elif line.strip():
            die(f"a control line without a field: {line!r}")
    return out


def version_key(v):
    """Limen's versions are X.Y.Z, maybe with a -suffix that sorts first."""
    m = re.fullmatch(r"(\d+(?:\.\d+)*)(?:[-~](.+))?", v)
    if not m:
        die(f"a version apt.sh does not know how to order: {v}")
    nums = tuple(int(n) for n in m.group(1).split("."))
    # 1.0.0-rc1 < 1.0.0: a release sorts after any pre-release of it
    return nums, (0, m.group(2)) if m.group(2) else (1, "")


def hashes(data):
    return {
        "MD5sum": hashlib.md5(data).hexdigest(),
        "SHA1": hashlib.sha1(data).hexdigest(),
        "SHA256": hashlib.sha256(data).hexdigest(),
    }


def scan(repo):
    """Every .deb under pool/: (path relative to repo, its control fields)."""
    debs = []
    for dirpath, dirnames, filenames in os.walk(os.path.join(repo, "pool")):
        dirnames.sort()
        for fn in sorted(filenames):
            if fn.endswith(".deb"):
                path = os.path.join(dirpath, fn)
                rel = os.path.relpath(path, repo).replace(os.sep, "/")
                debs.append((rel, fields(control_of(path))))
    return debs


def field(fs, name):
    for k, v in fs:
        if k == name:
            return v
    return None


def prune(repo, debs, keep):
    versions = {}
    for _, fs in debs:
        versions.setdefault(field(fs, "Package"), set()).add(field(fs, "Version"))
    drop = {(p, v) for p, vs in versions.items() for v in sorted(vs, key=version_key)[:-keep]} if keep > 0 else set()
    kept = []
    for rel, fs in debs:
        if (field(fs, "Package"), field(fs, "Version")) in drop:
            os.remove(os.path.join(repo, rel))
            print(f"removed {rel}")
        else:
            kept.append((rel, fs))
    return kept


def stanza(repo, rel, fs):
    with open(os.path.join(repo, rel), "rb") as f:
        data = f.read()
    extra = [("Filename", rel), ("Size", str(len(data)))] + list(hashes(data).items())
    head = [(k, v) for k, v in fs if k not in LAST]
    tail = [(k, v) for k, v in fs if k in LAST]
    return "".join(f"{k}: {v}\n" for k, v in head + extra + tail)


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("repo")
    ap.add_argument("--keep", type=int, default=0, help="keep only the N newest versions of each package (0: all)")
    ap.add_argument("--date", type=int, default=None, help="Release's Date, in seconds since 1970 (default: now)")
    a = ap.parse_args()
    repo = a.repo

    debs = scan(repo)
    if not debs:
        die(f"no .deb under {repo}/pool")
    for rel, fs in debs:
        for name in ("Package", "Version", "Architecture"):
            if not field(fs, name):
                die(f"{rel} has no {name}")
        if field(fs, "Architecture") not in ARCHS:
            die(f"{rel} is for {field(fs, 'Architecture')}, not one of {', '.join(ARCHS)}")
    debs = prune(repo, debs, a.keep)

    dist = os.path.join(repo, "dists", SUITE)
    listed = []
    for arch in ARCHS:
        mine = [(rel, fs) for rel, fs in debs if field(fs, "Architecture") == arch]
        mine.sort(key=lambda d: (field(d[1], "Package"), version_key(field(d[1], "Version"))))
        text = "\n".join(stanza(repo, rel, fs) for rel, fs in mine).encode("utf-8")
        rel = f"{COMPONENT}/binary-{arch}/Packages"
        # mtime=0: the same Packages always gives the same Packages.gz
        gz = gzip.compress(text, compresslevel=9, mtime=0)
        write(os.path.join(dist, rel), text)
        write(os.path.join(dist, rel + ".gz"), gz)
        listed += [(rel, text), (rel + ".gz", gz)]

    when = a.date if a.date is not None else int(os.environ.get("SOURCE_DATE_EPOCH", time.time()))
    lines = [
        "Origin: Limen",
        "Label: Limen",
        f"Suite: {SUITE}",
        f"Codename: {SUITE}",
        f"Date: {email.utils.formatdate(when, usegmt=True).replace('GMT', 'UTC')}",
        f"Architectures: {' '.join(ARCHS)}",
        f"Components: {COMPONENT}",
        "Description: Limen, a small compiled language where I/O needs a capability",
    ]
    for algo, fn in (("SHA256", hashlib.sha256), ("SHA512", hashlib.sha512)):
        lines.append(f"{algo}:")
        for rel, data in listed:
            lines.append(f" {fn(data).hexdigest()} {len(data):>16} {rel}")
    write(os.path.join(dist, "Release"), ("\n".join(lines) + "\n").encode("utf-8"))
    vs = sorted({(field(fs, "Package"), field(fs, "Version")) for _, fs in debs}, key=lambda d: (d[0], version_key(d[1])))
    print(f"indexed {len(debs)} packages: {', '.join(p + ' ' + v for p, v in vs)}")


if __name__ == "__main__":
    main()
