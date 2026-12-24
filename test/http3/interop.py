#!/usr/bin/env python3
"""The http3 module against another implementation, aioquic: each as the
client of the other. Needs aioquic from PyPI.

  python3 test/http3/interop.py PATH_TO_LIMEN
"""

import asyncio
import os
import subprocess
import sys
import tempfile

from aioquic.asyncio import QuicConnectionProtocol, connect, serve
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.tls import CipherSuite

HERE = os.path.dirname(os.path.abspath(__file__))
TLS = os.path.join(HERE, "..", "tls")
CA = os.path.join(TLS, "ca.pem")
failed = []


def ok(name, good, said=""):
    print("%s %s%s" % ("ok  " if good else "FAIL", name, "" if good else ": %s" % (said,)))
    if not good:
        failed.append(name)


class Peer(QuicConnectionProtocol):
    """Both ends: a client's requests, and a server that answers them."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.h3 = H3Connection(self._quic)
        self.streams = {}

    def quic_event_received(self, event):
        for e in self.h3.handle_event(event):
            if not isinstance(e, (HeadersReceived, DataReceived)):
                continue
            done, headers, body = self.streams.setdefault(e.stream_id, (None, [], []))
            if isinstance(e, HeadersReceived):
                headers.extend(e.headers)
            else:
                body.append(e.data)
            if not e.stream_ended:
                continue
            if done:
                done.set_result((dict(headers), b"".join(body)))
            else:
                self.answer(e.stream_id, dict(headers), b"".join(body))

    def answer(self, stream, headers, body):
        path = headers[b":path"]
        self.h3.send_headers(stream, [(b":status", b"200")])
        self.h3.send_data(stream, body if path == b"/echo" else headers[b":method"] + b" " + path, False)
        self.h3.send_headers(stream, [(b"x-end", b"yes")], end_stream=True)
        self.transmit()

    async def ask(self, method, path, body=b"", extra=[]):
        stream = self._quic.get_next_available_stream_id()
        done = asyncio.get_running_loop().create_future()
        self.streams[stream] = (done, [], [])
        self.h3.send_headers(stream, [(b":method", method), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path)] + extra, end_stream=not body)
        if body:
            self.h3.send_data(stream, body, True)
        self.transmit()
        return await asyncio.wait_for(done, 30)


async def as_client(port, cipher):
    conf = QuicConfiguration(is_client=True, alpn_protocols=["h3"], cafile=CA, server_name="localhost", cipher_suites=[cipher])
    name = cipher.name
    async with connect("127.0.0.1", port, configuration=conf, create_protocol=Peer) as c:
        h, b = await c.ask(b"GET", b"/x", extra=[(b"x-long", b"v" * 3000)])
        ok(name + " get", (h[b":status"], b) == (b"200", b"GET /x 3000"), (h, b))
        h, b = await c.ask(b"GET", b"/big")
        ok(name + " large response", b == b"x" * 2000000, len(b))
        sent = bytes(range(256)) * 4000
        h, b = await c.ask(b"PUT", b"/echo", sent)
        ok(name + " large request", b == sent, len(b))
        c.request_key_update()
        h, b = await c.ask(b"GET", b"/keys")
        ok(name + " after a key update", b == b"GET /keys 0", b)
        c.change_connection_id()
        h, b = await c.ask(b"GET", b"/id")
        ok(name + " after a new connection id", b == b"GET /id 0", b)


async def as_server(exe, env, grants):
    conf = QuicConfiguration(is_client=False, alpn_protocols=["h3"])
    conf.load_cert_chain(os.path.join(TLS, "server.pem"), os.path.join(TLS, "server-key.pem"))
    for retry in (False, True):
        server = await serve("127.0.0.1", 0, configuration=conf, create_protocol=Peer, retry=retry)
        port = server._transport.get_extra_info("sockname")[1]
        p = await asyncio.create_subprocess_exec(exe, *grants, "--", "ask", "127.0.0.1:%d" % port, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out, _ = await asyncio.wait_for(p.communicate(), 60)
        ok("client" + (" after a retry" if retry else ""), out == b"200 GET /hello yes\ntrue\n100\n", out)
        server.close()


async def main(limen):
    with tempfile.TemporaryDirectory() as tmp:
        exe = os.path.join(tmp, "peer")
        subprocess.run([limen, "build", os.path.join(HERE, "peer.lmn"), "-o", exe], check=True, stdout=subprocess.DEVNULL)
        env = dict(os.environ, SSL_CERT_FILE=CA)
        grants = ["--grant", "net=127.0.0.1/udp", "--grant", "listen=127.0.0.1/udp", "--grant", "fs=%s:ro" % os.path.realpath(TLS)]
        for how in ("serve", "serve-raw"):
            server = subprocess.Popen([exe] + grants + ["--", how], env=env, stdout=subprocess.PIPE, text=True)
            try:
                port = int(server.stdout.readline())
                for cipher in (CipherSuite.AES_128_GCM_SHA256, CipherSuite.AES_256_GCM_SHA384, CipherSuite.CHACHA20_POLY1305_SHA256):
                    await as_client(port, cipher)
                server.terminate()
                ok(how + " stops when told", server.wait(30) == 0, server.returncode)
            finally:
                server.kill()
        await as_server(exe, env, grants)


asyncio.run(main(os.path.abspath(sys.argv[1])))
print("http3 interop: %d failed" % len(failed))
sys.exit(1 if failed else 0)
