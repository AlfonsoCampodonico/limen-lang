# limen-lang

The [Limen](https://limen-lang.org) compiler from npm, and a Vite plugin that lets JavaScript and TypeScript import a Limen file.

```sh
npm install --save-dev limen-lang
npx limen --version
```

It has a compiler for Linux (x64 and arm64, with glibc) and for macOS on Apple silicon.

## Import Limen in a page

```js
// vite.config.js
import { defineConfig } from "vite";
import limen from "limen-lang/vite";

export default defineConfig({ plugins: [limen()] });
```

```
// src/cart.lmn
struct Item { name: Str, price: Float }

@export
fn total(items: List[Item]) -> Float {
    items.fold(0.0, |sum, i| sum + i.price)
}
```

```ts
import { load } from "./cart.lmn";

const cart = await load();
cart.total([{ name: "tea", price: 3.5 }]); // 3.5
```

- Each function with `@export` becomes one of the module, and runs as WebAssembly. A change to a `.lmn` file builds it again and reloads the page, and an error of the compiler shows over the page.
- **TypeScript**: the plugin writes the types beside the file, as `cart.d.lmn.ts`. Set `"allowArbitraryExtensions": true` in `tsconfig.json`, and commit these files if `tsc` runs without Vite before it. `limen({ types: false })` writes none.
- **Zig** compiles the WebAssembly. The first build fetches it (100 MB, from PyPI, checked against a hash) into `~/.cache/limen`, unless there is a `zig` on `PATH`.
- For a server's side of it, typed routes and a TypeScript client of them, see `api` in [the specification](https://github.com/AlfonsoCampodonico/limen-lang/blob/main/SPEC.md).

`LIMEN=/path/to/limen` uses a compiler of your own.
