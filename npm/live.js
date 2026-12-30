// What limen-lang/react and limen-lang/vue share: the reads of a page, each
// asked for once however many components show it, and again after a write.

/** What a read holds before its first answer. */
export const LOADING = { data: undefined, error: undefined, loading: true };

/** The reads of `api`, a client that a Limen program wrote (`api.typescript`). */
export function store(api) {
  if (!api.$reads) throw new Error("limen-lang: this client does not say which of its methods read; have a Limen after 0.9.30 write it again");
  const kept = new Map();

  const set = (read, state) => {
    read.state = state;
    for (const changed of [...read.watchers]) changed();
  };

  // never rejects: what went wrong is in the state
  const load = async (read) => {
    read.stop?.abort();
    const stop = (read.stop = new AbortController());
    if (!read.state.loading) set(read, { ...read.state, loading: true });
    const at = api.$reads[read.name];
    const init = read.args[at];
    const signal = init?.signal ? AbortSignal.any([init.signal, stop.signal]) : stop.signal;
    let state;
    try {
      const args = Array.from({ length: at }, (_, i) => read.args[i]);
      state = { data: await api[read.name](...args, { ...init, signal }), error: undefined, loading: false };
    } catch (error) {
      // what was read before is still there to show
      state = { data: read.state.data, error, loading: false };
    }
    // a later load has taken its place, or nobody watches any more
    if (read.stop === stop) set(read, state);
  };

  return {
    /** Tells reads apart: by the method and what it is given, without fetch's own options. */
    key: (name, args) => JSON.stringify([name, ...Array.from({ length: api.$reads[name] }, (_, i) => args[i])]),

    state: (key) => kept.get(key)?.state ?? LOADING,

    /** Calls `changed` at each new state of a read, which starts with its first watcher and ends with its last. */
    watch(key, name, args, changed) {
      let read = kept.get(key);
      if (!read) {
        read = { name, args, state: LOADING, watchers: new Set(), stop: undefined };
        kept.set(key, read);
        load(read);
      }
      // a function of its own, so that one watcher may be there twice
      const mine = () => changed();
      read.watchers.add(mine);
      return () => {
        read.watchers.delete(mine);
        // not at once: a component that is put back right away finds it here
        setTimeout(() => {
          if (read.watchers.size > 0 || kept.get(key) !== read) return;
          kept.delete(key);
          const { stop } = read;
          read.stop = undefined;
          stop.abort();
        });
      };
    },

    reload: (key) => {
      const read = kept.get(key);
      return read ? load(read) : Promise.resolve();
    },

    /** Loads again what the page shows: the reads named, or every one. */
    refresh: (names) => Promise.all([...kept.values()].filter((r) => !names || names.includes(r.name)).map(load)).then(() => {}),

    /** Calls a method that writes, then refreshes. `report` is told what to show; the answer says how it went. */
    async write(name, args, names, report) {
      report({ pending: true, error: undefined });
      try {
        const data = await api[name](...args);
        void this.refresh(names);
        report({ pending: false, error: undefined });
        return { ok: true, data };
      } catch (error) {
        report({ pending: false, error });
        return { ok: false, error };
      }
    },
  };
}
