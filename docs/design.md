# comlink's design

comlink is a language server for Zig. It answers an editor's requests through the
family's packages: glint parses, binds and lints, gantry knows the build and the imports,
strand reads and writes the protocol, reactor and conduit carry the I/O, aegis lays out
every table. One binary, `comlink`, speaks the Language Server Protocol (3.17) on stdin
and stdout. Every editor runs that same binary through a thin client with no logic of its
own.

## What v1 answers

| Request | Answer | Where it comes from |
|---|---|---|
| `textDocument/definition` | The declaration a name or a member access names | glint's binder (`glint.binding.definition`), with no compile |
| `textDocument/references` | Every name and member access that binds to that declaration | the reference index (below), checked by the binder |
| `textDocument/publishDiagnostics` | Parse and AstGen errors as you type, then glint's findings | `std.zig.Ast` and `std.zig.AstGen` in-process, then `glint.run` |
| `textDocument/hover` | The declaration's type from the last compile | `glint.Compiled` (the compiled root's DWARF) |
| `$/cancelRequest` | The request's task is cancelled | `std.Io` cancellation |

Completion, rename and live types come after v1. Live types (in "Next" below) rest on Zig's
incremental compilation.

## Data layout

Everything comlink keeps falls into three groups:
- what the editor sent (open documents);
- what the files say (their parses and the index built from them);
- what a compile established (types).

It is laid out with aegis's types, as if aegis's `.replaces` were already enforced: no
`std.HashMap`, `ArrayList` of owned pointers, `MemoryPool` or string-keyed maps.

- **Names** are interned once. The bytes go in one append-only byte region, and a `Name` is
  their `u32` offset (`aegis.handle.Offset`). One index from a name's hash to its `Name`
  dedupes them, keyed by offset, not by an owned string (visor's grapheme pool's shape).
  Paths, declaration names and module names are all `Name`s.
- **Files** are `FileId`s, from an `aegis.handle.SlotPool(FileRecord)`: generational, so a
  stale id from a cancelled request is caught, never reused unseen. A record holds:
  - the file's path `Name`;
  - its current generation;
  - whether an editor holds it open.
- **A generation** is one text of a file and everything derived from it, in one
  `aegis.Region`. The Region holds:
  - the source bytes;
  - glint's `File` (tokens, AST, ZIR) and `Model` (scopes, declarations, references),
    parsed with the Region as their allocator;
  - the file's index tables.

  An edit makes a new generation and frees the old one's Region whole, once no request still
  reads it (below). Nothing of a generation is freed piece by piece.
- **Index tables** are per generation, as `aegis.flat.Flat(T)` arrays:
  - `Decl`: the name, the token span, the kind and the scope.
  - `Ref`: the name, the token span, and the declaration it binds to lexically, if any.
  - `Import`: the spelling and the `FileId` it resolves to.
- **The reference index** maps a name to the places that spell it. It's an
  `aegis.handle.RunPool`, one run per `Name`, each entry a file and a reference in that
  file's table. A new generation rebuilds only its own entries. `references` reads the runs
  of the declaration's name and asks the binder to confirm each candidate. An unrelated name
  that happens to match never costs a binding.
- **Side tables** live off the `FileId`s as `aegis.handle.SecondaryMap`s:
  - each file's importers (the reverse import graph);
  - each file's last diagnostics, and the document version they were made for;
  - each file's resolved member bindings, each keyed on the generations of every file the
    binding read (below).
- **Open documents** are an `aegis.handle.DenseSlotMap(Document)`. A document holds its
  `FileId`, its version, and the position encoding agreed for the session.
- **Compiled types** are one `glint.Compiled` per compiled root, replaced whole when a newer
  compile lands.

## Incrementality

An edit re-parses one file. The binder is a set of queries over the parses, not a pass over
the project, so rebinding is lazy. A request binds what it asks about, through the files it
reaches. Nothing is cleared on an edit. A cached member binding records the generation of every file
it read, the re-export chain included (`pub const x = @import("c.zig").y` read through
`b.zig`). On use, those generations are checked against the current ones, and a binding that
read an old one is computed again. That is transitive by construction: an edit to `c.zig`
changes what `a.zig` sees through `b.zig`, and `a.zig`'s cached binding read `c.zig`'s
generation, so it is computed again. It costs a check per use instead of a walk of the
importers' closure on every edit.

Each query builds a `glint.Project` over the parses it needs. That is a view, not a re-parse:
building one from N parsed files costs N lookups. glint's `Project.Store` is how comlink hands
glint its parsed files. glint needs two changes for this (under "Changes in other packages"):
- a Store entry parsed into an allocator the caller gives (the generation's Region);
- an entry the caller removes once its generation is gone.

## Concurrency

comlink runs on reactor's evented `std.Io`, so every wait (stdin, a child process, a timer)
is the same kind of wait, and so is a cancel.

- **The reader task** reads messages from stdin through `aegis.input.Untrusted`. Each message
  is length-bounded and parsed by strand under limits. The reader hands each message to the
  dispatcher.
- **The dispatcher** applies document changes in order: `didOpen`, `didChange`, `didClose`
  and `didSave` mutate state, so they run on its task alone. It starts each request as an
  `Io` task, keyed by the request's id in a table, so `$/cancelRequest` cancels it.
- **Generations are read under an epoch.** A request takes the current epoch and reads the
  generations live at it. An edit publishes a new generation and retires the old one. A
  retired generation's Region is freed once every request that took an earlier epoch has
  ended or been cancelled. No request ever reads a freed byte, and no lock is held while a
  request runs.
- **Stale work is dropped.** A diagnostics pass is tied to the document version it ran
  for. It stops at its next cancellation point when a newer version arrives, and a result
  for an old version is never published.
- **Background work runs on idle.** The background indexer and glint's lint pass are `Io`
  tasks that yield to requests. The order is:
  1. the open file's module first;
  2. then the rest of the package;
  3. then the dependencies;
  4. then std.

  A request for something not yet indexed indexes what it needs first.

## The build and the imports

An `@import` spelling resolves in one of three ways:
- **a relative path** resolves against the importing file;
- **`std`** resolves to the Zig's own `lib/std`;
- **a module name** resolves through the build's module table.

The module table comes from the build itself, through the build protocol: `zig build
--listen=-` and its `std.Build.Configuration`, read once at startup and again when
`build.zig` or `build.zig.zon` changes. Under bay, `bay dev --listen=-` does the same.

Today preflight's `facts.zig` reads that configuration privately. One reader must serve both
preflight and comlink, and gantry owns build and import graphs, so the reader moves to gantry
(under "Changes in other packages"). gantry also gives comlink the import graph's edges, from
which the reverse import graph above is kept.

## Diagnostics

- **As you type:** the document's new generation is parsed by `std.zig.Ast` and lowered by
  `std.zig.AstGen`, through glint's `File`. Its parse errors and its ZIR's compile errors
  are the diagnostics `zig ast-check` would print. They are made in-process, with no child
  process per keystroke, and published for that version.
- **When typing pauses:** glint's rules run on the file's project (`glint.run`), held to the
  package's `glint.json`, and their findings join the diagnostics. Any change cancels that
  pass.

## Types (hover)

comlink compiles the open file's module root in the background, with Zig's self-hosted
x86_64 backend (`-fno-llvm -fno-lld`, target x86_64-linux), as preflight's lint does. The
compile runs as a child process through conduit, with a deadline, in a cache directory of its
own under the user's cache (`comlink/zig-cache`) held under a cap (1 GiB by default,
`--cache-cap`): past the cap it is cleared whole between compiles, never during one, so
comlink never grows a Zig cache without bound. glint reads the binary's
DWARF (`glint.Compiled.load`). Hover then names the type of the declaration under the cursor,
as the last compile established it. Code no compiled root holds says so ("not reached").

v1's types are as fresh as the last compile, which runs on save and on idle.

## The protocol

- **Framing and JSON:** the base protocol's framing (`Content-Length`) is comlink's, a few
  lines. Every message body is strand's. Requests and replies are typed Zig structs, read with
  `strand.json.parseLeaky` (unknown fields ignored, limits on) and written with
  `strand.json.write`. A request's `id` and a reply's `params` pass through as
  `strand.json.Raw`.
- **Positions** are counted in UTF-8 where the editor offers it (3.17's
  `positionEncodings`), else in UTF-16. They are converted at the edge.
- **Document sync** is incremental: change ranges apply to a new generation's buffer.
- **Lifecycle:**
  - before `initialize`, every request is refused (-32002);
  - after `shutdown`, every request but `exit` is refused;
  - `exit` ends the process with status 0 after a `shutdown`, else 1.
- **Logs** go through blackbox's `std.log` backend to the editor's log (`window/logMessage`)
  and to a file the user names. They never go to stdout, which belongs to the protocol.

## Each family package's part

| Package | Its part in comlink |
|---|---|
| aegis | Every table's layout (Region, Flat, SlotPool, DenseSlotMap, SecondaryMap, RunPool, Offset), input bounds (`input.Untrusted` at stdin and every file read), owned handles |
| glint | Parse and lowering (`File`), scopes and declarations (`Model`), the binder (`binding`), findings (`run`), compiled types (`Compiled`) |
| gantry | The build's modules (the configured-build reader) and the import graph |
| strand | Every JSON body, both ways |
| reactor | The evented `std.Io`: stdin, timers, cancellation |
| conduit | The background compile, as a child with a deadline |
| ensign | The command line (`comlink`, `comlink --log <file>`, `comlink --version`) |
| blackbox | Logs |
| shakedown | Simulated `Io` for the protocol tests, properties on the index, fuzzing the request path, the benchmarks |
| bay | Installs it (`bay install comlink`) and develops it |
| preflight | Its gate |
| almanac | Not used: comlink keeps no civil time |

## Where it runs

There is one binary, and a client per editor that only launches it:
- **Claude Code:** a plugin in the repo (`.lsp.json` and a marketplace entry).
- **VS Code:** an extension in `editors/vscode`. It is a launcher on
  `vscode-languageclient`, the JavaScript VS Code requires and nothing more. It is published
  to the Marketplace and Open VSX only on the owner's word.
- **Neovim, Helix and Zed:** configs documented in the README. A Zed extension is Rust/WASM,
  so it comes later, and only if wanted.

## Tests

- **The protocol driver:** the test runs the installed program over a pipe (conduit) and
  replays fixed transcripts: initialize, open, edit, definition, references, hover,
  diagnostics, cancel, shutdown. Each reply is compared byte for byte.
- **Properties on the index** (shakedown): any sequence of edits gives the same answers
  (definition, references, diagnostics) as a fresh index of the final texts. The cases
  include a re-export chain (`a` reads `b`'s `pub const x = @import("c.zig").y`, and `c` is
  the one edited).
- **Fuzzing the request path** (shakedown): arbitrary bytes into the reader, and arbitrary
  well-framed bodies into the dispatcher. No crash, every reply well-formed, and memory
  bounded.
- **The benchmark harness** (shakedown.bench) replays a transcript on relic and on Zig's std
  and records per-request latency (p50, p99) and peak memory. It's built now, and its numbers
  are measured in the benchmark phase on a quiet Mac.

## Changes in other packages

Each change lands in its own package, on its own branch, through its owner:
1. **glint:** `binding` is exported as the query surface, and `glint.Symbol` and
   `glint.Unknown` are removed (one name each: `binding.Decl`, `binding.Unknown`). Approved by
   main 12-03. The branch goes to glint-c.
2. **glint** (approved 12-03): `Project.Store` takes the caller's allocator per entry and lets the caller remove
   an entry. That way a generation's Region holds its parse, and an edit frees it whole.
3. **gantry, inside preflight 0.20.0's fold** (approved 12-03): the configured-build reader (modules, roots, import tables, from
   `std.Build.Configuration`) moves out of preflight's `facts.zig` into gantry. preflight then
   reads it from gantry, so one reader serves both.

## Next: live types

v1's types come from the last compile. Exact, live types, and with them exact completion,
come from Zig's incremental compilation:
- `zig build --watch -fincremental` keeps the compiler's state between edits and recompiles
  only what changed;
- comlink would hold such a compile of the open module and read its types after each update.

The design note for this, covering what the compiler exposes, how often, and how glint reads
it, comes after v1.
