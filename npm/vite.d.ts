import type { Plugin } from "vite";

export interface LimenOptions {
  /** Write `NAME.d.lmn.ts` beside each imported `NAME.lmn`, for TypeScript (with `allowArbitraryExtensions` in tsconfig.json); true without it. */
  types?: boolean;
}

/** Lets a page import a Limen file: `import { load } from "./cart.lmn"`. */
export default function limen(options?: LimenOptions): Plugin;
