//! What the compiler refused: the error bundle a build sends of a step (`std.zig.ErrorBundle`, the
//! bytes `std.zig.Server.serveErrorBundle` writes) read as the input it is, each error put in the
//! file of the package it is shown in, and moved with the lines of that file as they are edited.
const std = @import("std");
const diff = @import("diff.zig");
const Bundle = std.zig.ErrorBundle;

/// A place the compiler names: the file as the compiler spelled it, the line and the byte in it,
/// both counted from zero, and the bytes of the file the error spans.
pub const Place = struct {
    path: []const u8,
    line: u32,
    column: u32,
    span_start: u32,
    span_main: u32,
    span_end: u32,
    /// The text of the line, where the compiler sent it.
    source_line: ?[]const u8,
};

/// What the compiler says beside an error, and where.
pub const Note = struct { place: ?Place, message: []const u8 };

/// An error as the bundle holds it; `trace` is where the code it is in was reached from, the
/// nearest first (`-freference-trace`).
pub const Fault = struct { place: ?Place, message: []const u8, notes: []const Note, trace: []const Place };

pub const ReadError = error{ OutOfMemory, MalformedErrorBundle };

/// The errors of the bundle in `bytes`: its two counts, its words, its strings. The answer reads
/// `bytes`, and its lists are on `a`. Every index is held to the bundle, and the words read to a few
/// times those it has, so one that names itself over and over is refused.
pub fn read(a: std.mem.Allocator, bytes: []const u8) ReadError![]const Fault {
    if (bytes.len == 0) return &.{};
    if (bytes.len < 8) return error.MalformedErrorBundle;
    const words = std.mem.readInt(u32, bytes[0..4], .little);
    const strings = std.mem.readInt(u32, bytes[4..8], .little);
    const rest = bytes[8..];
    if (rest.len != @as(u64, words) * 4 + strings) return error.MalformedErrorBundle;
    if (words == 0) return &.{};
    const extra = rest[0 .. @as(usize, words) * 4];
    var reader: Reader = .{ .a = a, .extra = extra, .strings = rest[extra.len..], .left = 8 * @as(usize, words) };
    const list = try reader.fields(Bundle.ErrorMessageList, 0);
    const out = try a.alloc(Fault, try reader.count(list.len));
    for (out, 0..) |*fault, index| fault.* = try reader.fault(try reader.word(@as(usize, list.start) + index));
    return out;
}

const Reader = struct {
    a: std.mem.Allocator,
    /// The bundle's words, little-endian.
    extra: []const u8,
    strings: []const u8,
    /// How many words may still be read.
    left: usize,

    fn word(r: *Reader, index: usize) ReadError!u32 {
        if (index >= r.extra.len / 4 or r.left == 0) return error.MalformedErrorBundle;
        r.left -= 1;
        return std.mem.readInt(u32, r.extra[index * 4 ..][0..4], .little);
    }

    /// A count of things a word each at least, held to the words there are.
    fn count(r: *const Reader, given: u32) ReadError!usize {
        return if (given <= r.extra.len / 4) given else error.MalformedErrorBundle;
    }

    /// The words at `index` as the fields of `T`, each a word.
    fn fields(r: *Reader, comptime T: type, index: usize) ReadError!T {
        var out: T = undefined;
        inline for (@typeInfo(T).@"struct".field_names, 0..) |field_name, at| {
            const given = try r.word(index + at);
            const Field = @FieldType(T, field_name);
            @field(out, field_name) = if (Field == u32) given else @fromBackingInt(given);
        }
        return out;
    }

    fn string(r: *const Reader, index: u32) ReadError![]const u8 {
        if (index >= r.strings.len) return error.MalformedErrorBundle;
        const end = std.mem.findScalarPos(u8, r.strings, index, 0) orelse return error.MalformedErrorBundle;
        return r.strings[index..end];
    }

    fn place(r: *Reader, index: u32) ReadError!Place {
        const at = try r.fields(Bundle.SourceLocation, index);
        return .{
            .path = try r.string(at.src_path),
            .line = at.line,
            .column = at.column,
            .span_start = at.span_start,
            .span_main = at.span_main,
            .span_end = at.span_end,
            .source_line = if (at.source_line == 0) null else try r.string(at.source_line),
        };
    }

    fn fault(r: *Reader, index: u32) ReadError!Fault {
        const message = try r.fields(Bundle.ErrorMessage, index);
        const notes = try r.a.alloc(Note, try r.count(message.notes_len));
        for (notes, 0..) |*note, at| {
            const noted = try r.fields(Bundle.ErrorMessage, try r.word(@as(usize, index) + wordsOf(Bundle.ErrorMessage) + at));
            note.* = .{ .place = if (noted.src_loc == .none) null else try r.place(@backingInt(noted.src_loc)), .message = try r.string(noted.msg) };
        }
        return .{
            .place = if (message.src_loc == .none) null else try r.place(@backingInt(message.src_loc)),
            .message = try r.string(message.msg),
            .notes = notes,
            .trace = if (message.src_loc == .none) &.{} else try r.trace(@backingInt(message.src_loc)),
        };
    }

    /// The places of the reference trace after the location at `index`; one of no place stands for
    /// those left out, and is.
    fn trace(r: *Reader, index: u32) ReadError![]const Place {
        const at = try r.fields(Bundle.SourceLocation, index);
        var out: std.ArrayList(Place) = .empty;
        for (0..try r.count(at.reference_trace_len)) |each| {
            const reference = try r.fields(Bundle.ReferenceTrace, @as(usize, index) + wordsOf(Bundle.SourceLocation) + each * wordsOf(Bundle.ReferenceTrace));
            if (reference.src_loc != .none) try out.append(r.a, try r.place(@backingInt(reference.src_loc)));
        }
        return out.items;
    }
};

/// How many words of a bundle a `T` takes.
fn wordsOf(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

/// An error in a file, by the bytes of the file's text it spans.
pub const Shown = struct {
    start: u32,
    end: u32,
    message: []const u8,
    notes: []const Note,
};

/// The byte span of `place` in `text`, the text of its file: null where the text is not the one the
/// compiler read, as its line there is another. Where the compiler gives no span (a C file), from
/// the place to the end of its line.
pub fn spanIn(text: []const u8, place: Place) ?struct { u32, u32 } {
    var start: usize = 0;
    for (0..place.line) |_| start = 1 + (std.mem.findScalarPos(u8, text, start, '\n') orelse return null);
    const line_end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    const line = text[start..line_end];
    if (place.source_line) |written| if (!std.mem.eql(u8, std.mem.trimEnd(u8, written, "\r"), std.mem.trimEnd(u8, line, "\r"))) return null;
    if (place.column > line.len) return null;
    const main = start + place.column;
    if (place.span_main == main and place.span_start <= main and place.span_end >= main and place.span_end <= text.len)
        return .{ place.span_start, place.span_end };
    return .{ @intCast(main), @intCast(line_end) }; // safe: a text is held to what glint reads, below u32
}

/// `shown`, errors in the text `compiled`, where they are in the text `now`: each moved with its
/// lines, and those whose lines were edited left out, as the compiler said nothing of the ones there
/// now.
pub fn moved(a: std.mem.Allocator, shown: []const Shown, compiled: []const u8, now: []const u8) std.mem.Allocator.Error![]const Shown {
    if (std.mem.eql(u8, compiled, now)) return shown;
    const changes = try diff.lines(a, compiled, now);
    var out: std.ArrayList(Shown) = .empty;
    each: for (shown) |fault| {
        const first = if (std.mem.findScalarLast(u8, compiled[0..fault.start], '\n')) |newline| newline + 1 else 0;
        const last = std.mem.findScalarPos(u8, compiled, fault.end, '\n') orelse compiled.len;
        var at = fault;
        for (changes) |change| {
            // Changes are whole lines, in order: those above move the error, one of its own lines
            // ends it, and one below says nothing of it.
            if (change.start > last) break;
            if (change.end > first) continue :each;
            at.start = at.start - (change.end - change.start) + @as(u32, @intCast(change.text.len)); // safe: a text is below u32
            at.end = at.end - (change.end - change.start) + @as(u32, @intCast(change.text.len)); // safe: as above
        }
        try out.append(a, at);
    }
    return out.items;
}

/// A file of the package with errors: its path as the session spells it, the text the compiler
/// read, and the errors in it, each once.
pub const File = struct { path: []const u8, text: []const u8, shown: []const Shown };

/// What a session's compile gathers: the errors of each step, by the file of the package each is
/// shown in. An error in a file of the package is shown there. One in another (a dependency's,
/// Zig's library's), where the nearest line of the package that led to it is, with a note of
/// where the compiler reports it: the package's author wrote that line, and no other. One with
/// neither place is `Context.unplaced`'s.
pub const Gathered = struct {
    a: std.mem.Allocator,
    files: std.array_hash_map.String(Entry) = .empty,

    const Entry = struct { text: ?[]const u8, shown: std.ArrayList(Shown) = .empty };

    /// Adds `found`, which stays as long as the answer is read. `context` has `path(a, spelled)`,
    /// the session's spelling of a path as the compiler gives it; `own(path)`, whether that is a file of
    /// the package; `text(a, path)`, what it holds, or null; and `unplaced(message)`.
    pub fn add(g: *Gathered, found: []const Fault, context: anytype) !void {
        for (found) |fault| {
            const at, const path = try g.nearest(fault, context) orelse {
                context.unplaced(fault.message);
                continue;
            };
            const entry = try g.files.getOrPut(g.a, path);
            if (!entry.found_existing) entry.value_ptr.* = .{ .text = try context.text(g.a, path) };
            const start, const end = spanIn(entry.value_ptr.text orelse continue, at) orelse continue;
            const shown = &entry.value_ptr.shown;
            // One source compiled into a program and its tests has each error twice.
            for (shown.items) |held| {
                if (held.start == start and held.end == end and std.mem.eql(u8, held.message, fault.message)) break;
            } else try shown.append(g.a, .{ .start = start, .end = end, .message = fault.message, .notes = try g.notesOf(fault, at, context) });
        }
    }

    fn nearest(g: *Gathered, fault: Fault, context: anytype) !?struct { Place, []const u8 } {
        if (fault.place) |place| {
            const path = try context.path(g.a, place.path);
            if (context.own(path)) return .{ place, path };
        }
        for (fault.trace) |place| {
            const path = try context.path(g.a, place.path);
            if (context.own(path)) return .{ place, path };
        }
        return null;
    }

    fn notesOf(g: *Gathered, fault: Fault, at: Place, context: anytype) ![]const Note {
        var out: std.ArrayList(Note) = .empty;
        if (fault.place) |place| if (!std.meta.eql(place, at)) try out.append(g.a, .{ .place = place, .message = "the compiler reports the error here" });
        try out.appendSlice(g.a, fault.notes);
        for (out.items) |*note| if (note.place) |*place| {
            place.path = try context.path(g.a, place.path);
        };
        return out.items;
    }

    /// The files with errors, once every step was added.
    pub fn result(g: *Gathered) std.mem.Allocator.Error![]const File {
        var out: std.ArrayList(File) = .empty;
        for (g.files.keys(), g.files.values()) |path, entry| if (entry.shown.items.len != 0)
            try out.append(g.a, .{ .path = path, .text = entry.text.?, .shown = entry.shown.items });
        return out.items;
    }
};

/// The bytes a build sends of `bundle`.
fn sent(a: std.mem.Allocator, bundle: Bundle) ![]const u8 {
    var bytes: std.Io.Writer.Allocating = .init(a);
    try bytes.writer.writeInt(u32, @intCast(bundle.extra.len), .little);
    try bytes.writer.writeInt(u32, @intCast(bundle.string_bytes.len), .little);
    try bytes.writer.writeSliceEndian(u32, bundle.extra, .little);
    try bytes.writer.writeAll(bundle.string_bytes);
    return bytes.written();
}

const main_text = "const std = @import(\"std\");\npub fn main() void {\n    const x: u8 = 300;\n    call(x);\n}\n";

/// The start of `main_text`'s line `line`, counted from zero.
fn mainLine(line: usize) u32 {
    var at: usize = 0;
    for (0..line) |_| at = std.mem.findScalarPos(u8, main_text, at, '\n').? + 1;
    return @intCast(at);
}

/// Two errors as a compile of `main_text` gives them: one in it, its note of no place, and one in
/// Zig's library that its fourth line led to.
fn testBundle(a: std.mem.Allocator) ![]const u8 {
    var wip: Bundle.Wip = try .init(a);
    const own = try wip.addString("src/main.zig");
    const third = mainLine(2);
    const in_main = try wip.addSourceLocation(.{ .src_path = own, .line = 2, .column = 18, .span_start = third + 18, .span_main = third + 18, .span_end = third + 21, .source_line = try wip.addString("    const x: u8 = 300;") });
    try wip.addRootErrorMessageWithNotes(
        .{ .msg = try wip.addString("type 'u8' cannot represent integer value '300'"), .src_loc = in_main, .notes_len = 1 },
        &.{.{ .msg = try wip.addString("a note of no place") }},
    );
    const fourth = mainLine(3);
    const call = try wip.addSourceLocation(.{ .src_path = own, .line = 3, .column = 4, .span_start = fourth + 4, .span_main = fourth + 4, .span_end = fourth + 11, .source_line = try wip.addString("    call(x);") });
    const deep = try wip.addSourceLocation(.{ .src_path = try wip.addString("/zig/lib/std/deep.zig"), .line = 0, .column = 0, .span_start = 0, .span_main = 0, .span_end = 1, .reference_trace_len = 2 });
    try wip.addReferenceTrace(.{ .decl_name = try wip.addString("main"), .src_loc = call });
    // The one that says how many more there are.
    try wip.addReferenceTrace(.{ .decl_name = 3, .src_loc = .none });
    try wip.addRootErrorMessage(.{ .msg = try wip.addString("too deep"), .src_loc = deep });
    try wip.addRootErrorMessage(.{ .msg = try wip.addString("unable to find library 'x'") });
    return sent(a, try wip.toOwnedBundle(""));
}

/// The package at `/w`, whose `src/main.zig` holds `main_text`.
const TestPackage = struct {
    unplaced_count: usize = 0,

    pub fn path(_: *TestPackage, a: std.mem.Allocator, spelled: []const u8) ![]const u8 {
        return if (spelled[0] == '/') spelled else std.mem.concat(a, u8, &.{ "/w/", spelled });
    }

    pub fn own(_: *TestPackage, of: []const u8) bool {
        return std.mem.startsWith(u8, of, "/w/");
    }

    pub fn text(_: *TestPackage, _: std.mem.Allocator, of: []const u8) !?[]const u8 {
        return if (std.mem.eql(u8, of, "/w/src/main.zig")) main_text else null;
    }

    pub fn unplaced(package: *TestPackage, _: []const u8) void {
        package.unplaced_count += 1;
    }
};

test "a compile's errors are put in the package's file, one of the library at the line that led to it, each once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try read(a, try testBundle(a));
    try std.testing.expectEqual(3, found.len);
    try std.testing.expectEqualStrings("a note of no place", found[0].notes[0].message);
    try std.testing.expectEqual(1, found[1].trace.len);
    var package: TestPackage = .{};
    var gathered: Gathered = .{ .a = a };
    // The program's compile and the tests' say the same.
    for (0..2) |_| try gathered.add(found, &package);
    try std.testing.expectEqual(2, package.unplaced_count);
    const files = try gathered.result();
    try std.testing.expectEqual(1, files.len);
    try std.testing.expectEqualStrings("/w/src/main.zig", files[0].path);
    const shown = files[0].shown;
    try std.testing.expectEqual(2, shown.len);
    try std.testing.expectEqualStrings("300", main_text[shown[0].start..shown[0].end]);
    try std.testing.expectEqualStrings("call(x)", main_text[shown[1].start..shown[1].end]);
    try std.testing.expectEqualStrings("too deep", shown[1].message);
    try std.testing.expectEqualStrings("/zig/lib/std/deep.zig", shown[1].notes[0].place.?.path);
}

test "an error moves with its line, and leaves with it once the line is edited" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const third = mainLine(2);
    const shown = [_]Shown{.{ .start = third + 18, .end = third + 21, .message = "", .notes = &.{} }};
    const above = try std.mem.concat(a, u8, &.{ "// One line more.\n", main_text });
    const moved_down = try moved(a, &shown, main_text, above);
    try std.testing.expectEqualStrings("300", above[moved_down[0].start..moved_down[0].end]);
    const fewer = main_text[mainLine(1)..];
    const moved_up = try moved(a, &shown, main_text, fewer);
    try std.testing.expectEqualStrings("300", fewer[moved_up[0].start..moved_up[0].end]);
    // A line put in right above it, and one right below, are no edits of it.
    const around = try std.mem.concat(a, u8, &.{ main_text[0..third], "\n", main_text[third..mainLine(3)], "\n", main_text[mainLine(3)..] });
    const kept = try moved(a, &shown, main_text, around);
    try std.testing.expectEqualStrings("300", around[kept[0].start..kept[0].end]);
    const mended = try std.mem.concat(a, u8, &.{ main_text[0 .. third + 18], "30", main_text[third + 21 ..] });
    try std.testing.expectEqual(0, (try moved(a, &shown, main_text, mended)).len);
}

test "an error of a text the file no longer holds has no place in it" {
    const place: Place = .{ .path = "", .line = 2, .column = 18, .span_start = 0, .span_main = 0, .span_end = 0, .source_line = "    const x: u8 = 300;" };
    // With no span the compiler gave, the rest of its line.
    const start, const end = spanIn(main_text, place).?;
    try std.testing.expectEqualStrings("300;", main_text[start..end]);
    try std.testing.expectEqual(null, spanIn("const a = 1;\n\nconst b = 2;\n", place));
    try std.testing.expectEqual(null, spanIn("", place));
}

test "a bundle cut short, or whose indices leave it, is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = try testBundle(a);
    for (1..whole.len) |len| try std.testing.expectError(error.MalformedErrorBundle, read(a, whole[0..len]));
    // Each word in turn past everything: an answer or a refusal, and no other end.
    const words = std.mem.readInt(u32, whole[0..4], .little);
    for (0..words) |word| {
        const broken = try a.dupe(u8, whole);
        std.mem.writeInt(u32, broken[8 + 4 * word ..][0..4], std.math.maxInt(u32), .little);
        _ = read(a, broken) catch |err| try std.testing.expectEqual(error.MalformedErrorBundle, err);
    }
}

fn readAllocated(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try read(arena.allocator(), bytes);
}

test "a bundle read with no memory left is OutOfMemory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readAllocated, .{try testBundle(arena.allocator())});
}
