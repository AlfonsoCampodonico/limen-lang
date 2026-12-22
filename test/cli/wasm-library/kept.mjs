// Pages that keep files, on an IndexedDB as small as one can be: requests
// answered in order, and a transaction that does all it was asked or none.
const databases = new Map();
const later = (f) => setImmediate(f);
let full = false;
class Transaction {
  constructor(data) {
    this.data = data; this.changes = []; this.left = 0; this.over = false; this.error = null;
    later(() => this.end());
  }
  objectStore() {
    const ask = (f) => {
      if (this.over) throw new Error("TransactionInactiveError");
      const r = {};
      this.left++;
      later(() => { if (this.over) return; r.result = f(); r.onsuccess?.(); this.left--; later(() => this.end()); });
      return r;
    };
    const key = JSON.stringify;
    return {
      get: (k) => ask(() => structuredClone(this.data.get(key(k)))),
      put: (v, k) => { v = structuredClone(v); return ask(() => { if (full) return this.abort(new Error("QuotaExceededError")); this.changes.push(() => this.data.set(key(k), v)); }); },
      delete: ([[id, from], [, to]]) => ask(() => { this.changes.push(() => { for (const k of [...this.data.keys()]) { const [i, n] = JSON.parse(k); if (i === id && n >= (from ?? 0) && n <= to) this.data.delete(k); } }); }),
    };
  }
  end() {
    if (this.over || this.left > 0) return;
    this.over = true;
    for (const f of this.changes) f();
    this.oncomplete?.();
  }
  abort(error = null) { this.over = true; this.error = error; later(() => this.onabort?.()); }
}
globalThis.IDBKeyRange = { bound: (a, b) => [a, b] };
globalThis.indexedDB = {
  open(name) {
    const r = {};
    later(() => {
      const fresh = !databases.has(name);
      if (fresh) databases.set(name, new Map());
      r.result = { createObjectStore() {}, transaction: () => new Transaction(databases.get(name)), close() {} };
      if (fresh) r.onupgradeneeded?.();
      r.onsuccess();
    });
    return r;
  },
};
// Web Locks, or none
const held = new Map();
const locks = { request: (name, f) => { const r = (held.get(name) ?? Promise.resolve()).then(f); held.set(name, r.catch(() => {})); return r; } };
Object.defineProperty(globalThis, "navigator", { value: { locks }, configurable: true });

let wasm;
const instantiate = WebAssembly.instantiate;
WebAssembly.instantiate = async (...a) => {
  const i = await instantiate(...a);
  if (i.exports?.limen_live) wasm = i.exports;
  return i;
};
const { load } = await import("./kept.js");
const say = (what, x) => console.log(`${what}: ${typeof x === "string" ? x : JSON.stringify(x)}`);
const fails = async (what, f) => { try { say(what, await f()); } catch (e) { say(what, `${e.name}: ${e.message}`); } };
const page = async (options) => { const app = await load(undefined, options); return { app, fs: app.root.fs, clock: app.root.clock }; };
const count = async ({ app, fs }) => (await app.all(fs)).value.length;

let a = await page();
const alive = wasm.limen_live();
for (const l of await a.app.files(a.fs)) say("files", l);
say("add", await a.app.add(a.fs, ["one", "it's two"]));
say("side by side", (await Promise.all(["x", "y", "z"].map((t) => a.app.add(a.fs, [t])))).at(-1));
say("left alive", wasm.limen_live() - alive);
say("kept as", [...databases.keys()].join());

// the next visit
a = await page();
say("again", await a.app.all(a.fs));
say("another name", await count(await page({ files: "other" })));

// two pages
const b = await page();
say("two pages", await Promise.all([a, b].map(async (p) => { for (let i = 0; i < 10; i++) await p.app.add(p.fs, ["p"]); return count(p); })));

// one that closes in the middle of a transaction
const c = await page();
let inside;
const middle = new Promise((ok) => { inside = ok; });
c.app.slowly(c.fs, c.clock, 30, "lost ".repeat(100), () => { inside(); return new Promise(() => {}); });
await middle;
const [name] = databases.keys();
say("in the middle", JSON.parse(JSON.stringify(databases.get(name).get('"tree"').files.map((f) => f.path))).filter((p) => p.startsWith("notes")).join());
held.clear();
const d = await page();
say("after it", [await count(d), await d.app.check(d.fs)]);
say("a failed one", [await d.app.slowly(d.fs, d.clock, 1, "no", () => false), await count(d)]);

let meanwhile;
await d.app.slowly(d.fs, d.clock, 1, "no", async () => { meanwhile = await d.app.add(d.fs, ["x"]); return false; });
say("in another's transaction", meanwhile);

// what does not fit is not kept, and is once it does
full = true;
await fails("full", () => d.app.put(d.fs, "big", 100000));
full = false;
say("then not", await d.app.sizes(d.fs, ["big"]));
say("larger and smaller", [await d.app.put(d.fs, "big", 300000), await d.app.put(d.fs, "big", 40000)]);
say("blocks", [...databases.get(name).keys()].length);
const e = await page();
say("read back", await e.app.sizes(e.fs, ["big", "none"]));

// without Web Locks, a page finds that another came between
Object.defineProperty(globalThis, "navigator", { value: {}, configurable: true });
const f = await page(), g = await page();
await f.app.sizes(f.fs, []);
await fails("the other", () => f.app.slowly(f.fs, f.clock, 1, "mine", async () => {
  await fails("one", () => g.app.add(g.fs, ["theirs"]).then((r) => r.ok));
  return true;
}));
say("whole", [await f.app.check(f.fs), await g.app.check(g.fs)]);

// nothing to keep them in
delete globalThis.indexedDB;
const h = await page();
say("in memory", [await h.app.add(h.fs, ["a"]), await h.app.add(h.fs, ["b"])]);
process.exit(0);
