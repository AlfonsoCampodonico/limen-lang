"""call.py: starts server.lmn as a virtual machine and asks it for things over its network card."""

import http.client
import socket
import subprocess

s = socket.create_server(("127.0.0.1", 0))
port = s.getsockname()[1]
s.close()
vm = subprocess.Popen(["limen", "run", "--target", "vm-x86_64", "--grant", "listen=0.0.0.0:%d" % port, "server.lmn", "--", str(port)], stdout=subprocess.PIPE, text=True)
print(vm.stdout.readline(), end="")
for method, path, body in ("GET", "/", None), ("POST", "/up", b"x" * 3000000), ("GET", "/end", None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    c.request(method, path, body)
    print(c.getresponse().read().decode(), end="")
    c.close()
print("exit", vm.wait(60))
