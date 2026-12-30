/** A client that a Limen program wrote (`api.typescript`). */
export interface Api {
  readonly $reads: Readonly<Record<string, number>>;
}

/** The names of the methods that only read. */
export type Reads<A extends Api> = keyof A["$reads"] & keyof A & string;

/** The names of the methods that change something. */
export type Writes<A extends Api> = Exclude<keyof A & string, Reads<A> | "$reads">;

/** What a method takes; the last one, `init`, is fetch's own. */
export type Args<A extends Api, N extends keyof A> = A[N] extends (...args: infer P) => Promise<unknown> ? P : never;

/** What a method gives. */
export type Data<A extends Api, N extends keyof A> = A[N] extends (...args: never[]) => Promise<infer T> ? T : never;

/** How a write went: `run` never throws. */
export type Written<T> = { ok: true; data: T } | { ok: false; error: Error };

export interface WriteOptions<A extends Api> {
  /** The reads to load again when the write went well: all that the page shows, unless it says which; none for `[]`. */
  refresh?: readonly Reads<A>[];
}
