//! `comlink watch`: one process per Claude Code session, which watches the session's trees and
//! answers the session's hooks with the `.zig` files that changed since they last asked. The first
//! tree is the directory the session started in; one it moves to outside that is another, from the
//! first question asked there.
//!
//! Claude Code shows the language server only what its Edit and Write tools touch, so a file a
//! Bash command changes (sed, perl, a script, git) is never checked there. The watcher finds
//! those by effect. It keeps each `.zig` file of the tree with the stamp it had at the last
//! question (modification time, size, inode), and at each question looks at every one again:
//! a stamp that moved is a change, there and then, however far behind the system's file events
//! are. Those events (lookout: FSEvents on macOS, inotify on Linux) only tell it of files that
//! are new, which it names at the first question after it hears of them. It holds `max_files`
//! at most, and says so when a tree has more.
//!
//! The session's hooks find it by a socket named for the claude process they share
//! (`socketPath`), in a directory only the user writes (`directory`), and it ends when that
//! process does. The lock file beside the socket is its for its whole life, so a second watcher
//! for the same session finds it held and leaves.
const std = @import("std");
const builtin = @import("builtin");
const lookout = @import("lookout");
const aegis = @import("aegis");
const conduit = @import("conduit");
const input = @import("input.zig");
const Watch = @This();
const log = std.log.scoped(.watch);

/// What a hook asks: one line on the socket.
pub const Request = union(enum) {
    /// Whether the watcher is there. Every change stays to be named.
    present,
    /// The `.zig` files changed since the last ask, for a session in the directory at this path,
    /// absolute, which is watched from now on if it was not; empty for one to watch nothing more.
    changes: []const u8,
    /// Forget what the file at this path, absolute, changed since the last ask: an Edit's or a
    /// Write's, which the language server already checks. Every other change stays to be named.
    drain: []const u8,
};

/// The longest request read: a word and a path.
const max_request = std.Io.Dir.max_path_bytes + 16;

/// What the watcher answers.
pub const Answer = union(enum) {
    /// The `.zig` files that changed, each absolute, none twice, in name order.
    changed: []const []const u8,
    /// As `changed`, from a tree with more than `max_files` `.zig` files, of which the watcher
    /// holds the first `max_files` it found. Said once, to the first question for changes.
    capped: []const []const u8,
    /// As `changed`, to the first question asked from a directory that was not watched: what
    /// changed there before it is not known.
    joined: []const []const u8,
};

/// Where the watcher waits on a system with unix sockets and processes a pid names.
pub const supported = std.Io.net.has_unix_sockets and builtin.target.os.tag != .windows;

/// The longest socket path: what the system's `sockaddr_un` holds. std's
/// `UnixAddress.max_len` is 108 wherever it is not Windows, but macOS's `sun_path` is 104
/// bytes, and a longer path stops `connect` with an index out of bounds there.
pub const max_path = if (supported) @min(std.Io.net.UnixAddress.max_len, @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len) else std.Io.net.UnixAddress.max_len;

/// The directories whose files the watcher never names: Zig's caches and packages, the build's
/// output, git's own.
pub const ignored = [_][]const u8{ ".zig-cache", "zig-cache", "zig-pkg", "zig-out", ".git" };

/// The most `.zig` files the watcher holds. A question looks at each, about a microsecond
/// apiece, so the cap keeps a question within tens of milliseconds on any tree.
pub const max_files = 32_768;

/// How long one poll waits before it looks at `Polling` again, in milliseconds.
const Bound = aegis.units.Duration(.millisecond, u32);
const tick: Bound = .fromRaw(100);

/// How often lookout's poll backend scans, where it is the one (the tests).
const scan: Bound = .fromRaw(50);

/// How often the watcher looks for the claude process.
const look: Bound = .fromRaw(1000);

/// Whether the poll goes on: the watcher sets `stopped` as it ends.
pub const Polling = enum(u8) { running, stopped };

/// A file as the last question saw it; null for one heard of since, not yet seen by a question.
const Stamp = struct {
    mtime: std.Io.Timestamp,
    size: u64,
    inode: std.Io.File.INode,

    fn of(stat: std.Io.File.Stat) Stamp {
        return .{ .mtime = stat.mtime, .size = stat.size, .inode = stat.inode };
    }
};

/// The directory of a user's watchers' sockets, on `a`: `comlink` in `runtime` (the user's
/// `XDG_RUNTIME_DIR`), else in `home`'s `.cache`. Only the user writes there, so what answers at a
/// socket in it is the user's own. Null where neither is an absolute path.
pub fn directory(a: std.mem.Allocator, runtime: ?[]const u8, home: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    if (runtime) |dir| if (std.Io.Dir.path.isAbsolute(dir)) return try std.Io.Dir.path.join(a, &.{ dir, "comlink" });
    if (home) |dir| if (std.Io.Dir.path.isAbsolute(dir)) return try std.Io.Dir.path.join(a, &.{ dir, ".cache", "comlink" });
    return null;
}

/// The socket of the watcher for the claude process `claude`, in the directory `sockets`; null for
/// none, or one too long for a unix address.
pub fn socketPath(buffer: *[max_path]u8, sockets: ?[]const u8, claude: Pid) ?[]const u8 {
    return std.mem.print(buffer, "{s}/{d}.sock", .{ sockets orelse return null, claude }) catch null;
}

/// A process, by the number the system gives it (`CLAUDE_PID`).
pub const Pid = i32;

/// Whether the process `pid` still runs: a signal of 0 checks without sending.
pub fn alive(pid: Pid) bool {
    if (comptime !supported) return false;
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return err != error.ProcessNotFound;
    return true;
}

/// A process for a test to stand in for the session's claude: `sleep`, until its `deinit`.
pub fn standIn(gpa: std.mem.Allocator, io: std.Io) !conduit.Child {
    return conduit.Child.spawn(gpa, io, .{
        .argv = &.{ "sleep", "600" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .ignore, .stderr = .ignore } },
        .descendants = .contain,
    });
}

gpa: std.mem.Allocator,
/// The poll task's alone, once it runs.
watcher: lookout.Watcher,
/// What the poll and the questions share.
held: aegis.BlockingGuarded(Held),

/// A directory watched, both ways it is spelled: they differ where a link leads to it.
const Root = struct {
    /// As the session gave it: how an answer spells what is in it.
    given: []const u8,
    /// With no link in it, as the system's events spell it.
    real: []const u8,
};

/// The directory at `path` with no link in its spelling, as lookout spells one.
fn resolved(io: std.Io, path: []const u8, buffer: []u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    return buffer[0..try dir.realPath(io, buffer)];
}

const Held = struct {
    /// Each `.zig` file held, by absolute path (in `names`), with its stamp. The path is its
    /// root's `real` and what is below it, whichever way it was heard of: a file is held once.
    files: std.array_hash_map.String(?Stamp) = .empty,
    /// The paths of `files`, of files since let go, and of the roots: a few hundred bytes a file.
    names: std.heap.ArenaAllocator,
    /// The directories watched, none in one before it.
    roots: std.ArrayList(Root) = .empty,
    /// The `real` of those of `roots` the poll task has yet to hand to the system's watch.
    joining: std.ArrayList([]const u8) = .empty,
    /// The system's events overflowed: the next question walks the tree again for new files.
    rescan: bool = false,
    /// The poll ended before the watcher did: no event tells of a new file any more, so each
    /// question walks the trees again for them.
    unheard: bool = false,
    /// The tree has more `.zig` files than `max_files`; `told` once said.
    capped: bool = false,
    told: bool = false,

    /// Holds `path` with `stamp`, unless it is held already or the cap is reached.
    fn hold(h: *Held, gpa: std.mem.Allocator, path: []const u8, stamp: ?Stamp) !void {
        if (h.files.contains(path)) return;
        if (h.files.count() >= max_files) {
            h.capped = true;
            return;
        }
        try h.files.put(gpa, try h.names.allocator().dupe(u8, path), stamp);
    }

    /// The root whose `real` the `path` is in, or is; null for one of no tree watched.
    fn rootOf(h: *const Held, path: []const u8) ?Root {
        for (h.roots.items) |root| if (std.mem.eql(u8, root.real, path) or within(root.real, path)) return root;
        return null;
    }

    /// The path of the file held at `path`, in `a`, as the session spells its root.
    fn spelled(h: *const Held, a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
        const root = h.rootOf(path) orelse return a.dupe(u8, path);
        const below = path[std.mem.trimEnd(u8, root.real, "/").len..];
        return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, root.given, "/"), below });
    }

    /// Watches the directory at `given` too, whose `resolved` path is `real`, each `.zig` file in
    /// it held as it is now.
    fn join(h: *Held, gpa: std.mem.Allocator, io: std.Io, given: []const u8, real: []const u8) !void {
        const root: Root = .{ .given = try h.names.allocator().dupe(u8, given), .real = try h.names.allocator().dupe(u8, real) };
        try h.walk(gpa, io, root.real, true);
        try h.roots.ensureUnusedCapacity(gpa, 1);
        try h.joining.append(gpa, root.real);
        h.roots.appendAssumeCapacity(root);
    }

    fn deinit(h: *Held, gpa: std.mem.Allocator) void {
        h.files.deinit(gpa);
        h.roots.deinit(gpa);
        h.joining.deinit(gpa);
        h.names.deinit();
    }

    /// Holds the `.zig` file at `given` as it is now, so the next question does not name it. A file
    /// gone, or of no tree watched, is none to hold.
    fn drain(h: *Held, gpa: std.mem.Allocator, io: std.Io, given: []const u8) !void {
        if (!std.mem.endsWith(u8, given, ".zig")) return;
        var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const in = resolved(io, std.Io.Dir.path.dirname(given) orelse return, &directory_buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&buffer, "{s}/{s}", .{ std.mem.trimEnd(u8, in, "/"), std.Io.Dir.path.basename(given) }) catch |err|
            return log.warn("{s} is not watched: {t}", .{ given, err });
        if (skipped((h.rootOf(path) orelse return).real, path)) return;
        const now: Stamp = if (input.stat(io, std.Io.Dir.cwd(), path)) |stat| .of(stat) else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        if (h.files.getPtr(path)) |stamp| stamp.* = now else try h.hold(gpa, path, now);
    }

    /// Holds each `.zig` file under `root` not held yet: stamped as it is now when `seeding`,
    /// else unstamped, a file the next question names. A directory below it that cannot be read is
    /// left out, as the watch leaves it out.
    fn walk(h: *Held, gpa: std.mem.Allocator, io: std.Io, root: []const u8, seeding: bool) !void {
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(gpa);
        defer walker.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        while (true) {
            var entry = (walker.next(io) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |halt| return halt,
                else => {
                    log.warn("a directory in {s} was not read to its end: {t}", .{ root, err });
                    continue;
                },
            }) orelse return;
            entry.kind = input.kindOf(io, entry.dir, entry.basename, entry.kind) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.FileNotFound, error.SymLinkLoop => continue, // A link to nothing.
                else => {
                    log.warn("{s}/{s} is not watched: {t}", .{ root, entry.path, err });
                    continue;
                },
            };
            switch (entry.kind) {
                .directory => if (!isIgnored(entry.basename)) walker.enter(io, entry) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |halt| return halt,
                    else => log.warn("{s}/{s} is not watched: {t}", .{ root, entry.path, err }),
                },
                .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) {
                    const path = std.mem.print(&buffer, "{s}/{s}", .{ std.mem.trimEnd(u8, root, "/"), entry.path }) catch |err| {
                        log.warn("{s}/{s} is not watched: {t}", .{ root, entry.path, err });
                        continue;
                    };
                    const stamp: ?Stamp = if (!seeding) null else if (input.stat(io, entry.dir, entry.basename)) |stat| .of(stat) else |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        // A file that cannot be looked at now is unstamped: named at the next question.
                        else => null,
                    };
                    try h.hold(gpa, path, stamp);
                },
                else => {},
            }
        }
    }
};

/// A watch of `root` (absolute) on `backend`, each `.zig` file in it held as it is now.
pub fn init(gpa: std.mem.Allocator, io: std.Io, root: []const u8, backend: lookout.Backend) !Watch {
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = backend, .latency = .zero, .poll_interval = scan.toIoDuration() });
    errdefer watcher.deinit(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = try resolved(io, root, &buffer);
    _ = try watcher.add(io, real, scope);
    var held: Held = .{ .names = .init(gpa) };
    errdefer held.deinit(gpa);
    try held.join(gpa, io, root, real);
    held.joining.clearRetainingCapacity(); // Added above: a session's own directory has to be there.
    return .{ .gpa = gpa, .watcher = watcher, .held = .init(held) };
}

/// What the system watches of a root.
const scope: lookout.Watcher.AddOptions = .{ .recursive = true, .filter = .{ .ignore = &ignored } };

pub fn deinit(w: *Watch, io: std.Io) void {
    w.watcher.deinit(io);
    w.held.teardown().deinit(w.gpa);
}

fn isIgnored(name: []const u8) bool {
    for (ignored) |dir| if (std.mem.eql(u8, name, dir)) return true;
    return false;
}

/// Polls until `polling` is `stopped`, holding each new `.zig` file it hears of. Runs on a
/// task of its own.
pub fn poll(w: *Watch, io: std.Io, polling: *const aegis.Atomic(Polling)) !void {
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = tick.toIoDuration(), .clock = .awake } };
    while (polling.load(.acquire) == .running) {
        try w.addJoined(io);
        const events = try w.watcher.poll(io, timeout);
        if (events.len == 0) continue;
        var guard = try w.held.acquire(io);
        defer guard.deinit(io);
        const held = guard.value();
        for (events) |event| switch (event.kind) {
            .overflow => held.rescan = true,
            else => if (std.mem.endsWith(u8, event.path, ".zig") and !skipped(if (held.rootOf(event.path)) |root| root.real else "", event.path)) try held.hold(w.gpa, event.path, null),
        };
    }
}

/// The poll as `serve` runs it. Where it ends before the watcher does, the log says why, and the
/// questions look for new files themselves.
fn keepPolling(w: *Watch, io: std.Io, polling: *const aegis.Atomic(Polling)) void {
    w.poll(io, polling) catch |err| switch (err) {
        error.Canceled => io.recancel(),
        else => |e| {
            log.warn("the watch stopped, and each question walks the trees: {t}", .{e});
            var guard = w.held.acquireUncancelable(io);
            defer guard.deinit(io);
            guard.value().unheard = true;
        },
    };
}

/// Has the system watch each root joined since, for the files made in it.
fn addJoined(w: *Watch, io: std.Io) !void {
    while (true) {
        const root = joined: {
            var guard = try w.held.acquire(io);
            defer guard.deinit(io);
            break :joined guard.value().joining.pop() orelse return;
        };
        if (w.watcher.add(io, root, scope)) |_| {} else |err| switch (err) {
            error.OutOfMemory, error.Canceled => |halt| return halt,
            error.PathAlreadyWatched => {},
            else => log.warn("{s} is not watched for new files: {t}", .{ root, err }),
        }
        // A file made since its walk, before the system watched it, is found by another.
        var guard = try w.held.acquire(io);
        defer guard.deinit(io);
        guard.value().rescan = true;
    }
}

/// The `.zig` files whose stamps moved since the last question for changes, and those new since,
/// in `a`; each is held as it is now. A file gone is let go, and one that cannot be looked at now
/// waits for a question at which it can. None for any other request.
pub fn answer(w: *Watch, io: std.Io, a: std.mem.Allocator, request: Request) !Answer {
    var guard = try w.held.acquire(io);
    defer guard.deinit(io);
    const held = guard.value();
    const from = switch (request) {
        .changes => |directory_path| directory_path,
        .present => return .{ .changed = &.{} },
        .drain => |path| {
            try held.drain(w.gpa, io, path);
            return .{ .changed = &.{} };
        },
    };
    if (held.rescan or held.unheard) {
        held.rescan = false;
        for (held.roots.items) |root| held.walk(w.gpa, io, root.real, false) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |halt| return halt,
            else => log.warn("{s} was not looked at for new files: {t}", .{ root.given, err }),
        };
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = if (from.len == 0) from else resolved(io, from, &buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => from, // Not there now: a directory of a tree watched, or none to join.
    };
    const joins = from.len != 0 and held.rootOf(real) == null;
    if (joins) held.join(w.gpa, io, from, real) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |halt| return halt,
        else => log.warn("{s} is not watched: {t}", .{ from, err }),
    };
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < held.files.count()) {
        const path = held.files.keys()[i];
        const now: Stamp = if (input.stat(io, std.Io.Dir.cwd(), path)) |stat| .of(stat) else |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                held.files.swapRemoveAt(i);
                continue;
            },
            error.Canceled => return error.Canceled,
            else => {
                i += 1;
                continue;
            },
        };
        const stamp = &held.files.values()[i];
        i += 1;
        if (stamp.*) |was| if (std.meta.eql(was, now)) continue;
        stamp.* = now;
        try paths.append(a, try held.spelled(a, path));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    if (joins) return .{ .joined = paths.items };
    if (held.capped and !held.told) {
        held.told = true;
        return .{ .capped = paths.items };
    }
    return .{ .changed = paths.items };
}

/// Whether `path` is below the directory `root`.
fn within(root: []const u8, path: []const u8) bool {
    const top = std.mem.trimEnd(u8, root, "/");
    return std.mem.startsWith(u8, path, top) and path.len > top.len and path[top.len] == '/';
}

/// Whether `path`, under `root` where it starts with it, is in a directory the watcher leaves out
/// (`ignored`).
fn skipped(root: []const u8, path: []const u8) bool {
    const below = if (std.mem.startsWith(u8, path, root)) path[root.len..] else path;
    var parts = std.mem.tokenizeScalar(u8, below, '/');
    while (parts.next()) |part| if (isIgnored(part)) return true;
    return false;
}

/// The request as the socket carries it: its name, and a path where it has one, on one line.
fn writeRequest(writer: *std.Io.Writer, request: Request) !void {
    switch (request) {
        .present => try writer.print("{t}\n", .{request}),
        .changes, .drain => |path| try writer.print("{t} {s}\n", .{ request, path }),
    }
}

/// The request `writeRequest` wrote; null for text no hook writes.
fn readRequest(line: []const u8) ?Request {
    const text = std.mem.trimEnd(u8, line, "\n");
    if (std.mem.eql(u8, text, "present")) return .present;
    const word_end = std.mem.findScalar(u8, text, ' ') orelse return null;
    const path = text[word_end + 1 ..];
    if (std.mem.findScalar(u8, path, '\n') != null) return null;
    if (std.mem.eql(u8, text[0..word_end], "changes")) return if (path.len == 0 or std.Io.Dir.path.isAbsolute(path)) .{ .changes = path } else null;
    if (std.mem.eql(u8, text[0..word_end], "drain")) return if (std.Io.Dir.path.isAbsolute(path)) .{ .drain = path } else null;
    return null;
}

/// The answer as the socket carries it: `changed`, `capped` or `joined` on the first line, then
/// one path a line.
pub fn write(writer: *std.Io.Writer, reply: Answer) !void {
    try writer.print("{t}\n", .{reply});
    switch (reply) {
        .changed, .capped, .joined => |paths| for (paths) |path| try writer.print("{s}\n", .{path}),
    }
}

/// The answer `write` wrote, its paths in `a`; null for text no watcher writes.
pub fn read(a: std.mem.Allocator, text: []const u8) !?Answer {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const kind = std.meta.stringToEnum(std.meta.Tag(Answer), lines.first()) orelse return null;
    var paths: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!std.Io.Dir.path.isAbsolute(line)) return null;
        try paths.append(a, line);
    }
    return switch (kind) {
        .changed => .{ .changed = paths.items },
        .capped => .{ .capped = paths.items },
        .joined => .{ .joined = paths.items },
    };
}

/// The longest answer a hook reads: past it the watcher is not one.
pub const max_answer: usize = 4 << 20;

/// Asks the session's watcher at `path`; null when none answers there, and `error.Canceled` when
/// the asking is canceled.
pub fn ask(io: std.Io, a: std.mem.Allocator, path: []const u8, request: Request) !?Answer {
    const address = try std.Io.net.UnixAddress.init(path);
    var stream = address.connect(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
    defer stream.close(io);
    var out_buffer: [512]u8 = undefined;
    var out = stream.writer(io, &out_buffer);
    const end: aegis.io.WriteEnd = .fromStream(&out);
    writeRequest(end.writer(), request) catch |err| return end.settle(err);
    end.writer().flush() catch |err| return end.settle(err);
    try stream.shutdown(io, .send);
    var in_buffer: [4096]u8 = undefined;
    var in = input.socket(io, stream, &in_buffer);
    const text = input.watcher(&in.interface, a, max_answer) catch |err| switch (err) {
        error.ReadFailed => |e| return aegis.io.ReadEnd.fromStream(&in).settle(e),
        else => |e| return e,
    };
    return read(a, text) catch null;
}

/// The watcher's life: takes the lock beside the socket at `path` (or leaves, where another
/// watcher has it), watches `root`, answers each question, and ends when the process `claude`
/// does, or with `error.Canceled` once it is canceled. The socket's directory is made where it is
/// missing, and only its user enters it.
pub fn serve(gpa: std.mem.Allocator, io: std.Io, path: []const u8, root: []const u8, claude: Pid) !void {
    if (comptime !supported) return error.Unsupported;
    const address = try std.Io.net.UnixAddress.init(path);
    try own(io, std.Io.Dir.path.dirname(path) orelse return error.FileNotFound);
    var lock_buffer: [max_path + lock_suffix.len]u8 = undefined;
    const lock_path = try std.mem.print(&lock_buffer, "{s}" ++ lock_suffix, .{path});
    const lock = std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => return, // The session has its watcher.
        else => |e| return e,
    };
    defer lock.close(io);
    defer leave(io, path, lock_path);
    // A watcher that was killed left its socket.
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var w: Watch = try .init(gpa, io, root, .auto);
    defer w.deinit(io);
    var state: aegis.Atomic(Polling) = .init(.running);
    var polling = try io.concurrent(keepPolling, .{ &w, io, &state });
    defer {
        state.store(.stopped, .release);
        polling.await(io);
    }
    var watching = try io.concurrent(untilGone, .{ io, claude, path, lock_path });
    defer watching.cancel(io);
    while (true) {
        var stream = server.accept(io) catch |err| switch (err) {
            error.SocketNotListening => return,
            error.Canceled => |e| return e,
            else => |e| {
                log.warn("a hook's connection was not taken: {t}", .{e});
                continue;
            },
        };
        defer stream.close(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        respond(&w, io, arena.allocator(), stream) catch |err| switch (err) {
            error.Canceled => |e| return e,
            // The hook has no answer, which it tells its session.
            else => |e| log.warn("a hook's question was not answered: {t}", .{e}),
        };
    }
}

const lock_suffix = ".lock";

/// Makes the directory at `path` where it is missing, and its user's alone: another user's fails.
fn own(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o700));
}

/// Takes the watcher's files away, the lock's last. A cancel waits until both are.
fn leave(io: std.Io, path: []const u8, lock_path: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    for ([_][]const u8{ path, lock_path }) |each| std.Io.Dir.cwd().deleteFile(io, each) catch |err| switch (err) {
        // The watcher ended before it made it.
        error.FileNotFound => {},
        else => |e| log.warn("{s} is left for the next watcher: {t}", .{ each, e }),
    };
}

/// Answers the question on `stream`; one no hook writes is left without an answer.
fn respond(w: *Watch, io: std.Io, a: std.mem.Allocator, stream: std.Io.net.Stream) !void {
    var in_buffer: [512]u8 = undefined;
    var in = input.socket(io, stream, &in_buffer);
    const asked = input.watcher(&in.interface, a, max_request) catch |err| switch (err) {
        error.ReadFailed => |e| return aegis.io.ReadEnd.fromStream(&in).settle(e),
        else => |e| return e,
    };
    const request = readRequest(asked) orelse return;
    const reply = try w.answer(io, a, request);
    var out_buffer: [4096]u8 = undefined;
    var out = stream.writer(io, &out_buffer);
    const end: aegis.io.WriteEnd = .fromStream(&out);
    write(end.writer(), reply) catch |err| return end.settle(err);
    end.writer().flush() catch |err| return end.settle(err);
}

/// Ends the watcher's process once the claude process has ended, its files taken away first:
/// nothing is left to answer.
fn untilGone(io: std.Io, claude: Pid, path: []const u8, lock_path: []const u8) void {
    while (alive(claude)) io.sleep(look.toIoDuration(), .awake) catch |err| switch (err) {
        // The watcher ends first, and takes its files away itself.
        error.Canceled => return io.recancel(),
    };
    leave(io, path, lock_path);
    std.process.exit(0);
}

test "a socket path names the claude process, in a directory of the user's own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [max_path]u8 = undefined;
    if (supported) {
        try std.testing.expectEqualStrings("/run/user/7/comlink/42.sock", socketPath(&buffer, try directory(a, "/run/user/7", "/home/u"), 42).?);
        try std.testing.expectEqualStrings("/home/u/.cache/comlink/42.sock", socketPath(&buffer, try directory(a, null, "/home/u"), 42).?);
        try std.testing.expectEqualStrings("/home/u/.cache/comlink/42.sock", socketPath(&buffer, try directory(a, "run", "/home/u"), 42).?);
    }
    // None shared with others stands in for it.
    try std.testing.expectEqual(@as(?[]const u8, null), socketPath(&buffer, try directory(a, null, ""), 42));
    try std.testing.expectEqual(@as(?[]const u8, null), socketPath(&buffer, "/" ++ @as([max_path]u8, @splat('d')), 42));
}

test "an answer reads back as written, and text no watcher writes reads as none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    try write(&out.writer, .{ .changed = &.{ "/w/a.zig", "/w/b.zig" } });
    const back = (try read(a, out.written())).?;
    try std.testing.expectEqual(@as(usize, 2), back.changed.len);
    try std.testing.expectEqualStrings("/w/b.zig", back.changed[1]);
    try std.testing.expectEqual(@as(usize, 0), (try read(a, "capped\n")).?.capped.len);
    try std.testing.expectEqualStrings("/w/c.zig", (try read(a, "capped\n/w/c.zig\n")).?.capped[0]);
    try std.testing.expectEqual(@as(?Answer, null), try read(a, "changed\nrelative.zig\n"));
    try std.testing.expectEqual(@as(?Answer, null), try read(a, "HTTP/1.1 200 OK\n"));
}

test "a request reads back as written, and text no hook writes reads as none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Request{ .present, .{ .changes = "" }, .{ .changes = "/w/a dir" }, .{ .drain = "/w/a file.zig" } }) |request| {
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try writeRequest(&out.writer, request);
        try std.testing.expectEqualDeep(@as(?Request, request), readRequest(out.written()));
    }
    for ([_][]const u8{ "", "changes", "changes w\n", "drain", "drain \n", "drain a.zig\n", "drain /w/a.zig\n/w/b.zig\n", "GET / HTTP/1.1\n" }) |text| {
        try std.testing.expectEqual(@as(?Request, null), readRequest(text));
    }
}

test "a process that runs is alive, and one that ended is not" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var claude = try standIn(std.testing.allocator, io);
    const pid = claude.processId().?;
    {
        defer claude.deinit(io);
        try std.testing.expect(alive(pid));
    }
    try std.testing.expect(!alive(pid));
}

test "a question names the .zig files a command changed, at once, and a drain takes the one it names" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, ".zig-cache");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "const y = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/c.zig", .data = "cached" });
    var w: Watch = try .init(gpa, io, root, .auto);
    defer w.deinit(io);
    try std.testing.expectEqual(@as(usize, 2), w.held.aegis_data.files.count());
    // Nothing changed: nothing, with no event waited for.
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .changes = root })).changed.len);
    // A change to a file held is named at the next question, whatever the system's events.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const x = 22;\n" });
    const first = (try w.answer(io, a, .{ .changes = root })).changed;
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expect(std.mem.endsWith(u8, first[0], "/src/a.zig"));
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .changes = root })).changed.len);
    // A drain takes what an Edit changed, a file held or a new one, and no more: a command's
    // change made meanwhile is named, and so is a tree past the cap.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const x = 333;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "const y = 22;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/new.zig", .data = "const z = 1;\n" });
    w.held.aegis_data.capped = true;
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .drain = try a.print("{s}/src/b.zig", .{root}) })).changed.len);
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .drain = try a.print("{s}/src/new.zig", .{root}) })).changed.len);
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .present)).changed.len);
    const left = (try w.answer(io, a, .{ .changes = root })).capped;
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expect(std.mem.endsWith(u8, left[0], "/src/a.zig"));
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .changes = root })).changed.len);
    try tmp.dir.deleteFile(io, "src/new.zig");
    // A file removed is let go.
    try tmp.dir.deleteFile(io, "src/b.zig");
    try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .changes = root })).changed.len);
    try std.testing.expectEqual(@as(usize, 1), w.held.aegis_data.files.count());
}

test "a new .zig file is named though the poll that would tell of it has failed" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const fio = try @import("shakedown").FaultIo.init(gpa, io, .{});
    defer fio.deinit();
    var w: Watch = try .init(try fio.allocator(gpa), io, root, .poll);
    defer w.deinit(io);
    // A call to the file system that fails is an event of lookout's: a poll goes on past it, and ends
    // where its memory is refused.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .alloc, .n = 1 } }, .fault = .{ .fail = error.OutOfMemory }, .times = 0 }});
    const state: aegis.Atomic(Polling) = .init(.running);
    w.keepPolling(io, &state);
    try fio.setPlan(&.{});
    for ([_][]const u8{ "a.zig", "b.zig" }) |new| {
        try tmp.dir.writeFile(io, .{ .sub_path = new, .data = "const x = 1;\n" });
        const named = (try w.answer(io, a, .{ .changes = root })).changed;
        try std.testing.expectEqual(@as(usize, 1), named.len);
        try std.testing.expect(std.mem.endsWith(u8, named[0], new));
    }
}

test "a watch canceled as it looks at a file is told so, and the file is not held as one that changed" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const x = 1;\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const fio = try @import("shakedown").FaultIo.init(gpa, io, .{});
    defer fio.deinit();
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .cancel }});
    var held: Held = .{ .names = .init(gpa) };
    defer held.deinit(gpa);
    try std.testing.expectError(error.Canceled, held.walk(gpa, fio.io(), root, true));
    try std.testing.expectEqual(@as(usize, 0), held.files.count());
}

test "a watcher canceled while it waits for a hook's question is told so" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // From the working directory, as the whole path is too long for a socket.
    const address = try std.Io.net.UnixAddress.init(try a.print(".zig-cache/tmp/{s}/w.sock", .{&tmp.sub_path}));
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var hook = try address.connect(io);
    defer hook.close(io);
    var stream = try server.accept(io);
    defer stream.close(io);
    var w: Watch = try .init(gpa, io, try tmp.dir.realPathFileAlloc(io, ".", a), .poll);
    defer w.deinit(io);
    var answering = try io.concurrent(respond, .{ &w, io, a, stream });
    try std.testing.expectError(error.Canceled, answering.cancel(io));
}

test "a tree reached through a link is held once, and named as the session spells it" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "real/src");
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/src/a.zig", .data = "const x = 1;\n" });
    const link = try std.Io.Dir.path.join(a, &.{ top, "link" });
    var w: Watch = try .init(gpa, io, link, .poll);
    defer w.deinit(io);
    var state: aegis.Atomic(Polling) = .init(.running);
    var polling = try io.concurrent(poll, .{ &w, io, &state });
    defer {
        state.store(.stopped, .release);
        polling.await(io) catch {};
    }
    // An edit drained under either spelling, and told of by the watch since: named by nothing.
    for ([_][]const u8{ "link", "real" }, [_][]const u8{ "const x = 22;\n", "const x = 333;\n" }) |spelling, text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "real/src/a.zig", .data = text });
        _ = try w.answer(io, a, .{ .drain = try std.Io.Dir.path.join(a, &.{ top, spelling, "src/a.zig" }) });
        try std.testing.expectEqual(@as(usize, 0), (try w.answer(io, a, .{ .changes = link })).changed.len);
    }
    // A new file: the watch names it by its real path, the answer as the session does, once.
    try tmp.dir.writeFile(io, .{ .sub_path = "real/src/n.zig", .data = "const n = 1;\n" });
    var named: []const []const u8 = &.{};
    for (0..200) |_| {
        named = (try w.answer(io, a, .{ .changes = link })).changed;
        if (named.len != 0) break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), named.len);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ link, "src/n.zig" }), named[0]);
    // The directory asked from by its real path is the one watched already.
    try std.testing.expect(try w.answer(io, a, .{ .changes = try std.Io.Dir.path.join(a, &.{ top, "real" }) }) == .changed);
    try std.testing.expectEqual(@as(usize, 2), w.held.aegis_data.files.count());
}

test "a linked .zig file is held as the file it is, and a linked directory is not entered" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "tree" });
    try tmp.dir.createDirPath(io, "tree");
    try tmp.dir.createDirPath(io, "aside");
    try tmp.dir.writeFile(io, .{ .sub_path = "aside/a.zig", .data = "const x = 1;\n" });
    try tmp.dir.symLink(io, "../aside/a.zig", "tree/a.zig", .{});
    try tmp.dir.symLink(io, "../aside", "tree/aside", .{ .is_directory = true });
    try tmp.dir.symLink(io, "nothing.zig", "tree/none.zig", .{});
    var w: Watch = try .init(gpa, io, root, .poll);
    defer w.deinit(io);
    try std.testing.expectEqual(@as(usize, 1), w.held.aegis_data.files.count());
    try tmp.dir.writeFile(io, .{ .sub_path = "aside/a.zig", .data = "const x = 22;\n" });
    const changed = (try w.answer(io, a, .{ .changes = root })).changed;
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ root, "a.zig" }), changed[0]);
}

test "a directory a question comes from is watched from then on, new files in it too" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var top_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const top = top_buffer[0..try tmp.dir.realPath(io, &top_buffer)];
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "one/a.zig", .data = "const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two/src/b.zig", .data = "const y = 1;\n" });
    var w: Watch = try .init(gpa, io, try a.print("{s}/one", .{top}), .poll);
    defer w.deinit(io);
    var state: aegis.Atomic(Polling) = .init(.running);
    var polling = try io.concurrent(poll, .{ &w, io, &state });
    defer {
        state.store(.stopped, .release);
        polling.await(io) catch {};
    }
    // The first question there says so, and still names what changed in the others.
    const two = try a.print("{s}/two", .{top});
    try tmp.dir.writeFile(io, .{ .sub_path = "one/a.zig", .data = "const x = 22;\n" });
    const first = (try w.answer(io, a, .{ .changes = two })).joined;
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expect(std.mem.endsWith(u8, first[0], "/one/a.zig"));
    // The next names what changed there since, asked from below it as well.
    try tmp.dir.writeFile(io, .{ .sub_path = "two/src/b.zig", .data = "const y = 22;\n" });
    const second = (try w.answer(io, a, .{ .changes = try a.print("{s}/src", .{two}) })).changed;
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(std.mem.endsWith(u8, second[0], "/two/src/b.zig"));
    try tmp.dir.writeFile(io, .{ .sub_path = "two/src/n.zig", .data = "const n = 1;\n" });
    var named: []const []const u8 = &.{};
    for (0..200) |_| {
        named = (try w.answer(io, a, .{ .changes = two })).changed;
        if (named.len != 0) break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), named.len);
    try std.testing.expect(std.mem.endsWith(u8, named[0], "/two/src/n.zig"));
}

test "a directory that cannot be read, from the start or since, leaves the rest of the tree watched" {
    if (!supported) return error.SkipZigTest;
    // The system's superuser reads every directory.
    if (std.posix.system.geteuid() == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDirPath(io, "shut");
    try tmp.dir.createDirPath(io, "later");
    try tmp.dir.writeFile(io, .{ .sub_path = "later/b.zig", .data = "const y = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const x = 1;\n" });
    try tmp.dir.setFilePermissions(io, "shut", .fromMode(0), .{});
    defer tmp.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{}) catch {};
    var w: Watch = try .init(gpa, io, root, .poll);
    defer w.deinit(io);
    try std.testing.expectEqual(@as(usize, 2), w.held.aegis_data.files.count());
    try tmp.dir.setFilePermissions(io, "later", .fromMode(0), .{});
    defer tmp.dir.setFilePermissions(io, "later", .fromMode(0o755), .{}) catch {};
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const x = 22;\n" });
    const changed = (try w.answer(io, a, .{ .changes = root })).changed;
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expect(std.mem.endsWith(u8, changed[0], "/a.zig"));
}

test "a new .zig file is named once the watch tells of it, and one in an ignored directory is not" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "zig-out");
    // lookout's poll backend, which scans: no system's events to wait for.
    var w: Watch = try .init(gpa, io, root, .poll);
    defer w.deinit(io);
    var state: aegis.Atomic(Polling) = .init(.running);
    var polling = try io.concurrent(poll, .{ &w, io, &state });
    defer {
        state.store(.stopped, .release);
        polling.await(io) catch {};
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-out/c.zig", .data = "out" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not zig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/n.zig", .data = "const n = 1;\n" });
    var named: []const []const u8 = &.{};
    for (0..200) |_| {
        named = (try w.answer(io, a, .{ .changes = root })).changed;
        if (named.len != 0) break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), named.len);
    try std.testing.expect(std.mem.endsWith(u8, named[0], "/src/n.zig"));
}
