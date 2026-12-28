//! comlink's input seam: where bytes from outside enter the server, each read held to a limit
//! its caller names. The editor's messages, the workspace's files and a package's configuration,
//! and the build's protocol and the configuration it writes are read here and nowhere else; what
//! reads the bytes these hand back parses them as the input they are.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");

/// The bytes of the file at `path` (absolute, or from the working directory), at most `limit`
/// of them (`error.StreamTooLong` past it).
pub fn file(io: std.Io, path: []const u8, gpa: std.mem.Allocator, limit: aegis.units.Bytes(u64)) aegis.own.ReadFileError![]u8 {
    return aegis.own.readFile(io, std.Io.Dir.cwd(), path, gpa, limit);
}

/// The editor's messages: standard input, read as a stream; the base protocol's framing bounds
/// each message (`rpc.read`).
pub fn editor(io: std.Io, buffer: []u8) std.Io.File.Reader {
    return std.Io.File.stdin().readerStreaming(io, buffer);
}

/// What Claude Code tells a hook: standard input, read whole, at most `limit` bytes
/// (`error.StreamTooLong` past it).
pub fn hook(io: std.Io, a: std.mem.Allocator, limit: usize) ![]u8 {
    var buffer: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buffer);
    return stdin.interface.allocRemaining(a, .limited(limit));
}

/// A session's watcher and its hooks to each other: a reader of the unix socket between them.
pub fn socket(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) std.Io.net.Stream.Reader {
    return stream.reader(io, buffer);
}

/// A session's watcher and its hooks to each other (`Watch`): what one end wrote to the socket,
/// read to its end, at most `limit` bytes (`error.StreamTooLong` past it).
pub fn watcher(reader: *std.Io.Reader, a: std.mem.Allocator, limit: usize) ![]u8 {
    return reader.allocRemaining(a, .limited(limit));
}

/// What a program comlink started writes to `stream`, its standard output or error, read as a
/// stream: a build's protocol and its log, a test's; each frame is bounded where it is read
/// (`building`, `testing`).
pub fn child(io: std.Io, stream: std.Io.File, buffer: []u8) std.Io.File.Reader {
    return stream.readerStreaming(io, buffer);
}

/// What `path` in `dir`, one a client or a link gives, leads to. `access` is asked first: it has an error for a name
/// longer than the file system's names may be, and std's stat has not. On Windows it is the other way about.
pub fn stat(io: std.Io, dir: std.Io.Dir, path: []const u8) (std.Io.Dir.AccessError || std.Io.Dir.StatFileError)!std.Io.File.Stat {
    if (builtin.target.os.tag != .windows) try dir.access(io, path, .{});
    return dir.statFile(io, path, .{});
}

/// What the entry `name` of `dir` is, which its listing gave as `listed`: a link to a file is the
/// file it is, one to a directory stays a link, which no walk follows, and one a file system lists
/// with no kind (some network and FUSE mounts) is looked at. `error.FileNotFound` for a link to
/// nothing.
pub fn kindOf(io: std.Io, dir: std.Io.Dir, name: []const u8, listed: std.Io.File.Kind) (std.Io.Dir.AccessError || std.Io.Dir.StatFileError)!std.Io.File.Kind {
    const kind = if (listed == .unknown) (try dir.statFile(io, name, .{ .follow_symlinks = false })).kind else listed;
    if (kind != .sym_link) return kind;
    const target = (try stat(io, dir, name)).kind;
    return if (target == .directory) .sym_link else target;
}

/// The files of the directory at `path` whose names end in `suffix`, each joined to `path`, in
/// name order. A directory not there has none.
pub fn directoryFiles(io: std.Io, path: []const u8, a: std.mem.Allocator, suffix: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var paths: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, suffix)) continue;
        const kind = kindOf(io, dir, entry.name, entry.kind) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (kind != .file) continue;
        try paths.append(a, try std.Io.Dir.path.join(a, &.{ path, entry.name }));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return paths.items;
}

test "an entry is what it is where its listing does not say, and a link to a directory stays a link" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // A link there takes a privilege.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.symLink(io, "a.zig", "file", .{});
    try tmp.dir.symLink(io, "src", "directory", .{ .is_directory = true });
    try tmp.dir.symLink(io, "none", "nothing", .{});
    const cases = [_]struct { []const u8, std.Io.File.Kind, std.Io.File.Kind }{
        .{ "a.zig", .file, .file },
        .{ "src", .directory, .directory },
        .{ "file", .sym_link, .file },
        .{ "directory", .sym_link, .sym_link },
    };
    for (cases) |case| {
        const name, const listed, const kind = case;
        for ([_]std.Io.File.Kind{ listed, .unknown }) |as| try std.testing.expectEqual(kind, try kindOf(io, tmp.dir, name, as));
    }
    try std.testing.expectError(error.FileNotFound, kindOf(io, tmp.dir, "nothing", .sym_link));
}

test "a name longer than any is NameTooLong, a client's or a link's, and never reaches std's stat" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const past: [256]u8 = @splat('n');
    // A stat would be a cancel.
    const faults = try @import("shakedown").FaultIo.init(std.testing.allocator, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .cancel }} });
    defer faults.deinit();
    // Windows says of it that it is a bad one.
    const expected = if (@import("builtin").target.os.tag == .windows) error.BadPathName else error.NameTooLong;
    try std.testing.expectError(expected, stat(faults.io(), tmp.dir, &past));
    if (@import("builtin").target.os.tag == .windows) return; // A link there takes a privilege.
    try tmp.dir.symLink(io, &past, "link", .{});
    try std.testing.expectError(error.NameTooLong, kindOf(faults.io(), tmp.dir, "link", .sym_link));
}
