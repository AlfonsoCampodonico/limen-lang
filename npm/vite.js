// `import { load } from "./cart.lmn"`: the file is built as a WebAssembly
// library (`limen build --target wasi-wasm32`), again when a .lmn file
// changes, and the import is the module that build writes.
//
// `limen({ api: "../main.lmn" })`: the page's client of an API (`api.typescript`)
// is written again when a .lmn file of the API changes.
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { mkdir, rm } from "node:fs/promises";
import { basename, dirname, join, relative, resolve, sep } from "node:path";
import { environment, limen as command } from "./index.js";

const write = (path, text) => {
  if (!existsSync(path) || readFileSync(path, "utf8") !== text) writeFileSync(path, text);
};

export default function limen({ types = true, api } = {}) {
  let config, env, server;
  const { main, args = ["client"], to = "src/api.ts" } = typeof api === "string" ? { main: api } : (api ?? {});

  // the client, as the API's program prints it; kept as it is when that fails
  const client = async () => {
    const file = resolve(config.root, main);
    const text = await new Promise((done, fail) => {
      execFile(command(), ["run", file, "--", ...args], { cwd: dirname(file), maxBuffer: 1 << 26 }, (e, out, err) => (e ? fail(new Error((err || out || e.message).trim())) : done(out)));
    });
    if (!text.trim()) throw new Error(`\`limen run ${main} -- ${args.join(" ")}\` printed no client`);
    write(resolve(config.root, to), text);
  };

  // one at a time; what changes meanwhile has it written once more after
  let writing, again, failed;
  const update = () => {
    again = true;
    writing ??= (async () => {
      while (again) {
        again = false;
        try {
          await client();
          // takes the error off the page, also when the client is the same
          if (failed) server.ws.send({ type: "update", updates: [] });
          failed = false;
        } catch (e) {
          failed = true;
          config.logger.error(e.message);
          server.ws.send({ type: "error", err: { message: e.message, stack: "", plugin: "limen" } });
        }
      }
      writing = undefined;
    })();
    return writing;
  };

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
    async buildStart() {
      if (main && config.command === "build") await client();
    },
    configureServer(s) {
      server = s;
      if (!main) return;
      const dir = dirname(resolve(config.root, main));
      server.watcher.add(dir);
      server.watcher.on("all", (_, file) => {
        if (file.startsWith(dir + sep) && (file.endsWith(".lmn") || basename(file) === "limen.toml")) update();
      });
      update();
    },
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
      const imported = [...server.moduleGraph.idToModuleMap.values()].filter((m) => m.file?.endsWith(".lmn"));
      // an API's own files are not in the page
      if (imported.length === 0) return;
      for (const m of imported) server.moduleGraph.invalidateModule(m);
      server.ws.send({ type: "full-reload" });
      return [];
    },
  };
}
