/** The path of the `limen` command: $LIMEN, or the one npm installed for this machine. */
export function limen(): string;
/** The environment to run `limen` in; `wasm` when it is to build WebAssembly, which needs Zig (fetched the first time when there is none) and wasm-opt. */
export function environment(options?: { wasm?: boolean; say?: (line: string) => void }): Promise<NodeJS.ProcessEnv>;
