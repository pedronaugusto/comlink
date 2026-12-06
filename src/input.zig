//! comlink's input seam: where bytes from outside enter the server, each read held to a limit
//! its caller names. The editor's messages, the workspace's files and a package's configuration,
//! and the build's protocol and the configuration it writes are read here and nowhere else; what
//! reads the bytes these hand back parses them as the input they are.
const std = @import("std");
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

/// The build's stderr: read as a stream, its end kept to say why the build stopped
/// (`compiling`); nothing is parsed from it.
pub fn buildErrors(io: std.Io, stderr: std.Io.File, buffer: []u8) std.Io.File.Reader {
    return stderr.readerStreaming(io, buffer);
}

/// The build's protocol: the configuring build's standard output, read as a stream; each frame
/// is bounded where it is read (`configured.read`).
pub fn build(io: std.Io, stdout: std.Io.File, buffer: []u8) std.Io.File.Reader {
    return stdout.readerStreaming(io, buffer);
}

/// The files of the directory at `path` whose names end in `suffix`, each joined to `path`, in
/// name order: a build's installed outputs (`compiling`). A directory not there has none.
pub fn directoryFiles(io: std.Io, path: []const u8, a: std.mem.Allocator, suffix: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var paths: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, suffix)) continue;
        try paths.append(a, try std.Io.Dir.path.join(a, &.{ path, entry.name }));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return paths.items;
}
