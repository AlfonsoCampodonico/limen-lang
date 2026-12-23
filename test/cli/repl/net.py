"""A REPL granted one port of this machine, which a server here listens on."""
import http.server, subprocess, threading


class Hello(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"hello " + self.path.encode())

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Hello)
threading.Thread(target=server.serve_forever, daemon=True).start()
at = "127.0.0.1:%d" % server.server_port
session = r"""
use http
(http.get(root.net, "http://%(at)s/a")?).status
(root.net.get("http://%(at)s/b")?).body
let c = root.net.connect("%(at)s")?
c.write("GET /c HTTP/1.0\r\n\r\n")?
let mut all = ""
while !all.ends_with("/c") {
    all = all + c.read()?
}
all.slice(all.len() - 8, all.len())
root.net.get("http://127.0.0.1:1/")
root.net.only("127.0.0.1:1").connect("%(at)s").is_err()
""" % {"at": at}
r = subprocess.run(["limen", "repl", "--grant", "net=" + at], input=session, capture_output=True, text=True, timeout=60)
print(r.stdout.replace(at, "HERE") + r.stderr + "exit %d" % r.returncode)
