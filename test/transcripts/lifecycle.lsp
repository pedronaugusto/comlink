# The lifecycle: nothing before initialize, one initialize, nothing after shutdown but exit.
> {"jsonrpc":"2.0","id":1,"method":"textDocument/definition","params":{}}
< {"jsonrpc":"2.0","id":1,"error":{"code":-32002,"message":"initialize comes first"}}
> {"jsonrpc":"2.0","id":2,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8","utf-16"]}}}}
< {"jsonrpc":"2.0","id":2,"result":{"capabilities":{"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":true},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".","\"","/"]},"renameProvider":{"prepareProvider":true},"documentFormattingProvider":true,"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"callHierarchyProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
> {"jsonrpc":"2.0","id":3,"method":"initialize","params":{"capabilities":{}}}
< {"jsonrpc":"2.0","id":3,"error":{"code":-32600,"message":"initialize was already received"}}
> {"jsonrpc":"2.0","method":"initialized","params":{}}
# A method comlink does not answer, and a notification it does not know.
> {"jsonrpc":"2.0","id":4,"method":"textDocument/semanticTokens/full","params":{}}
< {"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"textDocument/semanticTokens/full"}}
> {"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{}}}
# Not JSON-RPC at all.
> {"jsonrpc":
< {"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"the message is not a JSON-RPC message"}}
> {"jsonrpc":"2.0","id":5,"method":"shutdown"}
< {"jsonrpc":"2.0","id":5,"result":null}
> {"jsonrpc":"2.0","id":6,"method":"textDocument/definition","params":{}}
< {"jsonrpc":"2.0","id":6,"error":{"code":-32600,"message":"the server was shut down"}}
> {"jsonrpc":"2.0","method":"exit"}
exit 0
