# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.0] - 2027-01-01

### Breaking

For Zig code that imports the `comlink` module; an editor or Claude Code changes nothing.

- `hook.Start.run` takes an allocator before its `std.Io`, as does `Watch.standIn`, which returns a `conduit.Child`:
  write `deinit` where its `kill` was.
- comlink is on glint 0.17, strand 0.21, conduit 0.16, reactor 0.14 and lookout 0.13: a program that uses one of
  them beside it moves to it.
- `Server.applyChanges` is gone: the server alone applied an editor's changes with it. `Server.Event` has a
  member more, `lost`, for a message that could not be read: name it in a `switch` over all of them.
- `rpc.read` reads past a body larger than `rpc.max_body` before it returns `error.MessageTooLarge`, so the next
  read takes the message after it; a stream that ends within such a body is `error.Truncated`.

### Added

- Completion offers, from a name's second letter on, what the package's other files and its modules declare
  publicly, and writes the `@import` with the name chosen.

### Changed

- Pins glint 0.17.0 and conduit 0.16.0; developed on preflight 0.29.0.

### Fixed

- An edit that begins or ends between the two UTF-16 units of one character leaves the line as long as the editor
  counts it, so the edits after it land where the editor made them.
- A message that cannot be read, or is longer than 64 MiB, no longer leaves a document with the text from before it: as
  it may have been an edit of any, every open document says in its diagnostics that comlink has no text of it, until
  the editor gives it whole. A message too long no longer ends the session.
- A change to a document whose opening could not be read is no longer answered from the file on disk.
- Many edits in one message, as a replace-all in a long file sends, take time by their number, not by the length of
  the file for each.
- On Windows, a file on a share is read and named by the URI editors give it, `file://server/share/…`, and a drive's
  colon escaped as `%3a` is read as `%3A` is.

## [0.5.0] - 2027-01-01

### Breaking

For Zig code that imports the `comlink` module; an editor or Claude Code changes nothing.

- `hook.isZigTree` returns `std.Io.Cancelable!bool`, where it returned a `bool`: write `try` before it.
- `Watch.serve` returns `error.Canceled` once it is canceled, where it returned as if its session had
  ended. `Watch.held` has a member more, private to the watcher.
- `Server.serve` and `Server.run` return `error.Canceled` when they are canceled while they wait for a
  message, where they returned the status of a session that ended without `exit`.
- `Server.run` takes an `aegis.io.ReadEnd`, where it took a `*std.Io.Reader`: write `.fromFile(&reader)` for a file's
  reader, or `.causeless(&reader)` for one that says nothing of why it fails.

### Added

- Compiled types in every package with a `build.zig`: its programs, libraries and tests are compiled
  by its own build as the session starts and after each save, with nothing declared for it and
  nothing installed or run. A build with the step `compiled-roots` is read as before.
- The compiler's errors in the file, from the same compile: moved with their lines, gone once a line
  of theirs is edited, and shown for files no editor has open. One reported in a dependency or in
  Zig's library is shown at the package's line that led to it.
- Signature help: what the call at the cursor takes, and which parameter the argument there is.
- Semantic tokens: each name by what the declaration it names is.
- Inlay hints: the type of a value that writes none, and the parameter each argument is for.
- Go to type definition.
- Document highlight: the document's places that name what the cursor is on, and which write it.
- Folding ranges and selection ranges, in a text that does not parse as well.
- Completion offers Zig's builtins, keywords, primitive types and snippets, and a function with a
  place for each argument where the editor takes snippets; hover and signature help describe a
  builtin as the installed Zig's language reference does.
- Quick fixes for a local, parameter or capture never used, a `var` never changed and a discard of a
  used name; a missing `@import` added; the imports sorted.
- A rename's edits carry each document's version where the editor takes that.
- Several workspace folders: each has its own build, types and errors, and uses are found across them.
- A command over each test that runs it alone, in the package's own build.
- Refactorings: extract an expression into a constant, inline a constant, each refused with the reason
  where the program might not stay the same.
- Fill in the fields a struct literal leaves out, and the cases a `switch` does.

### Changed

- A save made while the package compiles ends that compile and begins the next, where it waited
  for it to end.
- A document's address whose `%` is not followed by two hex digits names no document: `%+1` as well.
- Pins aegis 0.7.0, conduit 0.14.1, reactor 0.13.2 and preflight 0.28.0.

### Fixed

- `hook.run` and `hook.isZigTree` return `error.Canceled` when they are canceled while they look for a
  Zig tree, and `hook.run` and `Watch.ask` when they are while they ask the session's watcher.
- `Watch.init` and `Watch.answer` return `error.Canceled` when they are canceled while they look at a
  tree's files for the first time.
- A canceled `Server` does not take the `build.zig` it was looking for as one that cannot be read.
- A server whose session ends with its queue of events full ends too. The canceled read of its input was taken for the
  input's end, and waited for good for room to say so.
- `Watch.serve` ends when it is canceled while it takes an old socket away or waits for a hook's
  question, and takes its files away then too.
- A session's watcher that hears of no new files any more, as its events ended, looks through the
  trees at each question, so the new `.zig` files a Bash command makes are checked all the same.
- A file the editor or an `@import` names by a name longer than the file system's
  names may be is one that cannot be read, whatever the build mode.

## [0.4.0] - 2026-12-27

### Changed

- The README says what comlink does first, and how to build and install it with Zig alone. Installing it with bay takes no
  SSH key: `bay install git+https://github.com/pedronaugusto/comlink`.
- Upgrading from 0.2, which 0.3.0's section left out: the entries of
  `configured.Configured.modules` are gantry's `zig_build.Module` (they were `build.Module` of the
  module `gantry.zig`). The fields are the same, so only a program that names the type changes, to
  gantry 0.6's.
- Pins reactor 0.11.3, conduit 0.13.1, lookout 0.10.1 and glint 0.14.0.

### Removed

- The `comlink` module: comlink is a program, and its package exports no module. With it go `name`, `rpc`, `protocol`,
  `position`, `uri`, `Names`, `Workspace`, `configured`, `compiling`, `Server`, `toolchain`, `input`, `Watch` and `hook`.
  They were the program's own parts, for it and its tests. A project that needs comlink runs the program.

## [0.3.0] - 2026-12-25

### Breaking

- The build step comlink reads compiled types from is `compiled-roots`, glint's name for it
  (glint 0.11, preflight 0.25), where it was `preflight-compiled-roots`. A package whose build has
  only the old one shows the types its source writes: move it to preflight 0.25, or declare the
  step with glint's `addCompiledRoots`.
- What the lint is held to is read from `glint.json` and `build.zig.zon` alone, by glint's own
  `glint.Policy`. `ci/preflight.json` is not read: move what its `glint` and its lists of files say
  to `glint.json`. A problem in either file is published on that file with the source `glint`,
  where it was `preflight`.
- `compiling.step_name` and `compiling.directory` are gone from the `comlink` module: read
  `glint.Compiled.step_name` and `glint.Compiled.directory`.
- The session's watcher and its hooks meet at a socket in `$XDG_RUNTIME_DIR/comlink`, else in
  `~/.cache/comlink`, which only the user enters; `TMPDIR` and `/tmp` hold none. `Watch.socketPath`
  takes that directory (`Watch.directory`) and gives null for none, and `hook.run` takes it where
  it took `tmpdir`.
- `Watch.Request` is a union: `present` asks only whether the watcher is there,
  `Watch.Request.changes` names the directory the session is in, `Watch.Request.drain` the one
  file to forget. `Watch.Answer` has `joined`, for the first question from a directory not
  watched before, and `Watch.root` is gone. The two ends are one version's: end a session's
  watcher with the session, or its hooks say it did not run.
- `Workspace.callees` takes a null byte for the calls in no declaration of a file.
- `protocol.accept` is gone: `protocol.read` reads a message, `protocol.readExact` a value written
  back as it came, and `protocol.write` writes one. `hook.accept` is gone with it.
- `Workspace.opened` takes no allocator, `Workspace.savedAs` fails as a read does, and
  `Workspace.textGiven` gives a text comlink could not take, where it gave null.
- `Server.unsaved` is gone: whether an open document's text is other than its file's is the
  `edited` of its `Workspace.record`.
- `protocol.CallsParams.item` has a `kind`, the symbol's, 0 where none is given: a literal
  without it compiles as before.
- `compiling.developedWithBay` names its error set, `std.mem.Allocator.Error`, which held the same
  error before.

### Changed

- Pins aegis 0.6.0, glint 0.11.0, strand 0.18.0, conduit 0.13.0, gantry 0.6.0, reactor 0.11.1, ensign 0.5.0 and lookout 0.10.0.
- A finding's severity follows `glint.json`'s `profile` and `rules`, glint's `standard` where the
  package has neither. A rule set below its profile is noted on `glint.json`.
- A file `glint.json` lists as vendored has no findings while it is its upstream's unchanged copy,
  where only those of the rules for what a package ships were left out.
- preflight is no dependency of comlink: a project that depends on comlink does not fetch it.

### Added

- Compiled types for a package whose `build.zig.zon` has `.tools` and no `.dev_dependencies`:
  comlink builds it with `bay dev`, as it does one with `.dev_dependencies`.
  `compiling.developedWithBay` is true for either, and false for a file that does not parse.
- The modules of a package bay develops are read from its development build (`bay dev`), so what
  only its tests import is found too. Without bay they are the ones `zig build` names, as before.
- Before a package is built, a rename reaches the struct literal of a variable that writes its type
  (`var x: T = .{ .f = 1 }`), where it was refused, and an enum literal there completes.

### Fixed

- An edit whose text holds half a surrogate pair (half of an emoji deleted) is taken, the half read
  as U+FFFD. It was dropped unsaid, and every edit after it landed in the text before.
- A document whose change cannot be read is said to have no text, and answers nothing until the
  editor gives it whole. Its old text stayed, and the next edits were counted in it.
- A message is read and written up to 64 MiB, so a document past 8 MiB is opened and changed as any
  other is. It was dropped with nothing said of it.
- A module the build generates with a text past glint's limits (an expression of more than a
  thousand operands, a file past 16 MiB) is left unread, said in the log. It ended the server at
  every start, or dropped the edit that came while the build was read.
- A file opened or read before anything imports it reaches its build's modules once a file of one
  does: a definition through them is found, and a rename of what they declare is not refused for
  it. It reached none until it was edited or a build file was saved.
- The build that names its modules ends with the read of them: one still configuring when the editor
  closed ran on, and each save of a `build.zig` that does not compile left a dead process behind.
- The log of a compiled roots' build that failed has the end of what it wrote, where the step that
  failed is named, and says where there was more. It had the first 64 KiB.
- A hook reads up to 128 MiB of what it is given, and says so where it cannot read it. An
  Edit of a file past some hundred KiB failed its hook, and its errors were told again after the
  next Bash command.
- A file whose name holds `\` on Linux or macOS is answered under its own URI: a rename's edits and
  a finding for `a\b.zig` went to `a/b.zig`.
- The symbols of a file that does not parse have no constant for a pointer type with an alignment
  or an address space (`*align(1) const T`), and have the one written after an index whose `;` is
  missing (`const a = b[0]`, then `const c = 1;`).
- A file a program wrote over as the editor saved it (`zig fmt` on save) is read as it is. The
  text the editor had saved was answered from until the file was written again.
- A `.zig` file that is a symbolic link is checked after a Bash command as any other is, and a
  tree on a file system that lists its entries without their kinds (some network and FUSE mounts)
  is walked. The watcher held neither and said nothing of what changed there, and references left
  the second's files out.
- A session in a directory reached through a symbolic link has each `.zig` file checked once after
  a Bash command, under the path the session uses. A file an edit had changed was named again by
  its other path.
- A request whose `id`, or a code action whose diagnostic, is an object of hundreds of names is
  answered. The server ran out of the memory it kept for writing one.
- What was shown as wrong in a `glint.json` goes when the file is deleted. It stayed on it until
  the session ended.
- A save stops the query that is running before it is taken, as an edit does: the two never read
  and write the files' records at once.
- A text comlink cannot take holds up a document only until the edit that mends it: edits made as
  ranges are counted in it. The document was dead until it was closed and opened again. A file
  another program wrote so and then mended is read again too.
- A document opened with a text its file does not hold (an editor's kept buffer) reads the types
  its source writes, not those compiled for the file's text; and one an editor loaded again from
  disk reads the compiled types, without a save.
- Two sessions on one project build their compiled roots each into a prefix of its own, and a build
  that left none to read is a failed one: types stay as the last build left them. One session's
  build cleared the roots the other was reading, and its types were gone until the next.
- A package whose build takes no `-Dtarget` and declares no `compiled-roots` step is built once,
  and its types are the ones its source writes. It was built twice after every save, each a failure
  in the log.
- A `build.zig.zon` anywhere in the session's root is parsed within glint's limits: one nested past
  them names no dependencies. It ended the session with a crash.
- A request that fails once it is in line is let go once. The session ended with a crash where its
  task could not start and the reply could not be written.
- The build's modules are read again after a save of `build.zig` or `build.zig.zon`, so an import
  of a module just added resolves without a restart. A second `initialized` starts no second build;
  it ended the session with a crash.
- A call hierarchy item for a test named after a declaration (`test add`), for a file, or for a
  declaration whose value calls, is expanded: its calls are given, and none call a test or a file.
  The first two answered that the file had changed, the last with no calls.
- The Bash hook says which changed file it could not check, one past glint's limits or not to be
  read, and checks the others. Such a file ended the hook with nothing said of any.
- A session that moves to another Zig tree has it watched: its first command there is said not to
  have been checked, and those after are. Nothing changed there was ever said.
- A session has one watcher, held by a lock for its life: two started at once could take the
  socket from each other, and the one left without it ran on unseen.
- The session's watcher leaves out a directory or a file it cannot read, and watches the rest. One
  such directory ended it as it started, and one such file every question after.
- After an Edit or a Write the session's watcher forgets the file they wrote alone. A `.zig` file
  that a command still running, or the user, had changed was forgotten with it, and its errors
  never said; and so was that a tree holds more files than the watcher does.
- A text that does not parse has the one error `zig ast-check` prints, its notes in
  `relatedInformation`, and a string cut short is said to be. The notes were errors of their own,
  and so was what the parser said while it recovered. The Bash hook says the same.
- An answer's places are found through a table of the text's lines, made once for each text, not
  by reading the text from its start for each: a file's symbols take time in proportion to the
  file, where they took its declarations times its lines. A cancel or an edit stops such an answer
  between two of them.
- The session's root is kept in the one spelling its documents' paths are, so its documents are
  linted whatever the editor writes: a drive's letter in the other case, `/` for `\`, `/w/.` or
  `/w/src/..` for `/w`. Such a root had none linted.
- A document whose text comlink cannot take is left out of the lint. The session ended with a
  crash where its lint was in line.
- Formatting, renames, completion and the lint's fixes are made only for the text the editor
  holds. Where another program wrote an open file since, the first three answer ContentModified,
  saying to load the file again, and the lint names no version and offers no fix: the edits'
  places were the file's, and would have been applied to the editor's older text.
- After a save over what another program wrote to an open file, answers are from the text saved.
- Closing a document no longer drops the lint of another that was running or waiting: it goes on
  at once.

## [0.2.0] - 2026-12-22

### Breaking

For Zig code that imports the `comlink` module; an editor or Claude Code changes nothing.

- `Workspace.references` returns a `References`: the places that name the declaration (`found`) and,
  apart, those where nothing says what they name (`unsure`); null where nothing says which
  declaration the name is, where it returned an empty slice. Read `found` where you read the slice.
- `Workspace.references`, `rename` and `renaming` read the whole package, and fail as
  `Workspace.PackageError` does.
- `Server.Query` has a tag for each new request, and `compiling`'s `started` update carries the
  time the build began.

### Added

- `textDocument/documentSymbol`, `workspace/symbol` (by a part of a name, or `Container.name`)
  and the call hierarchy (`textDocument/prepareCallHierarchy`, `callHierarchy/incomingCalls`,
  `callHierarchy/outgoingCalls`).

### Changed

- `textDocument/references` gives, after the places that name the declaration, those that spell
  its name where nothing says what they name, each with `"unsure": true`. They were left out and
  nothing said so.
- A request about a whole package fails (RequestFailed), saying why, where a file of the package
  cannot be read, it has more than 32768 `.zig` files, or nothing says which declaration the name
  is. `textDocument/references` answered the last with an empty list.
- The diagnostics report more of glint's P009: a pointer to a literal or a `const` of run-time values that
  outlives the call whose frame holds it, and any such pointer in test code.
- Pins glint 0.9.3, gantry 0.5.1, conduit 0.11.3, reactor 0.10.3, strand 0.16.1, ensign 0.4.2 and
  lookout 0.8.3.
- A document whose text comlink cannot take gets a diagnostic saying so and no answers, not
  answers from the text before.

### Fixed

- `textDocument/references` and `textDocument/rename` cover every `.zig` file of the package the
  document is in, and the packages under the session's root that depend on it by path. A session
  started above the package, or one whose build had not answered, found only the files already
  read, and a rename left the uses in the others behind.
- `textDocument/rename` is refused where it left a use behind: a member named by a string given to
  a builtin (`@fieldParentPtr("node", n)`), a ZON file's field, the field of a union tagged by the
  enum, an assembly's output.
- A name written `@"..."` is the same name as without the quotes, and a slice's `len` and `ptr`
  are no longer taken for a member of what the slice holds. A primitive type (`void`) is no longer
  taken for a declaration that quotes its name (`@"void"`).
- `textDocument/rename` in a session with no root is refused for a declaration outside the package.
- An import that only a file's tests use is read: a name that came through it went unfound, by
  definition, references, hover and rename.
- A file changed on disk by anything but the editor is read again at the next request, an open
  document with no unsaved edits too.
- A plain `zig build` compiles: two versions of aegis met in one program, which only a build through
  bay made one.

## [0.1.0] - 2026-12-20

### Added

- Claude Code hooks, run by the plugin (`hooks/hooks.json`) as `comlink hook <event>`, and
  the session's watcher, `comlink watch --claude <pid> --root <dir>`. In a Zig tree a starting
  session is told to load the deferred LSP tool and how diagnostics reach it, and its watcher
  starts. After each Bash command the `.zig` files it changed, found by effect, never by
  reading the command, are checked as an open document is (parse and AstGen errors), and their
  errors come back as the Edit diagnostics do; Edit and Write drain the watcher. The watcher
  stats the `.zig` files it holds at each question, so an edit is named there and then, however
  far behind the system's file events are (seconds, on a loaded Mac's FSEvents); those events,
  through lookout, only tell it of new files, named at the next question after they arrive. It
  holds 32768 files at most, said once where a tree has more; a watcher that is missing is
  started, and said in one line. macOS and Linux; on Windows only Edit and Write are checked.

- A Zig language server over stdio: `initialize` (UTF-8 positions where the editor offers
  them, else UTF-16), open/change/close with incremental edits, parse diagnostics,
  `textDocument/definition` and `textDocument/references` across the build's modules and
  Zig's `std`, `shutdown` and `exit`.
- Members of a value no compile typed are found through the type its source writes; such a
  location carries `"writtenType": true`.
- `$/cancelRequest`: a query runs as a task of its own, one at a time; a cancel refuses it
  (RequestCancelled) and an edit refuses the queries asked before it (ContentModified), so no
  query reads the workspace while an edit writes it.
- Tests: the built program replayed over pipes against recorded transcripts, the dispatcher's
  schedules under shakedown's `explore`, a property that any sequence of edits answers as a
  fresh index does, and the request path fuzzed.
- preflight's gate (`bay ci`) and the hosted workflow it generates.
- The lint in the editor: in a package (a root with `build.zig.zon`), an open document is
  linted once the editor pauses, as the package's gate lints it, through preflight's
  `lint_policy` (its configuration, the files it reads, each file's input to glint): AstGen's
  errors and glint's findings for the version read, a finding the gate fails on an error and
  one it reports a warning (`code` the rule), and the configuration's refusals on
  `ci/preflight.json`, `glint.json` or `build.zig.zon`. A lint gives way to any request and an
  edit cancels it; a cancelled lint writes nothing. AstGen's notes are a diagnostic's
  `relatedInformation`.
- `src/input.zig`, the input seam (`glint.json`): the editor's messages, the workspace's and a
  package's files, and the build's protocol and configuration are read there, each to a limit.
- Compiled types: the package's build of preflight's `preflight-compiled-roots` step (`bay dev`
  for a package with development dependencies, `zig build` otherwise; `--bay` names bay),
  configured for x86_64 Linux, runs as the session starts and again after each save, one build
  at a time and the saves made during one asking for one more. Each build's roots, the objects
  the gate's lint reads, are what definition, references and hover read types from first. A
  query over a file with unsaved edits, or saved since the running build began, or in a build
  that failed, reads the types its source writes; a failed build keeps the last roots. A
  package whose build has no such step reads written types only, and is built no more. Each
  build is a process of its own, not one watched build session: Zig 0.17's build runner panics
  when its watch is asked to stop mid-build (Linux) and missed a save's rebuild (Windows).
- `textDocument/hover`: the declaration's first line, the type the compiled roots give a value
  (else the one its source writes, said with `"writtenType": true`), and its doc comment.
- `textDocument/didSave` (`textDocumentSync.save`): a save is what the next build compiles.
- `textDocument/completion`: the members of a value or type after `.` (by the compiled roots'
  type, else the one its source writes), an enum literal's tags by its place's type, the
  declarations in scope, and the files and modules an `@import` string may name, each with its
  declaration's first line and doc comment. The text is completed at the cursor until it
  parses, so a name half written, or a `.` with nothing after it, is offered for.
- `textDocument/rename` and `textDocument/prepareRename`: the declaration and every place
  `references` finds, across the project's files. A rename that could leave a use behind or
  write code Zig refuses is refused with where and why (RequestFailed): a declaration outside
  the project, a file spelling the name that does not parse, a new name that is no identifier,
  a primitive or `_`, a declaration it would collide with or shadow, and, for a container's
  member, a place spelling it as a member that no type places.
- `textDocument/references` and `textDocument/definition` read a struct literal's field
  (`.{ .count = 1 }`) and an enum literal (`.slow`) by the type of their place, or the type the
  literal writes.
- `textDocument/formatting`: the document as `zig fmt` writes it, byte for byte, rendered
  in-process by the same `std.zig.Ast.render`, replacing only the lines that differ (a line
  diff), so the cursor and folds elsewhere stay put. A document that does not parse is left as
  it is.
- `textDocument/codeAction`: a glint finding's fix as a quick fix. The fix rides on the
  published diagnostic as its `data`, with the version linted, and is offered only while the
  document is still that version.
- Editors: a VS Code extension (`editors/vscode`) that only starts `comlink` (from
  `comlink.path` or `PATH`; `comlink.zig` and `comlink.bay` pass `--zig` and `--bay`), and the
  configuration for Neovim, Helix, Zed and Emacs (eglot) in `editors/README.md`, each marked
  checked against comlink or not.

### Changed

- Pins the family's releases: aegis 0.5.1 (its RunPool no longer loses a free span, which
  stopped the transcripts), glint 0.9.1, strand 0.16.0, gantry 0.5.0, conduit 0.11.1, reactor
  0.10.1, ensign 0.4.1, lookout 0.8.2 (new: the hooks' watcher), preflight 0.23.1 and, in
  development, shakedown 0.8.0.
  comlink needs Zig 0.17.1 (`minimum_zig_version`), as they do. What strand accepts in every
  body is its comptime `protocol.accept`.
- Development on preflight 0.23.1, the workflow generated for it, its options job compiling
  `transcripts-optimize`'s four values; `site` in ci/preflight.json
  says what the package is in a release's `site.json`.
- The Claude Code plugin names comlink's version (`.claude-plugin/plugin.json`), so its users
  are offered releases rather than every commit on main; a test holds it to `build.zig.zon`'s.

### Fixed

- Every spelling of a path names one file: on Windows an editor's `file:///C:/x/b.zig` and an
  import's resolved `C:\x\b.zig` were two files, so a definition through the import read the
  file from disk rather than the open buffer.
- A closed document's diagnostics leave `version` out rather than write `null`, which LSP's
  `version?: integer` does not allow.
- A build that does not configure is logged (with why) rather than passed over in silence;
  so is a `build.zig` that exists but cannot be read.
