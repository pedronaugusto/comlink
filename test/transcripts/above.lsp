# A session started above the package: a rename and the references reach every file of it, its tests
# among them, though one document is open and no build named the rest.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"rootUri":"$ROOT/above","capabilities":{"general":{"positionEncodings":["utf-8"]}}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/","@"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true,"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"callHierarchyProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/above/package/src/uri.zig","languageId":"zig","version":1,"text":"pub fn toPath(uri: []const u8) []const u8 {\n    return uri[\"file://\".len..];\n}\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/above/package/src/uri.zig","version":1,"diagnostics":[]}}
> {"jsonrpc":"2.0","id":1,"method":"textDocument/rename","params":{"textDocument":{"uri":"$ROOT/above/package/src/uri.zig"},"position":{"line":0,"character":8},"newName":"pathOf"}}
< {"jsonrpc":"2.0","id":1,"result":{"changes":{"$ROOT/above/package/src/uri.zig":[{"range":{"start":{"line":0,"character":7},"end":{"line":0,"character":13}},"newText":"pathOf"}],"$ROOT/above/package/src/Server.zig":[{"range":{"start":{"line":3,"character":15},"end":{"line":3,"character":21}},"newText":"pathOf"}],"$ROOT/above/package/src/uri_test.zig":[{"range":{"start":{"line":4,"character":15},"end":{"line":4,"character":21}},"newText":"pathOf"},{"range":{"start":{"line":8,"character":49},"end":{"line":8,"character":55}},"newText":"pathOf"}]}}}
> {"jsonrpc":"2.0","id":2,"method":"textDocument/references","params":{"textDocument":{"uri":"$ROOT/above/package/src/uri.zig"},"position":{"line":0,"character":8},"context":{"includeDeclaration":false}}}
< {"jsonrpc":"2.0","id":2,"result":[{"uri":"$ROOT/above/package/src/Server.zig","range":{"start":{"line":3,"character":15},"end":{"line":3,"character":21}}},{"uri":"$ROOT/above/package/src/uri_test.zig","range":{"start":{"line":4,"character":15},"end":{"line":4,"character":21}}},{"uri":"$ROOT/above/package/src/uri_test.zig","range":{"start":{"line":8,"character":49},"end":{"line":8,"character":55}}}]}
> {"jsonrpc":"2.0","id":3,"method":"shutdown"}
< {"jsonrpc":"2.0","id":3,"result":null}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
