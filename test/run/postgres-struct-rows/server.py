"""A Postgres server that takes any login and answers a query by its name with
rows of several types, three bytes at a time, so that a row is cut anywhere."""
import socket
import struct
import threading

INT8, BOOL, FLOAT8, TEXT, BYTEA = 20, 16, 701, 25, 17
COLUMNS = [(b"extra", TEXT), (b"score", FLOAT8), (b"id", INT8), (b"on", BOOL), (b"code", TEXT), (b"raw", BYTEA)]
ROW = [b"-", b"-2.5", b"7", b"t", b"a", b"\\x00ff"]


def message(kind, body):
    return kind + struct.pack(">I", len(body) + 4) + body


def shape(columns):
    return message(b"T", struct.pack(">H", len(columns)) + b"".join(n + b"\0" + struct.pack(">IHIhIH", 0, 0, t, -1, 0, 0) for n, t in columns))


def row(*values):
    return message(b"D", struct.pack(">H", len(values)) + b"".join(struct.pack(">i", -1) if v is None else struct.pack(">I", len(v)) + v for v in values))


ANSWERS = {
    b"good": shape(COLUMNS) + row(*ROW) + row(None, b"0", b"-9223372036854775808", b"f", b"b", None),
    b"none": shape(COLUMNS[:2]),
    b"missing": shape(COLUMNS[:2]) + row(*ROW[:2]) * 3,
    b"null": shape(COLUMNS) + row(*ROW) + row(b"", b"1", None, b"t", b"a", None) + row(*ROW),
    b"refused": shape(COLUMNS) + row(*ROW) + row(b"", b"1", b"1", b"t", b"bad", None),
    b"panics": shape(COLUMNS) + row(*ROW) + row(b"", b"1", b"1", b"t", b"boom", None) + row(*ROW) * 50,
    b"fails": shape(COLUMNS) + row(*ROW) + message(b"E", b"SERROR\0C22012\0Mdivision by zero\0\0"),
}


def serve(sock):
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    f = sock.makefile("rb")
    f.read(struct.unpack(">I", f.read(4))[0] - 4)
    sock.sendall(message(b"R", struct.pack(">I", 0)) + message(b"Z", b"I"))
    kept = {}
    text, told = b"", True
    while True:
        kind = f.read(1)
        if kind in (b"", b"X"):
            return
        body = f.read(struct.unpack(">I", f.read(4))[0] - 4)
        if kind == b"P":
            name, sql = body.split(b"\0")[:2]
            kept[name] = sql
        elif kind == b"B":
            text, told = kept[body.split(b"\0")[1]], False
        elif kind == b"D":
            told = True
        elif kind == b"S":
            out = ANSWERS[text]
            if not told:
                # a statement the client knows: its columns are not said again
                out = out[1 + struct.unpack(">I", out[1:5])[0]:]
            out += message(b"C", b"SELECT 1\0") + message(b"Z", b"I")
            for i in range(0, len(out), 3):
                sock.sendall(out[i:i + 3])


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
