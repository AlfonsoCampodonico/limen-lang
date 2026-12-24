// The plugin's hooks as Vite calls them, on a compiler: LIMEN=PATH node --test npm/test
// It needs `zig` and `wasm-opt` on PATH.
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { after, test } from "node:test";
import limen from "../vite.js";

const root = mkdtempSync(join(tmpdir(), "limen-vite-"));
after(() => rmSync(root, { recursive: true, force: true }));
const file = join(root, "cart.lmn");
const context = { addWatchFile() {}, error(why) { throw new Error(why); } };

function plugin(command) {
  const p = limen();
  p.configResolved({ root, cacheDir: join(root, "cache"), command, logger: { info() {} } });
  return p;
}

for (const command of ["serve", "build"]) {
  test(`an import of a .lmn file is its library (${command})`, async () => {
    writeFileSync(file, "@export\nfn double(n: Int) -> Int { n * 2 }\n");
    const { code } = await plugin(command).load.call(context, file);
    const [, url] = /^import wasm from ("[^\n]*");\n/.exec(code);
    const wasm = JSON.parse(url);
    assert(wasm.endsWith("cart.wasm?url"));
    // what Vite makes of a `?url` import, here a file: address
    const js = join(root, `${command}.mjs`);
    writeFileSync(js, code.replace(/^[^\n]*\n/, `const wasm = ${JSON.stringify(pathToFileURL(wasm.replace("?url", "")).href)};\n`));
    const cart = await (await import(pathToFileURL(js).href)).load();
    assert.equal(cart.double(21), 42);
    assert(readFileSync(join(root, "cart.d.lmn.ts"), "utf8").includes("double"));
  });
}

test("what does not compile says why", async () => {
  writeFileSync(file, "@export\nfn double(n: Int) -> Int { m }\n");
  await assert.rejects(async () => plugin("serve").load.call(context, file), /unknown name `m`/);
  writeFileSync(file, "fn double(n: Int) -> Int { n }\nfn main() {}\n");
  await assert.rejects(async () => plugin("serve").load.call(context, file), /@export/);
});

test("other files are left to Vite", async () => {
  assert.equal(await plugin("serve").load.call(context, join(root, "a.ts")), undefined);
  assert.equal(await plugin("serve").load.call(context, `${file}?raw`), undefined);
});
