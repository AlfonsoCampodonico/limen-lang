// The JavaScript side of a Limen program built with `--target wasi-wasm32`:
// values in and out, the program's output, and the timer that runs its
// tasks. The rest of this file, after it, is the program's own.

/** A panic in the program: `where` is the place in its source. */
export class LimenPanic extends Error {
  constructor(message, where = "", options) {
    super(message, options);
    this.name = "LimenPanic";
    this.where = where;
  }
}

// ---- values ----
// Each type has write(out, value) and read(in). Numbers are little endian,
// a string or bytes is its length (32 bits) then its bytes, a list its
// length then its items, a struct its fields, an enum its variant (32 bits)
// then what it holds.

class Mismatch extends Error {
  constructor(want, got, range) {
    super();
    this.want = want; this.got = got; this.range = range; this.path = "";
  }
  within(step) { this.path = step + this.path; return this; }
}
const shown = (v) => {
  if (typeof v === "string") return JSON.stringify(v.length > 40 ? v.slice(0, 40) + "..." : v);
  if (typeof v === "bigint") return `${v}n`;
  if (v === null || typeof v !== "object") return String(v);
  return Array.isArray(v) ? `an array of ${v.length}` : v.constructor?.name ? `a value of ${v.constructor.name}` : "an object";
};
const inside = (step, f) => {
  try { return f(); } catch (e) { throw e instanceof Mismatch ? e.within(step()) : e; }
};
const encoder = new TextEncoder(), decoder = new TextDecoder("utf-8", { ignoreBOM: true });

class Out {
  constructor() { this.bytes = new Uint8Array(256); this.view = new DataView(this.bytes.buffer); this.at = 0; this.functions = []; }
  room(n) {
    const at = this.at;
    this.at += n;
    if (this.at > this.bytes.length) {
      const more = new Uint8Array(Math.max(this.at, this.bytes.length * 2));
      more.set(this.bytes);
      this.bytes = more; this.view = new DataView(more.buffer);
    }
    return at;
  }
  len(n) { const at = this.room(4); this.view.setUint32(at, n, true); }
  put(bytes) { this.len(bytes.length); const at = this.room(bytes.length); this.bytes.set(bytes, at); }
  whole() { return this.bytes.subarray(0, this.at); }
}
class In {
  constructor(bytes) { this.bytes = bytes; this.view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength); this.at = 0; }
  skip(n) { const at = this.at; this.at += n; return at; }
  len() { return this.view.getUint32(this.skip(4), true); }
  take() { const n = this.len(), at = this.skip(n); return this.bytes.subarray(at, at + n); }
}

const int = {
  write(out, v) {
    if (typeof v !== "number") throw new Mismatch("an integer", v);
    if (!Number.isSafeInteger(v)) throw new Mismatch(Number.isInteger(v) ? "an integer less than 2^53 from 0" : "an integer", v, true);
    const at = out.room(8);
    out.view.setUint32(at, v >>> 0, true);
    out.view.setInt32(at + 4, Math.floor(v / 4294967296), true);
  },
  read(from) {
    const at = from.skip(8);
    const v = from.view.getInt32(at + 4, true) * 4294967296 + from.view.getUint32(at, true);
    if (!Number.isSafeInteger(v)) throw new Mismatch("an integer less than 2^53 from 0", from.view.getBigInt64(at, true), true);
    return v;
  },
};
const small = (bits, signed) => {
  const lo = signed ? -(2 ** (bits - 1)) : 0, hi = signed ? 2 ** (bits - 1) - 1 : 2 ** bits - 1;
  const name = `${signed ? "Int" : "Uint"}${bits}`;
  return {
    write(out, v) {
      if (typeof v !== "number") throw new Mismatch("an integer", v);
      if (!Number.isInteger(v) || v < lo || v > hi) throw new Mismatch(`an integer from ${lo} to ${hi}`, v, true);
      const at = out.room(bits / 8);
      out.view[`set${name}`](at, v, true);
    },
    read(from) { return from.view[`get${name}`](from.skip(bits / 8), true); },
  };
};
const int8 = small(8, true), int16 = small(16, true), int32 = small(32, true);
const uint8 = small(8, false), uint16 = small(16, false), uint32 = small(32, false);
const uint64 = {
  write(out, v) {
    if (typeof v !== "bigint") throw new Mismatch("a bigint", v);
    if (v < 0n || v > 0xffffffffffffffffn) throw new Mismatch("a bigint from 0n to 18446744073709551615n", v, true);
    const at = out.room(8);
    out.view.setBigUint64(at, v, true);
  },
  read(from) { return from.view.getBigUint64(from.skip(8), true); },
};
const real = (bits) => ({
  write(out, v) {
    if (typeof v !== "number") throw new Mismatch("a number", v);
    const at = out.room(bits / 8);
    out.view[`setFloat${bits}`](at, v, true);
  },
  read(from) { return from.view[`getFloat${bits}`](from.skip(bits / 8), true); },
});
const float = real(64), float32 = real(32);
const bool = {
  write(out, v) {
    if (typeof v !== "boolean") throw new Mismatch("a boolean", v);
    const at = out.room(1);
    out.bytes[at] = v ? 1 : 0;
  },
  read(from) { return from.bytes[from.skip(1)] !== 0; },
};
const str = {
  write(out, v) {
    if (typeof v !== "string") throw new Mismatch("a string", v);
    // a short ASCII string is copied here: calling the encoder costs more
    const n = v.length;
    if (n < 64) {
      const at = out.room(4 + n), to = out.bytes;
      let i = 0;
      for (let c; i < n && (c = v.charCodeAt(i)) < 128; i++) to[at + 4 + i] = c;
      if (i === n) { out.view.setUint32(at, n, true); return; }
      out.at = at;
    }
    out.put(encoder.encode(v));
  },
  read(from) { return decoder.decode(from.take()); },
};
const bytes = {
  write(out, v) {
    if (!(v instanceof Uint8Array)) throw new Mismatch("a Uint8Array", v);
    out.put(v);
  },
  read(from) { return from.take().slice(); },
};
const unit = { write() {}, read() { return undefined; } };
const items = (of, n) => ({
  write(out, v) {
    if (!Array.isArray(v)) throw new Mismatch("an array", v);
    if (n === undefined) out.len(v.length);
    else if (v.length !== n) throw new Mismatch(`an array of ${n}`, v, true);
    let i = 0;
    inside(() => `[${i}]`, () => { for (; i < v.length; i++) of.write(out, v[i]); });
  },
  read(from) {
    const v = new Array(n === undefined ? from.len() : n);
    let i = 0;
    return inside(() => `[${i}]`, () => { for (; i < v.length; i++) v[i] = of.read(from); return v; });
  },
});
const list = (of) => items(of);
const array = (of, n) => items(of, n);
const mapOf = (key, value) => ({
  write(out, v) {
    if (!(v instanceof Map)) throw new Mismatch("a Map", v);
    out.len(v.size);
    for (const [k, x] of v) inside(() => `[${shown(k)}]`, () => { key.write(out, k); value.write(out, x); });
  },
  read(from) {
    const v = new Map();
    for (let n = from.len(); n > 0; n--) { const k = key.read(from); v.set(k, inside(() => `[${shown(k)}]`, () => value.read(from))); }
    return v;
  },
});
const option = (of) => ({
  write(out, v) {
    if (v === null || v === undefined) out.len(1);
    else { out.len(0); of.write(out, v); }
  },
  read(from) { return from.len() === 1 ? null : of.read(from); },
});
const result = (ok, error) => ({
  write(out, v) {
    if (typeof v?.ok !== "boolean") throw new Mismatch("{ ok: true, value } or { ok: false, error }", v);
    out.len(v.ok ? 0 : 1);
    if (v.ok) inside(() => ".value", () => ok.write(out, v.value));
    else inside(() => ".error", () => error.write(out, v.error));
  },
  read(from) { return from.len() === 0 ? { ok: true, value: ok.read(from) } : { ok: false, error: error.read(from) }; },
});
const tuple = (parts) => ({
  write(out, v) {
    if (!Array.isArray(v) || v.length !== parts.length) throw new Mismatch(`an array of ${parts.length}`, v);
    parts.forEach((p, i) => inside(() => `[${i}]`, () => p.write(out, v[i])));
  },
  read(from) { return parts.map((p, i) => inside(() => `[${i}]`, () => p.read(from))); },
});
const struct = (fields) => ({
  write(out, v) {
    if (v === null || typeof v !== "object") throw new Mismatch("an object", v);
    for (const [k, t] of fields) inside(() => `.${k}`, () => t.write(out, v[k]));
  },
  read(from) {
    const v = {};
    for (const [k, t] of fields) {
      const x = inside(() => `.${k}`, () => t.read(from));
      // assigning this one would set the object's prototype
      if (k === "__proto__") Object.defineProperty(v, k, { value: x, enumerable: true, configurable: true, writable: true });
      else v[k] = x;
    }
    return v;
  },
});
// an enum whose variants hold nothing: the variant's name
const names = (all) => ({
  write(out, v) {
    const i = all.indexOf(v);
    if (i < 0) throw new Mismatch(`one of ${all.map((n) => JSON.stringify(n)).join(", ")}`, v);
    out.len(i);
  },
  read(from) { return all[from.len()]; },
});
const variants = (all) => {
  const held = all.map(([, ...types]) => (types.length === 0 ? null : types.length === 1 ? types[0] : tuple(types)));
  return {
    write(out, v) {
      const i = all.findIndex(([name]) => name === v?.tag);
      if (i < 0) throw new Mismatch(`an object whose tag is one of ${all.map(([n]) => JSON.stringify(n)).join(", ")}`, v?.tag === undefined ? v : v.tag);
      out.len(i);
      if (held[i]) inside(() => ".value", () => held[i].write(out, v.value));
    },
    read(from) {
      const i = from.len(), tag = all[i][0];
      return held[i] ? { tag, value: held[i].read(from) } : { tag };
    },
  };
};
// a named type, which may hold itself: made when it is first needed
const type = (name, make) => {
  let made;
  return {
    write(out, v) { (made ??= make()).write(out, v); },
    read(from) { return (made ??= make()).read(from); },
  };
};
// a function JavaScript passes: the number the program knows it by
let functions = 0;
const func = (params, returns) => ({
  write(out, f) {
    if (typeof f !== "function") throw new Mismatch("a function", f);
    const id = functions = (functions + 1) | 0;
    out.functions.push([id, { f, params, returns }]);
    out.len(id);
  },
});

// The capabilities: a function that takes one is called with the one here,
// so what a call lets the program do shows where it is made.
const root = Object.freeze(Object.fromEntries(["stdout", "stderr", "clock", "rand", "net", "fs"].map((c) => [c, Object.freeze({ toString: () => `root.${c}` })])));
const capabilities = new Map(Object.entries(root).map(([name, c]) => [c, name]));

// ---- the program ----

// What a Limen program writes to a connection is an HTTP/1.1 request, and
// what it reads is the response: `http` is the same code as in a native
// program. Between the two is fetch, so a connection is one request. One
// that asks for a WebSocket gets the page's, and what follows it both ways
// are WebSocket frames, as `websocket` reads and writes them.
// `ready` is called when a read has something to give.
const latin1 = (bytes) => {
  let s = "";
  for (let i = 0; i < bytes.length; i += 4096) s += String.fromCharCode(...bytes.subarray(i, i + 4096));
  return s;
};
const unlatin1 = (s) => Uint8Array.from(s, (c) => c.charCodeAt(0));
// fetch's own, or the connection's
const hop = new Set(["host", "connection", "content-length", "accept-encoding"]);
const refuse = (what) => new Error(`net: ${what}`);
const joined = (a, b) => {
  const all = new Uint8Array(a.length + b.length);
  all.set(a); all.set(b, a.length);
  return all;
};
// SHA-1 in base64, for a handshake: a page has its own only over HTTPS
const sha1 = (text) => {
  const s = encoder.encode(text), words = new Uint32Array(((s.length + 8 >> 6) + 1) * 16);
  s.forEach((b, i) => { words[i >> 2] |= b << 24 - i % 4 * 8; });
  words[s.length >> 2] |= 0x80 << 24 - s.length % 4 * 8;
  words[words.length - 1] = s.length * 8;
  const h = new Uint32Array([0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0]), w = new Uint32Array(80);
  const turn = (x, n) => x << n | x >>> 32 - n;
  for (let at = 0; at < words.length; at += 16) {
    let [a, b, c, d, e] = h;
    for (let i = 0; i < 80; i++) {
      w[i] = i < 16 ? words[at + i] : turn(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      const f = i < 20 ? (b & c | ~b & d) + 0x5a827999 : i < 40 ? (b ^ c ^ d) + 0x6ed9eba1 : i < 60 ? (b & c | b & d | c & d) + 0x8f1bbcdc : (b ^ c ^ d) + 0xca62c1d6;
      [a, b, c, d, e] = [turn(a, 5) + f + e + w[i] | 0, a, turn(b, 30), c, d];
    }
    [a, b, c, d, e].forEach((x, i) => { h[i] += x; });
  }
  return btoa(String.fromCharCode(...[...h].flatMap((x) => [x >>> 24, x >>> 16 & 255, x >>> 8 & 255, x & 255])));
};
// a frame as a server sends it
const frame = (kind, b) => {
  const n = b.length, head = n < 126 ? 2 : n < 65536 ? 4 : 10, all = new Uint8Array(head + n), v = new DataView(all.buffer);
  all[0] = 128 | kind;
  all[1] = n < 126 ? n : n < 65536 ? 126 : 127;
  if (head === 4) v.setUint16(2, n); else if (head === 10) v.setBigUint64(2, BigInt(n));
  all.set(b, head);
  return all;
};
// how much a page may hold for a WebSocket to send before the program waits
const most = 4 << 20;

class Connection {
  constructor(at, tls, page, ready) {
    Object.assign(this, { at, scheme: tls ? "https" : "http", page, ready });
    this.sent = new Uint8Array(0);   // what is written, until the request is whole
    this.head = null;                // the request, once its headers are
    this.wants = 0;                  // how many bytes of its body are to come
    this.asked = false;
    this.error = null;
    this.got = null;                 // what the server sent and nobody read yet
    this.body = null;                // the reader of the rest
    this.reading = false;
    this.ended = false;
    this.abort = new AbortController();
    this.socket = null;              // the page's WebSocket
    this.open = false;
    this.messages = [];              // frames nobody read yet, after `got`
    this.part = null;                // the message whose frames are not all written
  }
  // false when it cannot be taken yet
  write(b) {
    if (this.error) throw this.error;
    if (b.length === 0) return true;
    if (this.socket) return this.frames(b);
    if (this.asked) throw refuse("a connection in WebAssembly carries one HTTP request");
    const all = this.sent = joined(this.sent, b);
    if (!this.head) {
      const text = latin1(all.subarray(0, 65536)), end = text.indexOf("\r\n\r\n");
      const line = text.indexOf("\r\n");
      if (line < 0 ? all.length > 16384 : !/^[!#$%&'*+.^_`|~0-9A-Za-z-]+ \/[^ ]* HTTP\/1\.1$/.test(text.slice(0, line))) throw refuse("a connection in WebAssembly carries an HTTP/1.1 request, and this is not one");
      if (end < 0) {
        if (all.length > 65536) throw refuse("the request's headers are too long");
        return true;
      }
      this.head = this.parse(text.slice(0, end).split("\r\n"));
      this.sent = all.subarray(end + 4);
    }
    if (this.sent.length < this.wants) return true;
    if (this.sent.length > this.wants) throw refuse("a connection in WebAssembly carries one HTTP request");
    this.asked = true;
    if (this.head.key) this.upgrade(); else this.ask();
    return true;
  }
  parse([first, ...lines]) {
    const [method, target] = first.split(" ");
    const headers = [], upgrade = lines.some((l) => /^upgrade:\s*websocket\s*$/i.test(l));
    let key = null, protocols = [];
    for (const l of lines) {
      const colon = l.indexOf(":"), name = l.slice(0, colon).toLowerCase(), value = l.slice(colon + 1).trim();
      if (name === "content-length") this.wants = Number(value);
      if (upgrade) {
        if (name === "sec-websocket-key") key = value;
        else if (name === "sec-websocket-protocol") protocols = value.split(",").map((p) => p.trim());
        else if (!hop.has(name) && !["upgrade", "sec-websocket-version", "sec-websocket-extensions"].includes(name)) throw refuse(`a page's WebSocket cannot send a header of its own (${name})`);
        continue;
      }
      if (name === "transfer-encoding" || name === "upgrade") throw refuse(`fetch cannot send a request with ${name === "upgrade" ? "an Upgrade" : "a Transfer-Encoding"} header`);
      if (!hop.has(name)) headers.push([name, value]);
    }
    // The program was granted the host it connected to, and a URL can say
    // another one in many ways.
    const url = new URL(`${this.scheme}://${this.at}${target}`);
    if (`${url.hostname}:${url.port || (this.scheme === "https" ? 443 : 80)}` !== this.at) throw refuse(`write ${this.at} as ${url.host}`);
    if (upgrade) {
      if (method !== "GET" || !key) throw refuse("not a WebSocket's request: it is a GET with a Sec-WebSocket-Key");
      url.protocol = this.scheme === "https" ? "wss:" : "ws:";
    }
    return { url: url.href, method, headers, key, protocols };
  }
  upgrade() {
    const { url, key, protocols } = this.head;
    this.sent = new Uint8Array(0);
    let s;
    try { s = this.socket = this.page.webSocket(url, protocols); } catch (e) { this.fail(e); return; }
    s.binaryType = "arraybuffer";
    s.onopen = () => {
      this.open = true;
      this.got = unlatin1(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${sha1(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)}\r\n${s.protocol ? `Sec-WebSocket-Protocol: ${s.protocol}\r\n` : ""}\r\n`);
      this.ready();
    };
    s.onmessage = ({ data }) => {
      this.messages.push(typeof data === "string" ? frame(1, encoder.encode(data)) : frame(2, new Uint8Array(data)));
      this.ready();
    };
    // Some versions of Node say `error` and no `close` when there is no connection.
    s.onerror = () => {
      if (this.open || this.ended) return;
      this.fail(refuse(`no WebSocket at ${url}`));
      this.ended = true;
      this.ready();
    };
    s.onclose = ({ code, reason }) => {
      if (this.ended) return;
      if (!this.open) this.fail(refuse(`no WebSocket at ${url}`));   // a page is not told why
      else if (code === 1005) this.messages.push(frame(8, new Uint8Array(0)));
      else if (code !== 1006) this.messages.push(frame(8, joined(Uint8Array.of(code >> 8, code & 255), encoder.encode(reason))));
      this.open = false;
      this.ended = true;
      this.ready();
    };
  }
  // what the program writes to a WebSocket: frames, each masked
  frames(b) {
    if (!this.open) throw refuse(this.ended ? "the WebSocket is closed" : "a WebSocket is written to after its handshake");
    if (this.socket.bufferedAmount > most) { setTimeout(this.ready, 20); return false; }
    let all = this.sent.length ? joined(this.sent, b) : b.slice();
    for (;;) {
      if (all.length < 6) break;
      const v = new DataView(all.buffer, all.byteOffset, all.length), short = all[1] & 127;
      const head = short < 126 ? 2 : short === 126 ? 4 : 10;
      if (all.length < head + 4) break;
      const n = short < 126 ? short : short === 126 ? v.getUint16(2) : Number(v.getBigUint64(2));
      if (all.length < head + 4 + n) break;
      const kind = all[0] & 15, key = all.subarray(head, head + 4), data = all.slice(head + 4, head + 4 + n);
      if (!(all[1] & 128)) throw refuse("a frame to a server is masked");
      for (let i = 0; i < n; i++) data[i] ^= key[i & 3];
      this.pass(kind, data, (all[0] & 128) !== 0);
      all = all.subarray(head + 4 + n);
    }
    this.sent = all.slice();
    return true;
  }
  pass(kind, data, last) {
    const s = this.socket;
    if (kind === 8) {
      const code = data.length < 2 ? 0 : data[0] << 8 | data[1];
      // the codes a page may give
      if (code === 1000 || (code >= 3000 && code < 5000)) s.close(code, decoder.decode(data.subarray(2))); else s.close();
    }
    if (kind > 2) return;   // the browser answers pings, and sends none for a page
    if (kind > 0) this.part = { kind, data }; else if (this.part) this.part.data = joined(this.part.data, data);
    if (!last || !this.part) return;
    const whole = this.part;
    this.part = null;
    s.send(whole.kind === 1 ? decoder.decode(whole.data) : whole.data);
  }
  async ask() {
    try {
      await null;   // the program is running: fetch may be the page's own function
      const { url, method, headers } = this.head;
      const r = await this.page.fetch(url, { method, headers, body: this.wants > 0 ? this.sent : undefined, redirect: "manual", credentials: "omit", cache: "no-store", signal: this.abort.signal });
      if (r.type === "opaqueredirect") throw refuse(`${url} redirects, and a browser does not say where to`);
      // fetch has decoded the body, so its length is not the header's, and
      // a browser may hide the header that would say so
      const decoded = r.headers.has("content-encoding") || r.type === "cors";
      let head = `HTTP/1.1 ${r.status} ${r.statusText}\r\n`;
      for (const [name, value] of r.headers) {
        if (name === "transfer-encoding" || (decoded && (name === "content-encoding" || name === "content-length"))) continue;
        head += `${name}: ${value}\r\n`;
      }
      this.got = unlatin1(`${head}\r\n`);
      this.body = r.body?.getReader() ?? null;
      this.ended = this.body === null;
    } catch (e) { this.fail(e); }
    this.ready();
  }
  fail(e) {
    const why = e?.cause?.message || e?.cause?.code || e?.message || String(e);
    this.error = why.startsWith("net: ") ? e : refuse(why);
  }
  // up to n bytes; none at the end, null when there are none yet
  read(n) {
    this.got ??= this.messages.shift() ?? null;
    if (this.got) {
      const b = this.got.subarray(0, n);
      this.got = b.length < this.got.length ? this.got.subarray(b.length) : null;
      return b;
    }
    if (this.error) throw this.error;
    if (this.ended) return new Uint8Array(0);
    if (!this.asked) throw refuse("a connection in WebAssembly is read after its request is written");
    if (this.body && !this.reading) this.more();
    return null;
  }
  async more() {
    this.reading = true;
    try {
      await null;
      let r;
      do r = await this.body.read(); while (!r.done && r.value.length === 0);
      if (r.done) this.ended = true; else this.got = r.value;
    } catch (e) { this.fail(e); }
    this.reading = false;
    this.ready();
  }
  close() { this.abort.abort(); this.socket?.close(); }
}

// The files behind root.fs, without the option `disk`: in memory while the program works on them, and
// kept in IndexedDB between visits. The program sees them through WASI. A
// call that takes root.fs has them to itself among the origin's pages (a
// Web Lock) until it is over, and its promise is settled once what it wrote
// is kept. What is kept is always what the program had written at one
// moment, so a page closed at any time leaves what a power cut would, which
// SQLite's journal makes whole again.
const block = 32768;
const settled = (request) => new Promise((ok, no) => { request.onsuccess = () => ok(request.result); request.onerror = () => no(request.error); });
const E = { SUCCESS: 0, BADF: 8, EXIST: 20, INVAL: 28, IO: 29, ISDIR: 31, NAMETOOLONG: 37, NOENT: 44, NOSPC: 51, NOSYS: 52, NOTDIR: 54, NOTEMPTY: 55, NOTSUP: 58, NOTCAPABLE: 76 };

class Files {
  constructor(name) {
    this.name = `limen:${name}`;
    this.users = 0;                  // the calls that have the files
    this.version = 0;                // what is kept, as these files know it
    this.saving = Promise.resolve();
    this.queued = null;
    this.fds = new Map();
    this.clear();
    this.fds.set(3, { node: this.at.get(""), at: 0 });
  }
  clear() {
    this.next = 1;
    this.changed = false;
    this.gone = [];                  // the files kept that are no more
    this.at = new Map();             // each file and directory by its path
    this.add("", true);
    this.changed = false;
  }
  add(path, dir, more) {
    const node = { path, dir, id: this.next++, size: 0, time: Date.now(), data: new Uint8Array(0), dirty: new Set(), ...more };
    this.at.set(path, node);
    this.changed = true;
    return node;
  }

  // ---- between visits ----
  async enter() {
    if (this.users++ === 0) this.held = this.hold();
    try { await this.held; } catch (e) { this.leave(); throw e; }
  }
  leave() {
    if (--this.users > 0) return;
    this.db?.close();
    this.db = null;
    this.release?.();
    this.release = null;
  }
  async hold() {
    if (typeof indexedDB === "undefined") return;   // Node: the files last as long as the program
    // a page without Web Locks (one not over HTTPS) finds out when it saves
    const locks = globalThis.navigator?.locks;
    if (locks) await new Promise((ok, no) => locks.request(this.name, () => new Promise((release) => { this.release = release; ok(); })).catch(no));
    const opening = indexedDB.open(this.name, 1);
    opening.onupgradeneeded = () => opening.result.createObjectStore("files");
    this.db = await settled(opening);
    this.db.onversionchange = () => this.db?.close();
    const store = this.db.transaction("files").objectStore("files");
    const tree = await settled(store.get("tree"));
    if ((tree?.version ?? 0) === this.version) return;
    this.clear();
    this.version = tree?.version ?? 0;
    for (const { path, dir, id, size, time } of tree?.files ?? []) {
      const node = this.add(path, dir, { id, size, time, data: new Uint8Array(size) });
      const reads = [];
      for (let i = 0; i * block < size; i++) reads.push(settled(store.get([id, i])).then((b) => { if (b) node.data.set(b, i * block); }));
      await Promise.all(reads);
    }
    this.next = tree?.next ?? this.next;
    // the runtime keeps the root's descriptor
    for (const o of this.fds.values()) o.node = this.at.get(o.node.path) ?? o.node;
    this.changed = false;
  }
  // Keeps what was written so far: one save at a time, and one that has not
  // begun will do for whoever asks meanwhile.
  save() {
    return this.queued ??= this.saving = this.saving.catch(() => {}).then(() => { this.queued = null; return this.keep(); });
  }
  async keep() {
    if (!this.changed || !this.db) return;
    this.changed = false;
    const { gone } = this, files = [], put = [], cut = [];
    this.gone = [];
    for (const n of this.at.values()) {
      // SQLite's lock, which nobody has once the page is gone
      if (n.dir && n.path.endsWith(".lock") && this.at.has(n.path.slice(0, -5)) && this.within(n.path).length === 0) continue;
      files.push({ path: n.path, dir: n.dir, id: n.id, size: n.size, time: n.time });
      for (const i of n.dirty) if (i * block < n.size) put.push([n, i]);
      if (n.cut) cut.push(n);
    }
    try {
      const t = this.db.transaction("files", "readwrite"), store = t.objectStore("files");
      const done = new Promise((ok, no) => { t.oncomplete = ok; t.onabort = () => no(t.error); });
      done.catch(() => {});
      const changes = put.map(([n, i]) => [[n.id, i], n.data.slice(i * block, Math.min((i + 1) * block, n.size))]);
      const ends = cut.map((n) => [n.id, Math.ceil(n.size / block)]);
      for (const n of [...put.map(([n]) => n), ...cut]) { n.dirty.clear(); n.cut = false; }
      const version = (await settled(store.get("tree")))?.version ?? 0;
      if (version !== this.version) { t.abort(); throw new Error("another page changed them"); }
      for (const id of gone) store.delete(IDBKeyRange.bound([id], [id, Infinity]));
      for (const e of ends) store.delete(IDBKeyRange.bound(e, [e[0], Infinity]));
      for (const [k, b] of changes) store.put(b, k);
      store.put({ version: version + 1, next: this.next, files }, "tree");
      await done;
      this.version = version + 1;
    } catch (e) {
      for (const [n, i] of put) n.dirty.add(i);
      for (const n of cut) n.cut = true;
      this.gone.push(...gone);
      this.changed = true;
      throw new Error(`the program's files could not be kept: ${e?.message || e}`, { cause: e });
    }
  }

  // ---- what they hold ----
  write(node, at, b) {
    const end = at + b.length;
    if (end > node.data.length) this.grow(node, end);
    node.data.set(b, at);
    // what a longer file had past the end is not there to read
    for (let i = Math.floor(Math.min(at, node.size) / block); i * block < end; i++) node.dirty.add(i);
    node.size = Math.max(node.size, end);
    this.touch(node);
  }
  grow(node, size) {
    const more = new Uint8Array(Math.max(size, node.data.length * 2, 4096));
    more.set(node.data.subarray(0, node.size));
    node.data = more;
  }
  resize(node, size) {
    if (size > node.data.length) this.grow(node, size);
    if (size < node.size) {
      node.data.fill(0, size, node.size);
      node.cut = true;
      if (size % block) node.dirty.add(Math.floor(size / block));
    } else for (let i = Math.floor(node.size / block); i * block < size; i++) node.dirty.add(i);
    node.size = size;
    this.touch(node);
  }
  touch(node) { node.time = Date.now(); this.changed = true; }
  // fills `into` from the file: how many bytes there were
  read(node, at, into) {
    const b = node.data.subarray(Math.min(at, node.size), Math.min(at + into.length, node.size));
    into.set(b);
    return b.length;
  }
  // `node` has another path, and what had it, if anything, is no more
  moved(node, old) { if (old) this.drop(old); this.at.set(node.path, node); this.changed = true; }
  // what the program asks to be safe now: the end of the call sees to it
  sync() {}
  closed() {}
  // while a call goes on; the call that wrote says when it cannot be
  meanwhile() { if (this.changed) this.save().catch(() => {}); }
  // the path from a directory, or an error's number
  find(fd, name) {
    const from = this.fds.get(fd)?.node;
    if (!from) return E.BADF;
    if (name.length > 1000) return E.NAMETOOLONG;
    const parts = from.path === "" ? [] : from.path.split("/");
    for (const p of name.split("/")) {
      if (p === "" || p === ".") continue;
      const dir = this.at.get(parts.join("/"));
      if (!dir) return E.NOENT;
      if (!dir.dir) return E.NOTDIR;
      if (p !== "..") parts.push(p); else if (parts.pop() === undefined) return E.NOTCAPABLE;
    }
    return parts.join("/");
  }
  within(path) { const p = path === "" ? "" : `${path}/`; return [...this.at.values()].filter((n) => n.path !== "" && n.path.startsWith(p)); }
  drop(node) {
    this.at.delete(node.path);
    this.gone.push(node.id);
    this.changed = true;
  }

  // ---- as WASI has them ----
  // `memory` gives the program's memory; what is here answers for the
  // descriptors from 3 on.
  wasi(memory) {
    const view = () => new DataView(memory()), text = (at, len) => decoder.decode(new Uint8Array(memory(), at, len));
    const entry = (f) => (fd, at, len, ...more) => { const p = this.find(fd, text(at, len)); return typeof p === "number" ? p : f(p, ...more); };
    const known = (f) => (fd, ...more) => { const o = this.fds.get(fd); return o ? f(o, ...more, fd) : E.BADF; };
    const file = (f) => known((o, ...more) => (o.node.dir ? E.ISDIR : f(o, ...more)));
    const stat = (n, at) => {
      const v = view(), time = BigInt(Math.floor(n.time)) * 1000000n;
      new Uint8Array(memory(), at, 64).fill(0);
      v.setBigUint64(at + 8, BigInt(n.id), true);
      v.setUint8(at + 16, n.dir ? 3 : 4);
      v.setBigUint64(at + 24, 1n, true);
      v.setBigUint64(at + 32, BigInt(n.size), true);
      for (const k of [40, 48, 56]) v.setBigUint64(at + k, time, true);
      return E.SUCCESS;
    };
    const times = (n, modified, flags) => {
      if (flags & 12) { this.touch(n); if (flags & 4) n.time = Number(modified / 1000000n); }
      return E.SUCCESS;
    };
    // moves bytes between a file and the program's pieces of memory: how
    // many, or -1 when there is no room, or a file could not be read
    const move = (o, iovs, n, at, done, writing) => {
      const v = view(), { node } = o;
      let total = 0;
      for (let i = 0; i < n; i++) {
        const p = v.getUint32(iovs + 8 * i, true), len = v.getUint32(iovs + 8 * i + 4, true);
        if (writing) {
          if (len > 0) try { this.write(node, at + total, new Uint8Array(memory(), p, len)); } catch { return -1; }
          total += len;
        } else {
          let got;
          try { got = this.read(node, at + total, new Uint8Array(memory(), p, len)); } catch { return -1; }
          total += got;
          if (got < len) break;
        }
      }
      v.setUint32(done, total, true);
      return total;
    };
    const along = (writing) => file((o, iovs, n, done) => {
      if (writing && o.append) o.at = o.node.size;
      const total = move(o, iovs, n, o.at, done, writing);
      if (total < 0) return writing ? E.NOSPC : E.IO;
      o.at += total;
      return E.SUCCESS;
    });
    const there = (writing) => file((o, iovs, n, at, done) => (move(o, iovs, n, Number(at), done, writing) >= 0 ? E.SUCCESS : writing ? E.NOSPC : E.IO));
    const fine = known(() => E.SUCCESS);
    const sync = known((o) => { try { this.sync(o.node); return E.SUCCESS; } catch { return E.IO; } });
    return {
      fd_read: along(false), fd_write: along(true), fd_pread: there(false), fd_pwrite: there(true),
      fd_sync: sync, fd_datasync: sync, fd_advise: fine, fd_fdstat_set_flags: known((o, flags) => { o.append = (flags & 1) !== 0; return E.SUCCESS; }),
      fd_close: known((o, fd) => { this.fds.delete(fd); this.closed(o.node); return E.SUCCESS; }),
      fd_seek: file((o, by, from, done) => {
        const at = Number(by) + (from === 0 ? 0 : from === 1 ? o.at : o.node.size);
        if (at < 0) return E.INVAL;
        o.at = at;
        view().setBigUint64(done, BigInt(at), true);
        return E.SUCCESS;
      }),
      fd_tell: file((o, done) => { view().setBigUint64(done, BigInt(o.at), true); return E.SUCCESS; }),
      fd_fdstat_get: known((o, at) => {
        const v = view();
        new Uint8Array(memory(), at, 24).fill(0);
        v.setUint8(at, o.node.dir ? 3 : 4);
        v.setUint16(at + 2, o.append ? 1 : 0, true);
        v.setBigUint64(at + 8, 0xffffffffffffffffn, true);
        v.setBigUint64(at + 16, 0xffffffffffffffffn, true);
        return E.SUCCESS;
      }),
      fd_filestat_get: known((o, at) => stat(o.node, at)),
      fd_filestat_set_size: file((o, size) => { try { this.resize(o.node, Number(size)); return E.SUCCESS; } catch { return E.NOSPC; } }),
      fd_filestat_set_times: known((o, _read, modified, flags) => times(o.node, modified, flags)),
      fd_prestat_get: (fd, at) => { if (fd !== 3) return E.BADF; view().setUint32(at, 0, true); view().setUint32(at + 4, 1, true); return E.SUCCESS; },
      fd_prestat_dir_name: (fd, at) => { if (fd !== 3) return E.BADF; new Uint8Array(memory())[at] = 47; return E.SUCCESS; },
      fd_readdir: known((o, at, len, from, done) => {
        if (!o.node.dir) return E.NOTDIR;
        const { path } = o.node, start = path === "" ? 0 : path.length + 1;
        // as they were when the reading began
        if (from === 0n || !o.names) o.names = [[".", o.node], ["..", o.node], ...this.within(path).filter((n) => !n.path.includes("/", start)).map((n) => [n.path.slice(start), n])];
        let used = 0;
        for (let i = Number(from); i < o.names.length && used < len; i++) {
          const [name, n] = o.names[i], b = encoder.encode(name), one = new Uint8Array(24 + b.length), v = new DataView(one.buffer);
          v.setBigUint64(0, BigInt(i + 1), true);
          v.setBigUint64(8, BigInt(n.id), true);
          v.setUint32(16, b.length, true);
          v.setUint8(20, n.dir ? 3 : 4);
          one.set(b, 24);
          const part = one.subarray(0, len - used);
          new Uint8Array(memory(), at + used, part.length).set(part);
          used += part.length;
        }
        view().setUint32(done, used, true);
        return E.SUCCESS;
      }),
      path_open: (fd, _follow, at, len, how, rights, _inherit, flags, done) => {
        const path = this.find(fd, text(at, len));
        if (typeof path === "number") return path;
        let node = this.at.get(path);
        if (!node) {
          if (!(how & 1)) return E.NOENT;
          if (how & 2) return E.INVAL;
          node = this.add(path, false);
        } else if ((how & 5) === 5) return E.EXIST;
        else if ((how & 2) && !node.dir) return E.NOTDIR;
        else if (node.dir && ((how & 9) || (!(how & 2) && rights & 64n))) return E.ISDIR;
        else if (how & 8) this.resize(node, 0);
        let n = 4;
        while (this.fds.has(n)) n++;
        this.fds.set(n, { node, at: 0, append: (flags & 1) !== 0 });
        view().setUint32(done, n, true);
        return E.SUCCESS;
      },
      path_filestat_get: (fd, _follow, at, len, to) => entry((p) => (this.at.has(p) ? stat(this.at.get(p), to) : E.NOENT))(fd, at, len),
      path_filestat_set_times: (fd, _follow, at, len, _read, modified, flags) => entry((p) => (this.at.has(p) ? times(this.at.get(p), modified, flags) : E.NOENT))(fd, at, len),
      path_create_directory: entry((p) => { if (this.at.has(p)) return E.EXIST; this.add(p, true); return E.SUCCESS; }),
      path_remove_directory: entry((p) => {
        const n = this.at.get(p);
        if (!n) return E.NOENT;
        if (!n.dir) return E.NOTDIR;
        if (p === "") return E.INVAL;
        if (this.within(p).length > 0) return E.NOTEMPTY;
        this.drop(n);
        return E.SUCCESS;
      }),
      path_unlink_file: entry((p) => {
        const n = this.at.get(p);
        if (!n) return E.NOENT;
        if (n.dir) return E.ISDIR;
        this.drop(n);
        return E.SUCCESS;
      }),
      path_rename: (fd, at, len, tofd, toat, tolen) => entry((from) => {
        const to = this.find(tofd, text(toat, tolen)), n = this.at.get(from);
        if (typeof to === "number") return to;
        if (!n) return E.NOENT;
        if (to === from) return E.SUCCESS;
        if (n.dir && (from === "" || to.startsWith(`${from}/`))) return E.INVAL;
        const old = this.at.get(to);
        if (old) {
          if (old.dir !== n.dir) return old.dir ? E.ISDIR : E.NOTDIR;
          if (old.dir && this.within(to).length > 0) return E.NOTEMPTY;
        }
        for (const x of [n, ...(n.dir ? this.within(from) : [])]) {
          this.at.delete(x.path);
          x.path = to + x.path.slice(from.length);
          this.moved(x, x === n ? old : undefined);
        }
        return E.SUCCESS;
      })(fd, at, len),
      path_readlink: entry((p) => (this.at.has(p) ? E.INVAL : E.NOENT)),
      path_symlink: () => E.NOTSUP, path_link: () => E.NOTSUP,
    };
  }
}

// The files behind root.fs with the option `disk`: in the origin's private
// file system, read and written there a piece at a time, so they may be
// larger than memory. Only a worker may do that without waiting, with a
// handle that takes a wait to get and that one page has at a time. So the
// program's files are the origin's under numbers, each beginning with a head
// that has its path, and they stay open; a few with no head are open for the
// files the program makes, which cannot wait. A page keeps them all open
// between calls until another asks for them.
const page = 4096, head = 2 * page, spares = 16;

class Disk extends Files {
  constructor(name) {
    if (typeof FileSystemSyncAccessHandle === "undefined") throw new Error("disk: only a dedicated worker, on a page over HTTPS or from localhost, can read files without waiting: call load there");
    super(name);
    this.key = `limen-disk:${name}`; // the lock's name, and the channel's
    this.folder = `limen-${encodeURIComponent(name)}`;
    this.forget();
  }
  forget() {
    this.spare = [];                 // the files open that the program has none in
    this.unsafe = new Set();         // those written since they were last flushed
    this.touched = new Set();        // the nodes whose head has an old time
    this.stamp = 0;                  // the last head written
    this.number = 0;                 // the last file's name
    this.filling = null;
  }

  // ---- between calls and pages ----
  async enter() {
    this.users++;
    try { await (this.held ??= this.hold()); } catch (e) { this.users--; throw e; }
  }
  leave() {
    if (--this.users > 0) return;
    if (this.asked) this.yield();
    // one that asked before this page listened waits for the lock all the same
    else navigator.locks.query().then(({ pending }) => { if (pending.some((l) => l.name === this.key)) this.yield(); });
  }
  yield() {
    if (this.users > 0 || !this.held) this.asked = true;
    else if (this.filling) this.filling.catch(() => {}).then(() => this.yield());
    else this.let();
  }
  let() {
    for (const s of this.open) s.file.close();
    this.open = null;
    this.channel.close();
    this.release?.();
    this.release = this.held = null;
    this.asked = false;
  }
  async hold() {
    this.open = new Set();
    this.channel = new BroadcastChannel(this.key);
    this.channel.onmessage = () => this.yield();
    try {
      await new Promise((ok, no) => {
        navigator.locks.request(this.key, () => new Promise((release) => { this.release = release; ok(); })).catch(no);
        this.channel.postMessage("");
      });
      this.dir = await (await navigator.storage.getDirectory()).getDirectoryHandle(this.folder, { create: true });
      await this.find_all();
    } catch (e) { this.let(); throw e; }
  }
  async find_all() {
    this.clear();
    this.forget();
    const names = [];
    for await (const n of this.dir.keys()) names.push(n);
    // written once the first visit has begun with what IndexedDB kept
    const begun = names.includes("begun");
    const found = await Promise.all(names.filter((n) => n !== "begun").map((n) => this.slot(n)));
    for (const s of found) {
      const h = begun ? this.heads(s) : null;
      if (!h) { this.empty(s); continue; }
      this.stamp = Math.max(this.stamp, h.stamp);
      this.next = Math.max(this.next, h.id + 1);
      // two with one path: a rename that was cut short
      const old = this.at.get(h.path);
      if (old && old.stamp > h.stamp) { this.empty(s); continue; }
      if (old) this.empty(old.slot);
      this.at.set(h.path, { ...h, size: h.dir ? 0 : Math.max(0, s.file.getSize() - head), slot: s, data: new Uint8Array(0), dirty: new Set() });
    }
    for (const n of [...this.at.values()]) for (let p = n.path; (p = p.slice(0, Math.max(0, p.lastIndexOf("/")))) !== "";) if (!this.at.has(p)) this.add(p, true);
    await this.fill();
    if (!begun) {
      const before = new Files(this.name.slice("limen:".length));
      await before.enter();
      try { for (const n of before.at.values()) if (n.path !== "") this.add(n.path, n.dir, { time: n.time, size: n.size, data: n.data }); } finally { before.leave(); }
      await this.keep();
      await this.dir.getFileHandle("begun", { create: true });
    }
    for (const o of this.fds.values()) o.node = this.at.get(o.node.path) ?? o.node;
  }

  // ---- the files as the browser has them ----
  async slot(name) {
    const { open } = this, h = await this.dir.getFileHandle(name, { create: true });
    this.number = Math.max(this.number, Number(name));
    for (let tries = 0; ; tries++) {
      try {
        const s = { name, file: await h.createSyncAccessHandle(), second: false };
        if (this.open === open) { open.add(s); return s; }
        // another could not be opened, and the files were let go meanwhile
        s.file.close();
        throw new Error("the files are closed");
      } catch (e) {
        // a page that is closing lets the lock go before its files, and
        // Safari has another name for one that is open
        if (!["NoModificationAllowedError", "InvalidStateError"].includes(e.name) || tries === 50) throw e;
        await new Promise((ok) => setTimeout(ok, 100));
      }
    }
  }
  // As many without a head as the program may need before it next waits.
  fill() {
    return this.filling ??= (async () => {
      try {
        const want = spares + this.homeless().length - this.spare.length;
        const made = await Promise.all(Array.from({ length: Math.max(0, want) }, () => this.slot(String(++this.number))));
        this.spare.push(...made);
        for (const n of this.homeless()) if (this.spare.length > 0) this.house(n);
        while (this.spare.length > 4 * spares) {
          const s = this.spare.pop();
          s.file.close();
          this.open.delete(s);
          this.unsafe.delete(s);
          await this.dir.removeEntry(s.name);
        }
      } finally { this.filling = null; }
    })();
  }
  // Those still in memory: made when no file was left. SQLite's lock is a
  // directory, which nobody has once the page is gone.
  roams(n) { return !n.slot && n.path !== "" && !(n.dir && n.path.endsWith(".lock") && this.at.has(n.path.slice(0, -5))); }
  homeless() { return [...this.at.values()].filter((n) => this.roams(n)); }
  house(node) {
    const { data, size } = node, s = this.spare.pop();
    node.slot = s;
    node.data = new Uint8Array(0);
    try {
      this.name_it(node);
      s.file.truncate(head);
      if (size > 0) this.put(s, 0, data.subarray(0, size));
    } catch (e) {
      node.slot = null;
      node.data = data;
      this.empty(s);
      throw e;
    }
  }
  empty(s) {
    if (s.file.getSize() > 0) { s.file.truncate(0); this.unsafe.add(s); }
    s.second = false;
    this.spare.push(s);
  }
  // A head is written twice over, in turns, so one cut short leaves the
  // other: its sum, when (a count), the file's number, time and path.
  name_it(node) {
    const b = new Uint8Array(page), v = new DataView(b.buffer), path = encoder.encode(node.path), s = node.slot;
    node.stamp = ++this.stamp;
    v.setFloat64(8, node.stamp, true);
    v.setFloat64(16, node.id, true);
    v.setFloat64(24, node.time, true);
    v.setUint16(32, node.dir ? 1 : 0, true);
    v.setUint16(34, path.length, true);
    b.set(path, 36);
    v.setUint32(0, 0x4e4d494c, true);
    v.setUint32(4, this.sum(b), true);
    this.put(s, (s.second ? page : 0) - head, b);
    s.second = !s.second;
    this.touched.delete(node);
  }
  heads(s) {
    let best = null;
    for (const second of [false, true]) {
      const b = new Uint8Array(page), v = new DataView(b.buffer);
      if (s.file.read(b, { at: second ? page : 0 }) < page || v.getUint32(0, true) !== 0x4e4d494c || v.getUint32(4, true) !== this.sum(b)) continue;
      const stamp = v.getFloat64(8, true);
      if (best && best.stamp > stamp) continue;
      s.second = !second;
      best = { stamp, id: v.getFloat64(16, true), time: v.getFloat64(24, true), dir: v.getUint16(32, true) === 1, path: decoder.decode(b.subarray(36, 36 + v.getUint16(34, true))) };
    }
    return best;
  }
  sum(b) {
    let h = 0x811c9dc5;
    for (let i = 8; i < b.length; i++) h = Math.imul(h ^ b[i], 0x01000193);
    return h >>> 0;
  }
  put(s, at, b) {
    this.unsafe.add(s);
    this.changed = true;
    for (let n = 0; n < b.length;) {
      const some = s.file.write(n === 0 ? b : b.subarray(n), { at: head + at + n });
      if (!(some > 0)) throw new Error("no room");
      n += some;
    }
  }
  flush(s) { if (this.unsafe.has(s)) { s.file.flush(); this.unsafe.delete(s); } }

  // ---- what they hold ----
  async keep() {
    if (!this.changed) return;
    this.changed = false;
    try {
      await this.filling;
      while (this.homeless().length > 0) await this.fill();
      for (const n of this.touched) if (n.slot) this.name_it(n);
      this.touched.clear();
      for (const s of [...this.unsafe]) this.flush(s);
      this.changed = false;
    } catch (e) {
      this.changed = true;
      throw new Error(`the program's files could not be kept: ${e?.message || e}`, { cause: e });
    }
  }
  meanwhile() { if (this.users > 0 && this.release && (this.spare.length < spares / 2 || this.homeless().length > 0)) this.fill().catch(() => {}); }
  add(path, dir, more) {
    const node = super.add(path, dir, more);
    // one that does not fit now is in memory, until the call's end says so
    if (this.spare?.length > 0 && this.roams(node)) try { this.house(node); } catch { /* the end tries again */ }
    return node;
  }
  write(node, at, b) {
    if (!node.slot) return super.write(node, at, b);
    this.put(node.slot, at, b);
    node.size = Math.max(node.size, at + b.length);
    this.touch(node);
  }
  resize(node, size) {
    if (!node.slot) return super.resize(node, size);
    node.slot.file.truncate(head + size);
    this.unsafe.add(node.slot);
    node.size = size;
    this.touch(node);
  }
  read(node, at, into) {
    if (!node.slot) return super.read(node, at, into);
    const n = Math.max(0, Math.min(into.length, node.size - at));
    return n === 0 ? 0 : node.slot.file.read(into.subarray(0, n), { at: head + at });
  }
  touch(node) { super.touch(node); if (node.slot) this.touched.add(node); }
  // An open file goes on without its path, until it is closed.
  drop(node) {
    if (this.at.get(node.path) === node) this.at.delete(node.path);
    node.gone = true;
    this.closed(node);
  }
  closed(node) {
    if (!node.gone || !node.slot || [...this.fds.values()].some((o) => o.node === node)) return;
    this.touched.delete(node);
    this.empty(node.slot);
    node.slot = null;
    this.changed = true;
  }
  moved(node, old) {
    this.at.set(node.path, node);
    this.changed = true;
    if (node.slot) this.name_it(node);
    if (!old) return;
    // the old one goes once the new one is sure to be there
    if (node.slot) this.flush(node.slot);
    this.drop(old);
  }
  sync(node) {
    if (node.slot) this.flush(node.slot);
    // a directory: the names in it
    if (node.dir) for (const s of [...this.unsafe]) this.flush(s);
  }
}

const compile = async (source) => {
  if (source instanceof WebAssembly.Module) return source;
  if (typeof source === "string" || source instanceof URL) {
    const node = typeof process === "object" && !!process.versions?.node && typeof window === "undefined";
    let url = null;
    try { url = new URL(source); } catch { /* a relative path */ }
    if (node && (url === null || url.protocol === "file:")) {
      const fs = await import(/* @vite-ignore */ /* webpackIgnore: true */ "node:fs/promises");
      return WebAssembly.compile(await fs.readFile(url ?? source));
    }
    source = await fetch(source);
  }
  if (typeof Response === "function" && source instanceof Response) {
    if (!source.ok) throw new Error(`cannot load ${source.url}: ${source.status} ${source.statusText}`);
    source = await source.arrayBuffer();
  }
  return WebAssembly.compile(source);
};

const start = async (own, source, { stdout = (l) => console.log(l), stderr = (l) => console.error(l), fetch = (url, init) => globalThis.fetch(url, init), webSocket = (url, protocols) => {
  if (typeof WebSocket === "undefined") throw refuse("this JavaScript has no WebSocket: pass load one, options.webSocket");
  return new WebSocket(url, protocols);
}, files: name = own, disk = false } = {}) => {
  const module = await compile(source);
  let wasm, memory;
  const view = () => new DataView(memory.buffer);

  // What the program prints is given out line by line, once the program is
  // not running: a function that gets a line may call the program.
  const lines = [];
  const streams = [stdout, stderr].map((to) => {
    let part = "";
    const utf8 = new TextDecoder("utf-8", { ignoreBOM: true });
    return {
      write(b) {
        const all = (part + utf8.decode(b, { stream: true })).split("\n");
        part = all.pop();
        for (const l of all) lines.push([to, l]);
      },
      // a last line no newline ends, given out when no call is left
      end() { const l = part; part = ""; if (l !== "") lines.push([to, l]); },
    };
  });
  const say = () => {
    if (calls.size === 0) for (const s of streams) s.end();
    while (lines.length > 0) { const [to, l] = lines.shift(); to(l); }
  };

  const { SUCCESS, BADF, NOSYS } = E;
  const wasi = {
    fd_write(fd, iovs, n, written) {
      const to = streams[fd - 1];
      if (!to) return BADF;
      const v = view();
      let total = 0;
      for (let i = 0; i < n; i++) {
        const at = v.getUint32(iovs + 8 * i, true), len = v.getUint32(iovs + 8 * i + 4, true);
        to.write(new Uint8Array(memory.buffer, at, len));
        total += len;
      }
      v.setUint32(written, total, true);
      return SUCCESS;
    },
    clock_time_get(id, _precision, at) {
      const ns = id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6));
      view().setBigUint64(at, ns, true);
      return SUCCESS;
    },
    clock_res_get(_id, at) { view().setBigUint64(at, 1000n, true); return SUCCESS; },
    random_get(at, len) {
      for (let i = 0; i < len; i += 65536) crypto.getRandomValues(new Uint8Array(memory.buffer, at + i, Math.min(65536, len - i)));
      return SUCCESS;
    },
    environ_sizes_get(n, size) { const v = view(); v.setUint32(n, 0, true); v.setUint32(size, 0, true); return SUCCESS; },
    environ_get: () => SUCCESS,
    args_sizes_get(n, size) { return wasi.environ_sizes_get(n, size); },
    args_get: () => SUCCESS,
    fd_fdstat_get(fd, at) {
      if (fd > 2) return BADF;
      new Uint8Array(memory.buffer, at, 24).fill(0);
      view().setUint8(at, 2);   // a character device
      return SUCCESS;
    },
    fd_close: () => SUCCESS,
    sched_yield: () => SUCCESS,
    proc_exit(code) { throw new Error(`the program exited with status ${code}`); },
  };
  const files = disk ? new Disk(name) : new Files(name), kept = files.wasi(() => memory.buffer);
  for (const [f, there] of Object.entries(kept)) {
    const here = wasi[f];
    wasi[f] = f.startsWith("fd_") ? (fd, ...more) => (fd > 2 ? there(fd, ...more) : here ? here(fd, ...more) : BADF) : there;
  }

  // the connections, and the calls of functions JavaScript passed, by the
  // number the program knows them by
  const conns = new Map();
  let opened = 0;
  const ready = (id) => {
    if (dead || !conns.has(id)) return false;
    try { under(() => wasm.limen_ready(id)); } catch { return false; }
    return true;
  };
  const conn = (id, f) => {
    const c = conns.get(id);
    try { return f(c); } catch (e) { c.error = e; return -2; }
  };
  const net = {
    open(at, len, tls) {
      const id = ++opened;
      conns.set(id, new Connection(decoder.decode(new Uint8Array(memory.buffer, at, len)), tls !== 0, { fetch, webSocket }, () => { if (ready(id)) pump(); }));
      return id;
    },
    write: (id, at, len) => conn(id, (c) => (c.write(new Uint8Array(memory.buffer, at, len)) ? len : -1)),
    read: (id, at, len) => conn(id, (c) => {
      const b = c.read(len);
      if (b === null) return -1;
      new Uint8Array(memory.buffer, at, b.length).set(b);
      return b.length;
    }),
    error: (id, at, len) => encoder.encodeInto(conns.get(id).error.message, new Uint8Array(memory.buffer, at, len)).written,
    close(id) { conns.get(id)?.close(); conns.delete(id); },
    call(f, at, len) {
      const id = ++opened, ask = { id, of: passed.get(f), sent: new Uint8Array(memory.buffer, at, len).slice(), got: null, error: null, close() {} };
      conns.set(id, ask);
      asks.push(ask);
      return id;
    },
    answer(id) { const a = conns.get(id); return a.error ? -2 : a.got ? a.got.length : -1; },
    take(id, at) { const { got } = conns.get(id); new Uint8Array(memory.buffer, at, got.length).set(got); },
  };

  // The functions JavaScript passed, while the calls they were passed to
  // last, and what the program asked them. They are called when the program
  // is not running, so they may call it.
  const passed = new Map(), asks = [];
  const reply = (ask) => {
    const { f, params, returns, call, name } = ask.of;
    const fail = (e) => { ask.error = e instanceof Error ? e : new Error(String(e)); call.threw = [ask.error.message, e]; };
    const got = (v) => {
      const out = new Out();
      try {
        returns.write(out, v);
        ask.got = out.whole();
      } catch (e) { fail(e instanceof Mismatch ? new (e.range ? RangeError : TypeError)(`${name}'s result${e.path} should be ${e.want}, not ${shown(e.got)}`) : e); }
    };
    if (!conns.has(ask.id)) return;   // the task that asked was cancelled
    try {
      const from = new In(ask.sent), r = f(...params.map((t) => t.read(from)));
      if (typeof r?.then !== "function") got(r);
      else if (call.now) fail(new TypeError(`${name} returned a promise: only a function that takes a capability waits for one`));
      else { Promise.resolve(r).then(got, fail).then(() => { if (ready(ask.id)) pump(); }); return; }
    } catch (e) { fail(e); }
    ready(ask.id);
  };
  const given = { wasi_snapshot_preview1: wasi, limen: net };
  const imports = {};
  for (const { module: from, name, kind } of WebAssembly.Module.imports(module)) {
    if (kind === "function") (imports[from] ??= {})[name] = given[from]?.[name] || (() => NOSYS);
  }

  // Once WebAssembly itself stops (it ran out of stack or memory), what the
  // program was doing is lost: no more calls.
  let dead = null;
  const under = (f) => {
    if (dead) throw new LimenPanic(`the program has stopped: ${dead.message}`, "", { cause: dead });
    try {
      return f();
    } catch (e) {
      for (const s of streams) s.end();
      const said = lines.map(([, l]) => l).filter((l) => l.startsWith("panic: ")).pop();
      const err = new LimenPanic(said ? said.slice(7) : e instanceof RangeError ? "stack overflow" : e.message, "", { cause: e });
      dead = err;
      for (const c of calls.values()) c.reject(err);
      calls.clear();
      for (const c of conns.values()) c.close();
      conns.clear();
      passed.clear();
      asks.length = 0;
      setTimeout(say, 0);
      throw err;
    }
  };

  const state = (x) => view().getInt32(x, true);
  // the result of call x, which is over
  const finish = (x, call) => {
    const { name, returns } = call;
    for (const id of call.passed) passed.delete(id);
    const v = view(), how = v.getInt32(x, true), at = v.getUint32(x + 4, true), len = v.getInt32(x + 8, true);
    const out = new Uint8Array(memory.buffer, at, len).slice();
    under(() => wasm.limen_end(x));
    if (how === 2) {
      const nul = out.indexOf(0);
      const said = decoder.decode(out.subarray(0, nul));
      throw new LimenPanic(said, decoder.decode(out.subarray(nul + 1)), call.threw?.[0].startsWith(said) ? { cause: call.threw[1] } : undefined);
    }
    try {
      return returns.read(new In(out));
    } catch (e) {
      throw e instanceof Mismatch ? new RangeError(`${name}: its result${e.path} is ${shown(e.got)}, not ${e.want}`) : e;
    }
  };
  // a call's arguments as the program reads them
  const encode = (name, params, args) => {
    const out = new Out();
    params.forEach(([p, t, ...given], k) => {
      const v = args[k] === undefined && given.length > 0 ? given[0] : args[k];
      const cap = capabilities.get(t);
      try {
        if (cap === undefined) {
          t.write(out, v);
          for (const f of out.functions) f[1].name ??= `${name}: ${p}`;
        }
        else if (v !== t) throw new Mismatch(`the program's root.${cap}`, v);
      } catch (e) {
        if (!(e instanceof Mismatch)) throw e;
        throw new (e.range ? RangeError : TypeError)(`${name}: ${p}${e.path} should be ${e.want}, not ${shown(e.got)}`);
      }
    });
    return out;
  };
  const begin = (i, out, call) => under(() => {
    const at = wasm.limen_alloc(out.at || 1) >>> 0;
    new Uint8Array(memory.buffer, at, out.at).set(out.whole());
    for (const [id, f] of out.functions) { passed.set(id, f); f.call = call; }
    call.passed = out.functions.map(([id]) => id);
    return wasm.limen_call(i, at, out.at) >>> 0;
  });
  const blocked = () => new LimenPanic("all tasks are blocked (deadlock)");

  // the calls under way that return promises, by address
  const calls = new Map();
  let timer = null;
  const settle = () => {
    for (const [x, c] of calls) {
      if (state(x) === 0) continue;
      calls.delete(x);
      try { c.resolve(finish(x, c)); } catch (e) { c.reject(e); }
    }
  };
  // runs the program's tasks for a while, and again when one can go on
  const pump = () => {
    clearTimeout(timer);
    timer = null;
    let wait;
    for (const until = performance.now() + 10; ;) {
      try { wait = under(() => wasm.limen_run(0, 10)); } catch { return; }
      settle();
      if (asks.length === 0) break;
      say();
      while (asks.length > 0) reply(asks.shift());
      if (dead) return;
      if (performance.now() > until) { wait = 0; break; }
    }
    files.meanwhile();
    if (calls.size > 0) {
      if (wait >= 0) timer = setTimeout(pump, Math.min(Math.ceil(wait), 0x7fffffff));
      else if (wait === -1) {   // and not waiting for fetch, which calls again
        for (const c of calls.values()) c.reject(blocked());
        calls.clear();
      }
    }
    say();
  };

  const instance = await WebAssembly.instantiate(module, imports);
  wasm = instance.exports;
  memory = wasm.memory;
  under(() => { wasm._initialize?.(); wasm.limen_init(); });
  return {
    // a function that takes no capability has nothing to wait for
    now: (i, name, params, returns) => (...args) => {
      const call = { name, returns, now: true };
      const x = begin(i, encode(name, params, args), call);
      try {
        for (;;) {
          under(() => wasm.limen_run(x, 0));
          if (state(x) !== 0) return finish(x, call);
          const mine = asks.filter((a) => a.of.call === call);
          if (mine.length === 0) throw blocked();
          say();
          for (const a of mine) { asks.splice(asks.indexOf(a), 1); reply(a); }
        }
      } finally {
        if (calls.size > 0) { clearTimeout(timer); timer = setTimeout(pump, 0); }
        say();
      }
    },
    later: (i, name, params, returns) => async (...args) => {
      const out = encode(name, params, args), call = { name, returns };
      const run = () => new Promise((resolve, reject) => {
        Object.assign(call, { resolve, reject });
        calls.set(begin(i, out, call), call);
        pump();
      });
      if (!params.some(([, t]) => t === root.fs)) return run();
      await files.enter();
      try { return await run(); } finally {
        try { await files.save(); } finally { files.leave(); }
      }
    },
    live: () => wasm.limen_live(),
  };
};
