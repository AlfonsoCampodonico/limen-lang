#!/usr/bin/env python3
"""Write src/runtime/mimalloc.c, the allocator of static Linux programs
(`limen build --target linux-arm64`, selfhost/native.lmn): mimalloc's
sources as the one file its own src/static.c makes of them, without the
parts for other systems than Linux.

  python3 dev/mimalloc/build.py            download the pinned release
  python3 dev/mimalloc/build.py --check    fail if the file is not what
                                           this writes

A new mimalloc: change VERSION and SHA256 (of the .tar.gz) and run it. It
stays on v2, which mimalloc's authors call stable and still fix.
"""
import hashlib, io, os, posixpath, re, sys, tarfile, urllib.request

VERSION = "2.5.5"
SHA256 = "cf085da70eec8f57ff8e82b48c537de07351302152c5bd313fa71e6e7fbf4d52"
URL = f"https://codeload.github.com/microsoft/mimalloc/tar.gz/refs/tags/v{VERSION}"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../src/runtime/mimalloc.c")

# left out: only other systems include them
OTHERS = re.compile(r"\b(windows|osx|wasi|emscripten)/")


def main():
    data = urllib.request.urlopen(URL, timeout=60).read()
    got = hashlib.sha256(data).hexdigest()
    if got != SHA256:
        sys.exit(f"{URL}: sha256 {got}, not {SHA256}")
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        for m in tar:
            if m.isfile():
                files[m.name.split("/", 1)[1]] = tar.extractfile(m).read()
    out = [
        f"/* mimalloc {VERSION} (https://github.com/microsoft/mimalloc) in one file, for",
        "   Linux: written by dev/mimalloc/build.py, not by hand.",
        "",
        *("   " + l if l else "" for l in files["LICENSE"].decode().strip().splitlines()),
        "*/",
    ]
    seen = set()

    def paste(path):
        for line in files[path].decode().splitlines():
            m = re.match(r'\s*#\s*include\s+(?:"|<(?=mimalloc))([^">]+)[">]', line)
            if not m:
                out.append(line.rstrip())
                continue
            if OTHERS.search(m[1]):
                out.append(f'#error "{m[1]} is left out"')
                continue
            beside = posixpath.normpath(posixpath.join(posixpath.dirname(path), m[1]))
            found = next((p for p in (beside, "include/" + m[1], "src/" + m[1]) if p in files), None)
            if found is None:
                sys.exit(f"{path}: no {m[1]}")
            if found.endswith(".h") and found in seen:
                out.append(f"/* {m[1]}: above */")
            else:
                seen.add(found)
                out.append(f"/* ---------- {found} ---------- */")
                paste(found)
                out.append(f"/* ---------- end of {found} ---------- */")

    paste("src/static.c")
    text = "\n".join(out) + "\n"
    if "--check" in sys.argv[1:]:
        with open(OUT) as f:
            if f.read() != text:
                sys.exit("src/runtime/mimalloc.c is not what dev/mimalloc/build.py writes")
        return
    with open(OUT, "w") as f:
        f.write(text)


main()
