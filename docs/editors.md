# Editors

`lyngl lsp` is a language server: it shows the errors of `lyngl check` while you type, and completes annotations and declarations. Any editor
that can start a language server can use it. `lyngl` must be on your `PATH`.

It checks the text in the editor, saved or not, with the rest of the app: names that aren't defined, syntax errors, components and
attributes that don't exist. That happens in the background, when a file is opened or saved and a moment after you stop typing. A
`.lyngl` file doesn't become Gleam code (the server runs it, and the browser gets JavaScript), so the Gleam compiler has nothing to add;
the Gleam files of the app get the Gleam language server.

## VS Code

The Lyn extension ([lyn-php, `editors/vscode`](https://github.com/lynjsx/lyn-php/tree/main/editors/vscode)) highlights the files of all Lyn
languages and starts their servers.

## Neovim

Neovim 0.11 or newer, in `init.lua`:

```lua
vim.filetype.add({ extension = { lyngl = 'lyngl', lgleam = 'lyngl' } })
vim.lsp.config('lyngl', { cmd = { 'lyngl', 'lsp' }, filetypes = { 'lyngl' }, root_markers = { 'lyn.json' } })
vim.lsp.enable('lyngl')
vim.treesitter.language.register('gleam', 'lyngl')
```

## Helix

In `~/.config/helix/languages.toml`:

```toml
[language-server.lyngl]
command = "lyngl"
args = ["lsp"]

[[language]]
name = "lyngl"
scope = "source.lyngl"
file-types = ["lyngl"]
roots = ["lyn.json"]
language-servers = ["lyngl"]
grammar = "gleam"
```

## Is it running?

```bash
printf 'Content-Length: 58\r\n\r\n{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | lyngl lsp
# {"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"lyngl","version":"0.3.4"},…
```
