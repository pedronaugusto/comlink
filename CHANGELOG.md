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

### Fixed

- Every spelling of a path names one file: on Windows an editor's `file:///C:/x/b.zig` and an
  import's resolved `C:\x\b.zig` were two files, so a definition through the import read the
  file from disk rather than the open buffer.
- A closed document's diagnostics leave `version` out rather than write `null`, which LSP's
  `version?: integer` does not allow.
- A build that does not configure is logged (with why) rather than passed over in silence;
  so is a `build.zig` that exists but cannot be read.
