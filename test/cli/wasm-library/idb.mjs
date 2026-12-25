// An IndexedDB as small as one can be: requests answered in order, and a
// transaction that does all it was asked or none.
export const databases = new Map();
const later = (f) => setImmediate(f);
export const room = { full: false };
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
      put: (v, k) => { v = structuredClone(v); return ask(() => { if (room.full) return this.abort(new Error("QuotaExceededError")); this.changes.push(() => this.data.set(key(k), v)); }); },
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
