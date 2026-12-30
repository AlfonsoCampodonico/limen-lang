import type { Api, Args, Data, Reads, WriteOptions, Writes, Written } from "./live.js";
export type { Written, WriteOptions } from "./live.js";

export interface Read<T> {
  /** The last answer that went well, also while it loads again. */
  data: T | undefined;
  /** Why the last try failed: an `ApiError` of the client when the server refused. */
  error: Error | undefined;
  loading: boolean;
  reload: () => Promise<void>;
}

export interface Write<P extends unknown[], T> {
  /** Calls the method. It never throws: the answer says how it went, and so does `error`. */
  run: (...args: P) => Promise<Written<T>>;
  pending: boolean;
  error: Error | undefined;
}

export interface Hooks<A extends Api> {
  /** What a method that reads gives, loaded when the component appears and when an argument changes. */
  useRead<N extends Reads<A>>(name: N, ...args: Args<A, N>): Read<Data<A, N>>;
  /** A method that changes something, to call from an event. */
  useWrite<N extends Writes<A>>(name: N, options?: WriteOptions<A>): Write<Args<A, N>, Data<A, N>>;
  /** Loads again what the page shows: the reads named, or every one. */
  refresh(...names: Reads<A>[]): Promise<void>;
}

/** The hooks of a client, made once: `export const { useRead, useWrite } = hooks(client())`. */
export function hooks<A extends Api>(api: A): Hooks<A>;
