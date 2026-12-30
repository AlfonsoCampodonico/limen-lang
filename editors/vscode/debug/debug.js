// F5 on a .lmn file: build it as `limen build --dev` does, and start it in
// lldb with the grants `limen run` would give it.
const vscode = require("vscode");
const { execFile } = require("child_process");
const crypto = require("crypto");
const fs = require("fs");
const path = require("path");
const adapter = require("./adapter");

const formatters = path.join(__dirname, "limen_lldb.py");

const run = (command, args, cwd) => new Promise((done) => {
  execFile(command, args, { cwd, maxBuffer: 1 << 26 }, (e, out, err) => done({ ok: !e, out, err: err || (e ? e.message : "") }));
});

// The user's setting, which a workspace cannot make.
function setting(name) {
  const set = vscode.workspace.getConfiguration("limen").inspect(name);
  return (set && (set.globalValue || set.defaultValue)) || "";
}

// lldb-dap: Debian and Ubuntu name it after its version, and the newest is
// taken; Apple's comes with the command line tools, off the PATH.
async function findDebugger() {
  const set = setting("debugger");
  if (set) return set;
  const dirs = (process.env.PATH || "").split(path.delimiter).filter((d) => path.isAbsolute(d));
  if (process.platform === "darwin") {
    const found = await run("/usr/bin/xcrun", ["-f", "lldb-dap"]);
    if (found.ok && found.out.trim()) return found.out.trim();
    dirs.push("/opt/homebrew/opt/llvm/bin");
  }
  let best = null;
  for (const dir of dirs) {
    let names = [];
    try { names = fs.readdirSync(dir); } catch (_) { continue; }
    for (const n of names) {
      const m = /^lldb-dap(?:-(\d+))?$/.exec(n);
      if (!m) continue;
      const version = m[1] ? Number(m[1]) : Infinity;
      if (!best || version > best.version) best = { version, path: path.join(dir, n) };
    }
  }
  return best && best.path;
}

function activate(context, output, findLimen) {
  const fail = async (message, ...buttons) => {
    const picked = await vscode.window.showErrorMessage(message, ...buttons);
    if (picked === "Show Output") output.show(true);
    return undefined; // no session, and no launch.json opened
  };

  const provider = {
    // F5 with no launch.json: the file in the editor
    resolveDebugConfiguration(_, config) {
      if (config.type || config.request || config.name) return config;
      const editor = vscode.window.activeTextEditor;
      if (editor?.document.languageId !== "limen") return undefined;
      return { type: "limen", request: "launch", name: "Debug Limen file", program: "${file}" };
    },

    async resolveDebugConfigurationWithSubstitutedVariables(folder, config) {
      if (!vscode.workspace.isTrusted) return fail("Limen: debugging runs the folder's program, so it needs a folder you trust.");
      if (!config.program) return fail("Limen: the launch configuration has no `program`, the .lmn file to debug.");
      const limen = findLimen();
      if (!limen) return fail("Limen: `limen` was not found. Put it on your PATH or set `limen.path` in your user settings.");
      const lldb = await findDebugger();
      if (!lldb) {
        const how = process.platform === "darwin" ? "Install Xcode's command line tools with `xcode-select --install`" : "Install LLDB (`sudo apt install lldb`)";
        return fail(`Limen: debugging needs lldb-dap, which was not found. ${how}, or set \`limen.debugger\` in your user settings.`);
      }
      const cwd = config.cwd || folder?.uri.fsPath || path.dirname(config.program);
      const file = path.resolve(cwd, config.program);
      const name = path.basename(file, ".lmn");
      const dir = path.join(context.globalStorageUri.fsPath, "debug", crypto.createHash("sha256").update(file).digest("hex").slice(0, 12));
      fs.mkdirSync(dir, { recursive: true });
      const exe = path.join(dir, name);
      const built = await vscode.window.withProgress({ location: vscode.ProgressLocation.Window, title: `Building ${name}.lmn` }, () => run(limen, ["build", "--dev", file, "-o", exe], cwd));
      if (!built.ok) {
        output.appendLine(built.err || built.out);
        return fail(`Limen: ${name}.lmn does not build.`, "Show Output");
      }
      // limen.toml's grants, as `limen run` adds them
      const caps = await run(limen, ["caps", file, "--json"], cwd);
      if (!caps.ok) {
        output.appendLine(caps.err || caps.out);
        return fail(`Limen: could not read the grants of ${name}.lmn.`, "Show Output");
      }
      const own = config.grants || [];
      const fromToml = JSON.parse(caps.out).grants || [];
      // one fs grant: the configuration's replaces limen.toml's
      const grants = [...fromToml.filter((g) => !(g.startsWith("fs=") && own.some((o) => o.startsWith("fs=")))), ...own];
      return {
        ...config,
        cwd,
        program: exe,
        args: [...grants.flatMap((g) => ["--grant", g]), "--", ...(config.args || [])],
        env: Object.entries({ ...process.env, ...config.env }).map(([k, v]) => `${k}=${v}`),
        initCommands: adapter.init(formatters),
        preRunCommands: adapter.beforeRun,
        lldb,
      };
    },
  };

  const factory = {
    createDebugAdapterDescriptor(session) {
      const messages = new vscode.EventEmitter();
      const ended = (why) => {
        if (why) output.appendLine(why);
        messages.fire({ type: "event", event: "terminated", seq: 0 });
      };
      const child = adapter.start(session.configuration.lldb, (m) => messages.fire(m), ended);
      return new vscode.DebugAdapterInlineImplementation({
        onDidSendMessage: messages.event,
        handleMessage: (m) => child.send(m),
        dispose: () => { child.stop(); messages.dispose(); },
      });
    },
  };

  // the file of the button, or the one in the editor
  const target = (uri) => uri || vscode.window.activeTextEditor?.document.uri;
  context.subscriptions.push(
    vscode.debug.registerDebugConfigurationProvider("limen", provider),
    vscode.debug.registerDebugAdapterDescriptorFactory("limen", factory),
    vscode.commands.registerCommand("limen.debug", async (uri) => {
      const file = target(uri);
      if (!file) return;
      await vscode.debug.startDebugging(vscode.workspace.getWorkspaceFolder(file), { type: "limen", request: "launch", name: `Debug ${path.basename(file.fsPath)}`, program: file.fsPath });
    }),
    vscode.commands.registerCommand("limen.run", async (uri) => {
      const file = target(uri);
      const limen = findLimen();
      if (!file) return;
      if (!vscode.workspace.isTrusted) return fail("Limen: running the folder's program needs a folder you trust.");
      if (!limen) return fail("Limen: `limen` was not found. Put it on your PATH or set `limen.path` in your user settings.");
      await vscode.workspace.saveAll(false);
      const folder = vscode.workspace.getWorkspaceFolder(file);
      // a task has no shell between, which a file's name could speak to
      const task = new vscode.Task({ type: "process" }, folder || vscode.TaskScope.Global, `run ${path.basename(file.fsPath)}`, "limen", new vscode.ProcessExecution(limen, ["run", file.fsPath], { cwd: folder?.uri.fsPath || path.dirname(file.fsPath) }));
      task.presentationOptions = { clear: true, focus: false };
      await vscode.tasks.executeTask(task);
    })
  );
}

module.exports = { activate, setting };
