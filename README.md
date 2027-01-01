# comlink

comlink is a language server for Zig: definitions, references, renames, completion, hover,
formatting and diagnostics, in any editor that speaks the Language Server Protocol. It asks a
package's own build which modules there are and what the compiler made of its types, so a name is
followed through both, and it shows the findings of the linter
[glint](https://github.com/pedronaugusto/glint) while you work. It is one program, `comlink`, on
stdin and stdout. The design is in [docs/design.md](docs/design.md).

It answers today:
- `textDocument/definition`: the declaration a name, a member access, an enum literal, a
  struct literal's field or an `@import` names,
  through `std`, relative imports and the build's modules (`zig build --listen=-`, or `bay dev
  --listen=-` for a package bay develops);
- `textDocument/references`: every name, member access, enum literal and struct literal's field
  that names that declaration, in every file of the package as it is on disk at that moment,
  whatever the editor opened and wherever the session started. A place that spells the
  name where nothing says what it names carries `"unsure": true`: it may name another's. A
  package that cannot be read whole gets an error, never a part of the answer;
- `textDocument/documentSymbol` and `workspace/symbol`: what a document declares, as a tree, and
  the declarations of the package by a part of their name, or by `Container.name`;
- `textDocument/prepareCallHierarchy` with `callHierarchy/incomingCalls` and `outgoingCalls`: the
  functions and tests that call a function, and what it calls (`"unsure": true` as above);
- `textDocument/codeAction`: a glint finding's fix as a quick fix, while the document is the
  version the finding was made for;
- `textDocument/formatting`: the document as `zig fmt` writes it, byte for byte, by the
  renderer `zig fmt` runs, in-process; only the lines that differ are replaced. A document that
  does not parse is left as it is;
- `textDocument/rename` (and `prepareRename`): the declaration and every place `references`
  finds, across the project's files. A rename is refused, with why, where it could leave a use
  behind or write code Zig refuses: a declaration outside the project, a file spelling the name
  that does not parse, a name that would collide with or shadow another, and, for a container's
  member, a place spelling the name as a member that no type places (an `anytype` holder, or a
  literal that is an array's element);
- members of a value (`self.update`) through the type its source writes: a parameter's, a
  field's or a variable's container type, where no compile has typed it yet. Such an answer
  carries `"writtenType": true` beside its `uri` and `range` (an `anytype` or generic
  parameter writes no type, and gets no answer);
- `textDocument/hover`: the declaration's first line, the type of a value and its doc comment;
- `textDocument/completion`: a value's or type's members after `.`, an enum literal's tags, the
  declarations in scope, and the files and modules an `@import` string may name, each with its
  declaration's first line and doc comment (`"writtenType": true` as above);
- `textDocument/signatureHelp`: what the call at the cursor takes, and which parameter you are at,
  by the callee's name, its receiver's type, or the type a `.init(` is written for;
- `textDocument/semanticTokens/full` and `/range`: names coloured by what they name;
- `textDocument/inlayHint`: the types of values that write none, and the parameters arguments are for;
- `textDocument/typeDefinition`: the container a value is of;
- `textDocument/documentHighlight`: the places of the document that name what the cursor is on;
- `textDocument/foldingRange` and `textDocument/selectionRange`;
- in completion also builtins, keywords, primitive types, snippets, and a call with a place for each
  argument; and from its second letter on, a name another file of the package or one of its modules
  declares, written with its `@import`; hover and signature help of builtins from the installed Zig's language reference;
- `textDocument/codeAction` also for compile errors: an unused name discarded, a `var` never changed
  made a `const`, a missing `@import` added; and the imports sorted (`source.organizeImports`);
- several workspace folders, opened and closed as the editor says;
- each test with a command that runs it, alone, as the package's build does;
- an expression extracted into a constant, a constant inlined, where the program stays the same;
- a struct literal's missing fields and a `switch`'s missing cases filled in;
- compiled types, in any package with a `build.zig`, which declares nothing for it: comlink has
  the package's own build (`zig build`, or `bay dev`) compile its programs, libraries and tests as
  the session starts and after each save, installing and running none of them, and reads the types
  from what the compiler made, so a member reached through a generic instance is found. They are the
  types of an x86_64 Linux build, whatever machine you are on. A build with the step
  `compiled-roots`, which glint's `addCompiledRoots` declares, has the types of that step's objects.
  A file with unsaved edits reads the types its source writes until saved and built;
- diagnostics as you type: parse and AstGen errors, as `zig ast-check` reports them;
- the compiler's own errors in the file, of the compile that gives the types: each moves with its
  line and goes as the line is edited, and one the compiler reports in a dependency or in `std` is
  shown at the line of yours that led to it. On another machine than x86_64 Linux their source reads
  `zig (x86_64-linux)`, the one they were compiled for;
- glint's findings when typing pauses, held to the package's `glint.json` and what its
  `build.zig.zon` ships: an error where the gate fails, a warning where it reports. What is wrong
  in either file is shown on that file;
- `$/cancelRequest`: a query is cancelled at its next cancellation point and answered
  RequestCancelled; an edit cancels the queries asked before it (ContentModified), whose
  positions it moved.

## Install

Requires Zig 0.17.1. Build `comlink` into a directory on your `PATH`, here `~/.local/bin`:

```sh
git clone https://github.com/pedronaugusto/comlink
cd comlink
zig build --release=safe --prefix ~/.local
```

[bay](https://github.com/pedronaugusto/bay) does the same in one command, and
`bay install --update comlink` brings it up to date:

```sh
bay install git+https://github.com/pedronaugusto/comlink
```

It runs on no 32-bit targets.

## Editors

Each editor only starts `comlink`, installed as above. [editors/README.md](editors/README.md) has
the configuration for each, and which were checked against comlink:

- **VS Code:** the extension in [editors/vscode](editors/vscode), which bundles no server.
- **Neovim** (0.11+, or nvim-lspconfig), **Helix**, **Zed** and **Emacs** (eglot): a few lines of
  configuration.
- **Claude Code:** the plugin in the gusto-plugins marketplace,
  `claude plugin install comlink@gusto-plugins`. Claude Code hands the server only what its
  Edit and Write tools touch, so the plugin also runs comlink's hooks (`hooks/hooks.json`):
  - `comlink hook session-start`: in a Zig tree (a `build.zig` in the session's directory, above
    it, or up to two directories below), the session is told how to load the deferred LSP tool
    and how diagnostics reach it, and the session's watcher starts.
  - `comlink hook bash`, after each Bash command: the `.zig` files the command changed (sed,
    perl, a script, git), found by the session's watcher (`comlink watch`, one per session,
    ending with it), are checked as the server checks an open file, and their parse and AstGen
    errors come back as the Edit diagnostics do. The watcher looks at each `.zig` file it holds
    when asked, so an edit is found at once whatever the system's file events are doing; those
    events tell it only of new files. A session that moves to another Zig tree has that one
    watched from its first command there. Nothing changed, nothing is said; a watcher that is
    missing, a tree not watched yet, or one past its 32768 files, is said in one line. At most 64
    files a command.
  - `comlink hook edit`, after Edit, MultiEdit and Write: the watcher forgets the file they
    wrote, which the server checks, and nothing else that changed.

  The watcher runs on macOS and Linux (lookout: FSEvents, inotify); on Windows only those
  edits are checked. It and the hooks meet at a socket in `$XDG_RUNTIME_DIR/comlink`, else in
  `~/.cache/comlink`, which only the user enters.

## Testing

`bay test` runs the unit tests, the dispatcher's schedules under shakedown's simulated `Io`,
the index's property and the fuzzed request path, then replays the transcripts in
`test/transcripts` against the built program over pipes. `bay ci` is the ci tier on the
machine at hand: preflight's source checks and glint's rules, then the tests; the hosted gate
(`.github/workflows/ci.yml`, made by `bay generate`) runs them on Linux, macOS and Windows.
[docs/design.md](docs/design.md#tests) says what each covers.

## Licence

MIT. See [LICENSE](LICENSE).
