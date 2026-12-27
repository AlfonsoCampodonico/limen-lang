# A registry as `limen deploy --push` meets one: it asks who comes, at an
# address that gives tokens, and takes an image only when all of it is there.
#   python3 registry.py AUTH COMMAND...
# runs COMMAND with REGISTRY set to localhost:PORT and ends as it does. AUTH
# is `basic`, `token` or `none`; the sign-in is ann:pa"ss.
import base64
import hashlib
import http.server
import json
import os
import re
import subprocess
import sys
import threading
import urllib.parse

auth = sys.argv[1]
who = "Basic " + base64.b64encode(b'ann:pa"ss').decode()
blobs, manifests, log = {}, {}, []


def sha(b):
    return "sha256:" + hashlib.sha256(b).hexdigest()


class Registry(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def say(self, status, body=b"", **headers):
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def no(self, status, why, **headers):
        self.say(status, json.dumps({"errors": [{"code": "X", "message": why}]}).encode(), **headers)

    def any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        url = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        given = self.headers.get("Authorization")
        if url.path == "/token":
            form = dict(urllib.parse.parse_qsl(body.decode()))
            if self.command == "POST" and form.get("refresh_token") == "r&1":
                q = form
            elif given != who:
                return self.no(401, "wrong name or password")
            if q.get("scope") != "repository:shop/orders:pull,push" or q.get("service") != "test":
                return self.no(400, "bad scope")
            return self.say(200, b'{"token":"t1"}')
        want = {"basic": who, "token": "Bearer t1", "none": None}[auth]
        if want and given != want:
            how = "Basic realm=\"x\"" if auth == "basic" else 'Bearer realm="http://%s/token",service="test"' % self.headers["Host"]
            return self.no(401, "authentication required", WWW_Authenticate=how)
        if url.path == "/v2/":
            return self.say(200, b"{}")
        m = re.fullmatch(r"/v2/shop/orders/(blobs|manifests)/(.+)", url.path)
        if not m:
            return self.no(404, "no such repository")
        kind, name = m[1], m[2]
        log.append(self.command + " " + kind)
        if self.command == "POST" and name == "uploads/":
            return self.say(202, Location="/v2/shop/orders/blobs/uploads/7?state=a%3D")
        if self.command == "PUT" and name == "uploads/7":
            if q.get("state") != "a=" or q.get("digest") != sha(body):
                return self.no(400, "not what its digest says")
            blobs[sha(body)] = body
            return self.say(201)
        if self.command == "PUT" and kind == "manifests":
            says = json.loads(body)
            parts = says.get("manifests") or [says["config"]] + says["layers"]
            for p in parts:
                there = manifests if "manifests" in says else blobs
                if len(there.get(p["digest"], b"")) != p["size"]:
                    return self.no(400, "a part is missing")
            manifests[name] = manifests[sha(body)] = body
            return self.say(201)
        there = blobs if kind == "blobs" else manifests
        if name not in there:
            return self.no(404, "unknown")
        return self.say(200, there[name], Docker_Content_Digest=sha(there[name]))

    do_GET = do_HEAD = do_POST = do_PUT = any


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Registry)
threading.Thread(target=server.serve_forever, daemon=True).start()
r = subprocess.run(sys.argv[2:], env={**os.environ, "REGISTRY": "localhost:%d" % server.server_port})
print("tags: %d, blobs: %d, uploads: %d" % (sum(1 for n in manifests if ":" not in n), len(blobs), log.count("POST blobs")))
sys.exit(r.returncode)
