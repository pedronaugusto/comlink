# comlink's design

comlink is a language server for Zig. It answers an editor's requests through the
family's packages: glint parses, binds and lints, gantry knows the build and the imports,
strand reads and writes the protocol, reactor and conduit carry the I/O, aegis lays out
every table. One binary, `comlink`, speaks the Language Server Protocol (3.17) on stdin
and stdout. Every editor runs that same binary through a thin client with no logic of its
own.

## What it answers

| Request | Answer | Where it comes from |
|---|---|---|
| `textDocument/definition` | The declaration a name or a member access names | glint's binder (`glint.binding.definition`), with no compile; a member of a value by `glint.Typed` (`.types = .compiled_or_written`): the compilation's type first, else the container type the source writes, marked `writtenType` |
| `textDocument/references` | Every name, member access, enum literal and struct literal's field that names that declaration, in the whole package (below); then, marked `unsure`, each place that spells the name where nothing says what it names | the reference index (below), checked by the binder, and a literal's member by its place's type (`glint.Typed.placeType`) |
| `textDocument/documentSymbol` | Each container's members and the tests, as a tree (as a list to an editor that takes no tree) | the document's `std.zig.Ast` alone (`src/outline.zig`) |
| `workspace/symbol` | The same for every file of the open documents' packages and the session root's, by a part of the name: equal names first, then those it starts, then the rest; `Container.name` asks for the container too | the same, file by file |
| `textDocument/prepareCallHierarchy`, `callHierarchy/incomingCalls`, `callHierarchy/outgoingCalls` | A function's calls, by the function or test they are written in, and the calls it makes, by what they name; a call no type establishes is given apart, marked `unsure` | `references`' places that are calls, and the binder over the function's own calls |
| `textDocument/rename` | The declaration and every place `references` finds, or a refusal saying why | the same, refused where a file spelling the name does not parse, the new name would collide with or shadow a declaration, or `references` marks a place `unsure` (below) |
| `textDocument/publishDiagnostics` | Parse and AstGen errors as you type, then glint's findings | `std.zig.Ast` and `std.zig.AstGen` in-process, then `glint.run` |
| `textDocument/hover` | The declaration's first line, the type the compiled roots give a value, its doc comment | `glint.Typed` over the package's compiled roots (`glint.Compiled`, the DWARF of the `compiled-roots` step's objects), reloaded after each build |
| `textDocument/completion` | A holder's members after `.`, an enum literal's tags, the declarations in scope, an `@import` string's files and modules | `glint.Typed` for a holder's type, glint's scopes for the rest, over the text completed at the cursor until it parses |
| `textDocument/formatting` | The document as `zig fmt` writes it | `std.zig.Ast.render` in-process |
| `textDocument/codeAction` | Each glint finding's fix as a quick fix | glint's fixes (`Report.Edit`, `glint.Fix`) |
| `$/cancelRequest` | The request's task is cancelled | `std.Io` cancellation |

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
  build completes, and taken by the workspace only while no query runs.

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
  and `didSave` mutate state, so they run on its task alone. It answers each query
  (definition, references, then hover and completion) from an `Io` task, kept with the
  request's id, so `$/cancelRequest` cancels it.
- **A query holds the workspace alone.** A query reads files from disk as it reaches them and
  grows the reference index, so it runs beside neither an edit nor another query: one query
  task runs at a time, the rest wait in the order they came. An edit, and a document opened, saved
  or closed, first cancels the running
  query and refuses the waiting ones with ContentModified (-32801), since their positions were
  counted in text the edit replaces. `$/cancelRequest` answers RequestCancelled (-32800); a
  query that finished first is answered as usual. A query stops at its next cancellation point:
  a file read, each file a view adds, each spot references binds. The build's modules, read
  while a query runs, are taken when it ends. A shutdown cancels what is still asked. This is
  rust-analyzer's rule (a write cancels the reads in flight). Snapshots read under an epoch, as
  gopls reads, would need the lazy reads, the names and the index made safe to share; that is
  measured against this rule if typing is ever seen waiting on a query.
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
--listen=-` and its `std.Build.Configuration`, read at startup and again after each save of the
root's `build.zig` or `build.zig.zon`. For a package bay develops it is `bay dev --listen=-`:
the development build names what only the tests import. Where that doesn't configure (no bay on
the machine), the modules are the ones `zig build` names. A file that is the root of several
modules, a library's and its tests', resolves names by the one that names the most.

gantry owns build and import graphs, so the configuration's reader is gantry's
(`gantry.zig_build`: `notification`, `load`, `modules`), one for preflight and comlink both.
gantry also gives comlink the import graph's edges (`gantry.imports`), from which the reverse
import graph above is kept.

## Diagnostics

- **As you type:** the document's new generation is parsed by `std.zig.Ast` and lowered by
  `std.zig.AstGen`, through glint's `File`. Its parse errors and its ZIR's compile errors
  are the diagnostics `zig ast-check` would print. They are made in-process, with no child
  process per keystroke, and published for that version.
- **When typing pauses:** glint's rules run on the file's project (`glint.run`), held to the
  package's policy, and their findings join the diagnostics. Any change cancels that pass.
  The policy is glint's own reading of `glint.json` and `build.zig.zon` (`glint.Policy`), the
  one the gate runs by, so the editor and the gate cannot differ over the level of a rule of
  glint's or of a package's `lint_rules`, or over which files are read. A finding that fails the
  gate is an error, another a warning, and a file that is its upstream's unchanged copy has none.
  What the policy refuses or notes is published on the file it is about. Two things of the gate's
  are not here: the rules a package compiles into its own linter (`Config.lint_rules`), so a
  `glint.json` that names one is refused in the editor alone, and the floor preflight's
  `"policy": "family"` puts under the levels.

## Types (hover)

comlink builds the package's compiled roots as the session starts and again after each save: `bay
dev` for a package whose manifest declares `.dev_dependencies` or `.tools`, `zig build` for another,
run for its `compiled-roots` step to its end, configured for x86_64 Linux
(`-Dtarget=x86_64-linux`, the target glint reads) with an install prefix and a local cache of its
own (`.zig-cache/comlink/compiled-roots`, `.zig-cache/comlink/cache`; a second session on the
project at the same time installs into `compiled-roots-1`, each held by a lock beside it,
`compiling.Prefix`). The step is
glint's (`glint.Compiled.step_name`), declared by glint's `addCompiledRoots` or by preflight's
gate, which lints by the same objects: each test, each exported module's API root, each program
and the build scripts, compiled by Zig's self-hosted backend. So the types the editor shows are
the ones the lint decides with, and generic code nothing instantiates is the only code without
them.

- **Builds.** A `didSave` asks for a build: the saves made while one runs ask for one build after
  it, however many they are (`compiling.Saved`, a queue of one). Each build configures from its
  cache, again where build.zig changed, and ends with its exit status; a failed one is logged
  with what it wrote, as is one cancelled. A build that fails and whose configuration has no
  `compiled-roots` step ends the builds (`--print-configuration-path`): the package's
  types are the ones its source writes. A file changed outside the editor is built at the next
  save.
- **Types.** After a build whose step succeeded, every installed root is read
  (`glint.Compiled.load`) and the set replaces the last. A failed build keeps the last set.
  Definition, references and hover read types from it first (`Typed.Types.compiled_or_written`).
- **Saved text only.** The build reads files from disk. A query whose project holds a document
  whose text is not its file's (edited, or opened so), or a file saved since the running build
  began or in a build that failed, reads no
  compiled type at all and falls back to written types: the compilation's lines are not that
  text's. Unsaved buffers are "Next".
- **The process.** Each build is a conduit child whose descendants end with it (`.contain`), its
  three streams piped (the server's own are the editor's). The one running ends with the session.

**Measured** (12-06, aarch64-macos host, warp with preflight 20bfc53's step: 36 roots, 1.1 GiB of
objects): with the build cache warm, a build took 0.8 s and reading the roots 1.4 s, and the
program held 1.8 GiB. Twelve locals of `inflate.zig` hovered each in 2 ms (the first 36 ms), every
one typed by the compilation (`usize`, `[]u8`, `Phase`). A saved edit to `inflate.zig` rebuilt in
22.5 s and read in 1.4 s: one file touches most roots, and each compiles whole.

**Not incremental.** `-fincremental` would make a save's build milliseconds (measured 12-03 on a
small program: 0.01 s per update), but Zig 0.17's incremental linker lays DWARF out apart: units
with zero-filled gaps between them, names through `.debug_str_offsets` (`strx`), addresses through
`.debug_addr`. glint's reader refuses it (`InvalidDebugInfo`), and `llvm-dwarfdump` warns at the
first gap. Reading that layout is glint's to add; then comlink passes `-fincremental`.

**The compiled roots' builds: one a save, not a watched session.** comlink first kept one
`zig build --listen=-` open, asked once for the step with files watched, and took each build
the build runner made as a file changed. Zig 0.17's build runner (`lib/compiler/Maker.zig`) does
not keep such a session reliably:

- *Linux: the serve loop races itself.* Each `bsp_build_steps` message calls
  `select.cancelDiscard()` and then goes on awaiting the same `Io.Select`. `cancelDiscard` closes
  the select's queue whenever the group still counts a running task, and in `Io.Threaded` a
  group's task puts its result in the queue before it takes itself off the group's running count.
  When the build runner's main thread wakes on the message first, the queue is closed: the next
  task's result is dropped (`error.Closed => {}`), and the `await` after the first build reads a
  closed, empty queue, which `Select.await` takes for `error.Closed => unreachable`. The build
  runner panics ("attempt to unwrap error: Closed") right after its first install. It depends on
  the threads' timing: CI on ubuntu-latest, run 47684475399, where an earlier run passed.
- *Windows: a missed rebuild.* The first build came in 7 s; after a save the build runner stayed
  alive and built nothing for 100 s (windows-latest, ReleaseSafe, the same run).

A build a save is the same on every system, needs no protocol and no watcher, and costs a
configure from the cache (0.3 to 3 s warm) beside the build itself, which was never incremental.
Restarting a session that died would only hide the race. **Revisit** when glint reads incremental
DWARF: the persistent compile is then the compiler's own server (`zig build-obj --listen=-`,
`std.zig.Server`), not the build runner's serve loop, whose watch is what fails here. The
configuring build (`configured.zig`) still reads the build runner's configuration over
`--listen=-`: it asks for no steps, so the race is not reached.

## Whole packages

`references`, `rename`, `workspace/symbol` and the incoming calls say something of every file, so
one file missing from the index makes the answer wrong and nothing in it says so. They are
answered over whole packages, read before the answer (`Workspace.readPackage`):

- **Which files.** The package is the directory above the document with a `build.zig.zon`, or,
  where there is none, the outermost with a `build.zig` (a source file may be named that); a
  package inside another, up to the session's root, is read with it. Every `.zig` file under it
  is read, whether or not a module or a test reaches it, except in Zig's caches and packages
  (`zig-pkg`), the build's output and dot directories, and with them what they import by path,
  `.zon` files too. The declaration's own package is read as well, and so is each package under
  the session's root whose `build.zig.zon` depends on that one by `.path`, and on those in turn.
  A link to a file is read as a file; one to a directory is not followed.
- **As they are now.** Each question looks once at every file it holds from disk (time, size,
  inode) and reads again those that changed, so a file Bash or git wrote is never answered from
  its old text. An open document's text is the editor's while it holds edits not saved, else the
  disk's too. It holds edits while its text is not what its file holds: an editor that loaded the
  file again holds none. The editor's own text is kept beside the disk's, as its edits are counted
  in it, and a save of it is what the document says again. While the two differ, no edit is made:
  formatting, renames and completion answer ContentModified, and the lint offers no fix. Within one
  question no text changes.
- **Every place accounted for.** The index gives each place that spells the name, `@"..."` as
  what it quotes, and a string given to a builtin (`@field(x, "count")`). A place is left out
  only where something says it names another declaration. Where nothing does, it is given and
  marked `unsure`: a holder of no known type, a name in a file that does not parse or that comes
  through one, a builtin's string, a container the build picks among others (`switch
  (builtin.os.tag)`: the compiled types are one target's), a ZON file's field, an assembly's
  output, and an enum's tag against the field of a union it tags.
- **Or no answer.** The request fails (RequestFailed, saying why) for a package past 32768
  files, a file that cannot be read, a document whose text comlink could not take, and a name
  whose declaration nothing says: an empty answer would say that it has no uses.

What this does not see: a name built while compiling (`"co" ++ "unt"`), or given to a function as
a string and to a builtin there; and a user of the package outside the session's root.

## Rename

A rename writes the new name over the declaration and every place `references` finds. That is
only right when no place that names the declaration goes unfound, so a rename that cannot know
that is refused, saying where and why, instead of leaving a use behind:

- **Outside the project.** Zig's library and a dependency are not the project's to edit. In a
  session with no root the project is the document's package.
- **A file that does not parse.** Its names bind to nothing for certain. Any file the reference
  index has spelling the name must parse.
- **A collision.** A declaration of the new name in the same scope, or, where neither is a field,
  in a scope that holds it or that it holds: Zig refuses both, as a duplicate and as shadowing.
- **A place marked `unsure`** (above). For a container's member (a field, an enum's tag, a
  container's declaration), every place that spells it as a member must have a holder or a place
  whose type is known. `holder.count` on an `anytype` holder, or `.{ .count = 1 }` initializing a variable
  before the compiled roots are built (glint types a variable's place only from the
  compilation), could each name it, so either refuses. A local is reached only by its name, so
  no member syntax can name it, and its rename is not refused this way.

A struct literal's field names the field of its place's type (the literal's own type, where it
writes one), and an enum literal the tag of its place's type: `glint.Typed.placeType`. These count
for `references` and `definition` too.

## Formatting

`textDocument/formatting` renders the document's current generation with `std.zig.Ast.render`,
the renderer `zig fmt` runs, over the parse glint's `File` already holds. No child process runs.
The reply is the edits between the document and the rendered text (a line diff, so the cursor
and folds outside the changes stay put): Myers' shortest edit over the lines between those both
texts begin and end with, and past 1500 lines inserted and deleted those lines as one
replacement (`src/diff.zig`). A document with parse errors isn't formatted, as `zig fmt` refuses
it too. Tests hold the output to `zig fmt --stdin`'s byte for byte, over std's sources with their
indentation stripped from every line or every seventh.

## Code actions

A glint finding with a fix (`Report.Edit`: a span and its replacement, Z034's two parentheses
being two edits) is offered as a quick fix on its range, with its edits as a `WorkspaceEdit`.
Overlapping edits keep the first, as `glint.Fix.apply` does. A finding without a fix offers
nothing. The edits ride on the published diagnostic as its `data` (`Diagnostic.Fix`), with the
document version the lint read; `textDocument/codeAction` reads them back from the diagnostics
the editor sends, so the server keeps no fixes. A fix for a version the document has moved past
isn't offered: its positions hold only in the text it was made for. A diagnostic of a shape
comlink doesn't write (another server's) is passed over.

## The protocol

- **Framing and JSON:** the base protocol's framing (`Content-Length`) is comlink's, a few
  lines. Every message body is strand's. Requests and replies are typed Zig structs, read with
  `protocol.read` and written with `protocol.write`. Members comlink doesn't know are passed
  over, and what is no Unicode is read as U+FFFD: an editor sends half a surrogate pair where an
  edit cuts one, and refusing it would leave the two texts apart. `rpc.max_body` (64 MiB) alone
  bounds a message: strand's limits are raised to its length. A request's `id` passes through as
  `strand.json.Raw`.
- **Positions** are counted in UTF-8 where the editor offers it (3.17's
  `positionEncodings`), else in UTF-16. They are converted at the edge.
- **Document sync** is incremental: change ranges apply to a new generation's buffer. A change
  that can't be read leaves the document with no text, and says so in its diagnostics, until the
  editor gives it whole: the edits after it are counted in a text comlink never had.
- **Lifecycle:**
  - before `initialize`, every request is refused (-32002);
  - after `shutdown`, every request but `exit` is refused;
  - `exit` ends the process with status 0 after a `shutdown`, else 1.
- **Logs** go to stderr (`std.log`), which editors show as the server's log. They never go to
  stdout, which belongs to the protocol.

## Each family package's part

| Package | Its part in comlink |
|---|---|
| aegis | Every table's layout (Region, Flat, SlotPool, DenseSlotMap, SecondaryMap, RunPool, Offset), input bounds (`input.Untrusted` at stdin and every file read), owned handles |
| glint | Parse and lowering (`File`), scopes and declarations (`Model`), the binder (`binding`), what a package's findings are held to (`Policy`), findings (`run`), compiled types (`Compiled`) |
| gantry | The build's modules (`zig_build`, the configured build's reader) and the import graph (`imports`) |
| strand | Every JSON body, both ways |
| reactor | The evented `std.Io`: stdin, timers, cancellation |
| conduit | The configuring build and each build of the compiled roots, as children whose descendants end with them |
| ensign | The command line (`comlink`, `comlink hook`, `comlink watch`, `comlink --version`) |
| lookout | The system's file events for a Claude Code session's watcher |
| blackbox | Not used: the logs are `std.log`'s, on stderr |
| shakedown | Simulated `Io` for the protocol tests, properties on the index, fuzzing the request path, the benchmarks |
| bay | Installs it (`bay install comlink`) and develops it |
| preflight | Its gate, a development tool: nothing of it is in what comlink ships |
| almanac | Not used: comlink keeps no civil time |

## Where it runs

There is one binary, and a client per editor that only launches it:
- **Claude Code:** a plugin in the repo (`.lsp.json`), listed in the gusto-plugins marketplace.
- **VS Code:** an extension in `editors/vscode`. It is a launcher on
  `vscode-languageclient`, the JavaScript VS Code requires and nothing more. It is published
  to the Marketplace and Open VSX only on the owner's word.
- **Neovim, Helix, Zed and Emacs (eglot):** configurations in `editors/README.md`, each marked
  checked against comlink or not. Zed takes comlink as its Zig extension's server binary; a Zed
  extension of comlink's own is Rust/WASM, so it comes later, and only if wanted.

## Tests

- **The transcripts** (`test/transcripts/*.lsp`, run by `zig build test`): the built program
  over a pipe (conduit), as an editor drives it, each on a program of its own. A transcript
  is the messages sent (`> `), the messages the program must write next (`< `), byte for
  byte, and the status it must end with (`exit `). `$ROOT`, `$ZIGLIB` and `$VERSION` stand
  for the fixtures, Zig's library and comlink's version, so one transcript holds on every
  machine. They cover the lifecycle (refusals before `initialize` and after `shutdown`, the
  exit status with and without one, input that ends), navigation across files and into
  std, a written type, edits and their diagnostics, and cancels that change nothing. A
  reply that never comes fails at a deadline rather than hanging the suite.
- **The dispatcher's schedules** (shakedown's `explore` on its simulated `Io`): a session of
  queries, a cancel and an edit, the editor making a call per message as the reader's read is,
  run in every schedule two preemptions reach. Each query is answered once, as its place in
  the session allows, before the shutdown's reply; every kind of answer is reached by some
  schedule; a lost wake fails as a reply that never comes, on a seed that replays it.
- **Properties on the index** (shakedown's `check`, `src/index_test.zig`): any sequence of
  edits, with queries read between them, gives the same definition and references at every
  name as a fresh index of the final texts. The cases include a re-export chain (`a` reads
  `b`'s `pub const x = @import("c.zig").y`, and `c` is the one edited) and a text that does
  not parse. Diagnostics join the property when they come from AstGen in-process.
- **Fuzzing the request path** (shakedown's `check`, the fuzzer's under `zig build test
  --fuzz`; `src/request_fuzz_test.zig`): arbitrary bytes into the reader, which takes a
  message or refuses the stream and always ends, and mutated editor messages into the
  dispatcher, whose session always ends and whose every message is a JSON-RPC 2.0 reply,
  error or notification. No crash, no leak, and a body bounded by `rpc.max_body`.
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

## Next

- **Types while typing, through incremental builds.** Once glint reads the incremental linker's
  DWARF (above), comlink keeps the compiler's own server open (`zig build-obj --listen=-`,
  `std.zig.Server`) and gives it each open document's unsaved text, so an edit's build, like a
  save's, takes milliseconds and types follow typing. Until then a build is whole (22 s on warp),
  so a build at each pause in typing, or a mirror of the package to build unsaved text in, would
  be a full rebuild at every pause: not done.
- **Written types at a variable's place** (glint): `placeType` reads a variable's place from the
  compilation alone, so before the compiled roots build a field rename meeting
  `var x: T = .{ .f = 1 }` is refused and `const m: Mode = .` completes nothing. glint reading
  the type the variable writes lifts both.
