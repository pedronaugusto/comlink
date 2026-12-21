# The lint's configuration refused: a rule ci/preflight.json names that no rule of the run has is
# the gate's refusal, shown on the configuration; the document's own diagnostics stand.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"rootUri":"$ROOT/misconfigured","capabilities":{"general":{"positionEncodings":["utf-8"]}}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true,"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"callHierarchyProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
> {"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"$ROOT/misconfigured/src/root.zig","languageId":"zig","version":1,"text":"pub const answer = 42;\n"}}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/misconfigured/src/root.zig","version":1,"diagnostics":[]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/misconfigured/ci/preflight.json","diagnostics":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"severity":1,"source":"preflight","message":"glint: `Q999` is not a rule glint has"}]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/misconfigured/build.zig.zon","diagnostics":[]}}
< {"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"$ROOT/misconfigured/src/root.zig","version":1,"diagnostics":[]}}
> {"jsonrpc":"2.0","id":2,"method":"shutdown"}
< {"jsonrpc":"2.0","id":2,"result":null}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
