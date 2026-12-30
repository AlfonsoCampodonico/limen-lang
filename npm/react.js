// React hooks for a client that a Limen program wrote.
import { useCallback, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { LOADING, store } from "./live.js";

export function hooks(api) {
  const reads = store(api);

  function useRead(name, ...args) {
    const key = reads.key(name, args);
    // the arguments are in the key, so the first ones of a key are its own
    const watch = useCallback((changed) => reads.watch(key, name, args, changed), [key]);
    const state = useSyncExternalStore(watch, () => reads.state(key), () => LOADING);
    const reload = useCallback(() => reads.reload(key), [key]);
    return useMemo(() => ({ ...state, reload }), [state, reload]);
  }

  function useWrite(name, { refresh } = {}) {
    const [state, set] = useState({ pending: false, error: undefined });
    const last = useRef(0);
    const names = refresh && JSON.stringify(refresh);
    const run = useCallback((...args) => {
      const mine = ++last.current;
      // of two writes under way, the later one is what shows
      return reads.write(name, args, names && JSON.parse(names), (now) => mine === last.current && set(now));
    }, [name, names]);
    return useMemo(() => ({ ...state, run }), [state, run]);
  }

  return { useRead, useWrite, refresh: (...names) => reads.refresh(names.length ? names : undefined) };
}
