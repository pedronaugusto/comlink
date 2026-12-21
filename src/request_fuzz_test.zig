//! The request path under arbitrary input, as shakedown's `check` draws it (and as the fuzzer
//! does under `zig build test --fuzz`): bytes into the reader, and well-framed bodies of any
//! shape into the dispatcher. No crash, no leak, a reader that always ends, and every message
//! the program writes a JSON-RPC 2.0 message the editor can read.
const std = @import("std");
const shakedown = @import("shakedown");
const strand = @import("strand");
const Server = @import("Server.zig");
const rpc = @import("rpc.zig");
const t = std.testing;

/// Messages an editor sends, for the mutations to start from: each kind of request and
/// notification comlink reads, a ranged edit among them.
const examples = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const b = @import(\\\"b.zig\\\");\\nconst x = 1;\\nconst y = x + b.z;\\n\"}}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":1,\"character\":6},\"end\":{\"line\":1,\"character\":7}},\"text\":\"w\"}]}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":3},\"contentChanges\":[{\"text\":\"const q = 1;\\n\"}]}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"},\"position\":{\"line\":2,\"character\":10}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/references\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"},\"position\":{\"line\":1,\"character\":6},\"context\":{\"includeDeclaration\":true}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"workspace/symbol\",\"params\":{\"query\":\"x\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/prepareCallHierarchy\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"},\"position\":{\"line\":1,\"character\":6}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"callHierarchy/incomingCalls\",\"params\":{\"item\":{\"name\":\"x\",\"kind\":12,\"uri\":\"file:///w/a.zig\",\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":12}},\"selectionRange\":{\"start\":{\"line\":1,\"character\":6},\"end\":{\"line\":1,\"character\":7}}}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"callHierarchy/outgoingCalls\",\"params\":{\"item\":{\"name\":\"x\",\"kind\":12,\"uri\":\"file:///w/a.zig\",\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":12}},\"selectionRange\":{\"start\":{\"line\":1,\"character\":6},\"end\":{\"line\":1,\"character\":7}}}}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":2}}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"s\",\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"untitled:x\"},\"position\":{\"line\":0,\"character\":0}}}",
};

/// The framed stream for the reader: an example framed whole, or with a header of its own.
fn framed(c: *shakedown.Case, out: *std.Io.Writer.Allocating) !void {
    var body: [512]u8 = undefined;
    const count = shakedown.gen.intRange(c.source, u8, 0, 4);
    for (0..count) |_| switch (shakedown.gen.weighted(c.source, &.{ 2, 1, 1 })) {
        0 => try rpc.write(&out.writer, shakedown.gen.mutated(c.source, &body, &examples)),
        // A header that may lie about the length, or name none.
        1 => {
            var header: [64]u8 = undefined;
            try out.writer.writeAll(shakedown.gen.mutated(c.source, &header, &.{ "Content-Length: 12\r\n\r\n", "Content-Type: x\r\nContent-Length: 3\r\n\r\n" }));
            try out.writer.writeAll(shakedown.gen.mutated(c.source, &body, &examples));
        },
        else => try out.writer.writeAll(shakedown.gen.bytesInto(c.source, &body)),
    };
}

fn reader(_: void, c: *shakedown.Case) !void {
    var stream: std.Io.Writer.Allocating = .init(c.gpa);
    try framed(c, &stream);
    var input: std.Io.Reader = .fixed(stream.written());
    // Each read takes a message or fails; one that fails leaves the stream where it was or
    // further on, so the loop ends.
    var reads: usize = 0;
    while (rpc.read(&input, t.allocator)) |body| {
        defer t.allocator.free(body);
        reads += 1;
        if (reads > stream.written().len) return error.ReaderNeverEnds;
        c.reached("a message read");
    } else |err| switch (err) {
        error.EndOfStream => c.reached("the stream ended between messages"),
        error.Truncated, error.MissingContentLength, error.InvalidHeader => c.reached("a stream refused"),
        error.MessageTooLarge, error.OutOfMemory, error.ReadFailed => {},
    }
}

test "any bytes into the reader: each read takes a message or refuses the stream, and the reads end" {
    try shakedown.check(t.allocator, {}, reader, .{
        .reach = &.{ "a message read", "the stream ended between messages", "a stream refused" },
    });
}

const Session = struct {
    server: Server = undefined,
    out: std.Io.Writer.Allocating,
    storage: [64]Server.Event = undefined,
};

fn dispatcher(_: void, c: *shakedown.Case) !void {
    const io = std.testing.io;
    var s: Session = .{ .out = .init(t.allocator) };
    defer s.out.deinit();
    try s.server.init(t.allocator, io, &s.out.writer, .{});
    defer s.server.deinit();
    s.server.events = .init(&s.storage);
    var serving = try io.concurrent(Server.serve, .{&s.server});
    // Fewer messages than the queue holds, so a put never waits on a dispatcher that a
    // fuzzed `exit` ended.
    const sent = shakedown.gen.intRange(c.source, u8, 0, 40);
    var bodies: [sent_max][]const u8 = undefined;
    bodies[0] = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"capabilities\":{}}}";
    var buffers: [sent_max][512]u8 = undefined;
    for (bodies[1..][0..sent], buffers[0..sent]) |*body, *buffer| body.* = shakedown.gen.mutated(c.source, buffer, &examples);
    bodies[sent + 1] = "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"shutdown\"}";
    bodies[sent + 2] = "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}";
    for (bodies[0 .. sent + 3]) |body| try s.server.events.putOne(io, .{ .message = try t.allocator.dupe(u8, body) });
    const status = try serving.await(io);
    s.server.drain();
    if (status == 0) c.reached("the session shut down");
    // Every message written is a JSON-RPC 2.0 message: a reply, an error, or a notification.
    var written: std.Io.Reader = .fixed(s.out.written());
    while (rpc.read(&written, c.gpa)) |body| {
        const value = strand.json.parseLeaky(strand.json.Value, c.gpa, body, .{}, .{}) catch {
            c.note("not JSON: {s}", .{body});
            return error.ReplyNotJson;
        };
        const members = switch (value) {
            .object => |object| object,
            else => return error.ReplyNotAnObject,
        };
        var version: ?strand.json.Value = null;
        var kind: ?[]const u8 = null;
        for (members) |member| {
            if (std.mem.eql(u8, member.key, "jsonrpc")) version = member.value;
            if (std.mem.eql(u8, member.key, "result") or std.mem.eql(u8, member.key, "error") or std.mem.eql(u8, member.key, "method")) {
                if (kind != null) return error.ReplyOfTwoKinds;
                kind = member.key;
            }
        }
        const named = version orelse return error.ReplyWithoutVersion;
        if (named != .string or !std.mem.eql(u8, named.string, "2.0")) return error.ReplyWithoutVersion;
        const of = kind orelse {
            c.note("neither a reply nor a notification: {s}", .{body});
            return error.ReplyOfNoKind;
        };
        if (std.mem.eql(u8, of, "result")) c.reached("a result");
        if (std.mem.eql(u8, of, "error")) c.reached("an error");
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
}

const sent_max = 43;

test "any well-framed bodies into the dispatcher: the session ends, and every message written is a JSON-RPC message" {
    try shakedown.check(t.allocator, {}, dispatcher, .{
        .cases = 128,
        .reach = &.{ "the session shut down", "a result", "an error" },
    });
}
