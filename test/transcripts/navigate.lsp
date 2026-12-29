# Navigation across the fixtures' files and into Zig's library, each document open.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"rootUri":"$ROOT/basic","capabilities":{"general":{"positionEncodings":["utf-8"]}}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/","@"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true,"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"callHierarchyProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/basic/a.zig","languageId":"zig","version":1,"text":"const std = @import(\"std\");\nconst b = @import(\"b.zig\");\n\npub fn main() void {\n    var counter: b.Counter = .{ .count = b.start };\n    counter.bump();\n    std.debug.assert(counter.count == 2);\n}\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/basic/a.zig","version":1,"diagnostics":[]}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/basic/b.zig","languageId":"zig","version":1,"text":"pub const Counter = struct {\n    count: u32 = 0,\n\n    pub fn bump(self: *Counter) void {\n        self.count += 1;\n    }\n};\n\npub const start = 1;\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/basic/b.zig","version":1,"diagnostics":[]}}
# A declaration in another file: Counter, then start.
> {"jsonrpc":"2.0","id":1,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":4,"character":19}}}
< {"jsonrpc":"2.0","id":1,"result":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":0,"character":10},"end":{"line":0,"character":17}}}}
> {"jsonrpc":"2.0","id":2,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":4,"character":43}}}
< {"jsonrpc":"2.0","id":2,"result":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":8,"character":10},"end":{"line":8,"character":15}}}}
# A method, through the variable's written type.
> {"jsonrpc":"2.0","id":3,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":5,"character":12}}}
< {"jsonrpc":"2.0","id":3,"result":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":3,"character":11},"end":{"line":3,"character":15}},"writtenType":true}}
# A field: the compilation never typed counter, so the answer comes from its written type.
> {"jsonrpc":"2.0","id":4,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":6,"character":29}}}
< {"jsonrpc":"2.0","id":4,"result":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":1,"character":4},"end":{"line":1,"character":9}},"writtenType":true}}
# Into Zig's library.
> {"jsonrpc":"2.0","id":5,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":6,"character":14}}}
< {"jsonrpc":"2.0","id":5,"result":{"uri":"$ZIGLIB/std/debug.zig","range":{"start":{"line":439,"character":7},"end":{"line":439,"character":13}}}}
# Every use of Counter, in both files.
> {"jsonrpc":"2.0","id":6,"method":"textDocument/references","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":0,"character":10},"context":{"includeDeclaration":true}}}
< {"jsonrpc":"2.0","id":6,"result":[{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":0,"character":10},"end":{"line":0,"character":17}}},{"uri":"$ROOT/basic/a.zig","range":{"start":{"line":4,"character":19},"end":{"line":4,"character":26}}},{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":3,"character":23},"end":{"line":3,"character":30}}}]}
# Hover: a variable, its declaration and the type its source writes, said so; then a method, its first line.
> {"jsonrpc":"2.0","id":8,"method":"textDocument/hover","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":5,"character":6}}}
< {"jsonrpc":"2.0","id":8,"result":{"contents":{"kind":"markdown","value":"```zig\nvar counter: b.Counter = .{ .count = b.start }\n```\n\n`Counter`"},"range":{"start":{"line":5,"character":4},"end":{"line":5,"character":11}},"writtenType":true}}
> {"jsonrpc":"2.0","id":9,"method":"textDocument/hover","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":5,"character":13}}}
< {"jsonrpc":"2.0","id":9,"result":{"contents":{"kind":"markdown","value":"```zig\npub fn bump(self: *Counter) void\n```"},"range":{"start":{"line":5,"character":12},"end":{"line":5,"character":16}},"writtenType":true}}
# Completion: a member after the dot, by the variable's written type, each replacing the name written.
> {"jsonrpc":"2.0","id":10,"method":"textDocument/completion","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":5,"character":12}}}
< {"jsonrpc":"2.0","id":10,"result":{"isIncomplete":false,"items":[{"label":"count","kind":5,"detail":"count: u32 = 0","textEdit":{"range":{"start":{"line":5,"character":12},"end":{"line":5,"character":16}},"newText":"count"}},{"label":"bump","kind":3,"detail":"pub fn bump(self: *Counter) void","textEdit":{"range":{"start":{"line":5,"character":12},"end":{"line":5,"character":16}},"newText":"bump"}}],"writtenType":true}}
# Rename: asked first, then Counter to Tally in both files; a name Zig takes as no declaration's is refused.
> {"jsonrpc":"2.0","id":12,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":0,"character":12}}}
< {"jsonrpc":"2.0","id":12,"result":{"range":{"start":{"line":0,"character":10},"end":{"line":0,"character":17}},"placeholder":"Counter"}}
> {"jsonrpc":"2.0","id":13,"method":"textDocument/rename","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":0,"character":12},"newName":"Tally"}}
< {"jsonrpc":"2.0","id":13,"result":{"changes":{"$ROOT/basic/b.zig":[{"range":{"start":{"line":0,"character":10},"end":{"line":0,"character":17}},"newText":"Tally"},{"range":{"start":{"line":3,"character":23},"end":{"line":3,"character":30}},"newText":"Tally"}],"$ROOT/basic/a.zig":[{"range":{"start":{"line":4,"character":19},"end":{"line":4,"character":26}},"newText":"Tally"}]}}}
> {"jsonrpc":"2.0","id":14,"method":"textDocument/rename","params":{"textDocument":{"uri":"$ROOT/basic/a.zig"},"position":{"line":4,"character":20},"newName":"u8"}}
< {"jsonrpc":"2.0","id":14,"error":{"code":-32803,"message":"`u8` is no name Zig takes for a declaration"}}
# Formatting: a document as zig fmt writes it, by its lines that differ.
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/basic/loose.zig","languageId":"zig","version":1,"text":"pub fn f()   void {}\n\npub const g=1;\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/basic/loose.zig","version":1,"diagnostics":[]}}
> {"jsonrpc":"2.0","id":15,"method":"textDocument/formatting","params":{"textDocument":{"uri":"$ROOT/basic/loose.zig"},"options":{"tabSize":4,"insertSpaces":true}}}
< {"jsonrpc":"2.0","id":15,"result":[{"range":{"start":{"line":0,"character":0},"end":{"line":1,"character":0}},"newText":"pub fn f() void {}\n"},{"range":{"start":{"line":2,"character":0},"end":{"line":3,"character":0}},"newText":"pub const g = 1;\n"}]}
> {"jsonrpc":"2.0","id":7,"method":"shutdown"}
< {"jsonrpc":"2.0","id":7,"result":null}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
