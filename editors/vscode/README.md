# Limen for VS Code

A local extension, not published to the marketplace.

- **Highlighting** for `.lmn` files and for ```` ```limen ```` blocks in Markdown. Capability types (`Net`, `Fs`, `Clock` and the rest) get their own scope, `support.type.capability.limen`, so authority entering a function stands out.
- **The language server** (`limen lsp`): errors as you type, hover, go to definition, references, rename, completion, parameter hints while you type a call, quick fixes and semantic highlighting. The warnings of `limen lint` (L0001 to L0005) appear when a file is opened or saved, each with its quick fix; they go away while the file has changes that are not saved.
- Comment toggling, bracket matching, auto-closing quotes and indentation.

## Install

```sh
editors/vscode/install.sh
```

It installs the npm dependencies, runs the grammar test, packages `limen.vsix` and installs it with `code --install-extension`. Run it again after changing the extension, then reload the VS Code window.

## Finding `limen`

The extension runs the first of:

1. the `limen.path` setting, from your user settings only (a workspace's `.vscode/settings.json` cannot set it);
2. `limen` on the PATH;
3. in a folder you have trusted (VS Code's Workspace Trust), `_build/limen` in that folder itself (not a folder above it, and not through a symlink leading out of it): this repository, after `sh bootstrap/build.sh`.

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

## Changing the grammar

Edit `tools/build-grammar.py`, not the JSON, then:

```sh
python3 tools/build-grammar.py && npm test
```

The test tokenizes a sample with VS Code's own TextMate engine and checks each kind of token's scope, then checks that every program in `examples/`, `bench/` and `src/std/` ends outside any string.
