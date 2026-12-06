//! The dispatcher: each message from the editor in order, the lifecycle held to the protocol,
//! document changes applied to new generations, and each query (definition, references) answered
//! from the workspace by a task of its own, one at a time, which `$/cancelRequest` or an edit
//! cancels. Before `initialize` every request is refused; after `shutdown` every one but `exit`.
const std = @import("std");
const aegis = @import("aegis");
const strand = @import("strand");
const protocol = @import("protocol.zig");
const rpc = @import("rpc.zig");
const position = @import("position.zig");
const uri = @import("uri.zig");
const name = @import("name.zig").name;
const Workspace = @import("Workspace.zig");
const configured = @import("configured.zig");
const Server = @This();
const log = std.log.scoped(.comlink);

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
pub const Event = union(enum) {
    /// A message's body, on the server's allocator.
    message: []u8,
    /// The stream ended, or its framing was lost (the error).
    ended: ?anyerror,
    configured: anyerror!configured.Configured,
    /// The query task with this ticket has its answer.
    answered: u64,
};

/// A request answered from the workspace by a task.
pub const Query = enum { definition, references };

/// A query asked and not yet answered: its id, kind and params, on the server's allocator.
pub const Pending = struct {
    id: []u8,
    query: Query,
    params: []u8,

    fn deinit(self: *Pending, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.params);
        self.* = undefined;
    }
};

/// What a query task gives back: the whole reply's body on the server's allocator, or why there
/// is none (`error.Canceled` for a cancelled task).
pub const Answer = anyerror![]u8;

/// The query whose task is running, and the ticket its `answered` event carries.
pub const Running = struct { pending: Pending, ticket: u64, task: std.Io.Future(Answer) };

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
/// The query running, if one is. One runs at a time, and never beside an edit: a query reads
/// files from disk and grows the index as it goes, so it holds the workspace alone.
running: ?Running = null,
/// Queries waiting their turn, in the order they came.
waiting: std.ArrayList(Pending) = .empty,
/// Tickets given so far: an `answered` event for a query already cancelled names an old one.
tickets: u64 = 0,
/// The build's modules, read while a query ran: taken once it ends, so no query sees them change.
held: ?(anyerror!configured.Configured) = null,
/// For tests: a query task waits on it before it answers, so a test finds it still running.
gate: ?*aegis.Signal(void) = null,

pub fn init(self: *Server, gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, options: Options) (Workspace.InitError || @import("Names.zig").InternError)!void {
    self.* = .{ .gpa = gpa, .io = io, .out = out, .options = options, .workspace = undefined };
    try self.workspace.init(gpa, io);
    if (options.zig_lib) |lib| {
        const root = try std.Io.Dir.path.join(gpa, &.{ lib, "std", "std.zig" });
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
    return self.serve();
}

/// The dispatcher's loop: each event from `events` in order until the session ends, and the
/// status the process ends with. `run` feeds it from stdin; a test may feed it itself.
pub fn serve(self: *Server) !u8 {
    defer if (self.configuring) |*task| task.cancel(self.io);
    defer self.abandon();
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        const event = self.events.getOne(self.io) catch return self.exitStatus();
        if (try self.step(arena.allocator(), event)) |status| return status;
    }
}

/// Takes one event; the process's status once the session ends.
pub fn step(self: *Server, a: std.mem.Allocator, event: Event) !?u8 {
    switch (event) {
        .message => |body| {
            defer self.gpa.free(body);
            return self.handle(a, body);
        },
        .ended => |why| {
            // The stream's framing is lost: nothing after it can be read as a message.
            if (why) |err| try self.fail(a, .null, .parse_error, @errorName(err));
            return self.exitStatus();
        },
        .configured => |result| {
            self.configuring.?.await(self.io);
            self.configuring = null;
            if (self.running != null) self.held = result else try self.takeConfiguration(a, result);
        },
        .answered => |ticket| {
            const running = self.running orelse return null;
            if (running.ticket != ticket) return null; // Cancelled before this event was taken.
            self.running = null;
            var done = running;
            defer done.pending.deinit(self.gpa);
            try self.deliver(a, done.pending.id, done.task.await(self.io), .request_cancelled);
            try self.next(a);
        },
    }
    return null;
}

/// Ends the running query and frees every query and configuration still held: the session is over.
fn abandon(self: *Server) void {
    if (self.running) |*running| {
        if (running.task.cancel(self.io)) |body| self.gpa.free(body) else |err| log.debug("query {s} ended with the session: {s}", .{ running.pending.id, @errorName(err) });
        running.pending.deinit(self.gpa);
        self.running = null;
    }
    for (self.waiting.items) |*pending| pending.deinit(self.gpa);
    self.waiting.deinit(self.gpa);
    if (self.held) |result| release(result);
    self.held = null;
}

/// The reader task: each message from `input`, framed and bounded, to the dispatcher.
fn readMessages(self: *Server, input: *std.Io.Reader) void {
    while (true) {
        const body = rpc.read(input, self.gpa) catch |err| {
            const why: ?anyerror = switch (err) {
                error.EndOfStream, error.Truncated, error.ReadFailed => null,
                else => err,
            };
            self.events.putOne(self.io, .{ .ended = why }) catch |closed|
                log.debug("the input ended after the session did: {s}", .{@errorName(closed)});
            return;
        };
        self.events.putOne(self.io, .{ .message = body }) catch {
            self.gpa.free(body);
            return;
        };
    }
}

/// Frees what the tasks put that the dispatcher never took: after `serve` returns, as `run`
/// does, and as a test that feeds `serve` must when the session ends before its input does.
/// Every task that puts is over by then, so what is queued is all there is; the queue closes
/// after, and a put that comes anyway fails rather than leaks.
pub fn drain(self: *Server) void {
    var batch: [16]Event = undefined;
    while (true) {
        const taken = self.events.getUncancelable(self.io, &batch, 0) catch
            aegis.assert.never("the events queue closes only once drained");
        if (taken == 0) break;
        for (batch[0..taken]) |event| switch (event) {
            .message => |body| self.gpa.free(body),
            .ended, .answered => {},
            .configured => |result| release(result),
        };
    }
    self.events.close(self.io);
}

/// Frees a configuration no one will take.
fn release(result: anyerror!configured.Configured) void {
    var taken = result catch |err| return log.debug("the build's configuration, never taken, failed: {s}", .{@errorName(err)});
    taken.deinit();
}

/// The configuring task: the build at the project's root configured and its modules read.
fn configure(self: *Server, root: []const u8) void {
    const result = configured.read(self.gpa, self.io, root, &.{ self.options.zig, "build", "--listen=-" }, self.options.zig_lib);
    self.events.putOne(self.io, .{ .configured = result }) catch |err| {
        log.debug("the build's configuration came after the session ended: {s}", .{@errorName(err)});
        release(result);
    };
}

/// Takes the build's modules: each import name resolves through them from here on, and the
/// project's own files are read so each knows its module.
fn takeConfiguration(self: *Server, a: std.mem.Allocator, result: anyerror!configured.Configured) !void {
    var taken = result catch |err|
        return log.warn("the build did not configure ({s}): imports of its modules stay unresolved", .{@errorName(err)});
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
        // Nothing is answered after a shutdown: what is still asked is cancelled.
        try self.settle(a, .request_cancelled);
        self.state = .shut_down;
        return self.reply(a, id, @as(?u8, null));
    }
    const query: Query = if (std.mem.eql(u8, method, "textDocument/definition"))
        .definition
    else if (std.mem.eql(u8, method, "textDocument/references"))
        .references
    else
        return self.fail(a, id, .method_not_found, method);
    var pending: Pending = .{ .id = try self.gpa.dupe(u8, id.bytes), .query = query, .params = undefined };
    errdefer self.gpa.free(pending.id);
    pending.params = try self.gpa.dupe(u8, params.bytes);
    errdefer self.gpa.free(pending.params);
    try self.waiting.append(self.gpa, pending);
    return self.next(a);
}

/// Starts the first waiting query when none runs, and takes the build's modules first if they
/// came while one ran.
fn next(self: *Server, a: std.mem.Allocator) !void {
    if (self.running != null) return;
    if (self.held) |result| {
        self.held = null;
        try self.takeConfiguration(a, result);
    }
    if (self.waiting.items.len == 0) return;
    var pending = self.waiting.orderedRemove(0);
    self.tickets += 1;
    const task = self.io.concurrent(answer, .{ self, pending, self.tickets }) catch |err| {
        defer pending.deinit(self.gpa);
        return self.fail(a, .{ .bytes = pending.id }, .internal_error, @errorName(err));
    };
    self.running = .{ .pending = pending, .ticket = self.tickets, .task = task };
}

/// The query task: the reply's body, then word to the dispatcher that it is ready. A task
/// cancelled before it tells is not waited for: its canceller takes the answer.
fn answer(self: *Server, pending: Pending, ticket: u64) Answer {
    const body = self.compose(pending);
    if (body) |_| {} else |err| if (err == error.Canceled) return body;
    self.events.putOne(self.io, .{ .answered = ticket }) catch |err| switch (err) {
        // Cancelled once composed: the canceller takes the answer from the task.
        error.Canceled => return body,
        // The session is over: `abandon` takes it.
        error.Closed => return body,
    };
    return body;
}

fn compose(self: *Server, pending: Pending) Answer {
    if (self.gate) |gate| _ = try gate.wait(self.io);
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const id: strand.json.Raw = .{ .bytes = pending.id };
    switch (pending.query) {
        .definition => {
            const given = strand.json.parseLeaky(protocol.TextDocumentPositionParams, a, pending.params, protocol.parse_options) catch
                return self.encode(failure(id, .invalid_params, "the params are no text document position"));
            const found = self.definition(a, given) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |halt| return halt,
                else => return self.encode(failure(id, .internal_error, @errorName(err))),
            };
            return self.encode(protocol.Reply(@TypeOf(found)){ .id = id, .result = found });
        },
        .references => {
            const given = strand.json.parseLeaky(protocol.ReferenceParams, a, pending.params, protocol.parse_options) catch
                return self.encode(failure(id, .invalid_params, "the params are no reference params"));
            const found = self.references(a, given) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |halt| return halt,
                else => return self.encode(failure(id, .internal_error, @errorName(err))),
            };
            return self.encode(protocol.Reply(@TypeOf(found)){ .id = id, .result = found });
        },
    }
}

/// Writes a query's answer, or why it has none: `cancelled` for a task cancelled before it
/// answered.
fn deliver(self: *Server, a: std.mem.Allocator, id: []const u8, given: Answer, cancelled: protocol.Code) !void {
    const body = given catch |err| switch (err) {
        error.Canceled => return self.fail(a, .{ .bytes = id }, cancelled, switch (cancelled) {
            .content_modified => "the document changed before the answer",
            else => "the request was cancelled",
        }),
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.fail(a, .{ .bytes = id }, .internal_error, @errorName(err)),
    };
    defer self.gpa.free(body);
    try rpc.write(self.out, body);
}

/// `$/cancelRequest`: a waiting query is refused at once; the running one is cancelled at its
/// next cancellation point, and its answer is written if it had one by then. An id already
/// answered, or never asked, changes nothing.
fn cancel(self: *Server, a: std.mem.Allocator, id: []const u8) !void {
    for (self.waiting.items, 0..) |pending, at| if (std.mem.eql(u8, pending.id, id)) {
        var gone = self.waiting.orderedRemove(at);
        defer gone.deinit(self.gpa);
        return self.deliver(a, gone.id, error.Canceled, .request_cancelled);
    };
    const running = self.running orelse return;
    if (!std.mem.eql(u8, running.pending.id, id)) return;
    try self.stop(a, .request_cancelled);
    return self.next(a);
}

/// Cancels the running query and refuses every waiting one, each answered with `why`, before an
/// edit or a shutdown: a query never reads the workspace while an edit writes it, and a waiting
/// one's position was counted in text the edit replaces (`content_modified`).
fn settle(self: *Server, a: std.mem.Allocator, why: protocol.Code) !void {
    try self.stop(a, why);
    while (self.waiting.items.len > 0) {
        var gone = self.waiting.orderedRemove(0);
        defer gone.deinit(self.gpa);
        try self.deliver(a, gone.id, error.Canceled, why);
    }
    if (self.held) |result| {
        self.held = null;
        try self.takeConfiguration(a, result);
    }
}

/// Cancels the running query, if one is, and writes what it gave: its answer, or `why`.
fn stop(self: *Server, a: std.mem.Allocator, why: protocol.Code) !void {
    var done = self.running orelse return;
    self.running = null;
    defer done.pending.deinit(self.gpa);
    try self.deliver(a, done.pending.id, done.task.cancel(self.io), why);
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
    if (std.mem.eql(u8, method, "$/cancelRequest")) {
        const given = try strand.json.parseLeaky(protocol.CancelParams, a, params.bytes, protocol.parse_options);
        return self.cancel(a, given.id.bytes);
    }
    const edit = std.mem.eql(u8, method, "textDocument/didOpen") or std.mem.eql(u8, method, "textDocument/didChange") or
        std.mem.eql(u8, method, "textDocument/didClose");
    if (edit) try self.settle(a, .content_modified);
    if (std.mem.eql(u8, method, "initialized")) {
        const root = self.root orelse return;
        const script = try std.Io.Dir.path.join(a, &.{ root, "build.zig" });
        std.Io.Dir.cwd().access(self.io, script, .{}) catch |err| switch (err) {
            error.FileNotFound => return, // No build: no modules.
            else => return log.warn("{s} cannot be read ({s}): no modules", .{ script, @errorName(err) }),
        };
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
    try self.send(a, failure(id, code, message));
}

fn failure(id: strand.json.Raw, code: protocol.Code, message: []const u8) protocol.Failure {
    return .{ .id = id, .@"error" = .{ .code = @backingInt(code), .message = message } };
}

/// A message's body on the server's allocator, for a task to hand the dispatcher.
fn encode(self: *Server, message: anytype) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(self.gpa);
    errdefer body.deinit();
    var scratch: [4096]u8 = undefined;
    try strand.json.write(&body.writer, message, .{ .scratch = &scratch });
    return body.toOwnedSlice();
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

/// A server driven one message and one event at a time, its output kept: no reader task, so a
/// test decides when a query's answer is taken.
const Harness = struct {
    server: Server,
    out: std.Io.Writer.Allocating,
    storage: [64]Event,
    arena: std.heap.ArenaAllocator,
    gate: aegis.Signal(void),

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text = "const x = 1;\nconst y = x;\n";

    /// Initialized, with a.zig open; `gated`: every query waits on the gate, which no test opens.
    fn init(self: *Harness, gated: bool) !void {
        self.out = .init(gpa);
        self.arena = .init(gpa);
        self.gate = .init();
        try self.server.init(gpa, io, &self.out.writer, .{});
        self.server.events = .init(&self.storage);
        if (gated) self.server.gate = &self.gate;
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"capabilities\":{}}}");
        try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const x = 1;\\nconst y = x;\\n\"}}}");
        self.out.clearRetainingCapacity();
    }

    fn deinit(self: *Harness) void {
        self.server.abandon();
        self.server.drain();
        self.server.deinit();
        self.out.deinit();
        self.arena.deinit();
    }

    fn send(self: *Harness, body: []const u8) !void {
        _ = try self.server.step(self.arena.allocator(), .{ .message = try gpa.dupe(u8, body) });
    }

    /// `y`'s use of `x`: line 1, character 10.
    fn define(self: *Harness, comptime id: []const u8) !void {
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"},\"position\":{\"line\":1,\"character\":10}}}");
    }

    fn cancel(self: *Harness, comptime id: []const u8) !void {
        try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":" ++ id ++ "}}");
    }

    /// Takes the next event, as the dispatcher's loop does.
    fn take(self: *Harness) !void {
        _ = try self.server.step(self.arena.allocator(), try self.server.events.getOne(io));
    }

    /// Every message written since the last check is `expected`'s, in order; a `*` ending one
    /// matches any rest.
    fn expect(self: *Harness, expected: []const []const u8) !void {
        var input: std.Io.Reader = .fixed(self.out.written());
        for (expected) |want| {
            const body = try rpc.read(&input, gpa);
            defer gpa.free(body);
            if (std.mem.endsWith(u8, want, "*")) {
                try std.testing.expectStringStartsWith(body, want[0 .. want.len - 1]);
            } else try std.testing.expectEqualStrings(want, body);
        }
        try std.testing.expectEqual(@as(usize, 0), input.bufferedLen());
        self.out.clearRetainingCapacity();
    }
};

const answer_1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"uri\":\"file:///w/a.zig\",\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":7}}}}";

test "queries are answered in the order asked, each once its task ends; a cancel after the answer changes nothing" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    try harness.define("1");
    try harness.define("2");
    try harness.take();
    try harness.take();
    try harness.cancel("1");
    try harness.expect(&.{ answer_1, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":*" });
}

test "a cancelled query is answered RequestCancelled: a waiting one at once, the running one at its next cancellation point" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.define("\"two\"");
    try harness.cancel("\"two\"");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":\"two\",\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}"});
    // An id never asked, and one spelled as another type (`"1"` is not `1`), cancel nothing.
    try harness.cancel("9");
    try harness.cancel("\"1\"");
    try harness.expect(&.{});
    try harness.cancel("1");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}"});
    try std.testing.expect(harness.server.running == null);
}

test "an edit cancels the running query and refuses the waiting ones as ContentModified, then applies" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.define("2");
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"const z = 1;\\n\"}]}}");
    try harness.expect(&.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32801,\"message\":\"the document changed before the answer\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32801,\"message\":\"the document changed before the answer\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/a.zig\",\"version\":2,*",
    });
    try std.testing.expectEqualStrings("const z = 1;\n", harness.server.workspace.current((try harness.server.workspace.find("/w/a.zig")).?).?.parse.source);
    // A query asked after the edit runs on the new text.
    harness.server.gate = null;
    try harness.define("3");
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}"});
}

test "a shutdown cancels what is still asked, then answers" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}");
    try harness.expect(&.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}",
    });
}
