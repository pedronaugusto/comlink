//! The dispatcher's interleavings under shakedown's simulated `Io`: a session of queries, a
//! cancel and an edit, run in every schedule a bounded search reaches (two preemptions, CHESS's
//! bound), each schedule one seed. The editor makes a call per message, as the reader's read of
//! it is: a simulated task is stopped only at calls, so an editor that made none between its
//! messages could be stopped before the edit only after about two preemptions per message. A lost wake shows as a deadlock or a reply that never comes,
//! a late or doubled reply as a reply out of place: a failing seed, not a timing.
const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const aegis = @import("aegis");
const Server = @import("Server.zig");
const rpc = @import("rpc.zig");
const Io = std.Io;
const t = std.testing;

/// What may answer each request of the session: a query asked before the edit is answered on the
/// first text or refused, one asked after it on the second text alone.
const Expected = struct {
    id: []const u8,
    /// Replies this request may get, each a whole body.
    allowed: []const []const u8,
    /// What each allowed reply means: a point the search must reach in some schedule.
    meaning: []const []const u8,
};

const first = "const x = 1;\\nconst y = x;\\n";
const second = "const zz = 2;\\nconst w = zz;\\n";
const uri = "file:///w/a.zig";

fn request(comptime id: []const u8, comptime method: []const u8, comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"" ++ method ++ "\",\"params\":" ++ params ++ "}";
}

fn notification(comptime method: []const u8, comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"method\":\"" ++ method ++ "\",\"params\":" ++ params ++ "}";
}

/// `y`'s use (line 1, character 10): `x` on the first text, `zz` on the second.
const at_use = "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\"},\"position\":{\"line\":1,\"character\":10}}";

fn found(comptime id: []const u8, comptime end: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"result\":{\"uri\":\"" ++ uri ++ "\",\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":" ++ end ++ "}}}}";
}

fn refused(comptime id: []const u8, comptime code: []const u8, comptime message: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"error\":{\"code\":" ++ code ++ ",\"message\":\"" ++ message ++ "\"}}";
}

const cancelled = "the request was cancelled";
const modified = "the document changed before the answer";

/// The session, in the order the editor sends it.
const asked = [_][]const u8{
    request("0", "initialize", "{\"capabilities\":{}}"),
    notification("textDocument/didOpen", "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\",\"languageId\":\"zig\",\"version\":1,\"text\":\"" ++ first ++ "\"}}"),
    request("1", "textDocument/definition", at_use),
    notification("$/cancelRequest", "{\"id\":1}"),
    request("2", "textDocument/definition", at_use),
    request("4", "textDocument/references", "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\"},\"position\":{\"line\":0,\"character\":6},\"context\":{\"includeDeclaration\":false}}"),
    notification("textDocument/didChange", "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\",\"version\":2},\"contentChanges\":[{\"text\":\"" ++ second ++ "\"}]}"),
    request("3", "textDocument/definition", at_use),
};

const expected = [_]Expected{
    // Cancelled before the edit is read: its answer, or RequestCancelled.
    .{ .id = "1", .allowed = &.{ found("1", "7"), refused("1", "-32800", cancelled) }, .meaning = &.{ "1 answered before its cancel", "1 cancelled" } },
    // Asked before the edit: on the first text, or ContentModified.
    .{ .id = "2", .allowed = &.{ found("2", "7"), refused("2", "-32801", modified) }, .meaning = &.{ "2 answered before the edit", "2 refused by the edit" } },
    .{ .id = "4", .allowed = &.{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{\"uri\":\"" ++ uri ++ "\",\"range\":{\"start\":{\"line\":1,\"character\":10},\"end\":{\"line\":1,\"character\":11}}}]}", refused("4", "-32801", modified) }, .meaning = &.{ "4 answered before the edit", "4 refused by the edit" } },
    // Asked after the edit: on the second text, always.
    .{ .id = "3", .allowed = &.{found("3", "8")}, .meaning = &.{"3 answered on the new text"} },
};

const shutdown_reply = "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":null}";

const Session = struct {
    server: Server = undefined,
    out: Io.Writer.Allocating,
    storage: [64]Server.Event = undefined,
    status: ?u8 = null,

    /// The editor: every message of the session, then a wait for an answer to every query,
    /// then shutdown and exit.
    fn drive(s: *Session, io: Io) !void {
        try s.server.init(t.allocator, io, &s.out.writer, .{});
        defer s.server.deinit();
        s.server.events = .init(&s.storage);
        var serving = try io.concurrent(Server.serve, .{&s.server});
        errdefer _ = serving.cancel(io) catch 0;
        for (asked) |message| try s.put(io, message);
        // Every query is answered without a shutdown pushing it: one that is not, after a
        // simulated second, was lost.
        var waited: usize = 0;
        while (!s.answeredAll()) : (waited += 1) {
            if (waited == 1000) return error.ReplyNeverCame;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        try s.put(io, request("99", "shutdown", "null"));
        try s.put(io, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}");
        s.status = try serving.await(io);
    }

    /// One message to the dispatcher, after a call as the reader's read of it is: the editor
    /// may be stopped between any two messages.
    fn put(s: *Session, io: Io, message: []const u8) !void {
        try io.checkCancel();
        try s.server.events.putOne(io, .{ .message = try t.allocator.dupe(u8, message) });
    }

    fn answeredAll(s: *Session) bool {
        var input: Io.Reader = .fixed(s.out.written());
        var count: usize = 0;
        while (rpc.read(&input, t.allocator)) |body| {
            defer t.allocator.free(body);
            const id = idOf(body) orelse continue;
            for (expected) |each| {
                if (std.mem.eql(u8, id, each.id)) count += 1;
            }
        } else |_| {}
        return count >= expected.len;
    }
};

/// The id a reply's body names.
fn idOf(body: []const u8) ?[]const u8 {
    const key = "\"id\":";
    const start = (std.mem.find(u8, body, key) orelse return null) + key.len;
    const end = std.mem.findAnyPos(u8, body, start, ",}") orelse return null;
    return body[start..end];
}

/// One schedule: the session runs to its end, and every reply is one its request allows, once,
/// before the shutdown's reply, which comes last.
fn schedule(_: void, c: *shakedown.Case) !void {
    const sim = try c.sim(.{});
    var session: Session = .{ .out = .init(t.allocator) };
    defer session.out.deinit();
    switch (sim.run(Session.drive, .{ &session, sim.io() })) {
        .finished => {},
        .failed => |err| return err,
        else => return error.SessionDidNotEnd,
    }
    try t.expectEqual(@as(?u8, 0), session.status);
    var input: Io.Reader = .fixed(session.out.written());
    var seen: [expected.len]bool = @splat(false);
    var shut = false;
    while (rpc.read(&input, t.allocator)) |body| {
        defer t.allocator.free(body);
        if (shut) return error.ReplyAfterShutdown;
        const id = idOf(body) orelse continue; // A notification: diagnostics.
        if (std.mem.eql(u8, id, "0")) continue;
        if (std.mem.eql(u8, id, "99")) {
            try t.expectEqualStrings(shutdown_reply, body);
            shut = true;
            continue;
        }
        const at = for (expected, 0..) |each, index| {
            if (std.mem.eql(u8, each.id, id)) break index;
        } else return error.ReplyToNothingAsked;
        if (seen[at]) return error.ReplyTwice;
        seen[at] = true;
        for (expected[at].allowed, expected[at].meaning) |allowed, meaning| {
            if (std.mem.eql(u8, allowed, body)) break c.reached(meaning);
        } else {
            std.debug.print("request {s} answered {s}\n", .{ id, body });
            return error.AnswerNotAllowed;
        }
    } else |_| {}
    try t.expect(shut);
    for (seen) |each| try t.expect(each);
}

/// Every answer a query may get, each reached by some schedule: the search spans the orders
/// that matter, not only the one a quiet machine runs.
const meanings = blk: {
    var all: []const []const u8 = &.{};
    for (expected) |each| all = all ++ each.meaning;
    break :blk all;
};

test "every schedule of a session with a cancel and an edit answers each query once, as its place in the session allows" {
    const result = try shakedown.explore(t.allocator, {}, schedule, .{ .preemptions = 2, .reach = meanings });
    try t.expect(result.complete);
}

/// A lint that gives way to a request in every schedule a bounded search reaches: the server
/// stepped as `Server.zig`'s harness steps it, a package at `/p` on the simulated disk. Each
/// query waits on a gate until the test takes it away; the lint started by the edit may run
/// past the gate before then and end with an event the dispatcher drops as stale, so how many
/// events the last give-way takes is the schedule's. `protocol` says how the test takes them:
/// as many as a quiet schedule takes (two here, the definition's and the lint's), as the
/// give-way test counted its three (a schedule fails it), or until nothing runs.
const GiveWay = struct {
    server: Server = undefined,
    out: Io.Writer.Allocating,
    storage: [64]Server.Event = undefined,
    arena: std.heap.ArenaAllocator,
    gate: aegis.Signal(void) = .init(),
    protocol: Protocol,

    const Protocol = enum { counted, until_idle };
    const root = "file:///p";
    const file = root ++ "/src/a.zig";
    const manifest = root ++ "/build.zig.zon";
    const glint_json = root ++ "/glint.json";

    fn send(g: *GiveWay, body: []const u8) !void {
        _ = try g.server.step(g.arena.allocator(), .{ .message = try t.allocator.dupe(u8, body) });
    }

    fn take(g: *GiveWay, io: Io) !void {
        _ = try g.server.step(g.arena.allocator(), try g.server.events.getOne(io));
    }

    /// Every message written since the last check is `expected`'s, in order; a `*` ending one
    /// matches any rest.
    fn expect(g: *GiveWay, expected_bodies: []const []const u8) !void {
        var input: Io.Reader = .fixed(g.out.written());
        for (expected_bodies) |want| {
            const body = try rpc.read(&input, t.allocator);
            defer t.allocator.free(body);
            if (std.mem.endsWith(u8, want, "*")) {
                try t.expectStringStartsWith(body, want[0 .. want.len - 1]);
            } else try t.expectEqualStrings(want, body);
        }
        try t.expectEqual(@as(usize, 0), input.bufferedLen());
        g.out.clearRetainingCapacity();
    }

    fn drive(g: *GiveWay, io: Io) !void {
        try g.server.init(t.allocator, io, &g.out.writer, .{ .pause = .fromRaw(0) });
        defer g.server.deinit();
        g.server.events = .init(&g.storage);
        defer g.server.drain();
        // However the test ends, the session ends as the dispatcher's loop ends it: what runs
        // is cancelled and what is held is freed.
        defer {
            g.server.events.putOne(io, .{ .message = t.allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}") catch @panic("OOM") }) catch {};
            _ = g.server.serve() catch {};
        }
        g.server.gate = &g.gate;
        try g.send("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"rootUri\":\"" ++ root ++ "\",\"capabilities\":{}}}");
        try g.send(notification("initialized", "{}"));
        g.out.clearRetainingCapacity();
        // Opened: AstGen's diagnostics at once, and its lint runs, held at the gate.
        try g.send(notification("textDocument/didOpen", "{\"textDocument\":{\"uri\":\"" ++ file ++ "\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const x = 1;\\n\"}}"));
        try g.expect(&.{"{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"" ++ file ++ "\",\"version\":1,\"diagnostics\":[]}}"});
        // A request: the lint gives way, writing nothing; cancelled, the lint runs again.
        try g.send(request("1", "textDocument/definition", "{\"textDocument\":{\"uri\":\"" ++ file ++ "\"},\"position\":{\"line\":0,\"character\":6}}"));
        try g.send(notification("$/cancelRequest", "{\"id\":1}"));
        try g.expect(&.{refused("1", "-32800", cancelled)});
        // An edit cancels it: the new version's AstGen diagnostics alone, and its lint runs.
        try g.send(notification("textDocument/didChange", "{\"textDocument\":{\"uri\":\"" ++ file ++ "\",\"version\":2},\"contentChanges\":[{\"text\":\"pub const x = 1;\\n\"}]}"));
        try g.expect(&.{"{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"" ++ file ++ "\",\"version\":2,\"diagnostics\":[]}}"});
        // Ungated, a request makes it give way once more; answered, the lint finishes: the
        // problems of glint.json and of the manifest (none), then the document's diagnostics for
        // the version it read.
        g.server.gate = null;
        try g.send(request("2", "textDocument/definition", "{\"textDocument\":{\"uri\":\"" ++ file ++ "\"},\"position\":{\"line\":0,\"character\":10}}"));
        switch (g.protocol) {
            .counted => for (0..2) |_| try g.take(io),
            .until_idle => while (g.server.running != null) try g.take(io),
        }
        try g.expect(&.{
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":*",
            "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"" ++ glint_json ++ "\",\"diagnostics\":[]}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"" ++ manifest ++ "\",\"diagnostics\":[]}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"" ++ file ++ "\",\"version\":2,*",
        });
        try t.expect(g.server.running == null and g.server.linting.items.len == 0);
    }
};

fn giveWay(protocol: GiveWay.Protocol, c: *shakedown.Case) !void {
    // A lint's task reads the package's policy and lowers its files: the stack the program
    // gives such a task (`main.zig`'s `answer_stack`), not the simulation's default. Its disk
    // names files as this system does: the server joins paths with the host's separator, which
    // the simulation's default (POSIX) names would read as one file named `p\build.zig.zon`.
    const os = builtin.target.os.tag;
    const names = if (os == .windows) .windows else if (os.isDarwin()) .darwin else .posix;
    const sim = try c.sim(.{ .fs = .{ .names = names }, .stack_size = .fromRaw(16 << 20) });
    try sim.fs().write("/p/build.zig.zon", ".{ .name = .pkg, .version = \"0.1.0\", .fingerprint = 0x1c0ffee, .paths = .{\"src\"} }\n");
    var session: GiveWay = .{ .out = .init(t.allocator), .arena = .init(t.allocator), .protocol = protocol };
    defer session.out.deinit();
    defer session.arena.deinit();
    switch (sim.run(GiveWay.drive, .{ &session, sim.io() })) {
        .finished => {},
        .failed => |err| return err,
        else => return error.SessionDidNotEnd,
    }
}

test "in every schedule, a lint gives way to a request and finishes after it, the test taking events until nothing runs" {
    const result = try shakedown.explore(t.allocator, GiveWay.Protocol.until_idle, giveWay, .{ .preemptions = 2 });
    try t.expect(result.complete);
}
