//! The dispatcher: each message from the editor in order, the lifecycle held to the protocol,
//! document changes applied to new generations, and each request answered from the workspace.
//! Before `initialize` every request is refused; after `shutdown` every one but `exit`.
const std = @import("std");
const strand = @import("strand");
const protocol = @import("protocol.zig");
const rpc = @import("rpc.zig");
const position = @import("position.zig");
const uri = @import("uri.zig");
const name = @import("name.zig").name;
const Workspace = @import("Workspace.zig");
const Server = @This();

/// The version `initialize` reports, as the build stamps it.
pub const Options = struct { version: []const u8 = "0.0.0", std_root: ?[]const u8 = null };

gpa: std.mem.Allocator,
io: std.Io,
out: *std.Io.Writer,
options: Options,
workspace: Workspace,
state: enum { waiting, running, shut_down } = .waiting,
encoding: position.Encoding = .@"utf-16",

pub fn init(self: *Server, gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, options: Options) (Workspace.InitError || @import("Names.zig").InternError)!void {
    self.* = .{ .gpa = gpa, .io = io, .out = out, .options = options, .workspace = undefined };
    try self.workspace.init(gpa, io);
    if (options.std_root) |root| self.workspace.std_root = try self.workspace.names.intern(root);
}

pub fn deinit(self: *Server) void {
    self.workspace.deinit();
    self.* = undefined;
}

/// Reads and answers messages until `exit`, and returns the status the process ends with: 0
/// after a `shutdown`, else 1. A stream that ends without `exit` ends as an `exit` would.
pub fn run(self: *Server, reader: *std.Io.Reader) !u8 {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        const body = rpc.read(reader, arena.allocator()) catch |err| switch (err) {
            error.EndOfStream, error.Truncated => return self.exitStatus(),
            error.MissingContentLength, error.InvalidHeader, error.MessageTooLarge => {
                // The stream's framing is lost: nothing after it can be read as a message.
                try self.fail(arena.allocator(), .null, .parse_error, @errorName(err));
                return self.exitStatus();
            },
            else => |other| return other,
        };
        if (try self.handle(arena.allocator(), body)) |status| return status;
    }
}

fn exitStatus(self: *const Server) u8 {
    return if (self.state == .shut_down) 0 else 1;
}

/// Answers one message; the process's status once it is `exit`.
pub fn handle(self: *Server, a: std.mem.Allocator, body: []const u8) !?u8 {
    const envelope = strand.json.parseLeaky(protocol.Envelope, a, body, protocol.parse_options) catch {
        try self.fail(a, .null, .parse_error, "the message is not a JSON-RPC message");
        return null;
    };
    const method = envelope.method orelse return null; // A reply to nothing comlink asked.
    if (envelope.id) |id| {
        try self.request(a, id, method, envelope.params);
        return null;
    }
    if (std.mem.eql(u8, method, "exit")) return self.exitStatus();
    if (self.state != .running) return null;
    self.notification(a, method, envelope.params) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // A notification has no reply: a malformed one changes nothing.
        else => {},
    };
    return null;
}

fn request(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, method: []const u8, params: strand.json.Raw) !void {
    if (std.mem.eql(u8, method, "initialize")) {
        if (self.state != .waiting) return self.fail(a, id, .invalid_request, "initialize was already received");
        const given = strand.json.parseLeaky(protocol.InitializeParams, a, params.bytes, protocol.parse_options) catch
            return self.fail(a, id, .invalid_params, "initialize's params are malformed");
        const offered: []const []const u8 = if (given.capabilities.general) |general| general.positionEncodings orelse &.{} else &.{};
        self.encoding = .chosen(offered);
        self.state = .running;
        return self.reply(a, id, protocol.InitializeResult{
            .capabilities = .{ .positionEncoding = @tagName(self.encoding) },
            .serverInfo = .{ .name = name, .version = self.options.version },
        });
    }
    switch (self.state) {
        .waiting => return self.fail(a, id, .server_not_initialized, "initialize comes first"),
        .shut_down => return self.fail(a, id, .invalid_request, "the server was shut down"),
        .running => {},
    }
    if (std.mem.eql(u8, method, "shutdown")) {
        self.state = .shut_down;
        return self.reply(a, id, @as(?u8, null));
    }
    if (std.mem.eql(u8, method, "textDocument/definition")) {
        const given = strand.json.parseLeaky(protocol.TextDocumentPositionParams, a, params.bytes, protocol.parse_options) catch
            return self.fail(a, id, .invalid_params, "the params are no text document position");
        const found = self.definition(a, given) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.fail(a, id, .internal_error, @errorName(err)),
        };
        return self.reply(a, id, found);
    }
    return self.fail(a, id, .method_not_found, method);
}

fn notification(self: *Server, a: std.mem.Allocator, method: []const u8, params: strand.json.Raw) !void {
    if (std.mem.eql(u8, method, "textDocument/didOpen")) {
        const given = try strand.json.parseLeaky(protocol.DidOpenParams, a, params.bytes, protocol.parse_options);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        try self.workspace.update(id, given.textDocument.text);
        self.workspace.record(id).version = given.textDocument.version;
        return self.publish(a, id, given.textDocument.uri);
    }
    if (std.mem.eql(u8, method, "textDocument/didChange")) {
        const given = try strand.json.parseLeaky(protocol.DidChangeParams, a, params.bytes, protocol.parse_options);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        if (self.workspace.record(id).version == null) return; // Not opened: nothing to change.
        const before = self.workspace.current(id).?.parse.source;
        const text = try applyChanges(a, before, given.contentChanges, self.encoding);
        try self.workspace.update(id, text);
        self.workspace.record(id).version = given.textDocument.version;
        return self.publish(a, id, given.textDocument.uri);
    }
    if (std.mem.eql(u8, method, "textDocument/didClose")) {
        const given = try strand.json.parseLeaky(protocol.DidCloseParams, a, params.bytes, protocol.parse_options);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        self.workspace.close(id);
        // A closed document's diagnostics are cleared.
        return self.notify(a, "textDocument/publishDiagnostics", protocol.PublishDiagnosticsParams{ .uri = given.textDocument.uri, .diagnostics = &.{} });
    }
}

/// The file a document's URI names; null for a URI that names no file (`untitled:`).
fn document(self: *Server, a: std.mem.Allocator, document_uri: []const u8) !?Workspace.FileId {
    const path = try uri.toPath(a, document_uri) orelse return null;
    return try self.workspace.file(path);
}

/// `before` with each change applied in order, a range counted in the session's encoding.
pub fn applyChanges(a: std.mem.Allocator, before: []const u8, changes: []const protocol.DidChangeParams.Change, encoding: position.Encoding) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, before);
    for (changes) |change| {
        const range = change.range orelse {
            text.clearRetainingCapacity();
            try text.appendSlice(a, change.text);
            continue;
        };
        const start = position.offset(text.items, range.start, encoding);
        const end = @max(start, position.offset(text.items, range.end, encoding));
        try text.replaceRange(a, start, end - start, change.text);
    }
    return text.items;
}

fn definition(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !?protocol.Location {
    const id = try self.document(a, given.textDocument.uri) orelse return null;
    if (!try self.workspace.ensureRead(id)) return null;
    const text = self.workspace.current(id).?.parse.source;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.definition(a, id, at) orelse return null;
    return try self.location(a, found);
}

fn location(self: *Server, a: std.mem.Allocator, found: Workspace.Location) !protocol.Location {
    const text = if (self.workspace.current(found.file)) |generation| generation.parse.source else "";
    return .{ .uri = try uri.fromPath(a, self.workspace.path(found.file)), .range = .{
        .start = position.position(text, found.start, self.encoding),
        .end = position.position(text, found.end, self.encoding),
    } };
}

/// Publishes the parse and AstGen errors of the file's current generation, for the version the
/// editor gave it: what `zig ast-check` prints.
fn publish(self: *Server, a: std.mem.Allocator, id: Workspace.FileId, document_uri: []const u8) !void {
    const generation = self.workspace.current(id) orelse return;
    const diagnostics = try diagnose(a, generation.parse, self.workspace.path(id), self.encoding);
    return self.notify(a, "textDocument/publishDiagnostics", protocol.PublishDiagnosticsParams{
        .uri = document_uri,
        .version = self.workspace.record(id).version,
        .diagnostics = diagnostics,
    });
}

/// A parse's syntax errors, else its lowering's compile errors.
pub fn diagnose(a: std.mem.Allocator, parse: anytype, path: []const u8, encoding: position.Encoding) ![]const protocol.Diagnostic {
    const tree = &parse.tree;
    const text = parse.source;
    var out: std.ArrayList(protocol.Diagnostic) = .empty;
    if (tree.errors.len != 0) {
        for (tree.errors) |parse_error| {
            var message: std.Io.Writer.Allocating = .init(a);
            try tree.renderError(parse_error, &message.writer);
            const start = tree.tokens.items(.start)[parse_error.token] + @as(u32, if (parse_error.token_is_prev) @intCast(tree.tokenSlice(parse_error.token).len) else 0);
            const end = if (parse_error.token_is_prev) start else start + @as(u32, @intCast(tree.tokenSlice(parse_error.token).len));
            try out.append(a, .{ .range = .{ .start = position.position(text, start, encoding), .end = position.position(text, end, encoding) }, .message = message.written() });
        }
        return out.items;
    }
    const zir = parse.zir orelse return out.items;
    if (!zir.hasCompileErrors()) return out.items;
    var wip: std.zig.ErrorBundle.Wip = try .init(a);
    try wip.addZirErrorMessages(zir, tree.*, text, path);
    const bundle = try wip.toOwnedBundle("");
    for (bundle.getMessages()) |index| {
        const message = bundle.getErrorMessage(index);
        const range: protocol.Range = if (message.src_loc == .none) .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } } else range: {
            const at = bundle.getSourceLocation(message.src_loc);
            break :range .{ .start = position.position(text, at.span_start, encoding), .end = position.position(text, at.span_end, encoding) };
        };
        try out.append(a, .{ .range = range, .message = bundle.nullTerminatedString(message.msg) });
    }
    return out.items;
}

fn reply(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, result: anytype) !void {
    try self.send(a, protocol.Reply(@TypeOf(result)){ .id = id, .result = result });
}

fn fail(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, code: protocol.Code, message: []const u8) !void {
    try self.send(a, protocol.Failure{ .id = id, .@"error" = .{ .code = @intFromEnum(code), .message = message } });
}

fn notify(self: *Server, a: std.mem.Allocator, method: []const u8, params: anytype) !void {
    try self.send(a, protocol.Notification(@TypeOf(params)){ .method = method, .params = params });
}

fn send(self: *Server, a: std.mem.Allocator, message: anytype) !void {
    var body: std.Io.Writer.Allocating = .init(a);
    var scratch: [4096]u8 = undefined;
    try strand.json.write(&body.writer, message, .{ .scratch = &scratch });
    try rpc.write(self.out, body.written());
}

test "changes apply in order, a range in the session's units, a change without one the whole text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try applyChanges(a, "const a = 1;\nconst b = 2;\n", &.{
        .{ .range = .{ .start = .{ .line = 1, .character = 6 }, .end = .{ .line = 1, .character = 7 } }, .text = "c" },
        .{ .range = .{ .start = .{ .line = 0, .character = 12 }, .end = .{ .line = 0, .character = 12 } }, .text = " // one" },
    }, .@"utf-16");
    try std.testing.expectEqualStrings("const a = 1; // one\nconst c = 2;\n", text);
    try std.testing.expectEqualStrings("x", try applyChanges(a, "abc", &.{.{ .text = "x" }}, .@"utf-8"));
}
