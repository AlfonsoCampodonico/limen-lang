// `import { load } from "./cart.lmn"`: the file is built as a WebAssembly
// library (`limen build --target wasi-wasm32`), again when a .lmn file
// changes, and the import is the module that build writes.
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { mkdir, rm } from "node:fs/promises";
import { basename, dirname, join, relative } from "node:path";
import { environment, limen as command } from "./index.js";

const write = (path, text) => {
  if (!existsSync(path) || readFileSync(path, "utf8") !== text) writeFileSync(path, text);
};

export default function limen({ types = true } = {}) {
  let config, env;

  const build = async (file) => {
    env ??= environment({ wasm: true, say: (line) => config.logger.info(line) });
    const name = basename(file, ".lmn");
    const place = createHash("sha256").update(relative(config.root, file)).digest("hex").slice(0, 12);
    const dir = join(config.cacheDir, "limen", config.command === "serve" ? "dev" : "build", place);
    await mkdir(dir, { recursive: true });
    // a file that lost its last @export leaves no loader, nor its old one
    await rm(join(dir, `${name}.js`), { force: true });
    const args = ["build", "--target", "wasi-wasm32", ...(config.command === "serve" ? ["--dev"] : []), file, "-o", join(dir, `${name}.wasm`)];
    const ran = await env.catch((e) => { env = undefined; throw e; });
    await new Promise((done, fail) => {
      execFile(command(), args, { env: ran, cwd: dirname(file), maxBuffer: 1 << 26 }, (e, out, err) => (e ? fail(new Error((err || out || e.message).trim())) : done()));
    });
    if (!existsSync(join(dir, `${name}.js`))) throw new Error(`${relative(config.root, file)} has no \`@export\` function for JavaScript to call`);
    if (types) write(join(dirname(file), `${name}.d.lmn.ts`), readFileSync(join(dir, `${name}.d.ts`), "utf8"));
    return join(dir, `${name}.js`);
  };

  return {
    name: "limen",
    enforce: "pre",
    configResolved(c) { config = c; },
    async load(id) {
      const [file, query] = id.split("?");
      if (!file.endsWith(".lmn") || query) return;
      try {
        const js = await build(file);
        // the time makes the browser fetch a new build, not the one it has
        const stamp = config.command === "serve" ? `?t=${Date.now()}` : "";
        const code = readFileSync(js, "utf8");
        const wasm = `${basename(file, ".lmn")}.wasm`;
        const at = `new URL("${wasm}", import.meta.url)`;
        if (!code.includes(at)) throw new Error(`this limen writes another ${wasm} loader than the plugin knows; update both`);
        const path = join(dirname(js), wasm);
        return { code: `import wasm from ${JSON.stringify(`${path}?url`)};\n${code.replace(at, `new URL(wasm + ${JSON.stringify(stamp)}, import.meta.url)`)}`, map: { mappings: "" } };
      } catch (e) {
        this.addWatchFile(file);
        this.error(e.message);
      }
    },
    // any .lmn file may be a module of any other: build what is imported
    // again (what did not change is quick) and load the page anew
    async handleHotUpdate({ file, server }) {
      if (!file.endsWith(".lmn")) return;
      for (const m of [...server.moduleGraph.idToModuleMap.values()]) {
        if (m.file?.endsWith(".lmn")) server.moduleGraph.invalidateModule(m);
      }
      server.ws.send({ type: "full-reload" });
      return [];
    },
  };
}
