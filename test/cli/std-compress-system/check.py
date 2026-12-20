# The lines main.lmn prints, on stdin, read back: the four gzip ones by
# the system's gzip, the last by zlib. Each must give the text again.
#   python3 check.py TEXT < lines
import subprocess
import sys
import zlib

text = open(sys.argv[1], "rb").read()
lines = [l for l in sys.stdin.read().split("\n") if l]
if len(lines) != 5:
    sys.exit("want 5 lines, got %d: %r" % (len(lines), lines[:5]))
for i, line in enumerate(lines[:4]):
    got = subprocess.run(["gzip", "-dc"], input=bytes.fromhex(line), capture_output=True).stdout
    if got != text:
        sys.exit("gzip line %d does not read back" % (i + 1))
if zlib.decompress(bytes.fromhex(lines[4])) != text:
    sys.exit("the zlib line does not read back")
print("ok")
