# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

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
- Compiled types: the package's build stays open over the build protocol (`bay dev --listen=-`
  for a package with development dependencies, `zig build --listen=-` otherwise; `--bay`
  names bay), configured for x86_64 Linux and asked for preflight's `preflight-compiled-roots`
  step with its files watched. Each build's roots, the objects the gate's lint reads, are what
  definition, references and hover read types from first. A query over a file with unsaved
  edits, or saved since the last build began, reads the types its source writes; a build that
  fails keeps the last roots. A package without the step reads written types only.
- `textDocument/hover`: the declaration's first line, the type the compiled roots give a value
  (else the one its source writes, said with `"writtenType": true`), and its doc comment.
- `textDocument/didSave` (`textDocumentSync.save`): a save is what the next build compiles.

### Fixed

- Every spelling of a path names one file: on Windows an editor's `file:///C:/x/b.zig` and an
  import's resolved `C:\x\b.zig` were two files, so a definition through the import read the
  file from disk rather than the open buffer.
- A closed document's diagnostics leave `version` out rather than write `null`, which LSP's
  `version?: integer` does not allow.
- A build that does not configure is logged (with why) rather than passed over in silence;
  so is a `build.zig` that exists but cannot be read.
