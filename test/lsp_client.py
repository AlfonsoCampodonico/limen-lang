"""A client of `limen lsp` over stdio, for the tests."""
import json, os, select, subprocess


class Server:
    def __init__(self, exe, env=None):
        self.p = subprocess.Popen([exe, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env or os.environ, bufsize=0)
        self.buf = b""
        self.next_id = 0

    def send(self, msg):
        body = json.dumps(msg).encode()
        self.p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.p.stdin.flush()

    def read(self, timeout):
        """The next message, or None after `timeout` seconds of nothing."""
        while True:
            head, sep, rest = self.buf.partition(b"\r\n\r\n")
            if sep:
                n = [int(l.split(b":")[1]) for l in head.split(b"\r\n") if l.lower().startswith(b"content-length")][0]
                if len(rest) >= n:
                    self.buf = rest[n:]
                    return json.loads(rest[:n])
            r, _, _ = select.select([self.p.stdout], [], [], timeout)
            if not r:
                return None
            chunk = os.read(self.p.stdout.fileno(), 65536)
            if not chunk:
                return None
            self.buf += chunk

    def ask(self, method, params):
        """A request's result, and what came before it."""
        self.next_id += 1
        rid = self.next_id
        self.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        before = []
        while True:
            m = self.read(60)
            assert m is not None, "no answer to " + method
            if m.get("id") == rid:
                return m, before
            before.append(m)

    def tell(self, method, params, settle=False):
        """What a notification makes the server say. With settle, also what
        comes once nothing is waiting (the lints)."""
        self.send({"jsonrpc": "2.0", "method": method, "params": params})
        _, said = self.ask("limen/nothing", {})
        if settle:
            while True:
                m = self.read(3)
                if m is None:
                    break
                said.append(m)
        return said

    def open(self, uri, text, settle=False):
        return self.tell("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "limen", "version": 1, "text": text}}, settle)

    def change(self, uri, text, settle=False):
        return self.tell("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2}, "contentChanges": [{"text": text}]}, settle)

    def result(self, method, params):
        return self.ask(method, params)[0].get("result")

    def close(self):
        self.ask("shutdown", None)
        self.send({"jsonrpc": "2.0", "method": "exit"})
        self.p.wait(10)
