import { execFile } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { defineConfig } from "vite";

// Writes src/api.ts again when a .lmn file is saved, so that the page and the
// editor know the API as it is now. A file that does not compile changes nothing.
const client = {
  name: "client",
  apply: "serve",
  configureServer(server) {
    const file = join(import.meta.dirname, "src/api.ts");
    const api = resolve(import.meta.dirname, "..");
    let running, again;
    const update = () => {
      if (running) { again = true; return; }
      running = execFile("limen", ["run", "main.lmn", "--", "client"], { cwd: api }, (error, text, why) => {
        running = undefined;
        if (again) { again = false; update(); return; }
        if (error) server.config.logger.error(why || error.message);
        else if (text !== readFileSync(file, "utf8")) writeFileSync(file, text);
      });
    };
    server.watcher.add(api);
    server.watcher.on("all", (_, changed) => { if (changed.endsWith(".lmn")) update(); });
    update();
  },
};

export default defineConfig({
  plugins: [client],
  // `limen run` serves what `npm run build` leaves there
  build: { outDir: "../page", emptyOutDir: true },
  // `npm run dev` serves the page, and asks the program for the API
  server: { proxy: { "/api": "http://127.0.0.1:8080" } },
});
