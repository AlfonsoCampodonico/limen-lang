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
  constructor() { this.bytes = new Uint8Array(256); this.view = new DataView(this.bytes.buffer); this.at = 0; }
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

// The capabilities: a function that takes one is called with the one here,
// so what a call lets the program do shows where it is made.
const root = Object.freeze(Object.fromEntries(["stdout", "stderr", "clock", "rand", "net"].map((c) => [c, Object.freeze({ toString: () => `root.${c}` })])));
const capabilities = new Map(Object.entries(root).map(([name, c]) => [c, name]));

// ---- the program ----

// What a Limen program writes to a connection is an HTTP/1.1 request, and
// what it reads is the response: `http` is the same code as in a native
// program. Between the two is fetch, so a connection is one request.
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

class Connection {
  constructor(at, tls, fetch, ready) {
    Object.assign(this, { at, scheme: tls ? "https" : "http", fetch, ready });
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
  }
  write(b) {
    if (this.error) throw this.error;
    if (b.length === 0) return;
    if (this.asked) throw refuse("a connection in WebAssembly carries one HTTP request");
    const all = new Uint8Array(this.sent.length + b.length);
    all.set(this.sent); all.set(b, this.sent.length);
    this.sent = all;
    if (!this.head) {
      const text = latin1(all.subarray(0, 65536)), end = text.indexOf("\r\n\r\n");
      const line = text.indexOf("\r\n");
      if (line < 0 ? all.length > 16384 : !/^[!#$%&'*+.^_`|~0-9A-Za-z-]+ \/[^ ]* HTTP\/1\.1$/.test(text.slice(0, line))) throw refuse("a connection in WebAssembly carries an HTTP/1.1 request, and this is not one");
      if (end < 0) {
        if (all.length > 65536) throw refuse("the request's headers are too long");
        return;
      }
      this.head = this.parse(text.slice(0, end).split("\r\n"));
      this.sent = all.subarray(end + 4);
    }
    if (this.sent.length < this.wants) return;
    if (this.sent.length > this.wants) throw refuse("a connection in WebAssembly carries one HTTP request");
    this.asked = true;
    this.ask();
  }
  parse([first, ...lines]) {
    const [method, target] = first.split(" ");
    const headers = [];
    for (const l of lines) {
      const colon = l.indexOf(":"), name = l.slice(0, colon).toLowerCase(), value = l.slice(colon + 1).trim();
      if (name === "content-length") this.wants = Number(value);
      if (name === "transfer-encoding" || name === "upgrade") throw refuse(`fetch cannot send a request with ${name === "upgrade" ? "an Upgrade" : "a Transfer-Encoding"} header`);
      if (!hop.has(name)) headers.push([name, value]);
    }
    // The program was granted the host it connected to, and a URL can say
    // another one in many ways.
    const url = new URL(`${this.scheme}://${this.at}${target}`);
    if (`${url.hostname}:${url.port || (this.scheme === "https" ? 443 : 80)}` !== this.at) throw refuse(`write ${this.at} as ${url.host}`);
    return { url: url.href, method, headers };
  }
  async ask() {
    try {
      await null;   // the program is running: fetch may be the page's own function
      const { url, method, headers } = this.head;
      const r = await this.fetch(url, { method, headers, body: this.wants > 0 ? this.sent : undefined, redirect: "manual", credentials: "omit", cache: "no-store", signal: this.abort.signal });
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
  close() { this.abort.abort(); }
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

const start = async (source, { stdout = (l) => console.log(l), stderr = (l) => console.error(l), fetch = (url, init) => globalThis.fetch(url, init) } = {}) => {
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

  const SUCCESS = 0, BADF = 8, NOSYS = 52;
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
    fd_prestat_get: () => BADF,
    fd_close: () => SUCCESS,
    sched_yield: () => SUCCESS,
    proc_exit(code) { throw new Error(`the program exited with status ${code}`); },
  };
  const conns = new Map();
  let opened = 0;
  const conn = (id, f) => {
    const c = conns.get(id);
    try { return f(c); } catch (e) { c.error = e; return -2; }
  };
  const net = {
    open(at, len, tls) {
      const id = ++opened;
      conns.set(id, new Connection(decoder.decode(new Uint8Array(memory.buffer, at, len)), tls !== 0, fetch, () => {
        if (dead || !conns.has(id)) return;
        try { under(() => wasm.limen_ready(id)); } catch { return; }
        pump();
      }));
      return id;
    },
    write: (id, at, len) => conn(id, (c) => { c.write(new Uint8Array(memory.buffer, at, len)); return len; }),
    read: (id, at, len) => conn(id, (c) => {
      const b = c.read(len);
      if (b === null) return -1;
      new Uint8Array(memory.buffer, at, b.length).set(b);
      return b.length;
    }),
    error: (id, at, len) => encoder.encodeInto(conns.get(id).error.message, new Uint8Array(memory.buffer, at, len)).written,
    close(id) { conns.get(id)?.close(); conns.delete(id); },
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
      setTimeout(say, 0);
      throw err;
    }
  };

  const state = (x) => view().getInt32(x, true);
  // the result of call x, which is over
  const finish = (x, name, returns) => {
    const v = view(), how = v.getInt32(x, true), at = v.getUint32(x + 4, true), len = v.getInt32(x + 8, true);
    const out = new Uint8Array(memory.buffer, at, len).slice();
    under(() => wasm.limen_end(x));
    if (how === 2) {
      const nul = out.indexOf(0);
      throw new LimenPanic(decoder.decode(out.subarray(0, nul)), decoder.decode(out.subarray(nul + 1)));
    }
    try {
      return returns.read(new In(out));
    } catch (e) {
      throw e instanceof Mismatch ? new RangeError(`${name}: its result${e.path} is ${shown(e.got)}, not ${e.want}`) : e;
    }
  };
  const begin = (i, name, params, args) => {
    const out = new Out();
    params.forEach(([p, t, ...given], k) => {
      const v = args[k] === undefined && given.length > 0 ? given[0] : args[k];
      const cap = capabilities.get(t);
      try {
        if (cap === undefined) t.write(out, v);
        else if (v !== t) throw new Mismatch(`the program's root.${cap}`, v);
      } catch (e) {
        if (!(e instanceof Mismatch)) throw e;
        throw new (e.range ? RangeError : TypeError)(`${name}: ${p}${e.path} should be ${e.want}, not ${shown(e.got)}`);
      }
    });
    return under(() => {
      const at = wasm.limen_alloc(out.at || 1) >>> 0;
      new Uint8Array(memory.buffer, at, out.at).set(out.bytes.subarray(0, out.at));
      return wasm.limen_call(i, at, out.at) >>> 0;
    });
  };
  const blocked = () => new LimenPanic("all tasks are blocked (deadlock)");

  // the calls under way that return promises, by address
  const calls = new Map();
  let timer = null;
  const settle = () => {
    for (const [x, c] of calls) {
      if (state(x) === 0) continue;
      calls.delete(x);
      try { c.resolve(finish(x, c.name, c.returns)); } catch (e) { c.reject(e); }
    }
  };
  // runs the program's tasks for a while, and again when one can go on
  const pump = () => {
    clearTimeout(timer);
    timer = null;
    let wait;
    try { wait = under(() => wasm.limen_run(0, 10)); } catch { return; }
    settle();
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
      const x = begin(i, name, params, args);
      try {
        under(() => wasm.limen_run(x, 0));
        if (state(x) === 0) throw blocked();
        return finish(x, name, returns);
      } finally {
        if (calls.size > 0) { clearTimeout(timer); timer = setTimeout(pump, 0); }
        say();
      }
    },
    later: (i, name, params, returns) => async (...args) => {
      const x = begin(i, name, params, args);
      return new Promise((resolve, reject) => {
        calls.set(x, { resolve, reject, name, returns });
        pump();
      });
    },
    live: () => wasm.limen_live(),
  };
};
