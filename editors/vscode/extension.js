// Starts `limen lsp` for .lmn files. Highlighting needs none of this: it
// comes from the grammar in syntaxes/. debug/ has the debugger.
const vscode = require("vscode");
const fs = require("fs");
const path = require("path");
const { LanguageClient } = require("vscode-languageclient/node");
const debug = require("./debug/debug");

let client;
let output;

// The `limen` to run: the user setting, else `limen` on the PATH, else (in a
// trusted folder only) the build in an open folder, which is this repository
// while working on Limen itself. A workspace can never choose the executable:
// opening a folder must not run a program that folder supplies.
function findLimen() {
  const userPath = debug.setting("path");
  if (userPath) return userPath;
  const dirs = (process.env.PATH || "").split(path.delimiter);
  for (const d of dirs) {
    if (!path.isAbsolute(d)) continue; // a relative PATH entry would resolve inside the workspace
    const p = path.join(d, "limen");
    if (fs.existsSync(p)) return p;
  }
  if (!vscode.workspace.isTrusted) return null;
  // only the trusted folder itself: not its parents, which were never
  // trusted, and not through a symlink that leads out of it
  for (const folder of vscode.workspace.workspaceFolders || []) {
    if (folder.uri.scheme !== "file") continue;
    try {
      const root = fs.realpathSync(folder.uri.fsPath);
      const p = fs.realpathSync(path.join(root, "_build", "limen"));
      if (p.startsWith(root + path.sep) && fs.statSync(p).isFile()) return p;
    } catch (_) {
      // no build in this folder
    }
  }
  return null;
}

async function start() {
  if (!vscode.workspace.getConfiguration("limen").get("languageServer.enabled")) return;
  const command = findLimen();
  if (!command) {
    vscode.window.showWarningMessage(
      vscode.workspace.isTrusted
        ? "Limen: `limen` was not found, so there are no errors, hover or rename (highlighting still works). Put it on your PATH or set `limen.path` in your user settings."
        : "Limen: `limen` was not found on your PATH or in your user settings, and this folder is not trusted, so its own build is not used. Highlighting still works."
    );
    return;
  }
  output.appendLine(`starting ${command} lsp`);
  client = new LanguageClient(
    "limen",
    "Limen",
    { command, args: ["lsp"] },
    { documentSelector: [{ scheme: "file", language: "limen" }], outputChannel: output }
  );
  try {
    await client.start();
  } catch (e) {
    client = undefined;
    vscode.window.showErrorMessage(`Limen: could not start \`${command} lsp\`: ${e.message}`);
  }
}

async function stop() {
  if (client) {
    const c = client;
    client = undefined;
    await c.stop();
  }
}

async function activate(context) {
  output = vscode.window.createOutputChannel("Limen");
  context.subscriptions.push(
    output,
    vscode.commands.registerCommand("limen.restartLanguageServer", async () => {
      await stop();
      await start();
    }),
    vscode.workspace.onDidGrantWorkspaceTrust(async () => {
      if (!client) await start();
    }),
    vscode.workspace.onDidChangeConfiguration(async (e) => {
      if (e.affectsConfiguration("limen.path") || e.affectsConfiguration("limen.languageServer")) {
        await stop();
        await start();
      }
    })
  );
  debug.activate(context, output, findLimen);
  await start();
}

function deactivate() {
  return stop();
}

module.exports = { activate, deactivate };
