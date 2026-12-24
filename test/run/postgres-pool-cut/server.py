"""A Postgres server that takes any login and answers each query with its
own text, 300 ms late for one that says `slow`. `BEGIN` opens a transaction,
`die` ends the connection, and `last` does once it is answered."""
import socket
import struct
import threading
import time


def message(kind, body):
    return kind + struct.pack(">I", len(body) + 4) + body


def serve(sock):
    f = sock.makefile("rb")
    f.read(struct.unpack(">I", f.read(4))[0] - 4)
    state = b"I"
    sock.sendall(message(b"R", struct.pack(">I", 0)) + message(b"Z", state))
    while True:
        kind = f.read(1)
        if kind in (b"", b"X"):
            return
        text = f.read(struct.unpack(">I", f.read(4))[0] - 4)[:-1]
        if text == b"die":
            sock.shutdown(socket.SHUT_RDWR)
            return
        if b"slow" in text:
            time.sleep(0.3)
        if text == b"BEGIN":
            state = b"T"
        row = struct.pack(">HI", 1, len(text)) + text
        sock.sendall(message(b"T", struct.pack(">H", 1) + b"v\0" + struct.pack(">IHIhIH", 0, 0, 25, -1, 0, 0))
                     + message(b"D", row) + message(b"C", b"SELECT 1\0") + message(b"Z", state))
        if text == b"last":
            sock.shutdown(socket.SHUT_RDWR)
            return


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
