// Makes the packages to publish, from a release's archives:
//
//   node npm/pack.mjs dist-release [OUT]
//
// The first directory holds limen-V-linux-amd64.tar.gz, limen-V-linux-arm64.tar.gz
// and limen-V-macos-arm64.tar.gz, all of version V. OUT (dist-npm) gets a
// directory for each package: one for each platform, with its `limen`, and
// limen-lang, which has npm install the one that fits. Publish that one last.
import { execFileSync } from "node:child_process";
import { chmodSync, copyFileSync, cpSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const [from, out = "dist-npm"] = process.argv.slice(2);
if (!from) throw new Error("usage: node npm/pack.mjs ARCHIVES [OUT]");
const PLATFORMS = [["linux-amd64", "linux", "x64"], ["linux-arm64", "linux", "arm64"], ["macos-arm64", "darwin", "arm64"]];

const archives = readdirSync(from).map((name) => [name, /^limen-(\d+\.\d+\.\d+)-([a-z]+-[a-z0-9]+)\.tar\.gz$/.exec(name)]).filter(([, m]) => m);
const versions = new Set(archives.map(([, m]) => m[1]));
if (versions.size !== 1) throw new Error(`${from} has the archives of ${versions.size} versions, not of one`);
const [version] = versions;
const main = JSON.parse(readFileSync(join(here, "package.json"), "utf8"));
const { homepage, repository, license, files } = main;

rmSync(out, { recursive: true, force: true });
const optionalDependencies = {};
for (const [name, os, cpu] of PLATFORMS) {
  const archive = archives.find(([, m]) => m[2] === name);
  if (!archive) throw new Error(`${from} has no limen-${version}-${name}.tar.gz`);
  const pkg = `limen-lang-${os}-${cpu}`;
  const dir = join(out, pkg);
  mkdirSync(join(dir, "bin"), { recursive: true });
  const top = `limen-${version}`;
  execFileSync("tar", ["-xzf", join(from, archive[0]), "-C", dir, "--strip-components=1", `${top}/bin/limen`, `${top}/LICENSE-APACHE`, `${top}/LICENSE-MIT`]);
  chmodSync(join(dir, "bin", "limen"), 0o755);
  write(dir, { name: pkg, version, description: `The Limen compiler for ${os} on ${cpu}: install limen-lang, which picks it`, homepage, repository, license, os: [os], cpu: [cpu], ...(os === "linux" ? { libc: ["glibc"] } : {}), files: ["bin/limen"], preferUnplugged: true });
  optionalDependencies[pkg] = version;
}

const dir = join(out, main.name);
mkdirSync(dir);
for (const f of files) cpSync(join(here, f), join(dir, f));
copyFileSync(join(here, "README.md"), join(dir, "README.md"));
for (const l of ["LICENSE-APACHE", "LICENSE-MIT"]) copyFileSync(join(here, "..", l), join(dir, l));
write(dir, { ...main, version, optionalDependencies });
console.log(Object.keys(optionalDependencies).concat(main.name).map((p) => `npm publish ${join(out, p)}`).join("\n"));

function write(dir, pkg) {
  writeFileSync(join(dir, "package.json"), `${JSON.stringify(pkg, null, 2)}\n`);
}
