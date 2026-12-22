import http from "node:http";
import { createHash } from "node:crypto";

let wasm;
const instantiate = WebAssembly.instantiate;
WebAssembly.instantiate = async (...a) => {
  const i = await instantiate(...a);
  if (i.exports?.limen_live) wasm ??= i.exports;
  return i;
};
const { load } = await import("./sockets.js");

// a WebSocket server, as small as one can be
const frame = (kind, b, last = 128) => {
  const head = b.length < 126 ? Buffer.from([last | kind, b.length]) : b.length < 65536 ? Buffer.from([last | kind, 126, b.length >> 8, b.length & 255]) : Buffer.concat([Buffer.from([last | kind, 127]), Buffer.alloc(8)]);
  if (b.length >= 65536) head.writeBigUInt64BE(BigInt(b.length), 2);
  return Buffer.concat([head, b]);
};
let flooded = 0;
const server = http.createServer((q, r) => { r.statusCode = 404; r.end(); });
server.on("upgrade", (q, s) => {
  if (q.url === "/no") return s.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
  s.on("error", () => {});
  s.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${createHash("sha1").update(`${q.headers["sec-websocket-key"]}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64")}\r\n\r\n`);
  if (q.url === "/news") { for (const t of ["one", "two é", "three"]) s.write(frame(1, Buffer.from(t))); s.write(frame(9, Buffer.from("?"))); return void s.end(frame(8, Buffer.from([3, 233, 98, 121, 101]))); }
  if (q.url === "/cut") { s.write(frame(1, Buffer.from("one"))); return void setTimeout(() => s.destroy(), 20); }
  let got = Buffer.alloc(0);
  s.on("data", (d) => {
    if (q.url === "/flood") { flooded += d.length; s.pause(); setTimeout(() => s.resume(), 2); return; }
    got = Buffer.concat([got, d]);
    for (;;) {
      if (got.length < 6) return;
      const short = got[1] & 127, head = short < 126 ? 2 : short === 126 ? 4 : 10;
      if (got.length < head + 4) return;
      const n = short < 126 ? short : short === 126 ? got.readUInt16BE(2) : Number(got.readBigUInt64BE(2));
      if (got.length < head + 4 + n) return;
      const b = Buffer.from(got.subarray(head + 4, head + 4 + n)).map((x, i) => x ^ got[head + (i & 3)]), kind = got[0] & 15, last = got[0] & 128;
      got = got.subarray(head + 4 + n);
      s.write(frame(kind, b, last));   // a browser sends a large message in parts
      if (kind === 8) s.end();
    }
  });
});
await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
const { port } = server.address(), url = `ws://127.0.0.1:${port}`;

const app = await load();
const { net, rand, clock } = app.root;
const say = (what, x) => console.log(`${what}: ${(typeof x === "string" ? x : JSON.stringify(x)).replaceAll(port, "PORT")}`);
const alive = wasm.limen_live();
say("echo", await app.talk(net, rand, clock, `${url}/a?b=c`, ["hello", "é", "", "x".repeat(300), "y".repeat(70000)], 200000, 1000));
say("a code of its own", await app.talk(net, rand, clock, url, [], 0, 4001));
say("a code a page may not give", await app.talk(net, rand, clock, url, [], 0, 1009));
const heard = [];
say("news", await app.listen(net, rand, `${url}/news`, (t) => { heard.push(t); }));
say("heard", heard);
say("cut", await app.listen(net, rand, `${url}/cut`, async (t) => { say("got", t); }));
say("refused", await app.listen(net, rand, `${url}/no`, () => {}));
say("nobody there", await app.listen(net, rand, "ws://127.0.0.1:1/", () => {}));
say("not granted", await app.listen(net, rand, "ws://example.com/", () => {}));
say("flood", await app.flood(net, rand, `${url}/flood`, 40));
say("left alive", wasm.limen_live() - alive);
const own = await load(undefined, { webSocket: (u, protocols) => { throw new Error(`asked for ${u} ${JSON.stringify(protocols)}`); } });
say("the page's own", await own.listen(own.root.net, own.root.rand, url, () => {}));
// some versions of Node say `error` alone when there is no connection
const mute = await load(undefined, { webSocket: () => { const s = { close() {} }; setTimeout(() => s.onerror({}), 5); return s; } });
say("an error alone", await mute.listen(mute.root.net, mute.root.rand, url, () => {}));
server.close();
server.closeAllConnections();
process.exit(0);
