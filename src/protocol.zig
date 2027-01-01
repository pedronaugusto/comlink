//! The Language Server Protocol's messages comlink reads and writes, as Zig structs strand reads
//! (unknown members ignored) and writes. Only the members comlink reads are declared.
const std = @import("std");
const strand = @import("strand");
const Raw = strand.json.Raw;
const position = @import("position.zig");
const rpc = @import("rpc.zig");

pub const Position = position.Position;
pub const Range = position.Range;

/// Any message's envelope: a request has an id and a method, a notification a method alone, a
/// reply an id alone. The params stay raw until the method says what they are.
pub const Envelope = struct {
    id: ?strand.json.Raw = null,
    method: ?[]const u8 = null,
    params: strand.json.Raw = .null,
};

/// The errors a reply carries (JSON-RPC's and the protocol's codes).
pub const Code = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    server_not_initialized = -32002,
    request_cancelled = -32800,
    content_modified = -32801,
    /// A request understood and refused: a rename that could leave a use behind.
    request_failed = -32803,
};

/// `$/cancelRequest`'s params: the id of the request to cancel, a number or a string.
pub const CancelParams = struct { id: strand.json.Raw };

pub fn Reply(comptime Result: type) type {
    return struct { jsonrpc: []const u8 = "2.0", id: strand.json.Raw, result: Result };
}

pub const Failure = struct {
    jsonrpc: []const u8 = "2.0",
    id: strand.json.Raw,
    @"error": struct { code: i32, message: []const u8 },
};

pub fn Notification(comptime Params: type) type {
    return struct { jsonrpc: []const u8 = "2.0", method: []const u8, params: Params };
}

/// A request of comlink's own to the editor; its reply says nothing comlink reads.
pub const Request = struct { jsonrpc: []const u8 = "2.0", id: []const u8, method: []const u8 };

pub const InitializeParams = struct {
    rootUri: ?[]const u8 = null,
    workspaceFolders: ?[]const WorkspaceFolder = null,
    capabilities: ClientCapabilities = .{},
};

/// What the editor says it takes, of what comlink asks about. A feature the editor names no
/// support for is not announced to it (`ServerCapabilities`).
pub const ClientCapabilities = struct {
    general: ?struct { positionEncodings: ?[]const []const u8 = null } = null,
    textDocument: ?struct {
        documentSymbol: ?struct { hierarchicalDocumentSymbolSupport: bool = false } = null,
        signatureHelp: ?struct {
            signatureInformation: ?struct {
                documentationFormat: ?[]const []const u8 = null,
                parameterInformation: ?struct { labelOffsetSupport: bool = false } = null,
            } = null,
        } = null,
        semanticTokens: ?struct {
            /// Each a bool, or an object that says more: `false` alone is none.
            requests: struct { range: ?strand.json.Raw = null, full: ?strand.json.Raw = null } = .{},
            tokenTypes: []const []const u8 = &.{},
            augmentsSyntaxTokens: bool = false,
        } = null,
        inlayHint: ?struct {} = null,
        typeDefinition: ?struct {} = null,
        documentHighlight: ?struct {} = null,
        completion: ?struct { completionItem: ?struct { snippetSupport: bool = false } = null } = null,
        foldingRange: ?struct { rangeLimit: ?u32 = null, lineFoldingOnly: bool = false } = null,
        selectionRange: ?struct {} = null,
        codeLens: ?struct {} = null,
        codeAction: ?struct { codeActionLiteralSupport: ?strand.json.Raw = null, disabledSupport: bool = false } = null,
    } = null,
    workspace: ?struct {
        semanticTokens: ?struct { refreshSupport: bool = false } = null,
        inlayHint: ?struct { refreshSupport: bool = false } = null,
        workspaceEdit: ?struct { documentChanges: bool = false } = null,
        workspaceFolders: bool = false,
        executeCommand: ?struct {} = null,
    } = null,

    /// Whether a member that is a bool or an object says the editor takes what it names.
    pub fn takes(member: ?strand.json.Raw) bool {
        const raw = member orelse return false;
        return !std.mem.eql(u8, raw.bytes, "false") and !std.mem.eql(u8, raw.bytes, "null");
    }
};

pub const WorkspaceFolder = struct { uri: []const u8 };

/// `workspace/didChangeWorkspaceFolders`' params: the folders opened and those closed.
pub const DidChangeWorkspaceFoldersParams = struct {
    event: struct { added: []const WorkspaceFolder = &.{}, removed: []const WorkspaceFolder = &.{} },
};

pub const InitializeResult = struct {
    capabilities: ServerCapabilities,
    serverInfo: struct { name: []const u8, version: []const u8 },
};

/// What comlink answers. What came to the protocol before an editor could say it takes it is
/// always there; the rest is left out for an editor that does not say so.
pub const ServerCapabilities = struct {
    positionEncoding: []const u8,
    /// Open and close, incremental changes (2), and saves (the package is compiled as it is saved).
    textDocumentSync: struct { openClose: bool = true, change: u8 = 2, save: bool = true } = .{},
    definitionProvider: bool = true,
    referencesProvider: bool = true,
    hoverProvider: bool = true,
    /// A member after `.`, a builtin after `@`, an `@import` string's file as it opens and after each `/`.
    completionProvider: struct { triggerCharacters: []const []const u8 = &.{ ".", "\"", "/", "@" } } = .{},
    /// Rename, asked first whether the name may be renamed (`textDocument/prepareRename`).
    renameProvider: struct { prepareProvider: bool = true } = .{},
    /// The document as `zig fmt` writes it.
    documentFormattingProvider: bool = true,
    /// A glint finding's fix as a quick fix.
    /// To an editor that takes actions of a kind, a fix of a compile error, a refactoring and the imports in order too.
    codeActionProvider: struct { codeActionKinds: []const []const u8 = &.{"quickfix"} } = .{},
    documentSymbolProvider: bool = true,
    workspaceSymbolProvider: bool = true,
    callHierarchyProvider: bool = true,
    signatureHelpProvider: ?SignatureHelpOptions = null,
    semanticTokensProvider: ?SemanticTokensOptions = null,
    inlayHintProvider: ?bool = null,
    typeDefinitionProvider: ?bool = null,
    documentHighlightProvider: ?bool = null,
    workspace: ?WorkspaceOptions = null,
    foldingRangeProvider: ?bool = null,
    selectionRangeProvider: ?bool = null,
    codeLensProvider: ?struct { resolveProvider: bool = false } = null,
    executeCommandProvider: ?struct { commands: []const []const u8 } = null,
    pub const strand = .{ .fields = .{
        .signatureHelpProvider = .{ .omit = .null_value },
        .semanticTokensProvider = .{ .omit = .null_value },
        .inlayHintProvider = .{ .omit = .null_value },
        .typeDefinitionProvider = .{ .omit = .null_value },
        .documentHighlightProvider = .{ .omit = .null_value },
        .workspace = .{ .omit = .null_value },
        .foldingRangeProvider = .{ .omit = .null_value },
        .selectionRangeProvider = .{ .omit = .null_value },
        .codeLensProvider = .{ .omit = .null_value },
        .executeCommandProvider = .{ .omit = .null_value },
    } };
};

/// That several folders may be open, and that comlink is to be told as they change.
pub const WorkspaceOptions = struct {
    workspaceFolders: struct { supported: bool = true, changeNotifications: bool = true } = .{},
};

/// What `textDocument/semanticTokens` answers, and the names its numbers stand for.
pub const SemanticTokensOptions = struct {
    legend: struct { tokenTypes: []const []const u8, tokenModifiers: []const []const u8 },
    range: bool,
    full: bool,
};

/// The characters that ask for a call's signature, and those that ask again while one is shown.
pub const SignatureHelpOptions = struct {
    triggerCharacters: []const []const u8 = &.{ "(", "," },
    retriggerCharacters: []const []const u8 = &.{")"},
};

pub const TextDocumentIdentifier = struct { uri: []const u8 };

pub const DidOpenParams = struct {
    textDocument: struct { uri: []const u8, version: i32 = 0, text: []const u8 },
};

pub const DidChangeParams = struct {
    textDocument: struct { uri: []const u8, version: i32 = 0 },
    contentChanges: []const Change,
    /// A range's text replaces it; a change without one is the whole document.
    pub const Change = struct { range: ?Range = null, text: []const u8 };
};

/// What a document's notification says where the rest of it cannot be read.
pub const DocumentNamed = struct {
    textDocument: struct { uri: []const u8, version: ?i32 = null },
};

pub const DidCloseParams = struct { textDocument: TextDocumentIdentifier };
pub const DidSaveParams = struct { textDocument: TextDocumentIdentifier };

pub const TextDocumentPositionParams = struct {
    textDocument: TextDocumentIdentifier,
    position: Position,
};

pub const ReferenceParams = struct {
    textDocument: TextDocumentIdentifier,
    position: Position,
    context: struct { includeDeclaration: bool = false } = .{},
};

/// A place in a document. `writtenType`, comlink's own member, left out unless true: the answer
/// came through a type the source writes, not one the compilation established (a member of
/// `self` in code no compile reached), which an editor may show beside it. `unsure`, comlink's
/// own as well: the place spells the name and no type says what it names.
pub const Location = struct {
    uri: []const u8,
    range: Range,
    writtenType: bool = false,
    unsure: bool = false,
    pub const strand = .{ .fields = .{ .writtenType = .{ .omit = .default_value }, .unsure = .{ .omit = .default_value } } };
};

pub const DocumentSymbolParams = struct { textDocument: TextDocumentIdentifier };
pub const WorkspaceSymbolParams = struct { query: []const u8 = "" };

/// `textDocument/documentSymbol`'s answer to an editor that takes a tree: `range` is all of the
/// declaration, `selectionRange` its name.
pub const DocumentSymbol = struct {
    name: []const u8,
    kind: SymbolKind,
    range: Range,
    selectionRange: Range,
    children: []const DocumentSymbol,
};

/// A declaration and where it is: `workspace/symbol`'s answer, and `textDocument/documentSymbol`'s
/// to an editor that takes no tree.
pub const SymbolInformation = struct {
    name: []const u8,
    kind: SymbolKind,
    location: Location,
    containerName: ?[]const u8 = null,
    pub const strand = .{ .fields = .{ .containerName = .{ .omit = .null_value } } };
};

/// LSP's SymbolKind, a number on the wire.
pub const SymbolKind = u8;

/// A declaration of the call hierarchy; `detail` is what it is written in.
pub const CallHierarchyItem = struct {
    name: []const u8,
    kind: SymbolKind,
    detail: ?[]const u8 = null,
    uri: []const u8,
    range: Range,
    selectionRange: Range,
    pub const strand = .{ .fields = .{ .detail = .{ .omit = .null_value } } };
};

/// `callHierarchy/incomingCalls`' and `callHierarchy/outgoingCalls`' params: the item as comlink
/// gave it: its place, and its name, which that place must still hold. A `kind` of 1 is a file's.
pub const CallsParams = struct {
    item: struct { uri: []const u8, name: []const u8, kind: SymbolKind = 0, selectionRange: Range },
};

/// Calls of the item, by the declaration they are written in. `unsure` as a `Location`'s.
pub const IncomingCall = struct {
    from: CallHierarchyItem,
    fromRanges: []const Range,
    unsure: bool = false,
    pub const strand = .{ .fields = .{ .unsure = .{ .omit = .default_value } } };
};

/// Calls written in the item, by the declaration they call. `unsure` as a `Location`'s: `to` is
/// then the name where it is called.
pub const OutgoingCall = struct {
    to: CallHierarchyItem,
    fromRanges: []const Range,
    unsure: bool = false,
    pub const strand = .{ .fields = .{ .unsure = .{ .omit = .default_value } } };
};

/// `textDocument/hover`'s answer: markdown, over the name's range. `writtenType` as a
/// `Location`'s: a type shown came from what the source writes, not the compilation.
pub const Hover = struct {
    contents: struct { kind: []const u8 = "markdown", value: []const u8 },
    range: Range,
    writtenType: bool = false,
    pub const strand = .{ .fields = .{ .writtenType = .{ .omit = .default_value } } };
};

/// Text and what it is written in: `markdown` or `plaintext`.
pub const MarkupContent = struct { kind: []const u8, value: []const u8 };

/// `textDocument/signatureHelp`'s answer: what the call at the cursor may call, and which
/// parameter the argument there is.
pub const SignatureHelp = struct {
    signatures: []const SignatureInformation,
    activeSignature: u32 = 0,
    activeParameter: ?u32 = null,
    pub const strand = .{ .fields = .{ .activeParameter = .{ .omit = .null_value } } };
};

pub const SignatureInformation = struct {
    label: []const u8,
    documentation: ?MarkupContent = null,
    parameters: ?[]const ParameterInformation = null,
    pub const strand = .{ .fields = .{ .documentation = .{ .omit = .null_value }, .parameters = .{ .omit = .null_value } } };
};

pub const ParameterInformation = struct {
    label: Label,

    /// The parameter's text, which the signature's label holds, or, to an editor that takes it
    /// (`labelOffsetSupport`), where in that label it is: from and to, counted in UTF-16 units
    /// whatever encoding positions are in (LSP 3.17, `ParameterInformation`).
    pub const Label = union(enum) {
        text: []const u8,
        offsets: [2]u32,

        pub fn strandSerialize(self: Label, access: anytype) @TypeOf(access.*).Error!void {
            return switch (self) {
                .text => |text| access.write(text),
                .offsets => |offsets| access.write(offsets),
            };
        }
    };
};

/// `textDocument/semanticTokens/full`'s params, and `/range`'s, which gives a range.
pub const SemanticTokensParams = struct { textDocument: TextDocumentIdentifier, range: ?Range = null };

/// `textDocument/semanticTokens`' answer: five numbers a token. Lines after the token before,
/// characters after it on one line (else from the line's start), length, both in the session's
/// units, then the type and modifiers by the legend announced.
pub const SemanticTokens = struct { data: []const u32 };

/// `textDocument/inlayHint`'s params: the part of the document an editor shows.
pub const InlayHintParams = struct { textDocument: TextDocumentIdentifier, range: Range };

/// A text an editor shows at a position, which the document does not hold: a type (kind 1) or a
/// parameter's name (2).
pub const InlayHint = struct {
    position: Position,
    label: []const u8,
    kind: u8,
    paddingRight: bool = false,
    pub const strand = .{ .fields = .{ .paddingRight = .{ .omit = .default_value } } };
};

/// A place that names what the cursor is on: read there (kind 2) or written (3).
pub const DocumentHighlight = struct { range: Range, kind: u8 };

/// Lines an editor may hide: from the end of `startLine`, or from `startCharacter` on it, to the end
/// of `endLine`, or to `endCharacter`.
pub const FoldingRange = struct {
    startLine: u32,
    startCharacter: ?u32 = null,
    endLine: u32,
    endCharacter: ?u32 = null,
    /// `comment` or `imports`; none for any other.
    kind: ?[]const u8 = null,
    pub const strand = .{ .fields = .{ .startCharacter = .{ .omit = .null_value }, .endCharacter = .{ .omit = .null_value }, .kind = .{ .omit = .null_value } } };
};

pub const SelectionRangeParams = struct { textDocument: TextDocumentIdentifier, positions: []const Position };

/// A range a selection grows to, and the one that grows to.
pub const SelectionRange = struct {
    range: Range,
    parent: ?*const SelectionRange = null,
    pub const strand = .{ .fields = .{ .parent = .{ .omit = .null_value } } };
};

/// The command that runs one test: comlink's own, its one argument a `RunTest`.
pub const run_test = "comlink.runTest";

/// The test a `run_test` names: the document it is in, and its name there (`testing.Test`).
pub const RunTest = struct { uri: []const u8, @"test": []const u8 };

/// A command shown over a line of the document (`textDocument/codeLens`): here always `run_test`.
pub const CodeLens = struct {
    range: Range,
    command: struct { title: []const u8, command: []const u8 = run_test, arguments: []const RunTest },
};

/// `workspace/executeCommand`'s params: a command comlink announced, and what it takes.
pub const ExecuteCommandParams = struct { command: []const u8, arguments: []const strand.json.Raw = &.{} };

/// What an editor shows its user (`window/showMessage`) or keeps in its log (`window/logMessage`), its
/// type LSP's MessageType: 1 an error, 3 information.
pub const MessageParams = struct { type: u8, message: []const u8 };

/// `textDocument/formatting`'s params: the editor's options are not read, as `zig fmt` has none.
pub const DocumentFormattingParams = struct { textDocument: TextDocumentIdentifier };

/// `textDocument/codeAction`'s params. The diagnostics are read one by one (`CodeActionParams.Seen`):
/// an editor sends every diagnostic at the range, another server's among them, in shapes comlink
/// does not write (a number for `code`).
pub const CodeActionParams = struct {
    textDocument: TextDocumentIdentifier,
    range: Range,
    context: struct {
        diagnostics: []const strand.json.Raw = &.{},
        /// The kinds asked for, each with those under it; null for any.
        only: ?[]const []const u8 = null,
        /// 1 as someone asked for them, 2 as the cursor moved.
        triggerKind: ?u8 = null,
    } = .{},

    /// What a diagnostic must have for comlink to offer its fix.
    pub const Seen = struct {
        range: Range,
        message: []const u8,
        source: ?[]const u8 = null,
        data: ?Diagnostic.Fix = null,
    };
};

/// A change offered: its title and kind, the diagnostics it fixes (as the editor sent them), and its
/// edits, or why it cannot be made.
pub const CodeAction = struct {
    title: []const u8,
    kind: []const u8 = "quickfix",
    diagnostics: ?[]const Raw = null,
    edit: ?WorkspaceEdit = null,
    isPreferred: ?bool = null,
    disabled: ?struct { reason: []const u8 } = null,
    pub const strand = .{ .fields = .{ .diagnostics = .{ .omit = .null_value }, .edit = .{ .omit = .null_value }, .isPreferred = .{ .omit = .null_value }, .disabled = .{ .omit = .null_value } } };
};

pub const RenameParams = struct {
    textDocument: TextDocumentIdentifier,
    position: Position,
    newName: []const u8,
};

/// `textDocument/prepareRename`'s answer: the name's range, and the name as the editor offers it.
pub const PrepareRename = struct { range: Range, placeholder: []const u8 };

/// The edits of each document: by its URI, or, to an editor that takes those, each with the version
/// its edits are counted in, which the editor refuses them for once it has another.
pub const WorkspaceEdit = struct {
    changes: ?Changes = null,
    documentChanges: ?[]const TextDocumentEdit = null,
    pub const strand = .{ .fields = .{ .changes = .{ .omit = .null_value }, .documentChanges = .{ .omit = .null_value } } };

    /// A document's edits. Its version is null, which LSP writes out, for one that is not open.
    pub const TextDocumentEdit = struct {
        textDocument: struct { uri: []const u8, version: ?i32 },
        edits: []const TextEdit,
    };

    /// A JSON object keyed by URI.
    pub const Changes = struct {
        entries: []const Entry,

        pub const Entry = struct { key: []const u8, value: []const TextEdit };

        pub fn strandSerialize(self: Changes, access: anytype) @TypeOf(access.*).Error!void {
            return access.writePairs(self.entries);
        }
    };
};

/// Text that replaces a range.
pub const TextEdit = struct { range: Range, newText: []const u8 };

/// `textDocument/completion`'s answer: the names that may be written, each replacing the name
/// being written (`textEdit`). `writtenType` as a `Location`'s: a holder's type came from what
/// the source writes, not the compilation.
pub const CompletionList = struct {
    /// Whether a letter more may bring names this answer has not.
    isIncomplete: bool = false,
    items: []const CompletionItem,
    writtenType: bool = false,
    pub const strand = .{ .fields = .{ .writtenType = .{ .omit = .default_value } } };
};

/// One name offered: its LSP kind, its declaration's first line (`detail`) and its doc comment
/// (`documentation`, markdown), where it has them.
pub const CompletionItem = struct {
    label: []const u8,
    /// LSP's CompletionItemKind: 3 function, 5 field, 6 variable, 9 module, 14 keyword, 15 snippet,
    /// 17 file, 20 enum member, 21 constant, 22 struct (any type).
    kind: u8,
    detail: ?[]const u8 = null,
    documentation: ?struct { kind: []const u8 = "markdown", value: []const u8 } = null,
    /// What it is ordered by where a label would not do.
    sortText: ?[]const u8 = null,
    /// 2: the edit's text is a snippet (`${1:name}`); none: it is text.
    insertTextFormat: ?u8 = null,
    textEdit: TextEdit,
    /// What else is written with it: the import of a name another file declares.
    additionalTextEdits: ?[]const TextEdit = null,
    pub const strand = .{ .fields = .{ .additionalTextEdits = .{ .omit = .null_value }, .detail = .{ .omit = .null_value }, .documentation = .{ .omit = .null_value }, .sortText = .{ .omit = .null_value }, .insertTextFormat = .{ .omit = .null_value } } };
};

pub const Diagnostic = struct {
    range: Range,
    /// 1 error, 2 warning, 3 information, 4 hint.
    severity: u8 = 1,
    /// The rule a lint finding is of (`Z011`); none for the compiler's errors.
    code: ?[]const u8 = null,
    source: []const u8 = "zig",
    message: []const u8,
    /// Where else it bears: a compile error's notes, a finding's related spans.
    relatedInformation: ?[]const Related = null,
    /// A glint finding's fix, which `textDocument/codeAction` reads back from the editor.
    data: ?Fix = null,
    pub const strand = .{ .fields = .{ .code = .{ .omit = .null_value }, .relatedInformation = .{ .omit = .null_value }, .data = .{ .omit = .null_value } } };

    /// A finding's edits, in the document as it was at `version`: offered only while the
    /// document is still that version, as the edits' positions hold only there.
    pub const Fix = struct { version: i32, edits: []const TextEdit };

    /// LSP's DiagnosticRelatedInformation.
    pub const Related = struct { location: Location, message: []const u8 };
};

pub const PublishDiagnosticsParams = struct {
    uri: []const u8,
    /// The document's version, left out for a document not open (LSP's `version?: integer`).
    version: ?i32 = null,
    diagnostics: []const Diagnostic,
    pub const strand = .{ .fields = .{ .version = .{ .omit = .null_value } } };
};

/// Every type comlink writes to the editor, but a reply's `result`, which LSP makes nullable.
const outgoing = .{ Location, Hover, DocumentSymbol, SymbolInformation, CallHierarchyItem, IncomingCall, OutgoingCall, CodeAction, PrepareRename, WorkspaceEdit, CompletionList, CompletionItem, TextEdit, Diagnostic, Diagnostic.Related, PublishDiagnosticsParams, InitializeResult, ServerCapabilities, SignatureHelp, SignatureInformation, SemanticTokens, InlayHint, DocumentHighlight, FoldingRange, SelectionRange, CodeLens, MessageParams, Failure };

/// `bytes`, a message's body or a value in one, as a `T`, its strings in `bytes` or on `a`. A member
/// comlink does not read is passed over. A byte or an escape that is no Unicode is read as U+FFFD:
/// an editor cuts a surrogate pair in two where an edit does, and U+FFFD is one UTF-16 unit as the
/// half is, so the positions after it stay the editor's. `rpc.max_body` alone bounds a message:
/// strand's limits are raised to what one of this length needs.
pub fn read(comptime T: type, a: std.mem.Allocator, bytes: []const u8) strand.json.ParseError(T)!T {
    return strand.json.parseLeaky(T, a, bytes, .{ .ignore_unknown_fields = true, .invalid_unicode = .replace, .limits = .sized(bytes.len) });
}

/// `read`, for a value written back as it came: one that is no Unicode is refused, as strand writes
/// none.
pub fn readExact(comptime T: type, a: std.mem.Allocator, bytes: []const u8) strand.json.ParseError(T)!T {
    return strand.json.parseLeaky(T, a, bytes, .{ .ignore_unknown_fields = true, .limits = .sized(bytes.len) });
}

/// Writes `message` to `out` as JSON, as long as a message read may be (`rpc.max_body`). `gpa` holds
/// what strand keeps while it writes.
pub fn write(out: *std.Io.Writer, gpa: std.mem.Allocator, message: anytype) strand.json.WriteError(@TypeOf(message))!void {
    return strand.json.write(out, message, .{ .gpa = gpa, .limits = .sized(rpc.max_body) });
}

test "an envelope reads a request, a notification and a reply, each member it lacks at its default" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try read(Envelope, a, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"shutdown\"}");
    try std.testing.expectEqualStrings("7", request.id.?.bytes);
    try std.testing.expectEqualStrings("shutdown", request.method.?);
    try std.testing.expectEqualStrings("null", request.params.bytes);
    const notification = try read(Envelope, a, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":{\"x\":[1]}}");
    try std.testing.expect(notification.id == null);
    try std.testing.expectEqualStrings("{\"x\":[1]}", notification.params.bytes);
    const reply = try read(Envelope, a, "{\"id\":\"a\",\"result\":null}");
    try std.testing.expect(reply.method == null);
}

test "a message is written however long, up to what a message read may be" {
    const gpa = std.testing.allocator;
    const long = try gpa.alloc(u8, 17 << 20);
    defer gpa.free(long);
    @memset(long, 'x');
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer.Discarding = .init(&buffer);
    const start: Position = .{ .line = 0, .character = 0 };
    try write(&out.writer, gpa, TextEdit{ .range = .{ .start = start, .end = start }, .newText = long });
    try std.testing.expect(out.fullCount() > long.len);
}

test "a location carries writtenType only when a written type gave it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const range: Range = .{ .start = .{ .line = 1, .character = 2 }, .end = .{ .line = 1, .character = 8 } };
    try strand.json.write(&out.writer, Location{ .uri = "file:///w/b.zig", .range = range }, .{});
    try std.testing.expectEqualStrings("{\"uri\":\"file:///w/b.zig\",\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":8}}}", out.written());
    out.clearRetainingCapacity();
    try strand.json.write(&out.writer, Location{ .uri = "file:///w/b.zig", .range = range, .writtenType = true }, .{});
    try std.testing.expectEqualStrings("{\"uri\":\"file:///w/b.zig\",\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":8}},\"writtenType\":true}", out.written());
}

test "a member LSP makes optional is left out when it has no value, never written as null" {
    // LSP's `name?: T` is absent or a T: an editor may refuse a null there. Every optional field
    // of every type comlink writes says so to strand.
    inline for (outgoing) |T| {
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |field, Field| {
            if (@typeInfo(Field) == .optional) {
                if (!@hasDecl(T, "strand") or !@hasField(@TypeOf(T.strand.fields), field) or
                    @field(T.strand.fields, field).omit != .null_value)
                    @compileError(@typeName(T) ++ "." ++ field ++ " is optional and would be written as null");
            }
        }
    }
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // A closed document's diagnostics: no version.
    try strand.json.write(&out.writer, PublishDiagnosticsParams{ .uri = "file:///w/b.zig", .diagnostics = &.{} }, .{});
    try std.testing.expectEqualStrings("{\"uri\":\"file:///w/b.zig\",\"diagnostics\":[]}", out.written());
    out.clearRetainingCapacity();
    try strand.json.write(&out.writer, PublishDiagnosticsParams{ .uri = "file:///w/b.zig", .version = 3, .diagnostics = &.{} }, .{});
    try std.testing.expectEqualStrings("{\"uri\":\"file:///w/b.zig\",\"version\":3,\"diagnostics\":[]}", out.written());
}
