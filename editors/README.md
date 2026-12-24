# comlink in editors

comlink is one program, `comlink`, speaking the Language Server Protocol on stdin and stdout.
Every editor below only starts it: install it with bay first, which puts it in `~/.local/bin`:

```
bay install git+ssh://git@github.com/pedronaugusto/comlink
```

It takes two options, both optional: `--zig <PROGRAM>`, the Zig whose standard library it reads
(default `zig` on `PATH`), and `--bay <PROGRAM>`, the bay that names a package's modules and builds
its compiled roots (default `bay`). The workspace root is the editor's: the directory holding `build.zig` or
`build.zig.zon`.

Checked here means started against comlink on 12-06 (macOS, comlink main b4eec22), the configuration
below as written, a Zig document opened and answered. The others are written from each editor's
documentation and not yet checked.

## VS Code: checked (1.148)

The extension in [vscode/](vscode/) starts `comlink` and nothing else. It bundles no server.
Build it with `npx @vscode/vsce package` in that directory and install the `.vsix`
(`code --install-extension comlink-0.2.0.vsix`). Settings `comlink.path`, `comlink.zig` and
`comlink.bay` name the programs; see [vscode/README.md](vscode/README.md). With the Zig
extension installed too, set `zig.zls.enabled` to `off`.

## Neovim: checked (0.12, native and nvim-lspconfig)

Neovim 0.11 and later, in `init.lua`:

```lua
vim.lsp.config('comlink', {
  cmd = { 'comlink' },
  filetypes = { 'zig', 'zon' },
  root_markers = { 'build.zig', 'build.zig.zon', '.git' },
})
vim.lsp.enable('comlink')
```

With nvim-lspconfig's `setup` (its older interface, before Neovim's own `vim.lsp.config`):

```lua
local configs = require('lspconfig.configs')
if not configs.comlink then
  configs.comlink = {
    default_config = {
      cmd = { 'comlink' },
      filetypes = { 'zig', 'zon' },
      root_dir = require('lspconfig.util').root_pattern('build.zig', 'build.zig.zon', '.git'),
    },
  }
end
require('lspconfig').comlink.setup({})
```

Drop `zls` from any `vim.lsp.enable` or `lspconfig` setup of yours, so the two do not both answer.

## Helix: not checked here

In `~/.config/helix/languages.toml`:

```toml
[language-server.comlink]
command = "comlink"

[[language]]
name = "zig"
language-servers = ["comlink"]
```

## Zed: not checked here

Zed runs language servers its extensions register. With the Zig extension installed, point its
server at `comlink` in `settings.json`:

```json
{
  "lsp": {
    "zls": {
      "binary": { "path": "/Users/you/.local/bin/comlink", "arguments": [] }
    }
  }
}
```

## Emacs (eglot): not checked here

```elisp
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs '((zig-mode zig-ts-mode) . ("comlink"))))
```

Then `M-x eglot` in a Zig buffer, or `(add-hook 'zig-mode-hook #'eglot-ensure)`.

## Claude Code

The plugin is listed in the gusto-plugins marketplace: `claude plugin install comlink@gusto-plugins`.
Its `.lsp.json` runs `comlink` for `.zig` and `.zon` files.
