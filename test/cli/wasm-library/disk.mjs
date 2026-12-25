// Workers that keep files on the browser's disk (the option `disk`), on an
// origin private file system as small as one can be: a file open once at a
// time, and what was not flushed lost when the power goes.
import { databases } from "./idb.mjs";

const files = new Map(), open = new Set();
let most = Infinity, writes = 0, stop = Infinity;
const refused = (name) => Object.assign(new Error(name), { name });
class Handle {
  constructor(file) { this.file = file; file.open = true; open.add(this); }
  // the power goes at the `stop`th write
  write(b, { at }) {
    if (++writes >= stop) throw refused("the power went");
    const { file } = this, end = at + b.length;
    if (end > file.bytes.length && [...files.values()].reduce((n, f) => n + f.bytes.length, 0) - file.bytes.length + end > most) throw refused("QuotaExceededError");
    if (end > file.bytes.length) { const more = new Uint8Array(end); more.set(file.bytes); file.bytes = more; }
    file.bytes.set(b, at);
    return b.length;
  }
  read(b, { at }) { const some = this.file.bytes.subarray(at, at + b.length); b.set(some); return some.length; }
  truncate(n) {
    if (++writes >= stop) throw refused("the power went");
    const old = this.file.bytes;
    this.file.bytes = new Uint8Array(n);
    this.file.bytes.set(old.subarray(0, n));
  }
  getSize() { return this.file.bytes.length; }
  flush() { if (writes < stop) this.file.safe = this.file.bytes.slice(); }
  close() { this.file.open = false; open.delete(this); }
}
const folder = {
  async *keys() { yield* [...files.keys()]; },
  async getFileHandle(name) {
    if (!files.has(name)) files.set(name, { bytes: new Uint8Array(0), safe: new Uint8Array(0), open: false });
    const file = files.get(name);
    return { async createSyncAccessHandle() { if (file.open) throw refused(writes % 2 ? "NoModificationAllowedError" : "InvalidStateError"); return new Handle(file); } };
  },
  async removeEntry(name) { files.delete(name); },
};
let folders = new Set();
const storage = { getDirectory: async () => ({ getDirectoryHandle: async (name) => { folders.add(name); return folder; } }) };
// Web Locks, which say who waits
const waiting = new Map();
const locks = {
  request(name, f) {
    const q = waiting.get(name) ?? waiting.set(name, []).get(name);
    return new Promise((ok, no) => {
      const run = () => Promise.resolve(f()).then(ok, no).finally(() => { q.shift(); q[0]?.(); });
      q.push(run);
      if (q.length === 1) run();
    });
  },
  query: async () => ({ pending: [...waiting].flatMap(([name, q]) => q.slice(1).map(() => ({ name }))) }),
};
Object.defineProperty(globalThis, "navigator", { value: { locks, storage }, configurable: true });
// every page of before is gone, and what it had not flushed
const cut = () => {
  for (const h of open) h.close();
  for (const f of files.values()) f.bytes = f.safe.slice();
  waiting.clear();
  writes = 0; stop = Infinity;
};

const { load } = await import("./kept.js");
const say = (what, x) => console.log(`${what}: ${typeof x === "string" ? x : JSON.stringify(x)}`);
const fails = async (what, f) => { try { say(what, await f()); } catch (e) { say(what, `${e.name}: ${e.message}`); } };
const page = async (options) => { const app = await load(undefined, { disk: true, stderr() {}, ...options }); return { app, fs: app.root.fs, clock: app.root.clock }; };
const count = async ({ app, fs }) => (await app.all(fs)).value.length;

await fails("on a page", () => page());
globalThis.FileSystemSyncAccessHandle = Handle;

// what the program kept before it had the option comes along, once
const before = await page({ disk: false });
await before.app.add(before.fs, ["from before"]);
await before.app.put(before.fs, "old", 70000);
let a = await page();
say("from before", [await a.app.all(a.fs), await a.app.sizes(a.fs, ["old"])]);
await before.app.add(before.fs, ["not seen"]);

for (const l of await a.app.files(a.fs)) say("files", l);
say("add", await a.app.add(a.fs, ["one", "it's two"]));
say("side by side", (await Promise.all(["x", "y", "z"].map((t) => a.app.add(a.fs, [t])))).at(-1));
say("kept in", [...folders].join());

// two workers, each letting the files go when the other asks
let b = await page();
say("two workers", await Promise.all([a, b].map(async (p) => { for (let i = 0; i < 10; i++) await p.app.add(p.fs, ["p"]); return count(p); })));

// the next visit, though the power went once the last call was over, and
// the browser still has a file open
cut();
const [slow] = files.values();
slow.open = true;
setTimeout(() => { slow.open = false; }, 150);
a = await page();
say("again", [await count(a), await a.app.check(a.fs), await a.app.sizes(a.fs, ["old", "none"])]);

// more files than are open and empty
say("many", (await Promise.all(Array.from({ length: 5 }, (_, i) => a.app.put(a.fs, `m${i}`, 10)))).every((r) => r.ok));
say("more", await a.app.puts(a.fs, 100));
cut();
a = await page();
say("all there", (await a.app.sizes(a.fs, Array.from({ length: 100 }, (_, i) => `n${i}`))).every((n) => n === 10));
say("removed", await a.app.removes(a.fs, 100));

// the power goes at each write of a transaction in turn: all of it is there
// at the next visit, or none
const were = await count(a);
let done = 0, none = 0, wrong = 0;
for (let at = 1; done < 3; at++) {
  cut();
  let p = await page();
  await count(p);
  writes = 0; stop = at;
  let kept = false;
  try { kept = (await p.app.add(p.fs, Array(40).fill("t".repeat(500)))).ok; } catch { /* it went */ }
  cut();
  p = await page();
  const n = await count(p), whole = (await p.app.check(p.fs)).value === "ok";
  if (whole && n === were + 40 * (done + 1)) done++;
  else if (whole && n === were + 40 * done && !kept) none++;
  else { wrong++; break; }
}
say("the power goes", [none > 10, done, wrong]);

// what does not fit
a = await page();
most = [...files.values()].reduce((n, f) => n + f.bytes.length, 0) + 50000;
say("full", await a.app.put(a.fs, "big", 1000000));
most = Infinity;
say("then", [await a.app.put(a.fs, "big", 1000000), await a.app.sizes(a.fs, ["big"]), await a.app.check(a.fs)]);
process.exit(0);
