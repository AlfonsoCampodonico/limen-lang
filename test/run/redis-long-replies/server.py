# Answers ECHO WORD with a reply kept under that word, sent in small pieces.
import socket, threading, time

LONG = 200000
REPLIES = {
    "nested": b"*6\r\n*2\r\n$2\r\n\r\n\r\n:7\r\n$-1\r\n*0\r\n*-1\r\n$0\r\n\r\n+a $5 b\r\n",
    "error": b"-ERR no *3 such thing\r\n",
    "list": b"*%d\r\n" % LONG + b"".join(b"$%d\r\nitem %d\r\n" % (len(str(i)) + 5, i) for i in range(LONG)),
}


def serve(c):
    c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    while True:
        got = c.recv(1000)
        if not got:
            return
        word = got.split(b"\r\n")[4].decode()
        r = REPLIES[word]
        if len(r) > 1000:
            c.sendall(r)
        else:
            for i in range(len(r)):
                c.sendall(r[i : i + 1])
                time.sleep(0.002)


s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
print(s.getsockname()[1], flush=True)
while True:
    threading.Thread(target=serve, args=(s.accept()[0],), daemon=True).start()
