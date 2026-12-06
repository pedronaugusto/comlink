# Input that ends with no exit ends the program as an exit would: here with no shutdown, 1.
> {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"capabilities":{}}}
< {"jsonrpc":"2.0","id":0,"result":{"capabilities":{"positionEncoding":"utf-16","textDocumentSync":{"openClose":true,"change":2},"definitionProvider":true,"referencesProvider":true},"serverInfo":{"name":"comlink","version":"$VERSION"}}}
exit 1
