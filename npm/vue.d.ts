import type { ComputedRef, MaybeRefOrGetter } from "vue";
import type { Api, Args, Data, Reads, WriteOptions, Writes, Written } from "./live.js";
export type { Written, WriteOptions } from "./live.js";

export interface Read<T> {
  /** The last answer that went well, also while it loads again. */
  data: ComputedRef<T | undefined>;
  /** Why the last try failed: an `ApiError` of the client when the server refused. */
  error: ComputedRef<Error | undefined>;
  loading: ComputedRef<boolean>;
  reload: () => Promise<void>;
}

export interface Write<P extends unknown[], T> {
  /** Calls the method. It never throws: the answer says how it went, and so does `error`. */
  run: (...args: P) => Promise<Written<T>>;
  pending: ComputedRef<boolean>;
  error: ComputedRef<Error | undefined>;
}

/** Arguments that may each be a ref or a getter: a change of one loads again. */
export type Live<P extends unknown[]> = { [K in keyof P]: MaybeRefOrGetter<P[K]> };

export interface Composables<A extends Api> {
  /** What a method that reads gives, loaded in the component's setup and when an argument changes. */
  useRead<N extends Reads<A>>(name: N, ...args: Live<Args<A, N>>): Read<Data<A, N>>;
  /** A method that changes something, to call from an event. */
  useWrite<N extends Writes<A>>(name: N, options?: WriteOptions<A>): Write<Args<A, N>, Data<A, N>>;
  /** Loads again what the page shows: the reads named, or every one. */
  refresh(...names: Reads<A>[]): Promise<void>;
}

/** The composables of a client, made once: `export const { useRead, useWrite } = composables(client())`. */
export function composables<A extends Api>(api: A): Composables<A>;
