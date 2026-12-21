//! The index's property: any sequence of edits leaves it answering as a fresh index of the final
//! texts would. Each case draws a sequence of edits to three files, each edit one file's text
//! from a few that matter: a re-export chain (`a` reads `b`'s `pub const x = @import("c.zig").y`
//! and `c` is the one edited), a declaration renamed away and back, a member access through a
//! local import, and a text that does not parse. Then at every name of every file, definition
//! and references agree with the fresh index's. An index that kept anything of a replaced text
//! (a stale spot, an import's old target, a declaration's old place) answers differently.
const std = @import("std");
const shakedown = @import("shakedown");
const Workspace = @import("Workspace.zig");
const t = std.testing;

const paths = [_][]const u8{ "/w/a.zig", "/w/b.zig", "/w/c.zig" };

/// The texts each file may take; the first is each file's text before any edit.
const texts = [paths.len][]const []const u8{
    &.{
        "const b = @import(\"b.zig\");\nconst u = b.x;\n",
        "const b = @import(\"b.zig\");\nconst v = b.x;\nconst w = v;\n",
        "const c = @import(\"c.zig\");\nconst u = c.y;\nconst k = c.y.k;\n",
        "const b = @import(\"b.zig\");\n",
    },
    &.{
        "pub const x = @import(\"c.zig\").y;\n",
        "const c = @import(\"c.zig\");\npub const x = c.y;\npub const y = c.z;\n",
        "pub const x = 1;\n",
        "pub const x = @import(\"c.zig\").z;\n",
    },
    &.{
        "pub const y = 1;\n",
        "pub const y = 2;\npub const z = y;\n",
        "pub const z = 3;\n",
        "pub const y = struct {\n    pub const k = 1;\n};\n",
        "pub const y = \n",
    },
};

/// One answer, by path, so two indexes with different ids compare.
const Answer = struct {
    path: []const u8,
    start: u32,
    end: u32,
    written: bool,

    fn of(workspace: *Workspace, location: Workspace.Location) Answer {
        return .{ .path = workspace.path(location.file), .start = location.start, .end = location.end, .written = location.written };
    }

    fn less(_: void, left: Answer, right: Answer) bool {
        return switch (std.mem.order(u8, left.path, right.path)) {
            .lt => true,
            .gt => false,
            .eq => left.start < right.start,
        };
    }

    fn eql(left: Answer, right: Answer) bool {
        return std.mem.eql(u8, left.path, right.path) and left.start == right.start and left.end == right.end and
            left.written == right.written;
    }
};

/// A workspace with each file at its text.
fn index(workspace: *Workspace, io: std.Io, chosen: [paths.len][]const u8) !void {
    try workspace.init(t.allocator, io);
    errdefer workspace.deinit();
    for (paths, chosen) |each, text| try workspace.update(try workspace.file(each), text);
}

fn property(_: void, c: *shakedown.Case) !void {
    const io = std.testing.io;
    var chosen: [paths.len][]const u8 = undefined;
    for (&chosen, texts) |*each, options| each.* = options[0];
    var edited: Workspace = undefined;
    try index(&edited, io, chosen);
    defer edited.deinit();
    const edits = shakedown.gen.intRange(c.source, u8, 1, 12);
    for (0..edits) |_| {
        const which = shakedown.gen.intRange(c.source, usize, 0, paths.len - 1);
        const text = shakedown.gen.oneOf(c.source, []const u8, texts[which]);
        c.note("{s} <- {s}", .{ paths[which], text });
        chosen[which] = text;
        try edited.update((try edited.find(paths[which])).?, text);
        // Every query reads the index between edits too, as an editor's do: a query must not
        // leave a cache the next edit forgets to drop.
        if (shakedown.gen.boolean(c.source)) {
            const at = shakedown.gen.intRange(c.source, usize, 0, text.len - 1);
            _ = try edited.definition(c.gpa, (try edited.find(paths[which])).?, at);
            _ = try edited.references(c.gpa, (try edited.find(paths[which])).?, at, true);
        }
    }
    var fresh: Workspace = undefined;
    try index(&fresh, io, chosen);
    defer fresh.deinit();
    for (paths, chosen) |each, text| {
        var tokens: std.zig.Tokenizer = .init(try c.gpa.dupeSentinel(u8, text, 0));
        while (true) {
            const token = tokens.next();
            if (token.tag == .eof) break;
            if (token.tag != .identifier) continue;
            const at = token.loc.start;
            const want = try fresh.definition(c.gpa, (try fresh.find(each)).?, at);
            const got = try edited.definition(c.gpa, (try edited.find(each)).?, at);
            if ((want == null) != (got == null) or (want != null and !Answer.of(&fresh, want.?).eql(Answer.of(&edited, got.?)))) {
                c.note("definition at {s}:{d}: fresh {any}, edited {any}", .{ each, at, want, got });
                return error.DefinitionDiffers;
            }
            if (want != null) c.reached("a name found its declaration");
            if (want != null and !std.mem.eql(u8, fresh.path(want.?.file), each)) c.reached("a name found a declaration in another file");
            const want_places = try fresh.references(c.gpa, (try fresh.find(each)).?, at, true);
            const got_places = try edited.references(c.gpa, (try edited.find(each)).?, at, true);
            if ((want_places == null) != (got_places == null)) {
                c.note("references at {s}:{d}: fresh {any}, edited {any}", .{ each, at, want_places, got_places });
                return error.ReferencesDiffer;
            }
            const wanted = want_places orelse continue;
            const got_unsure = try sorted(c.gpa, &edited, got_places.?.unsure);
            for (try sorted(c.gpa, &fresh, wanted.unsure), 0..) |w, index_of| if (got_unsure.len != wanted.unsure.len or !w.eql(got_unsure[index_of])) {
                c.note("unsure places at {s}:{d}: fresh {any}, edited {any}", .{ each, at, wanted.unsure, got_places.?.unsure });
                return error.ReferencesDiffer;
            };
            if (wanted.unsure.len == 0 and got_unsure.len != 0) return error.ReferencesDiffer;
            const want_all = try sorted(c.gpa, &fresh, wanted.found);
            const got_all = try sorted(c.gpa, &edited, got_places.?.found);
            if (want_all.len != got_all.len) {
                c.note("references at {s}:{d}: fresh {d}, edited {d}", .{ each, at, want_all.len, got_all.len });
                return error.ReferencesDiffer;
            }
            for (want_all, got_all) |w, g| if (!w.eql(g)) {
                c.note("references at {s}:{d}: fresh {s}:{d}, edited {s}:{d}", .{ each, at, w.path, w.start, g.path, g.start });
                return error.ReferencesDiffer;
            };
            if (want_all.len > 2) c.reached("references spanned more than a declaration and one use");
        }
    }
}

fn sorted(a: std.mem.Allocator, workspace: *Workspace, locations: []const Workspace.Location) ![]Answer {
    const out = try a.alloc(Answer, locations.len);
    for (out, locations) |*each, location| each.* = .of(workspace, location);
    std.mem.sortUnstable(Answer, out, {}, Answer.less);
    return out;
}

test "any sequence of edits leaves the index answering as a fresh index of the final texts" {
    try shakedown.check(t.allocator, {}, property, .{
        .cases = 64,
        .reach = &.{
            "a name found its declaration",
            "a name found a declaration in another file",
            "references spanned more than a declaration and one use",
        },
    });
}
