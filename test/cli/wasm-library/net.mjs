import http from "node:http";
import { gzipSync } from "node:zlib";

// the program's own exports, to count what is left alive
let wasm;
const instantiate = WebAssembly.instantiate;
WebAssembly.instantiate = async (...a) => {
  const i = await instantiate(...a);
  if (i.exports?.limen_live) wasm ??= i.exports;
  return i;
};
const { load } = await import("./net.js");

const gone = {};   // the requests given up on before their answer
const answers = {
  "/hello?a=b": (q, r) => r.end("hello"),
  "/echo": (q, r, body) => { r.writeHead(201, { "x-kind": `${q.headers["x-kind"]}!`, "content-type": "text/plain" }); r.end(`${q.method} ${body}`); },
  "/moved": (q, r) => { r.writeHead(302, { location: "http://elsewhere.example/" }); r.end(); },
  "/zipped": (q, r) => { const b = gzipSync("limen ".repeat(1000)); r.writeHead(200, { "content-encoding": "gzip", "content-length": b.length }); r.end(b); },
  "/large": (q, r) => r.end("x".repeat(3000000)),
  "/cut": (q, r) => { r.writeHead(200, { "content-length": 100 }); r.write("ab"); setTimeout(() => r.destroy(), 20); },
  "/none": (q, r) => { r.writeHead(204); r.end(); },
  "/lines": (q, r) => { let i = 0; const t = setInterval(() => r.write(`line ${++i}\n`), 10); r.on("close", () => clearInterval(t)); },
  "/never": () => {},
};
const server = http.createServer(async (q, r) => {
  r.on("close", () => { if (!r.writableEnded) gone[q.url] = (gone[q.url] ?? 0) + 1; });
  let body = "";
  for await (const b of q) body += b;
  const f = answers[q.url];
  if (f) f(q, r, body); else { r.statusCode = 404; r.end("no such page"); }
});
await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
const { port } = server.address(), at = `127.0.0.1:${port}`, url = `http://${at}`;

const lines = [];
const app = await load(undefined, { stdout: (l) => lines.push(l) });
const { net, clock, stdout } = app.root;
const say = (what, r) => {
  if (Array.isArray(r)) return r.forEach((x) => say(what, x));
  const v = r?.value?.status ? `${r.value.status} ${r.value.body.length > 40 ? `${r.value.body.length} bytes` : r.value.body}` : r?.ok ? r.value : r?.error ?? r;
  console.log(`${what}: ${String(v).replaceAll(port, "PORT")}`);
};
const alive = wasm.limen_live();
say("get", await app.get(net, `${url}/hello?a=b#part`));
const sent = await app.send(net, "PUT", `${url}/echo`, "tea", "é, a body");
say("put", sent);
say("headers", [sent.value.headers.get("x-kind"), sent.value.headers.get("content-type")].join(" "));
say("head", await app.send(net, "HEAD", `${url}/hello?a=b`, "", ""));
for (const p of ["moved", "zipped", "large", "none", "other"]) say(p, await app.get(net, `${url}/${p}`));
say("cut", (await app.get(net, `${url}/cut`)).ok);
say("no server", (await app.get(net, "http://127.0.0.1:1/")).ok);
say("not granted", await app.only(net, "example.com", url));
say("granted", await app.only(net, at, `${url}/hello?a=b`));
say("another way to write the host", await app.get(net, `http://2130706433:${port}/`));
say("Net.get", await app.builtin(net, `${url}/hello?a=b`));
say("both", await app.both(net, `${url}/hello?a=b`, `${url}/other`));
say("within", await app.within(net, clock, 50, `${url}/never`));
say("lines", await app.lines(net, stdout, `${url}/lines`, 3));
say("printed", lines.join(", "));
say("in pieces", await app.raw(net, clock, at, ["GET /hel", "lo?a=b HTTP/1.1\r\nA: b\r", "\n\r\n"]));
say("no answer", await app.raw(net, clock, at, ["GET /never HTTP/1.1\r\n\r\n"]));
say("not HTTP", await app.raw(net, clock, at, ["PING\r\n"]));
say("not a path", await app.raw(net, clock, at, ["GET @example.com/ HTTP/1.1\r\n\r\n"]));
say("half", await app.raw(net, clock, at, ["GET / HTTP/1.1\r\n"]));
say("twice", await app.raw(net, clock, at, ["GET /hello?a=b HTTP/1.1\r\n\r\n", "GET / HTTP/1.1\r\n\r\n"]));
say("upgrade", await app.raw(net, clock, at, ["GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n"]));
say("left alive", wasm.limen_live() - alive);
// what was not read to its end is given up on
while (!(gone["/never"] === 2 && gone["/lines"])) await new Promise((ok) => setTimeout(ok, 5));
// the page's own fetch
const other = await load(undefined, { fetch: async (url, { method, redirect }) => new Response(`${method} ${url} ${redirect}`) });
say("own fetch", await other.get(other.root.net, "https://api.example.com/a"));
server.close();
server.closeAllConnections();
