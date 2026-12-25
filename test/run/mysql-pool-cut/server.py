"""A MySQL server that takes any login and answers each query with one row:
the number of the connection and what it was asked so far. After `die` it says
why it ends the connection, as MySQL does once `wait_timeout` is over, and
closes it; `gone` it closes without a word. `slow` it answers late."""
import itertools
import socket
import struct
import threading
import time


def ok():
    return b"\0\0\0" + struct.pack("<HH", 2, 0)


def eof():
    return b"\xfe" + struct.pack("<HH", 0, 2)


def text(b):
    return bytes([len(b)]) + b


def serve(sock, number):
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    f = sock.makefile("rb")

    def read():
        head = f.read(4)
        return f.read(int.from_bytes(head[:3], "little")) if len(head) == 4 else b"\x01"

    def send(seq, *messages):
        sock.sendall(b"".join(len(m).to_bytes(3, "little") + bytes([seq + i]) + m for i, m in enumerate(messages)))

    can = 0x81ffffff & ~0x800
    send(0, b"\x0a8.4.0\0" + struct.pack("<I", number) + b"01234567\0" + struct.pack("<HBHH", can & 0xffff, 255, 2, can >> 16) + b"\x15" + b"\0" * 10 + b"89abcdefghij\0caching_sha2_password\0")
    read()
    send(2, b"\x01\x03", ok())
    asked = []
    while True:
        m = read()
        if m[0] == 1:
            return
        # a kind of message by its number, a query by its text
        asked.append(m[1:].decode() if m[0] == 3 else "<%d>" % m[0])
        if asked[-1] == "slow":
            time.sleep(0.3)
        column = b"".join(text(x) for x in (b"def", b"", b"", b"", b"v", b"")) + b"\x0c" + struct.pack("<HIBHBH", 255, 0, 253, 0, 0, 0)
        send(1, b"\x01", column, eof(), text(b"%d: %s" % (number, ",".join(asked).encode())), eof())
        if asked[-1] == "die":
            send(0, b"\xff" + struct.pack("<H", 4031) + b"#HY000The client was disconnected by the server because of inactivity")
        if asked[-1] in ("die", "gone"):
            return


def run(sock, number):
    try:
        serve(sock, number)
    except (OSError, struct.error):
        pass
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
for number in itertools.count(1):
    threading.Thread(target=run, args=(listener.accept()[0], number), daemon=True).start()
