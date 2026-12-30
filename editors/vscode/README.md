# Limen for VS Code

[Limen](https://limen-lang.org) is a compiled language where code can only do what it is handed: a function that opens a connection takes a `Net`, and one that reads a file takes an `Fs`. This extension has:

- **Errors as you type**, hover, go to definition, references, rename, completion, parameter hints and quick fixes, from the language server in `limen`. The warnings of `limen lint` appear when a file is opened or saved.
- **Debugging**: breakpoints, stepping, the call stack, and Limen's values as you would write them.
- **Highlighting** for `.lmn` files and for ```` ```limen ```` blocks in Markdown. Capability types (`Net`, `Fs`, `Clock` and the rest) have a scope of their own, so that authority entering a function stands out.
- Comment toggling, bracket matching, auto-closing quotes and indentation.

![A Limen program stopped at a breakpoint, with its variables](images/debug.png)

It needs `limen` for all but the highlighting: `curl -fsSL https://limen-lang.org/install | sh`, or [another way to install it](https://limen-lang.org).

## Debugging

Open a `.lmn` file with a `main` and press F5, or choose **Debug Limen File** on the button at the top right. It builds the program as `limen build --dev` does, and runs it with the grants of your `limen.toml`.

The debugger is LLDB's `lldb-dap`:

- **macOS**: it is in Xcode's command line tools, `xcode-select --install`.
- **Debian and Ubuntu**: `sudo apt install lldb`.
- **Elsewhere**: it is part of LLVM. `limen.debugger` in your user settings names one that is not on the PATH.

For arguments and more grants, add a `.vscode/launch.json`:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "type": "limen",
      "request": "launch",
      "name": "Debug the server",
      "program": "${workspaceFolder}/main.lmn",
      "args": ["--port", "8080"],
      "grants": ["listen=127.0.0.1:8080"],
      "env": { "LOG": "debug" }
    }
  ]
}
```

- It stops where the program **panics**, with the message. Turn that off with **Panics** under Breakpoints.
- Limen frees a value after its last use, so a variable that the rest of the function does not need shows `<freed or unset>`, or something that was put in its place.
- What is in a map shows with a Limen newer than 0.9.30. Before that you see how many entries it has.
- Watch and the Debug Console take a variable and its fields, `order.paid`, and LLDB's own commands after a `` ` ``. They do not run Limen code.
- The program can't read from the keyboard while it is debugged.

In a terminal, `command script import debug/limen_lldb.py` makes `lldb` show the same values.

## Finding `limen`

The extension runs the first of:

1. the `limen.path` setting, from your user settings only (a workspace's `.vscode/settings.json` cannot set it);
2. `limen` on the PATH;
3. in a folder you have trusted (VS Code's Workspace Trust), `_build/limen` in that folder itself (not a folder above it, and not through a symlink leading out of it): Limen's own repository, after `sh bootstrap/build.sh`.

So opening a folder you haven't trusted never runs a program that folder supplies. Highlighting works without any of them. Turn the language server off with `limen.languageServer.enabled`, and restart it with **Limen: Restart Language Server**.

## Coloring capabilities

Themes don't know the capability scope, so capabilities get the theme's color for built-in types. To give them their own, add this to your settings:

```json
"editor.tokenColorCustomizations": {
  "textMateRules": [
    { "scope": "support.type.capability.limen", "settings": { "foreground": "#E5A50A", "fontStyle": "bold" } }
  ]
}
```

With the language server running, semantic highlighting adds what the grammar cannot know: a module (`http` in `http.read_request`) is a `namespace`, a value (`c` in `c.write`) a `parameter` or `variable`, and anything whose type holds authority (a struct keeping a `Net`, a parameter of that struct's type, a field holding an `Fs`) has the `capability` modifier; the built-in capabilities are the `capability` token type. Without a theme rule they fall back to the TextMate scopes above. To color all authority alike:

```json
"editor.semanticTokenColorCustomizations": {
  "rules": {
    "capability": { "foreground": "#E5A50A", "fontStyle": "bold" },
    "*.capability": { "foreground": "#E5A50A" }
  }
}
```

## Building it

```sh
editors/vscode/install.sh
```

installs the extension from a clone of the repository: it needs Node and the `code` command. Run it again after a change, then reload the VS Code window. `npm run test:debug` debugs a program without VS Code; `LIMEN` and `LLDB_DAP` name the two commands it uses.

## Changing the grammar

In `editors/vscode` of [Limen's repository](https://github.com/AlfonsoCampodonico/limen-lang), edit `tools/build-grammar.py`, not the JSON, then:

```sh
python3 tools/build-grammar.py && npm test
```

The test tokenizes a sample with VS Code's own TextMate engine and checks each kind of token's scope, then checks that every program in `examples/`, `bench/` and `src/std/` ends outside any string.
