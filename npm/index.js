// Where the compiler is, and what it needs around it.
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { delimiter, dirname, join } from "node:path";
import { zig } from "./zig.js";

const require = createRequire(import.meta.url);

/** The path of the `limen` command: $LIMEN, or the one npm installed for this machine. */
export function limen() {
  if (process.env.LIMEN) return process.env.LIMEN;
  const name = `limen-lang-${process.platform}-${process.arch}`;
  try {
    return join(dirname(require.resolve(`${name}/package.json`)), "bin", "limen");
  } catch {
    throw new Error(`limen-lang has no compiler for ${process.platform} on ${process.arch}, or npm left out its optional dependency ${name}. Set LIMEN to the path of a limen of your own.`);
  }
}

const onPath = (name) => (process.env.PATH ?? "").split(delimiter).some((d) => d !== "" && existsSync(join(d, name)));

/** The environment to run `limen` in. For WebAssembly it needs Zig, fetched the first time when there is none, and Binaryen's wasm-opt. */
export async function environment({ wasm = false, say = console.error } = {}) {
  const dirs = [];
  if (wasm) {
    if (!onPath("wasm-opt")) dirs.push(dirname(require.resolve("binaryen/bin/wasm-opt")));
    if (!process.env.LIMEN_TARGET_CC && !onPath("zig")) dirs.push(await zig(say));
  }
  return { ...process.env, PATH: [process.env.PATH, ...dirs].filter(Boolean).join(delimiter) };
}
