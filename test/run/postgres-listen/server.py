"""A Postgres server that takes any login and answers LISTEN with a
notification before it is ready, one right after, and one sent in two halves,
the second when the client sends anything more. Then it says that it stops."""
import socket
import struct
import threading


def message(kind, body):
    return kind + struct.pack(">I", len(body) + 4) + body


def note(pid, channel, payload):
    return message(b"A", struct.pack(">I", pid) + channel + b"\0" + payload + b"\0")


def read(f):
    kind = f.read(1)
    return kind, f.read(struct.unpack(">I", f.read(4))[0] - 4)


def serve(sock, half):
    f = sock.makefile("rb")
    f.read(struct.unpack(">I", f.read(4))[0] - 4)
    sock.sendall(message(b"R", struct.pack(">I", 0)) + message(b"Z", b"I"))
    kind, body = read(f)
    if b"LISTEN" not in body:
        # the other connection: its query lets the second half go
        half.set()
        sock.sendall(message(b"C", b"SELECT 0\0") + message(b"Z", b"I"))
        f.read()
        return
    third = note(3, b"a", b"in two halves")
    sock.sendall(message(b"C", b"LISTEN\0") + note(1, b"a", b"early") + message(b"Z", b"I")
                 + message(b"S", b"TimeZone\0UTC\0") + note(2, b"a", body[:-1]) + third[:9])
    half.wait()
    sock.sendall(third[9:] + message(b"E", b"SFATAL\0C57P01\0Mstopping\0\0"))
    f.read()


def run(sock, half):
    try:
        serve(sock, half)
    except (OSError, struct.error):
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
half = threading.Event()
while True:
    threading.Thread(target=run, args=(listener.accept()[0], half), daemon=True).start()
