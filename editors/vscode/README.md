# comlink for VS Code

Zig language support from [comlink](https://github.com/pedronaugusto/comlink): diagnostics as
you type and glint's findings, definition, references, hover with compiled types, completion,
rename, formatting as `zig fmt` writes it, and glint's fixes as quick fixes.

This extension only starts the `comlink` program. It bundles, downloads and builds nothing.
Install comlink with bay first, which puts it in `~/.local/bin`:

```
bay install git+ssh://git@github.com/pedronaugusto/comlink
```

## Settings

- `comlink.path`: the comlink program. Empty (the default): `comlink` on `PATH`.
- `comlink.zig`: the Zig whose standard library comlink reads (`--zig`). Empty: `zig` on `PATH`.
- `comlink.bay`: the bay that names a package's modules and builds its compiled roots (`--bay`). Empty: `bay` on `PATH`.

A change to any of them restarts the server, as does the command
**comlink: Restart the language server**.

If you also have the Zig extension (`ziglang.vscode-zig`) installed, turn off its own language
server (`zig.zls.enabled`: `off`) so the two do not answer the same requests.

## Licence

MIT.
