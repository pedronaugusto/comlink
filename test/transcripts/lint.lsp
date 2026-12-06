# The lint: an open document of a package is linted as its gate lints it once the editor pauses: the
# manifest's problems (none), then AstGen's errors with glint's findings for the version it read, a
# finding the gate fails on an error. An edit that clears it is linted again for its version.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"rootUri":"$ROOT/linted","capabilities":{"general":{"positionEncodings":["utf-8"]}}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/linted/src/greet.zig","languageId":"zig","version":1,"text":"const std = @import(\"std\");\n\npub fn greet(a: std.mem.Allocator, who: []const u8) ![]u8 {\n    const greetingWord = \"hello\";\n    return std.fmt.allocPrint(a, \"{s} {s}\", .{ greetingWord, who });\n}\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/linted/src/greet.zig","version":1,"diagnostics":[]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/linted/build.zig.zon","diagnostics":[]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/linted/src/greet.zig","version":1,"diagnostics":[{"range":{"start":{"line":4,"character":19},"end":{"line":4,"character":29}},"severity":1,"code":"Z011","source":"glint","message":"uses a deprecated declaration"}]}}
> {"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"$ROOT/linted/src/greet.zig","version":2},"contentChanges":[{"range":{"start":{"line":4,"character":11},"end":{"line":4,"character":33}},"text":"a.print("}]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/linted/src/greet.zig","version":2,"diagnostics":[]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/linted/build.zig.zon","diagnostics":[]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/linted/src/greet.zig","version":2,"diagnostics":[]}}
> {"jsonrpc":"2.0","id":2,"method":"shutdown"}
< {"jsonrpc":"2.0","id":2,"result":null}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
