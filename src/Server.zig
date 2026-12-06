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
const configured = @import("configured.zig");
const Server = @This();

/// What the program tells the server: the version `initialize` reports, as the build stamps it,
/// and the Zig it reads `std` and configures builds with.
pub const Options = struct {
    version: []const u8 = "0.0.0",
    /// Zig's library directory (`zig env`'s `lib_dir`): `std` and the test runners are there.
    zig_lib: ?[]const u8 = null,
    /// The program that configures a project's build (`zig build --listen=-`).
    zig: []const u8 = "zig",
};

/// What the dispatcher takes, in the order it arrived: the editor's messages from the reader
/// task, and the build's modules from the configuring task.
const Event = union(enum) {
    /// A message's body, on the server's allocator.
    message: []u8,
    /// The stream ended, or its framing was lost (the error).
    ended: ?anyerror,
    configured: anyerror!configured.Configured,
};

gpa: std.mem.Allocator,
io: std.Io,
out: *std.Io.Writer,
options: Options,
workspace: Workspace,
state: enum { waiting, running, shut_down } = .waiting,
encoding: position.Encoding = .@"utf-16",
/// The project's root directory, from `initialize`, on `gpa`.
root: ?[]const u8 = null,
events: std.Io.Queue(Event) = undefined,
/// The build's configuration being read, while it is.
configuring: ?std.Io.Future(void) = null,

pub fn init(self: *Server, gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, options: Options) (Workspace.InitError || @import("Names.zig").InternError)!void {
    self.* = .{ .gpa = gpa, .io = io, .out = out, .options = options, .workspace = undefined };
    try self.workspace.init(gpa, io);
    if (options.zig_lib) |lib| {
        const root = try std.fs.path.join(gpa, &.{ lib, "std", "std.zig" });
        defer gpa.free(root);
        self.workspace.std_root = try self.workspace.names.intern(root);
    }
}

pub fn deinit(self: *Server) void {
    self.workspace.deinit();
    if (self.root) |root| self.gpa.free(root);
    self.* = undefined;
}

/// Reads and answers messages until `exit`, and returns the status the process ends with: 0
/// after a `shutdown`, else 1. A stream that ends without `exit` ends as an `exit` would.
pub fn run(self: *Server, input: *std.Io.Reader) !u8 {
    var storage: [64]Event = undefined;
    self.events = .init(&storage);
    var reading = try self.io.concurrent(readMessages, .{ self, input });
    defer self.drain();
    defer reading.cancel(self.io);
    defer if (self.configuring) |*task| task.cancel(self.io);
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        const event = self.events.getOne(self.io) catch return self.exitStatus();
        switch (event) {
            .message => |body| {
                defer self.gpa.free(body);
                if (try self.handle(arena.allocator(), body)) |status| return status;
            },
            .ended => |why| {
                // The stream's framing is lost: nothing after it can be read as a message.
                if (why) |err| try self.fail(arena.allocator(), .null, .parse_error, @errorName(err));
                return self.exitStatus();
            },
            .configured => |result| {
                self.configuring.?.await(self.io);
                self.configuring = null;
                try self.takeConfiguration(arena.allocator(), result);
            },
        }
    }
}

/// The reader task: each message from `input`, framed and bounded, to the dispatcher.
fn readMessages(self: *Server, input: *std.Io.Reader) void {
    while (true) {
        const body = rpc.read(input, self.gpa) catch |err| {
            const why: ?anyerror = switch (err) {
                error.EndOfStream, error.Truncated, error.ReadFailed => null,
                else => err,
            };
            self.events.putOne(self.io, .{ .ended = why }) catch {};
            return;
        };
        self.events.putOne(self.io, .{ .message = body }) catch {
            self.gpa.free(body);
            return;
        };
    }
}

/// Frees what the tasks put that the dispatcher never took.
fn drain(self: *Server) void {
    self.events.close(self.io);
    while (self.events.getOneUncancelable(self.io)) |event| switch (event) {
        .message => |body| self.gpa.free(body),
        .ended => {},
        .configured => |result| if (result) |taken| {
            var owned = taken;
            owned.deinit();
        } else |_| {},
    } else |_| {}
}

/// The configuring task: the build at the project's root configured and its modules read.
fn configure(self: *Server, root: []const u8) void {
    const result = configured.read(self.gpa, self.io, root, &.{ self.options.zig, "build", "--listen=-" }, self.options.zig_lib);
    self.events.putOne(self.io, .{ .configured = result }) catch if (result) |taken| {
        var owned = taken;
        owned.deinit();
    } else |_| {};
}

/// Takes the build's modules: each import name resolves through them from here on, and the
/// project's own files are read so each knows its module.
fn takeConfiguration(self: *Server, a: std.mem.Allocator, result: anyerror!configured.Configured) !void {
    var taken = result catch return; // A build that does not configure leaves module names unresolved.
    defer taken.deinit();
    const modules = try a.alloc(Workspace.Module, taken.modules.len);
    for (modules, taken.modules) |*module, given| {
        const bindings = try a.alloc(Workspace.Module.Binding, given.imports.len);
        for (bindings, given.imports) |*binding, import| binding.* = .{ .name = import.name, .module = @intCast(import.module) };
        module.* = .{ .root = if (given.root) |root| try self.workspace.names.intern(root) else null, .imports = bindings };
    }
    try self.workspace.configure(modules);
    // A generated root (an options step's file) is its text, never read from disk.
    for (taken.modules) |given| if (given.contents) |contents| {
        try self.workspace.update(try self.workspace.file(given.root.?), contents);
    };
    try self.workspace.indexProject(self.root orelse return);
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
        const root_uri = given.rootUri orelse if (given.workspaceFolders) |folders| (if (folders.len > 0) folders[0].uri else null) else null;
        if (root_uri) |given_uri| self.root = try uri.toPath(self.gpa, given_uri);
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
    if (std.mem.eql(u8, method, "textDocument/references")) {
        const given = strand.json.parseLeaky(protocol.ReferenceParams, a, params.bytes, protocol.parse_options) catch
            return self.fail(a, id, .invalid_params, "the params are no reference params");
        const found = self.references(a, given) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.fail(a, id, .internal_error, @errorName(err)),
        };
        return self.reply(a, id, found);
    }
    return self.fail(a, id, .method_not_found, method);
}

fn references(self: *Server, a: std.mem.Allocator, given: protocol.ReferenceParams) ![]const protocol.Location {
    const id = try self.document(a, given.textDocument.uri) orelse return &.{};
    if (!try self.workspace.ensureRead(id)) return &.{};
    const text = self.workspace.current(id).?.parse.source;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.references(a, id, at, given.context.includeDeclaration);
    const out = try a.alloc(protocol.Location, found.len);
    for (out, found) |*each, place| each.* = try self.location(a, place);
    return out;
}

fn notification(self: *Server, a: std.mem.Allocator, method: []const u8, params: strand.json.Raw) !void {
    if (std.mem.eql(u8, method, "initialized")) {
        const root = self.root orelse return;
        const script = try std.fs.path.join(a, &.{ root, "build.zig" });
        std.Io.Dir.cwd().access(self.io, script, .{}) catch return; // No build: no modules.
        self.configuring = try self.io.concurrent(configure, .{ self, root });
        return;
    }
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
    }, .writtenType = found.written };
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
