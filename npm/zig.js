// Zig, the C compiler of `limen build --target wasi-wasm32`: the wheel that
// PyPI has for this machine, checked against its hash here and kept under
// the user's cache.
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, normalize } from "node:path";
import { inflateRawSync } from "node:zlib";

const VERSION = "0.17.1";
const WHEELS = {
  "linux-x64": ["59/e3/2a34676370a11c36b7cd04ffb2439c1089c0530cf4b01408c77cf7f8d9c3/ziglang-0.17.1-py3-none-manylinux_2_12_x86_64.manylinux2010_x86_64.musllinux_1_1_x86_64.whl", "ea6cc5d87b033cf0aedfbc8f9549a908cae6c50ac31f1698188fa48a74524b54"],
  "linux-arm64": ["91/72/bb7c4f098ba3e535fa2ebefd9f26327ba63fb0672562959255cb5dd37aff/ziglang-0.17.1-py3-none-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl", "b7c5f02fccd40f89b999ee16a1f5ddced56e6182370f8affe494bcf8a28cf07e"],
  "darwin-arm64": ["ea/e1/4a9a97324fcf2d292c14a2e0121ea0df86c01d0c307ea24fa35aebaccd15/ziglang-0.17.1-py3-none-macosx_13_0_arm64.whl", "09953b6af7f64168b915180a42774f520f92d86ef6331b28e33915c7e1f0bb23"],
};

let fetching;

/** The directory of a `zig` command, fetched when it is not there yet. */
export function zig(say) {
  return (fetching ??= find(say).catch((e) => { fetching = undefined; throw e; }));
}

async function find(say) {
  const cache = process.env.XDG_CACHE_HOME || join(homedir(), ".cache");
  const home = join(cache, "limen", `npm-zig-${VERSION}`);
  const dir = join(home, "ziglang");
  if (existsSync(join(dir, "zig"))) return dir;
  const wheel = WHEELS[`${process.platform}-${process.arch}`];
  if (!wheel) throw new Error(`WebAssembly needs Zig ${VERSION}: put \`zig\` on PATH`);
  say(`fetching Zig ${VERSION}, which builds WebAssembly (once, into ${home})`);
  const [path, hash] = wheel;
  const got = await fetch(`https://files.pythonhosted.org/packages/${path}`);
  if (!got.ok) throw new Error(`Zig ${VERSION} did not download: HTTP ${got.status}; or put a \`zig\` on PATH`);
  const bytes = Buffer.from(await got.arrayBuffer());
  if (createHash("sha256").update(bytes).digest("hex") !== hash) throw new Error(`the download of Zig ${VERSION} is not the file expected`);
  // under another name first, so that a stop half way leaves nothing that looks whole
  mkdirSync(dirname(home), { recursive: true });
  const part = mkdtempSync(`${home}.`);
  try {
    unzip(bytes, part);
    chmodSync(join(part, "ziglang", "zig"), 0o755);
    try {
      renameSync(part, home);
    } catch (e) {
      if (!existsSync(join(dir, "zig"))) throw e; // another process was first
    }
  } finally {
    rmSync(part, { recursive: true, force: true });
  }
  return dir;
}

function unzip(b, to) {
  const end = b.lastIndexOf(Buffer.from("PK\x05\x06"));
  let at = b.readUInt32LE(end + 16);
  for (let n = b.readUInt16LE(end + 10); n > 0; n--) {
    const method = b.readUInt16LE(at + 10);
    const size = b.readUInt32LE(at + 20);
    const nameLen = b.readUInt16LE(at + 28);
    const local = b.readUInt32LE(at + 42);
    const name = b.toString("utf8", at + 46, at + 46 + nameLen);
    at += 46 + nameLen + b.readUInt16LE(at + 30) + b.readUInt16LE(at + 32);
    if (name.endsWith("/")) continue;
    const from = local + 30 + b.readUInt16LE(local + 26) + b.readUInt16LE(local + 28);
    const packed = b.subarray(from, from + size);
    const path = join(to, normalize(name));
    if (!path.startsWith(join(to, "/"))) throw new Error(`a strange name in Zig's archive: ${name}`);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, method === 0 ? packed : inflateRawSync(packed));
  }
}
