# comlink

A language server for Zig, built on the family's packages: glint parses and binds, gantry reads
the build, strand speaks JSON, reactor carries the I/O, aegis lays out every table. One binary,
`comlink`, speaks the Language Server Protocol on stdin and stdout. The design is in
[docs/design.md](docs/design.md).

It answers today:
- `textDocument/definition`: the declaration a name, a member access or an `@import` names,
  through `std`, relative imports and the build's modules (`zig build --listen=-`);
- `textDocument/references`: every name and member access that binds to that declaration;
- diagnostics as you type: parse and AstGen errors, as `zig ast-check` reports them.

## Install

`comlink` goes onto your `PATH` with bay, which fetches it over SSH and builds it (ReleaseSafe)
into `~/.local/bin`:

```
bay install git+ssh://git@github.com/pedronaugusto/comlink
```

## Editors

- **Claude Code:** this repository is a plugin marketplace. Add it over SSH and install the plugin:
  `claude plugin marketplace add git@github.com:pedronaugusto/comlink.git && claude plugin install comlink@comlink`.
  The plugin (`.lsp.json`) runs `comlink` for `.zig` and `.zon` files.
- **Neovim (0.11+):** `vim.lsp.config('comlink', { cmd = { 'comlink' }, filetypes = { 'zig', 'zon' }, root_markers = { 'build.zig' } })`
  and `vim.lsp.enable('comlink')`.
