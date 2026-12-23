"""A Postgres server that takes any login and answers `N M` with N rows of a
value M bytes long, sent `STEP` bytes at a time so that messages are cut
anywhere."""
import socket
import struct
import threading


def message(kind, body):
    return kind + struct.pack(">I", len(body) + 4) + body


def serve(sock):
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    f = sock.makefile("rb")
    f.read(struct.unpack(">I", f.read(4))[0] - 4)
    sock.sendall(message(b"R", struct.pack(">I", 0)) + message(b"Z", b"I"))
    while True:
        kind = f.read(1)
        if kind in (b"", b"X"):
            return
        text = f.read(struct.unpack(">I", f.read(4))[0] - 4)[:-1]
        rows, size, step = map(int, text.split())
        out = message(b"T", struct.pack(">H", 1) + b"v\0" + struct.pack(">IHIhIH", 0, 0, 25, -1, 0, 0))
        for i in range(rows):
            value = (b"%d " % i) * size
            out += message(b"D", struct.pack(">HI", 1, size) + value[:size])
        out += message(b"C", b"SELECT %d\0" % rows) + message(b"Z", b"I")
        for i in range(0, len(out), step):
            sock.sendall(out[i : i + step])


def run(sock):
    try:
        serve(sock)
    except (OSError, struct.error):
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
while True:
    threading.Thread(target=run, args=(listener.accept()[0],), daemon=True).start()
