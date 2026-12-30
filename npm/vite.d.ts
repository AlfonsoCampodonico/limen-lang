import type { Plugin } from "vite";

export interface LimenOptions {
  /** Write `NAME.d.lmn.ts` beside each imported `NAME.lmn`, for TypeScript (with `allowArbitraryExtensions` in tsconfig.json); true without it. */
  types?: boolean;
  /**
   * The program of the page's API: `vite` writes the page's client of it (`api.typescript`) when it starts and
   * when a .lmn file beside the program or below changes, and `vite build` before it builds. A path is short for `{ main: path }`.
   */
  api?: string | {
    /** The program's file, from Vite's root: `"../main.lmn"`. */
    main: string;
    /** What the program is run with to print the client; `["client"]` without it. */
    args?: string[];
    /** The file to write, from Vite's root; `"src/api.ts"` without it. */
    to?: string;
  };
}

/** Lets a page import a Limen file: `import { load } from "./cart.lmn"`. */
export default function limen(options?: LimenOptions): Plugin;
