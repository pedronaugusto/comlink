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
| `workspace/symbol` | The same for every file of the open documents' packages and of the folders open, by a part of the name: equal names first, then those it starts, then the rest; `Container.name` asks for the container too | the same, file by file |
| `textDocument/prepareCallHierarchy`, `callHierarchy/incomingCalls`, `callHierarchy/outgoingCalls` | A function's calls, by the function or test they are written in, and the calls it makes, by what they name; a call no type establishes is given apart, marked `unsure` | `references`' places that are calls, and the binder over the function's own calls |
| `textDocument/rename` | The declaration and every place `references` finds, or a refusal saying why | the same, refused where a file spelling the name does not parse, the new name would collide with or shadow a declaration, or `references` marks a place `unsure` (below) |
| `textDocument/publishDiagnostics` | Parse and AstGen errors as you type, the errors of the package's last compile, and glint's findings | `std.zig.Ast` and `std.zig.AstGen` in-process, the compile the types come from (`src/faults.zig`), and `glint.run` |
| `textDocument/hover` | The declaration's first line, the type the compile gives a value, its doc comment | `glint.Typed` over the binaries of the package's compile (`glint.Compiled`, their DWARF), each read again when a build made it anew |
| `textDocument/completion` | A holder's members after `.`, an enum literal's tags, the declarations in scope, an `@import` string's files and modules | `glint.Typed` for a holder's type, glint's scopes for the rest, over the text completed at the cursor until it parses |
| `textDocument/formatting` | The document as `zig fmt` writes it | `std.zig.Ast.render` in-process |
| `textDocument/codeAction` | Each glint finding's fix as a quick fix | glint's fixes (`Report.Edit`, `glint.Fix`) |
| `textDocument/signatureHelp` | What the call at the cursor calls, on one line, and which parameter the argument there is | `glint.Typed.calls` for the callee and its receiver, the declaration's own text for the label (`src/signature.zig`) |
| `textDocument/semanticTokens/full`, `/range` | Each name by what it names: a type, a parameter, a field, a tag, a function; the syntax's tokens too, to an editor with no colours beneath | glint's binder, `glint.Typed` for a member of a value (`src/tokens.zig`) |
| `textDocument/inlayHint` | The type of a constant, variable or capture that writes none, and the parameter an argument is for | `glint.Typed.declaration` and `Typed.calls` (`src/hints.zig`) |
| `textDocument/typeDefinition` | The container a value is of, through pointers, slices, optionals and error unions | `glint.Typed.declaration` (`src/type_definition.zig`) |
| `textDocument/documentHighlight` | The document's places that name what the cursor is on, those that write it apart | the binder and `glint.Typed`, over the document alone (`src/highlight.zig`) |
| `textDocument/foldingRange`, `textDocument/selectionRange` | What may be hidden: brackets, comments, imports, string lines; and what a selection grows to | the document's tokens and tree alone (`src/folding.zig`, `src/selection.zig`) |
| builtins, keywords, primitive types and snippets in completion; hover and signature help of a builtin | The language's own words | the tokenizer's keywords, the compiler's primitive names, and the builtins of the `doc/langref.html` beside the library of the Zig the project uses (`src/words.zig`) |
| `textDocument/codeAction`, quick fixes and sorted imports | A name never used or never changed, a discard of a used one, a name declared nowhere; the imports in order | AstGen's errors of the document's own text and its tree (`src/fixes.zig`, `src/importing.zig`); for a missing import the build's modules and the package's files, listed when such a name is asked about |
| `workspace/didChangeWorkspaceFolders` | A folder opened is read and compiled and its open documents linted, one closed takes back what its compile and its lint said | each folder's own build (`Server.Folder`) |
| `textDocument/codeLens`, `workspace/executeCommand` | A document's tests, each with a command that runs it | the document's syntax for the tests; the package's build for the run (`testing`) |
| `textDocument/codeAction`, `refactor.extract`, `refactor.inline` | The expression selected as a constant before its statement; a local constant's value where it is used | the document's syntax, and glint's facts of what its names are (`refactor`) |
| `textDocument/codeAction`, `refactor.rewrite` | The fields a struct literal leaves out that have no default, the tags a `switch` has no case for | the type's declaration, and which type it is as completion knows it (`filling`) |
| `$/cancelRequest` | The request's task is cancelled | `std.Io` cancellation |

## Data layout

Everything comlink keeps falls into three groups:
- what the editor sent (open documents);
- what the files say (their parses and the index built from them);
- what a compile established (types).

What refers to a name, a file or a generation holds its id, a number aegis gives, and never a
pointer to it.

- **Names** are interned once (`src/Names.zig`). The bytes go in one append-only byte region, and
  a `Name` is their `u32` offset (`aegis.handle.Offset`). One index from a name's hash to its
  `Name` dedupes them, keyed by offset, not by an owned string (visor's grapheme pool's shape).
  Paths, declaration names and module names are all `Name`s.
- **Files** are `FileId`s, from an `aegis.handle.SlotPool`: generational, so a stale id from a
  cancelled request is caught, never reused unseen. A record (`Workspace.File`) holds:
  - the file's path `Name`;
  - its current generation;
  - the version of an open document, the text the editor gave where the current generation is not
    made from it, and whether it holds edits;
  - what the disk said of the file when it was read;
  - the module whose import table resolves its module names.
- **A generation** is one text of a file and everything derived from it, in one
  `aegis.Region`. The Region holds:
  - glint's parse (the text, tokens, AST, ZIR) and its model (scopes, declarations, references),
    held in glint's `Project.Store` by the text;
  - each `@import` the text spells and the `FileId` it resolves to;
  - each name it spells, once;
  - its lines, once an answer was written with positions.

  An edit makes a new generation and frees the old one's Region whole. Nothing of a generation
  is freed piece by piece.
- **The reference index** maps a name to the places that spell it: an `aegis.handle.RunPool`,
  one run per `Name`, each entry a file's path and a token (`Workspace.Spot`). A new generation
  replaces only its own entries. `references` reads the run of the declaration's name and asks
  the binder what each candidate names. An unrelated name that happens to match costs that one
  question, and only a request asks it.
- **Compiled types** are one `glint.Compiled` per binary the package's compile made, replaced whole
  when a newer one gives any, and taken by the workspace only while no query runs. A binary the
  newer build left as it was is shared by the two (`compiling.Binary`), and not read again.

## Incrementality

An edit re-parses one file. The binder is a set of queries over the parses, not a pass over
the project, so a request binds what it asks about, through the files it reaches, and nothing it
bound is kept: an edit to `c.zig` changes what `a.zig` sees through `b.zig` with no cache to
invalidate.

Each query builds a `glint.Project` over the parses it needs. That is a view, not a re-parse:
building one from N parsed files costs N lookups in glint's `Project.Store`, where each
generation's parse is held until the generation ends.

## Concurrency

comlink runs on reactor's evented `std.Io`, so every wait (stdin, a child process, a timer)
is the same kind of wait, and so is a cancel.

- **The reader task** reads messages from stdin (`rpc.read`), each bounded by `rpc.max_body`, and
  hands each to the dispatcher, which parses it.
- **The dispatcher** applies document changes in order: `didOpen`, `didChange`, `didClose`
  and `didSave` mutate state, so they run on its task alone. It answers each query
  from an `Io` task, kept with the request's id, so `$/cancelRequest` cancels it.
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
- **The lint runs on idle.** An open document's lint is a task like a query's, started when no
  request waits, and it gives way to one: a lint cut short waits its turn again. Nothing else runs
  unasked but the builds. A file is read and indexed when a request reaches it.

## The build and the imports

An `@import` spelling resolves in one of three ways:
- **a relative path** resolves against the importing file;
- **`std`** resolves to the Zig's own `lib/std`;
- **a module name** resolves through the build's module table.

The module table comes from the build itself, through the build protocol: `zig build
--listen=-` and its `std.Build.Configuration`, read at startup and again after each save of the
folder's `build.zig` or `build.zig.zon`. For a package bay develops it is `bay dev --listen=-`:
the development build names what only the tests import. Where that doesn't configure (no bay on
the machine), the modules are the ones `zig build` names. A file that is the root of several
modules, a library's and its tests', resolves names by the one that names the most.

gantry owns build and import graphs, so the configuration's reader is gantry's
(`gantry.zig_build`: `notification`, `load`, `modules`), one for preflight and comlink both.
gantry also gives comlink the imports a text spells (`gantry.imports`).

## Diagnostics

- **As you type:** the document's new generation is parsed by `std.zig.Ast` and lowered by
  `std.zig.AstGen`, through glint's `File`. Its parse errors and its ZIR's compile errors
  are the diagnostics `zig ast-check` would print. They are made in-process, with no child
  process per keystroke, and published for that version.
- **As the package compiles:** the errors of the compile that gives the types (below), never of a
  second one. A step that fails sends an error bundle, which is read as the input it is
  (`src/faults.zig`), and each error is shown in the file of the package it is in. One the
  compiler reports in a dependency or in Zig's library (a format string that fits no argument) is
  shown at the nearest line of the package that led there (`-freference-trace`), with the place the
  compiler names beside it. One with neither, a library the linker does not find, is logged. A
  `build.zig` the compiler refuses has its errors the same way. Compiled for another machine than
  this one, they are said to be: the diagnostic's source is `zig (x86_64-linux)`.
  An error is of the text the compiler read. As the document is edited it moves with its lines (the
  line diff formatting uses), and once a line it is on is edited it goes, as the compiler said
  nothing of the line there now. One mended by an edit elsewhere stays until the save's compile
  says so. A file no editor has open has its errors published too, without a version, and each
  compile's errors replace the last's whole. What AstGen says already is not said twice.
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

## Types

What a value's type is, in Zig, only the compiler knows: comptime decides it. comlink has the
compiler compile the package and reads the types from what it made (`glint.Typed` over
`glint.Compiled`). Hover, definition, references, completion and every feature below that shows a
type stand on this one mechanism, and a package declares nothing for it.

**What is compiled.** The package's own build decides it, as it does for its user. comlink
starts it (`bay dev` for a package whose manifest declares `.dev_dependencies` or `.tools`, `zig
build` for another) with `--listen=-`, reads the configuration it names, and asks it, over the same
protocol, for some of its compile steps (`compiling.chosen`):
- where the build has a top-level step `compiled-roots` (glint's, `glint.Compiled.step_name`,
  declared by `addCompiledRoots` or by a gate that lints by its objects), every compile that step
  is made of: the types the editor shows are the ones the gate decides with;
- in any other build, the compiles that plain `zig build`, a step named `check` and one named
  `test` are made of, whose root is a file of the package's. One root is compiled once for the
  programs and once for the tests, however many machines and modes the build compiles it for, and
  the one whose types can be read is the one taken.

Only those steps are named to the build, so what runs is what they read: a generated file's
generator, a dependency's compile. The install step, a run step and the tests themselves are never
asked for. A step that expects its compile to fail is no source of the package's to check. The
build has a local cache of comlink's own (`.zig-cache/comlink/cache`), so it neither waits for the
user's builds nor is waited for.

**For which machine.** glint reads the DWARF of Zig's self-hosted x86_64 backend, in ELF. So the
build is configured with `-Dtarget=x86_64-linux`, but on such a machine, where its own target is
that already and finds the system's libraries. A build that takes no target (`takesTarget`) is
configured as it is. What this gives, plainly:
- a type is the one the package has on x86_64 Linux: `usize` is the same everywhere comlink runs,
  a container the build picks by its system is Linux's, which the answers that depend on it say
  (`references` marks it `unsure`);
- a binary glint cannot read gives no types: another machine's, one LLVM made (a release
  mode, `use_llvm`), a static library's archive (its tests' binary gives them). A program that
  links a system library no x86_64 Linux build finds here links to nothing, and gives none. Its
  source is still answered about, by the types it writes;
- generic code nothing instantiates, and a function nothing reaches, have no compiled type, as the
  compiler gave them none.

**When.** As the session starts, and after each save. A save made while a build runs ends that
one, as the text it reads is gone, and begins the next (`compiling.Session.untilSaved`); saves
that come faster than a compile ends leave the types as they were until they stop. A file another
program wrote starts one at the next question that meets it.

**What an edit does.** The build reads files from disk. A query whose project holds a document
whose text is not its file's, or a file saved since the running build began or in one that gave no
types, reads no compiled type at all and falls back to written types: the compile's lines are
not that text's. A compile that gives no types at all leaves the last ones for the files that are as
they were then.

**The process.** Each build is a conduit child whose descendants end with it (`.contain`), its
three streams piped (the server's own are the editor's). What it writes to its standard error is
kept, the end of it, and logged where it fails. Every count and length of the protocol is held to the
bytes there are (`src/building.zig`).

**Measured** (12-06, aarch64-macos host, warp with 36 compiled roots, 1.1 GiB of
objects): with the build cache warm, a build took 0.8 s and reading the roots 1.4 s, and the
program held 1.8 GiB. Twelve locals of `inflate.zig` hovered each in 2 ms (the first 36 ms), every
one typed by the compilation (`usize`, `[]u8`, `Phase`). A saved edit to `inflate.zig` rebuilt in
22.5 s and read in 1.4 s: one file touches most roots, and each compiles whole.

**Not incremental.** `-fincremental` would make a save's build milliseconds (measured 12-03 on a
small program: 0.01 s per update). glint 0.14 reads what Zig's incremental linker writes once it is
told the lines the sources have now (`glint.follow`). It needs a compiler that stays between saves,
and that is not the build runner, for the reasons below: the next step is the compiler's own
server (`zig build-obj --listen=-`, `std.zig.Server`) given the arguments the build gives each
compile.

**The builds: one a save, not a watched session.** comlink first kept one
`zig build --listen=-` open, asked once for a step with files watched, and took each build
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

So a build runner is asked for steps once, and let go. Each step's end is told before the loop
that races goes on, so a runner that panics there has said all it had to, and how it ends is
nothing comlink reads. A build a save costs a configure from the cache (0.3 to 3 s warm) beside
the build itself.

## As a document is written

These answer about one document, most of them at every key. Each is asked of the document's
current text and the files its imports reach, and never reads the package for it; a file on disk is
looked at as an answer reaches it (`Workspace.beginDocument`). Where one reads types, it reads
them through the one reader above: the compile's where every file read is as it was compiled, else
the ones the source writes. Each is announced only to an editor whose capabilities name it
(`Server.Client`), and written in the shape they ask for.

**Signature help** (`src/signature.zig`). A call being written seldom parses, so the text is read
as completion reads it, with the argument and the parentheses it lacks. The label is the
declaration's parameters and result as it writes them, line breaks and comments but a space; a
value a method is called on is its first parameter, so the argument's place counts it. A
function a field holds is given by the pointer type the field writes. An argument past the last
parameter gives the signature with no parameter to mark. A callee no type names has no answer.
It reads the text now, and the compile only for the receiver's type.

**Semantic tokens** (`src/tokens.zig`). A name is coloured by the declaration it names, each read
once a question, through every constant that is another name of it: `const Allocator =
std.mem.Allocator;` is a type at each use. A file is a namespace, or a type where it has fields. A
name nothing is known of is left out: the editor's own colours stand there. The legend is LSP's
standard names; a kind the editor does not list is not sent. A text that does not parse is
answered ContentModified, which leaves an editor the colours it has. After a compile, or once the
build's modules are read, an editor that takes it is told to ask again
(`workspace/semanticTokens/refresh`). No delta: a reply is written whole.

**Inlay hints** (`src/hints.zig`). A type is shown after a name whose text writes none and whose
value does not say it (a literal, `Point{ … }`, `@as`), spelled as hover spells it; it is the
compile's, so while a file has edits the compile has not seen no type is shown, and they come back with the
save's compile (`workspace/inlayHint/refresh`). A parameter's name is shown
before an argument that does not end in that name, where one function is known to be called. A
hint carries no edit: the name of a type here may not be one the file can write.

**Go to type definition** (`src/type_definition.zig`). The declaration the name names, then the
containers its type is of or points at or holds: the name of the constant that is the container,
else its keyword, else its file. Several where the compile gives several. A type the language
declares, and one nothing says, lead nowhere. With edits the compile has not seen, a value leads
where the type it writes does, marked `writtenType` as a definition is.

**Document highlight** (`src/highlight.zig`). The names of the document spelled as the one at the
cursor, each asked what it names, as `references` asks, and kept where that is the same
declaration. No other file is asked about and the package is not read. A place that spells it where
nothing says what it names is left out: a highlight has no way to say so.

**Folding and selection ranges** (`src/folding.zig`, `src/selection.zig`). Folds come from the
tokens' brackets and the lines' first characters, so a text that does not parse folds too; to an
editor that hides whole lines, the line a bracket closes on stays shown, and past the number it takes
the outermost are kept. A selection grows by the tree's nodes and the brackets' contents, each
inside the next; where the text does not parse, by the brackets alone. Neither reads a type or
another file.

**The language's own words** (`src/words.zig`). A builtin is what the language reference of the
project's own Zig says it is: `doc/langref.html` beside its library, read once, when first asked for.
Where a package manager put it elsewhere, a builtin has its name and how many arguments it takes, and
no signature is made up. Keywords and types come after every name the program declares. A function is
completed with a place for each argument only to an editor with `snippetSupport`, and not where
its arguments are written already. None of it depends on a compile.

**A name with its import** (`importing.completing`). From its second letter on, a name completes also to
the modules the file may import, the files of its package and what they and the modules' roots declare
publicly, after everything in scope, with the import it needs as an edit beside it. The import goes
where the quick fix for a missing one puts it. A name the file declares anywhere is left out, as the
two would clash, and a name a file only imports is offered from where it is declared. The package's
files are listed when a name of two letters is asked for; past 64 names the editor is told to ask again.

**What may be done about a place** (`src/action.zig`). Whatever offers a change makes one thing: the
edits of one document, or the sentence that says why it cannot be made, which an editor with
`disabledSupport` shows. The edits go out with the version they were counted in where the editor
takes `documentChanges`, as a rename's do. An action about the whole file is offered when someone asks for it,
not as the cursor moves.

**Fixes of names** (`src/fixes.zig`, `src/importing.zig`). They are made from the errors AstGen gives of the
text as it is now, so none is ever of an older text, and no compile is waited for. A missing import is
offered only where Zig would take it: a module the build gives the file's module, or a file in the
directory of that module's root that no other module has; where no build said which module it is, a file
under its own directory. A name that something else in the file already has is offered nothing.
The imports are sorted run by run (`std`, modules, files), a run ending at an empty line or a comment of its
own, so what was grouped stays so.

**Several folders** (`Server.Folder`, `Workspace.Folder`). There is one workspace: a file has one text and
one place in the index, whichever folders reach it. What a folder has of its own is its build's modules,
its compile with the types and errors that gives, and the files saved since. A question about a file is
answered with the types of the innermost folder it is in, so two folders that compile one file never mix
theirs; a use is looked for in all of them, and a declaration in any of them may be renamed. A save
builds the folder the file is in, and another that depends on it once a question there finds the
file changed. A folder's tasks name it by a number, so word from one closed since is dropped.

**Running a test** (`testing`). A test's place and name are the document's syntax. Its run is the
package's own build: in the session's cache and for this machine, it makes the one test program whose
root file is nearest the document, and that program is asked over Zig's test protocol for the test by
the compiler's name of it, so no other test runs, no filter is guessed and no step but that compile and what it reads is
made. The program runs where the build runs it and with the environment it gives. One the build hands
arguments or an input, or runs with a runner that does not speak the protocol, is not run, and the
answer says so. The build reads files, so a document with edits not saved is refused rather than its
older text tested. One test runs at a time: another asked for, or a cancel, ends it with its build.

**Extract and inline** (`refactor`). Each moves an expression over other code, and is offered as an edit
only where the text proves the program the same: what lies between the two places does not change what
the expression reads, the expression does not change what they read, and it is evaluated on the same
paths and as often. An expression is taken for the most any part of it meets, from a literal to a call
that may do anything; what a name is comes from its declaration, and a field is part of a value only
where the value's type is known. One that takes its type from its place, or whose place is used and not
its value, stays. What is not proved is refused with the reason, which an editor that shows disabled
actions shows. Both read the document's own text, edits not compiled among them. A function is not
extracted: its parameters' types would be the compiler's names for them, which the file may have no
name for.

**Filling a struct or a `switch`** (`filling`). The type is the one the literal names, or its place
gives, or the operand's: from the compile, and from what the source writes for a file with changes it has
not seen. Its fields and tags are read from its declaration as it is now. Where the type is not
known, or is one of several, nothing is offered. A field is filled with `undefined` and a case with a
panic, and the action's title says so: what belongs there is the author's to write.

## Whole packages

`references`, `rename`, `workspace/symbol` and the incoming calls say something of every file, so
one file missing from the index makes the answer wrong and nothing in it says so. They are
answered over whole packages, read before the answer (`Workspace.readPackage`):

- **Which files.** The package is the directory above the document with a `build.zig.zon`, or,
  where there is none, the outermost with a `build.zig` (a source file may be named that); a
  package inside another, up to the folder open that holds it, is read with it. Every `.zig` file under it
  is read, whether or not a module or a test reaches it, except in Zig's caches and packages
  (`zig-pkg`), the build's output and dot directories, and with them what they import by path,
  `.zon` files too. The declaration's own package is read as well, and so is each package under
  the folders open whose `build.zig.zon` depends on that one by `.path`, and on those in turn.
  A link to a file is read as a file; one to a directory is not followed.
- **As they are now.** Each question looks once at every file it holds from disk (time, size,
  inode) and reads again those that changed, so a file Bash or git wrote is never answered from
  its old text. An open document's text is the editor's while it holds edits not saved, else the
  disk's too. It holds edits while its text is not what its file holds: an editor that loaded the
  file again holds none. The editor's own text is kept beside the disk's, as its edits are counted
  in it, and a save of it is what the document says again, unless another program has written the
  file since. While the two differ, no edit is made: formatting, renames and completion
  answer ContentModified, and the lint offers no fix. Within one question no text changes.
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
a string and to a builtin there; and a user of the package outside the folders open.

## Rename

A rename writes the new name over the declaration and every place `references` finds. That is
only right when no place that names the declaration goes unfound, so a rename that cannot know
that is refused, saying where and why, instead of leaving a use behind:

- **Outside the project.** Zig's library and a dependency are not the project's to edit. In a
  session with no folder the project is the document's package.
- **A file that does not parse.** Its names bind to nothing for certain. Any file the reference
  index has spelling the name must parse.
- **A collision.** A declaration of the new name in the same scope, or, where neither is a field,
  in a scope that holds it or that it holds: Zig refuses both, as a duplicate and as shadowing.
- **A place marked `unsure`** (above). For a container's member (a field, an enum's tag, a
  container's declaration), every place that spells it as a member must have a holder or a place
  whose type is known. `holder.count` on an `anytype` holder, or `.{ .count = 1 }` as an
  array's element, whose place glint gives no type, could each name it, so either refuses. A local is reached only by its name, so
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
- **Document sync** is incremental: a message's changes are made on a balanced tree of the text's
  pieces (`changes.zig`), each subtree knowing its units and lines, and joined once into the next
  generation's buffer. An edit that cuts a surrogate pair leaves U+FFFD for the half it keeps, one
  unit as the editor's half is. A change that can't be read leaves the document with no text, and
  says so in its diagnostics, until the editor gives it whole: the edits after it are counted in a
  text comlink never had. A message that can't be read at all, or is past `rpc.max_body`, leaves
  every open document so, as it may have been an edit of any.
- **Lifecycle:**
  - before `initialize`, every request is refused (-32002);
  - after `shutdown`, every request but `exit` is refused;
  - `exit` ends the process with status 0 after a `shutdown`, else 1.
- **Logs** go to stderr (`std.log`), which editors show as the server's log. They never go to
  stdout, which belongs to the protocol.

## Each family package's part

| Package | Its part in comlink |
|---|---|
| aegis | The names', files', generations' and index's layout (Region, Offset, SlotPool, RunPool), files read whole to a bound (`own.readFile`), times and sizes by their unit (`units`) |
| glint | Parse and lowering (`File`), scopes and declarations (`Model`), the binder (`binding`), what a package's findings are held to (`Policy`), findings (`run`), compiled types (`Compiled`) |
| gantry | The build's modules (`zig_build`, the configured build's reader) and the imports a text spells (`imports`) |
| strand | Every JSON body, both ways |
| reactor | The evented `std.Io`: stdin, timers, cancellation |
| conduit | The configuring build and each compile of the package, as children whose descendants end with them |
| ensign | The command line (`comlink`, `comlink hook`, `comlink watch`, `comlink --version`) |
| lookout | The system's file events for a Claude Code session's watcher |
| blackbox | Not used: the logs are `std.log`'s, on stderr |
| shakedown | Simulated `Io` for the protocol tests, properties on the index, fuzzing the request path |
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
  not parse.
- **Fuzzing the request path** (shakedown's `check`, the fuzzer's under `zig build test
  --fuzz`; `src/request_fuzz_test.zig`): arbitrary bytes into the reader, which takes a
  message or refuses the stream and always ends, and mutated editor messages into the
  dispatcher, whose session always ends and whose every message is a JSON-RPC 2.0 reply,
  error or notification. No crash, no leak, and a body bounded by `rpc.max_body`.

## Next

- **Types while typing, through incremental builds.** Once glint reads the incremental linker's
  DWARF (above), comlink keeps the compiler's own server open (`zig build-obj --listen=-`,
  `std.zig.Server`) and gives it each open document's unsaved text, so an edit's build, like a
  save's, takes milliseconds and types follow typing. Until then a build is whole (22 s on warp),
  so a build at each pause in typing, or a mirror of the package to build unsaved text in, would
  be a full rebuild at every pause: not done.
