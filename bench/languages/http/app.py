# Run by uvicorn: GET / answers a short text, GET /json a small JSON object.
import json

TEXT = [(b"content-type", b"text/plain; charset=utf-8")]
JSON = [(b"content-type", b"application/json")]


async def app(scope, receive, send):
    if scope["type"] != "http":
        return
    path = scope["path"]
    if path == "/":
        status, headers, body = 200, TEXT, b"hello, world\n"
    elif path == "/json":
        body = json.dumps({"message": "hello, world", "id": 42, "tags": ["a", "b"]}, separators=(",", ":")).encode()
        status, headers = 200, JSON
    else:
        status, headers, body = 404, TEXT, b"not found\n"
    headers = headers + [(b"content-length", str(len(body)).encode())]
    await send({"type": "http.response.start", "status": status, "headers": headers})
    await send({"type": "http.response.body", "body": body})
