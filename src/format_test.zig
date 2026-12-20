//! Formatting: the document as `zig fmt` writes it, byte for byte, by replacing only the lines
//! that differ; a document that does not parse is left as it is.
const std = @import("std");
const conduit = @import("conduit");
const Workspace = @import("Workspace.zig");
const diff = @import("diff.zig");
const toolchain = @import("toolchain.zig");
const test_paths = @import("test_paths");
const compiling_test = @import("compiling_test.zig");
const t = std.testing;

const Fixture = struct {
    workspace: Workspace,
    arena: std.heap.ArenaAllocator,
    id: Workspace.FileId,

    fn init(self: *Fixture, text: []const u8) !void {
        try self.workspace.init(t.allocator, t.io);
        errdefer self.workspace.deinit();
        self.arena = .init(t.allocator);
        self.id = try self.workspace.file("/w/a.zig");
        try self.workspace.update(self.id, text);
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.workspace.deinit();
    }

    /// The text formatting makes, and the replacements that made it.
    fn formatted(self: *Fixture) !?struct { []const u8, []const diff.Replacement } {
        const a = self.arena.allocator();
        const made = try self.workspace.format(a, self.id) orelse return null;
        return .{ try diff.apply(a, self.workspace.current(self.id).?.parse.source, made), made };
    }
};

test "a document is formatted by replacing the lines zig fmt writes otherwise, and no other" {
    var fixture: Fixture = undefined;
    try fixture.init("const std = @import(\"std\");\n\npub fn main()   void {\n    const x=1;\n    _ = x;\n}\n");
    defer fixture.deinit();
    const text, const made = (try fixture.formatted()).?;
    try t.expectEqualStrings("const std = @import(\"std\");\n\npub fn main() void {\n    const x = 1;\n    _ = x;\n}\n", text);
    // The signature and the declaration, one run of lines: the lines around it are kept.
    try t.expectEqual(@as(usize, 1), made.len);
    try t.expectEqualStrings("pub fn main() void {\n    const x = 1;\n", made[0].text);
}

test "a formatted document is formatted by nothing, and one that does not parse is not formatted" {
    var fixture: Fixture = undefined;
    try fixture.init("const x = 1;\n");
    defer fixture.deinit();
    _, const made = (try fixture.formatted()).?;
    try t.expectEqual(@as(usize, 0), made.len);
    try fixture.workspace.update(fixture.id, "const x = ;\n");
    try t.expect(try fixture.formatted() == null);
}

/// What `zig fmt --stdin` writes for `text`.
fn zigFmt(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    try compiling_test.needHostZig(t.io);
    var child = try conduit.Child.spawn(a, t.io, .{ .argv = &.{ test_paths.zig, "fmt", "--stdin" }, .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } } });
    defer child.deinit(t.io);
    var output = try child.exchange(a, t.io, text, .{});
    if (output.stdout().len == 0) std.debug.print("zig fmt: {s}\n", .{output.stderr()});
    return output.takeStdout();
}

test "std's sources, their indentation taken from every line or every seventh, format as zig fmt formats them, byte for byte" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try compiling_test.needHostZig(t.io);
    const lib = try toolchain.libDir(a, t.io, test_paths.zig);
    const sources = [_][]const u8{ "std/array_list.zig", "std/hash_map.zig", "std/zig/tokenizer.zig", "std/mem.zig" };
    for (sources) |relative| for ([_]usize{ 1, 7 }) |every| {
        const path = try std.Io.Dir.path.join(a, &.{ lib, relative });
        const original = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
        // Leading whitespace is never Zig's syntax: stripped, the text parses as before.
        var stripped: std.ArrayList(u8) = .empty;
        var each = std.mem.splitScalar(u8, original, '\n');
        var index: usize = 0;
        while (each.next()) |line| : (index += 1) {
            if (index != 0) try stripped.append(a, '\n');
            try stripped.appendSlice(a, if (index % every == 0) std.mem.trimStart(u8, line, " ") else line);
        }
        var fixture: Fixture = undefined;
        try fixture.init(stripped.items);
        defer fixture.deinit();
        const text, _ = (try fixture.formatted()).?;
        const want = try zigFmt(a, stripped.items);
        if (!std.mem.eql(u8, want, text)) {
            std.debug.print("{s}, every {d}: differs from zig fmt\n", .{ relative, every });
            return error.TestUnexpectedResult;
        }
        try t.expectEqualStrings(original, text);
    };
}
