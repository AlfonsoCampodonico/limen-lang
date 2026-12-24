# openssl s_client talking to a server of the test's, with key updates in
# between, which no client written in Limen sends.
#   python3 key_client.py CA
# Prints its port. The test connects there and says which port its server
# has; then come the connections in RUNS, one after another, and the line
# "done", or what went wrong.
# It needs OpenSSL 3 or later's openssl (see s_server.sh).
import os
import re
import shutil
import socket
import subprocess
import sys
import threading

RUNS = [
    # the options, what to type (K and k are commands: change the keys, and
    # ask the server to or not), how it ends
    (["-tls1_3", "-ciphersuites", "TLS_AES_128_GCM_SHA256"], ["one", "K", "two", "k", "three", "K", "K", "four"], "close"),
    (["-tls1_3", "-ciphersuites", "TLS_AES_256_GCM_SHA384"], ["one", "K", "two", "k", "three"], "close"),
    (["-tls1_3", "-ciphersuites", "TLS_CHACHA20_POLY1305_SHA256"], ["one", "K", "two", "k", "three"], "close"),
    (["-tls1_3", "-maxfraglen", "512"], ["one", "K", "x" * 1500], "close"),
    (["-tls1_2"], ["one", "two"], "close"),
    (["-tls1_3"], ["one", "K", "two"], "cut"),
]


def openssl():
    for d in os.environ.get("PATH", "").split(":") + ["/opt/homebrew/opt/openssl@3/bin", "/usr/local/opt/openssl@3/bin"]:
        exe = shutil.which("openssl", path=d) if d else None
        if exe and re.match(r"OpenSSL [3-9]\.", subprocess.run([exe, "version"], capture_output=True, text=True).stdout):
            return exe
    sys.exit("key_client.py: no OpenSSL 3 or later openssl")


def run(exe, port, options, lines, end):
    p = subprocess.Popen([exe, "s_client", "-connect", "127.0.0.1:" + port, "-CAfile", sys.argv[1], "-verify_return_error"] + options,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    late = threading.Timer(30, p.kill)
    late.start()
    said = b""

    def until(text):
        nonlocal said
        while text not in said:
            got = os.read(p.stdout.fileno(), 65536)
            if not got:
                raise RuntimeError(f"{options}: no {text[:40]!r} in {said[-600:]!r}")
            said += got
        said = said[said.index(text) + len(text):]

    def say(line):
        p.stdin.write(line.encode() + b"\n")
        p.stdin.flush()

    try:
        until(b"Verify return code: 0 (ok)")
        for line in lines:
            say(line)
            # s_client says so once it has sent the update
            until(b"KEYUPDATE" if line in ("K", "k") else b"echo " + line.encode() + b"\n")
        if end == "cut":
            p.kill()
        else:
            say("Q")
        p.wait()
    finally:
        late.cancel()
        p.kill()


srv = socket.socket()
srv.bind(("127.0.0.1", 0))
srv.listen(1)
srv.settimeout(120)
print(srv.getsockname()[1], flush=True)
conn, _ = srv.accept()
port = conn.makefile().readline().strip()
try:
    exe = openssl()
    for r in RUNS:
        run(exe, port, *r)
    conn.sendall(b"done")
except (RuntimeError, OSError) as e:
    conn.sendall(str(e).encode())
conn.close()
