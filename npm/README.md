# limen-lang

The [Limen](https://limen-lang.org) compiler from npm, and a Vite plugin that lets JavaScript and TypeScript import a Limen file, and React and Vue helpers for an API written in Limen.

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

## Call an API written in Limen

A Limen program with typed routes writes its own TypeScript client (`api.typescript`, see `api` in [the specification](https://github.com/AlfonsoCampodonico/limen-lang/blob/main/SPEC.md); `limen new DIR --app` makes a project with one). The plugin keeps the client up to date:

```js
export default defineConfig({ plugins: [limen({ api: "../main.lmn" })] });
```

Each time you save a `.lmn` file, it runs `limen run main.lmn -- client` and writes what that prints to `src/api.ts`, so your editor shows at once what in the page no longer fits. When the program does not compile, the error shows over the page and the file stays as it was. `vite build` writes the file before it builds. For another command or file, use `api: { main, args, to }`.

### React

```tsx
import { hooks } from "limen-lang/react";
import { client } from "./api";

export const { useRead, useWrite } = hooks(client());

function Todos() {
  const { data, error, loading } = useRead("list");
  const add = useWrite("add");
  return <>
    <button disabled={add.pending} onClick={() => add.run({ title: "tea" })}>Add tea</button>
    {add.error && <p>{add.error.message}</p>}
    <ul>{data?.map((todo) => <li key={todo.id}>{todo.title}</li>)}</ul>
  </>;
}
```

### Vue

```vue
<script setup lang="ts">
import { composables } from "limen-lang/vue";
import { client } from "./api";

const { useRead, useWrite } = composables(client());
const props = defineProps<{ id: number }>();
const { data, error, loading } = useRead("todo", () => props.id);
const { run, pending } = useWrite("change");
</script>
```

- `useRead(method, ...arguments)` takes the methods that read, and loads again when an argument changes. In Vue an argument may be a ref or a getter. Components that read the same thing share one request.
- `useWrite(method)` takes the others. `run` never throws: it gives `{ ok: true, data }` or `{ ok: false, error }`. After a write that went well, everything the page shows loads again; `useWrite("add", { refresh: ["list"] })` says which reads do.
- While something loads again, `data` is still the last answer. `reload()` loads one read again, and `refresh()` all of them.
- What nobody shows any more is forgotten, and its request stopped. Nothing is loaded while a page is rendered on a server.
- They need React 18 or Vue 3.3, and a client written by a Limen newer than 0.9.30.

`LIMEN=/path/to/limen` uses a compiler of your own.
