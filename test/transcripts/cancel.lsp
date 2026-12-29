# A cancel of a request already answered, or never asked, changes nothing.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"rootUri":"$ROOT/basic","capabilities":{"general":{"positionEncodings":["utf-8"]}}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/","@"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true,"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"callHierarchyProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/basic/b.zig","languageId":"zig","version":1,"text":"pub const Counter = struct {\n    count: u32 = 0,\n\n    pub fn bump(self: *Counter) void {\n        self.count += 1;\n    }\n};\n\npub const start = 1;\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/basic/b.zig","version":1,"diagnostics":[]}}
> {"jsonrpc":"2.0","id":1,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":3,"character":23}}}
< {"jsonrpc":"2.0","id":1,"result":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":0,"character":10},"end":{"line":0,"character":17}}}}
> {"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":1}}
> {"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":"never"}}
> {"jsonrpc":"2.0","id":2,"method":"textDocument/definition","params":{"textDocument":{"uri":"$ROOT/basic/b.zig"},"position":{"line":4,"character":13}}}
< {"jsonrpc":"2.0","id":2,"result":{"uri":"$ROOT/basic/b.zig","range":{"start":{"line":1,"character":4},"end":{"line":1,"character":9}},"writtenType":true}}
> {"jsonrpc":"2.0","id":3,"method":"shutdown"}
< {"jsonrpc":"2.0","id":3,"result":null}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
