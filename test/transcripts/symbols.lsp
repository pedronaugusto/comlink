# Symbols and calls: one document open, and its package's other files read from disk for the answer.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"rootUri":"$ROOT/basic","capabilities":{"general":{"positionEncodings":["utf-8"]},"textDocument":{"documentSymbol":{"hierarchicalDocumentSymbolSupport":true}}}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/","@"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true,"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"callHierarchyProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/basic/b.zig","languageId":"zig","version":1,"text":"pub const Counter = struct {\n    count: u32 = 0,\n\n    pub fn bump(self: *Counter) void {\n        self.count += 1;\n    }\n};\n\npub const start = 1;\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/basic/b.zig","version":1,"diagnostics":[]}}
# What the document declares, as a tree.
> {"jsonrpc":"2.0","id":1,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"}}}
< {"jsonrpc":"2.0","id":1,"result":[{"name":"Counter","kind":23,"range":{"start":{"line":0,"character":0},"end":{"line":6,"character":1}},"selectionRange":{"start":{"line":0,"character":10},"end":{"line":0,"character":17}},"children":[{"name":"count","kind":8,"range":{"start":{"line":1,"character":4},"end":{"line":1,"character":18}},"selectionRange":{"start":{"line":1,"character":4},"end":{"line":1,"character":9}},"children":[]},{"name":"bump","kind":6,"range":{"start":{"line":3,"character":4},"end":{"line":5,"character":5}},"selectionRange":{"start":{"line":3,"character":11},"end":{"line":3,"character":15}},"children":[]}]},{"name":"start","kind":14,"range":{"start":{"line":8,"character":0},"end":{"line":8,"character":19}},"selectionRange":{"start":{"line":8,"character":10},"end":{"line":8,"character":15}},"children":[]}]}
# A symbol by a part of its name, then by its container's.
> {"jsonrpc":"2.0","id":2,"method":"workspace/symbol","params":{"query":"mai"}}
< {"jsonrpc":"2.0","id":2,"result":[{"name":"main","kind":12,"location":{"uri":"$ROOT/basic/a.zig","range":{"start":{"line":3,"character":7},"end":{"line":3,"character":11}}}}]}
> {"jsonrpc":"2.0","id":3,"method":"workspace/symbol","params":{"query":"Counter.bump"}}
< {"jsonrpc":"2.0","id":3,"result":[{"name":"bump","kind":6,"location":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":3,"character":11},"end":{"line":3,"character":15}}},"containerName":"Counter"}]}
# Every use of bump: the one in a.zig, which no one opened.
> {"jsonrpc":"2.0","id":4,"method":"textDocument/references","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":3,"character":11},"context":{"includeDeclaration":false}}}
< {"jsonrpc":"2.0","id":4,"result":[{"uri":"$ROOT/basic/a.zig","range":{"start":{"line":5,"character":12},"end":{"line":5,"character":16}},"writtenType":true}]}
# Who calls bump, and what main calls; a field starts no call hierarchy.
> {"jsonrpc":"2.0","id":5,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":3,"character":12}}}
< {"jsonrpc":"2.0","id":5,"result":[{"name":"bump","kind":6,"detail":"Counter","uri":"$ROOT/basic/b.zig","range":{"start":{"line":3,"character":4},"end":{"line":5,"character":5}},"selectionRange":{"start":{"line":3,"character":11},"end":{"line":3,"character":15}}}]}
> {"jsonrpc":"2.0","id":6,"method":"callHierarchy/incomingCalls","params":{"item":{"name":"bump","kind":6,"uri":"$ROOT/basic/b.zig","range":{"start":{"line":3,"character":4},"end":{"line":5,"character":5}},"selectionRange":{"start":{"line":3,"character":11},"end":{"line":3,"character":15}}}}}
< {"jsonrpc":"2.0","id":6,"result":[{"from":{"name":"main","kind":12,"uri":"$ROOT/basic/a.zig","range":{"start":{"line":3,"character":0},"end":{"line":7,"character":1}},"selectionRange":{"start":{"line":3,"character":7},"end":{"line":3,"character":11}}},"fromRanges":[{"start":{"line":5,"character":12},"end":{"line":5,"character":16}}]}]}
> {"jsonrpc":"2.0","id":7,"method":"callHierarchy/outgoingCalls","params":{"item":{"name":"main","kind":12,"uri":"$ROOT/basic/a.zig","range":{"start":{"line":3,"character":0},"end":{"line":7,"character":1}},"selectionRange":{"start":{"line":3,"character":7},"end":{"line":3,"character":11}}}}}
< {"jsonrpc":"2.0","id":7,"result":[{"to":{"name":"bump","kind":6,"detail":"Counter","uri":"$ROOT/basic/b.zig","range":{"start":{"line":3,"character":4},"end":{"line":5,"character":5}},"selectionRange":{"start":{"line":3,"character":11},"end":{"line":3,"character":15}}},"fromRanges":[{"start":{"line":5,"character":12},"end":{"line":5,"character":16}}]},{"to":{"name":"assert","kind":12,"uri":"$ZIGLIB/std/debug.zig","range":{"start":{"line":439,"character":0},"end":{"line":442,"character":1}},"selectionRange":{"start":{"line":439,"character":7},"end":{"line":439,"character":13}}},"fromRanges":[{"start":{"line":6,"character":14},"end":{"line":6,"character":20}}]}]}
> {"jsonrpc":"2.0","id":8,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":1,"character":5}}}
< {"jsonrpc":"2.0","id":8,"result":null}
> {"jsonrpc":"2.0","id":9,"method":"shutdown"}
< {"jsonrpc":"2.0","id":9,"result":null}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
