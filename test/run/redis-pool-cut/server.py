"""A Redis server that answers each command with its last word, 300 ms late
for `slow`. `die` ends the connection, and `last` does once it is answered."""
import socket
import threading
import time


def serve(sock):
    f = sock.makefile("rb")
    while True:
        head = f.readline()
        if not head:
            return
        words = []
        for _ in range(int(head[1:])):
            words.append(f.read(int(f.readline()[1:]) + 2)[:-2])
        word = words[-1]
        if word == b"die":
            sock.shutdown(socket.SHUT_RDWR)
            return
        if word == b"slow":
            time.sleep(0.3)
        sock.sendall(b"$%d\r\n%s\r\n" % (len(word), word))
        if word == b"last":
            sock.shutdown(socket.SHUT_RDWR)
            return


def run(sock):
    try:
        serve(sock)
    except OSError:
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
while True:
    threading.Thread(target=run, args=(listener.accept()[0],), daemon=True).start()
