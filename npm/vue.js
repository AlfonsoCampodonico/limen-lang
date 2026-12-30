// Vue composables for a client that a Limen program wrote.
import { computed, onScopeDispose, shallowRef, toValue, watch } from "vue";
import { LOADING, store } from "./live.js";

export function composables(api) {
  const reads = store(api);

  function useRead(name, ...args) {
    const state = shallowRef(LOADING);
    const key = () => reads.key(name, args.map(toValue));
    // a page made on a server loads nothing there
    if (typeof document !== "undefined") {
      let stop;
      watch(key, (k) => {
        const before = stop;
        const show = () => { state.value = reads.state(k); };
        stop = reads.watch(k, name, args.map(toValue), show);
        before?.();
        show();
      }, { immediate: true });
      onScopeDispose(() => stop());
    }
    return {
      data: computed(() => state.value.data),
      error: computed(() => state.value.error),
      loading: computed(() => state.value.loading),
      reload: () => reads.reload(key()),
    };
  }

  function useWrite(name, { refresh } = {}) {
    const state = shallowRef({ pending: false, error: undefined });
    let last = 0;
    return {
      pending: computed(() => state.value.pending),
      error: computed(() => state.value.error),
      run: (...args) => {
        const mine = ++last;
        // of two writes under way, the later one is what shows
        return reads.write(name, args, refresh, (now) => { if (mine === last) state.value = now; });
      },
    };
  }

  return { useRead, useWrite, refresh: (...names) => reads.refresh(names.length ? names : undefined) };
}
