#!/usr/bin/env node
import { spawn } from "node:child_process";
import { environment, limen } from "./index.js";

try {
  const args = process.argv.slice(2);
  const own = args.includes("--") ? args.slice(0, args.indexOf("--")) : args;
  const child = spawn(limen(), args, { stdio: "inherit", env: await environment({ wasm: own.includes("--target") }) });
  for (const s of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(s, () => child.kill(s));
  child.on("error", (e) => { console.error(`limen: ${e.message}`); process.exit(127); });
  child.on("exit", (code, signal) => {
    if (signal === null) process.exit(code);
    process.removeAllListeners(signal);
    process.kill(process.pid, signal);
  });
} catch (e) {
  console.error(`limen: ${e.message}`);
  process.exit(2);
}
