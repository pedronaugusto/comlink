//! Claude Code's hooks, which the plugin (`hooks/hooks.json`) runs as `comlink hook <event>`:
//! what a session in a Zig tree is told as it starts, and the parse and AstGen errors of the
//! `.zig` files a Bash command changed.
//!
//! Claude Code's language server integration opens only what its Edit and Write tools touch,
//! and reports their errors after each. A file a Bash command changes is never opened there, so
//! its errors waited for a compile. The session's watcher (`Watch`) finds those files by effect;
//! the Bash hook checks exactly them, as the server checks an opened file, and hands their
//! errors back in the form of the Edit diagnostics. A hook that cannot check says so in one
//! line, never nothing.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const strand = @import("strand");
const Workspace = @import("Workspace.zig");
const Server = @import("Server.zig");
const protocol = @import("protocol.zig");
const input = @import("input.zig");
const Watch = @import("Watch.zig");
const log = std.log.scoped(.hook);

/// The hooks the plugin runs.
pub const Event = enum {
    /// SessionStart: the guidance, in a Zig tree, and the session's watcher started.
    @"session-start",
    /// PostToolUse after Bash: the errors of the `.zig` files the command changed.
    bash,
    /// PostToolUse after Edit and Write: the watcher forgets what they changed of their file,
    /// which the language server checks.
    edit,

    fn name(event: Event) []const u8 {
        return switch (event) {
            .@"session-start" => "SessionStart",
            .bash, .edit => "PostToolUse",
        };
    }
};

/// What Claude Code tells a hook on standard input: the members comlink reads.
pub const Given = struct {
    cwd: []const u8 = "",
    tool_input: struct {
        /// The file an Edit or a Write changed, absolute.
        file_path: []const u8 = "",
    } = .{},
};

/// The most a hook reads of its input: an Edit's holds the text before, its replacement and what
/// became of it, for a file as large as `max_file`, each escaped.
pub const max_given: usize = 8 * max_file;

/// What a session in a Zig tree is told as it starts.
pub const guidance =
    \\comlink, the Zig language server, is on for this session:
    \\- The LSP tool is deferred: load it once with ToolSearch "select:LSP", then use it before grep for Zig names: goToDefinition, findReferences (the whole package, tests included), hover, documentSymbol, workspaceSymbol, incomingCalls.
    \\- Edit .zig files with the Edit and Write tools: their parse and AstGen errors (unused locals, shadows, undeclared names, syntax) arrive by themselves as a <new-diagnostics> block marked "(zig)" on your next tool result. Fix them before compiling.
    \\- A Bash command that changes .zig files (sed, perl, a script, git) is checked too: comlink reports the errors of exactly the files it changed, the same way.
;

/// The most files one Bash command's check reads; the rest are counted.
pub const max_checked = 64;

/// The largest file checked.
pub const max_file: u64 = 16 << 20;

/// Whether `dir` is in a Zig tree: it or a directory above it holds `build.zig`, or one of its
/// directories, or theirs, does (a session started above its packages' clones).
pub fn isZigTree(io: std.Io, dir: []const u8) std.Io.Cancelable!bool {
    var at: ?[]const u8 = dir;
    while (at) |each| : (at = std.Io.Dir.path.dirname(each)) {
        if (try holdsBuild(io, each)) return true;
    }
    return below(io, dir, 2);
}

fn holdsBuild(io: std.Io, dir: []const u8) std.Io.Cancelable!bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&buffer, "{s}/build.zig", .{dir}) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    return true;
}

/// The most directories `below` looks at, each level.
const max_listed = 512;

/// Whether a directory in `dir`, or in one of its, holds `build.zig`. What cannot be looked at
/// holds none.
fn below(io: std.Io, dir: []const u8, depth: u8) std.Io.Cancelable!bool {
    if (depth == 0) return false;
    var opened = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    defer opened.close(io);
    var entries = opened.iterate();
    var listed: usize = 0;
    while (entries.next(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    }) |entry| {
        if (entry.name[0] == '.' or listed == max_listed) continue;
        const kind: std.Io.File.Kind = input.kindOf(io, opened, entry.name, entry.kind) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => .unknown,
        };
        if (kind != .directory) continue;
        listed += 1;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const joined: ?[]const u8 = std.mem.print(&buffer, "{s}/{s}", .{ dir, entry.name }) catch |err| switch (err) {
            // Past the system's longest path, which nothing opens.
            error.NoSpaceLeft => null,
        };
        const path = joined orelse continue;
        if (try holdsBuild(io, path) or try below(io, path, depth - 1)) return true;
    }
    return false;
}

/// One changed file's errors.
pub const Checked = struct {
    path: []const u8,
    diagnostics: []const protocol.Diagnostic,
    /// Why the file could not be checked (`check`'s error), where it could not.
    unchecked: ?[]const u8 = null,
};

/// The parse and AstGen errors of the `.zig` file at `path`, as the server reports an opened
/// file's; none for a file that is gone. Fails for one that cannot be read or taken: past
/// `max_file`, or past glint's limits.
pub fn check(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, path: []const u8) ![]const protocol.Diagnostic {
    const bytes = input.file(io, path, a, .fromRaw(max_file)) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => return &.{},
        else => return err,
    };
    var parse: Workspace.Parse = try .initWithLowering(gpa, bytes, .{}, true, .zig);
    defer parse.deinit();
    const found = try Server.diagnose(a, &parse, path, path, .@"utf-8");
    // `diagnose` writes into `a`, but its messages may point into the parse's own memory.
    const kept = try a.alloc(protocol.Diagnostic, found.len);
    for (kept, found) |*each, one| each.* = .{ .range = one.range, .message = try a.dupe(u8, one.message) };
    return kept;
}

/// The errors as Claude Code writes the Edit diagnostics: each file by its path from `root`,
/// each error at its line and column counted from 1; then each file that could not be checked, and
/// how many more there were. Empty where there are none.
pub fn report(a: std.mem.Allocator, root: []const u8, checked: []const Checked, unchecked: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    var any = false;
    for (checked) |file| {
        if (file.diagnostics.len == 0) continue;
        if (!any) try w.writeAll("<new-diagnostics>The following new diagnostic issues were detected in .zig files this Bash command changed (comlink):\n");
        any = true;
        try w.print("\n{s}:\n", .{shownPath(root, file.path)});
        for (file.diagnostics) |one| try w.print("  ✘ [Line {d}:{d}] {s} (zig)\n", .{ one.range.start.line + 1, one.range.start.character + 1, one.message });
    }
    for (checked) |file| if (file.unchecked) |why| {
        if (!any) try w.writeAll("<new-diagnostics>");
        any = true;
        try w.print("comlink could not check {s}: {s}.\n", .{ shownPath(root, file.path), why });
    };
    if (unchecked != 0) {
        if (!any) try w.writeAll("<new-diagnostics>");
        try w.print("comlink checked {d} of the .zig files this command changed; {d} more were not checked.\n", .{ max_checked, unchecked });
        any = true;
    }
    if (any) try w.writeAll("</new-diagnostics>");
    return out.written();
}

/// `path` from `root`, where it is below it.
fn shownPath(root: []const u8, path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, root) and path.len > root.len and path[root.len] == '/') path[root.len + 1 ..] else path;
}

/// What a hook writes on standard output, as Claude Code reads it.
pub const Output = struct {
    hookSpecificOutput: struct { hookEventName: []const u8, additionalContext: []const u8 },
};

/// The hook's standard output: `context` handed to the session, or nothing for none.
pub fn write(writer: *std.Io.Writer, event: Event, context: []const u8) !void {
    if (context.len == 0) return;
    try strand.json.write(writer, Output{ .hookSpecificOutput = .{ .hookEventName = event.name(), .additionalContext = context } }, .{});
    try writer.writeByte('\n');
}

/// What the session is told where a hook's input could not be read, `why` an error's name.
pub fn unread(a: std.mem.Allocator, why: []const u8) std.mem.Allocator.Error![]const u8 {
    return a.print("comlink: what this hook was given could not be read ({s}), so it checked nothing.", .{why});
}

/// What the session learns from the hook `event`, given `given` (its standard input) and the
/// claude process it runs under, if known. The session's watcher is asked at its socket in the
/// directory `sockets` (`Watch.directory`), and `start` starts it.
pub fn run(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, event: Event, given_text: []const u8, claude: ?Watch.Pid, sockets: ?[]const u8, start: Start) ![]const u8 {
    const given = protocol.read(Given, a, given_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return unread(a, @errorName(err)),
    };
    const root = if (given.cwd.len != 0 and std.Io.Dir.path.isAbsolute(given.cwd)) given.cwd else return "";
    const zig = event != .edit and try isZigTree(io, root);
    if (!Watch.supported) {
        return if (event == .@"session-start" and zig) try a.print("{s}\n- On this system comlink does not check Bash edits: only Edit and Write are checked.", .{guidance}) else "";
    }
    const pid = claude orelse return switch (event) {
        .@"session-start" => if (zig) try a.print("{s}\n- comlink was not told the session's process (CLAUDE_PID), so Bash edits are not checked.", .{guidance}) else "",
        .bash => if (zig) "comlink: this hook was not told the session's process (CLAUDE_PID), so this command's .zig edits were not checked." else "",
        .edit => "",
    };
    var path_buffer: [Watch.max_path]u8 = undefined;
    const path = Watch.socketPath(&path_buffer, sockets, pid) orelse return switch (event) {
        .@"session-start" => if (zig) try a.print("{s}\n- comlink found no directory of the user's own for its watcher's socket (in XDG_RUNTIME_DIR or HOME, short enough for a socket), so Bash edits are not checked.", .{guidance}) else "",
        .bash => if (zig) "comlink: no directory of the user's own holds the watcher's socket (in XDG_RUNTIME_DIR or HOME, short enough for a socket), so this command's .zig edits were not checked." else "",
        .edit => "",
    };
    switch (event) {
        .@"session-start" => {
            if (!zig) return "";
            if (try Watch.ask(io, a, path, .present) == null) try start.run(gpa, io, pid, root);
            return guidance;
        },
        .edit => {
            const edited = given.tool_input.file_path;
            // A request is one line.
            if (std.Io.Dir.path.isAbsolute(edited) and std.mem.findScalar(u8, edited, '\n') == null) _ = try Watch.ask(io, a, path, .{ .drain = edited });
            return "";
        },
        .bash => {
            // The session may have moved to a tree the watcher does not know yet. A request is one line.
            const from = if (zig and std.mem.findScalar(u8, root, '\n') == null) root else "";
            const answer = try Watch.ask(io, a, path, .{ .changes = from }) orelse {
                if (!zig) return "";
                try start.run(gpa, io, pid, root);
                return "comlink: the session's watcher was not running, so this command's .zig edits were not checked; it is started, and checks the commands after this one.";
            };
            const paths = switch (answer) {
                .changed, .capped, .joined => |paths| paths,
            };
            const taken = paths[0..@min(paths.len, max_checked)];
            const checked = try a.alloc(Checked, taken.len);
            // Each on its own: one that cannot be checked is said, and the others are checked.
            for (checked, taken) |*each, file| each.* = if (check(gpa, io, a, file)) |found| .{ .path = file, .diagnostics = found } else |err| switch (err) {
                error.OutOfMemory, error.Canceled => |halt| return halt,
                else => .{ .path = file, .diagnostics = &.{}, .unchecked = @errorName(err) },
            };
            const found = try report(a, root, checked, paths.len - taken.len);
            const gap = if (found.len == 0) "" else "\n";
            return switch (answer) {
                .changed => found,
                .capped => try a.print("{s}{s}comlink: this tree has more than {d} .zig files; the watcher holds the first {d} it found, and edits to the rest are not checked.", .{ found, gap, Watch.max_files, Watch.max_files }),
                .joined => try a.print("{s}{s}comlink: {s} was not watched yet, so this command's .zig edits there were not checked; it is now, and the commands after this one are checked.", .{ found, gap, root }),
            };
        },
    }
}

/// How a hook starts the session's watcher: `comlink watch` in the background, its own process
/// group, so the hook's end does not end it.
pub const Start = struct {
    /// The comlink program to run; null starts nothing (tests).
    program: ?[]const u8,

    pub fn run(start: Start, gpa: std.mem.Allocator, io: std.Io, claude: Watch.Pid, root: []const u8) !void {
        // On Windows, which has no watcher, a child let go of before it ended is ended.
        if (comptime !Watch.supported) return;
        const program = start.program orelse return;
        var pid_text: [16]u8 = undefined;
        const argv = [_][]const u8{ program, "watch", "--claude", try std.mem.print((&pid_text), "{d}", .{claude}), "--root", root };
        var watcher = try conduit.Child.spawn(gpa, io, .{
            .argv = &argv,
            .cwd = root,
            .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .ignore, .stderr = .ignore } },
            .detach = true,
        });
        // Lets go of it: it runs on, and the system reaps it once this hook has ended.
        watcher.deinit(io);
    }
};

/// A test's tree under /tmp: the test runner's temporary directories are inside the package,
/// whose build.zig would make every one of them a Zig tree.
const Outside = struct {
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init(io: std.Io) !Outside {
        var random: [8]u8 = undefined;
        io.random(&random);
        var name: [64]u8 = undefined;
        const made = try std.mem.print(&name, "/tmp/comlink-test-{x}", .{&random});
        try std.Io.Dir.cwd().createDirPath(io, made);
        var tree: Outside = .{ .buffer = undefined, .len = 0 };
        var dir = try std.Io.Dir.cwd().openDir(io, made, .{});
        defer dir.close(io);
        tree.len = try dir.realPath(io, &tree.buffer);
        return tree;
    }

    fn where(tree: *const Outside) []const u8 {
        return tree.buffer[0..tree.len];
    }

    /// The tree's directory, the caller's to close.
    fn open(tree: *const Outside, io: std.Io) !std.Io.Dir {
        return std.Io.Dir.cwd().openDir(io, tree.where(), .{});
    }

    fn deinit(tree: *Outside, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, tree.where()) catch |err| log.warn("{s} is left: {t}", .{ tree.where(), err });
    }
};

test "a Zig tree is a directory with build.zig, one below such a directory, or one above it" {
    const io = std.testing.io;
    var tmp: Outside = try .init(io);
    defer tmp.deinit(io);
    const root = tmp.where();
    var dir = try tmp.open(io);
    defer dir.close(io);
    var paths: [3][std.Io.Dir.max_path_bytes]u8 = undefined;
    try dir.createDirPath(io, "clones/pkg/src");
    try dir.createDirPath(io, "docs");
    const docs = try std.mem.print((&paths[0]), "{s}/docs", .{root});
    try std.testing.expect(!try isZigTree(io, docs));
    try dir.writeFile(io, .{ .sub_path = "clones/pkg/build.zig", .data = "" });
    const src = try std.mem.print((&paths[1]), "{s}/clones/pkg/src", .{root});
    try std.testing.expect(try isZigTree(io, src));
    try std.testing.expect(try isZigTree(io, root));
    const clones = try std.mem.print((&paths[2]), "{s}/clones", .{root});
    try std.testing.expect(try isZigTree(io, clones));
}

/// Asks `isZigTree` on a task that is canceled, and has yet to end for it.
fn askedCanceled(io: std.Io, dir: []const u8) std.Io.Cancelable!bool {
    const past: aegis.units.Duration(.millisecond, u32) = .fromRaw(600_000);
    if (io.sleep(past.toIoDuration(), .awake)) |_| {} else |err| switch (err) {
        error.Canceled => io.recancel(),
    }
    return isZigTree(io, dir);
}

test "a cancel ends the search for a Zig tree, and is no answer to it" {
    const io = std.testing.io;
    var tmp: Outside = try .init(io);
    defer tmp.deinit(io);
    var asking = try io.concurrent(askedCanceled, .{ io, tmp.where() });
    try std.testing.expectError(error.Canceled, asking.cancel(io));
}

test "a changed file's errors are its parse's, or else its AstGen's, as the server reports them" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "unused.zig", .data = "fn f() void {\n    const x = 1;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.zig", .data = "fn f() void {\n    return\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "fine.zig", .data = "pub fn f() u8 {\n    return 1;\n}\n" });
    const unused = try check(std.testing.allocator, io, a, try a.print("{s}/unused.zig", .{root}));
    try std.testing.expectEqual(@as(usize, 1), unused.len);
    try std.testing.expectEqualStrings("unused local constant", unused[0].message);
    try std.testing.expectEqual(@as(u32, 1), unused[0].range.start.line);
    try std.testing.expectEqual(@as(usize, 1), (try check(std.testing.allocator, io, a, try a.print("{s}/broken.zig", .{root}))).len);
    try std.testing.expectEqual(@as(usize, 0), (try check(std.testing.allocator, io, a, try a.print("{s}/fine.zig", .{root}))).len);
    try std.testing.expectEqual(@as(usize, 0), (try check(std.testing.allocator, io, a, try a.print("{s}/gone.zig", .{root}))).len);
}

test "the report reads as the Edit diagnostics do, each path from the session's root, and says what it left unchecked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one: protocol.Diagnostic = .{ .range = .{ .start = .{ .line = 8, .character = 10 }, .end = .{ .line = 8, .character = 16 } }, .message = "unused local constant" };
    try std.testing.expectEqualStrings("", try report(a, "/w", &.{.{ .path = "/w/src/fine.zig", .diagnostics = &.{} }}, 0));
    try std.testing.expectEqualStrings(
        "<new-diagnostics>The following new diagnostic issues were detected in .zig files this Bash command changed (comlink):\n" ++
            "\nsrc/main.zig:\n  ✘ [Line 9:11] unused local constant (zig)\n</new-diagnostics>",
        try report(a, "/w", &.{ .{ .path = "/w/src/fine.zig", .diagnostics = &.{} }, .{ .path = "/w/src/main.zig", .diagnostics = &.{one} } }, 0),
    );
    try std.testing.expectEqualStrings(
        "<new-diagnostics>comlink checked 64 of the .zig files this command changed; 3 more were not checked.\n</new-diagnostics>",
        try report(a, "/w", &.{}, 3),
    );
    try std.testing.expectEqualStrings(
        "<new-diagnostics>comlink could not check src/deep.zig: SourceTooComplex.\n</new-diagnostics>",
        try report(a, "/w", &.{.{ .path = "/w/src/deep.zig", .diagnostics = &.{}, .unchecked = "SourceTooComplex" }}, 0),
    );
}

test "a hook writes its context as Claude Code reads it, and nothing where it has none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try write(&out.writer, .bash, "");
    try std.testing.expectEqualStrings("", out.written());
    try write(&out.writer, .@"session-start", "line \"one\"\nline two");
    try std.testing.expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"additionalContext\":\"line \\\"one\\\"\\nline two\"}}\n", out.written());
}

test "a session in a Zig tree is told the guidance; one elsewhere, an Edit's drain, and a hook given no directory are told nothing" {
    if (!Watch.supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: Outside = try .init(io);
    defer tmp.deinit(io);
    const root = tmp.where();
    var dir = try tmp.open(io);
    defer dir.close(io);
    const none: Start = .{ .program = null };
    const given = try a.print("{{\"session_id\":\"s\",\"cwd\":\"{s}\",\"hook_event_name\":\"SessionStart\"}}", .{root});
    // No pid that runs a watcher: a pid of none is past any the system gives.
    const nobody: Watch.Pid = std.math.maxInt(i32);
    try std.testing.expectEqualStrings("", try run(std.testing.allocator, io, a, .@"session-start", given, nobody, root, none));
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try std.testing.expectEqualStrings(guidance, try run(std.testing.allocator, io, a, .@"session-start", given, nobody, root, none));
    try std.testing.expectEqualStrings("", try run(std.testing.allocator, io, a, .edit, given, nobody, root, none));
    try std.testing.expectEqualStrings("", try run(std.testing.allocator, io, a, .bash, "{}", nobody, root, none));
    // A Bash command with no watcher to ask says so, and starts one.
    try std.testing.expect(std.mem.startsWith(u8, try run(std.testing.allocator, io, a, .bash, given, nobody, root, none), "comlink: the session's watcher was not running"));
    // So does one with no directory for the watcher's socket.
    try std.testing.expect(std.mem.find(u8, try run(std.testing.allocator, io, a, .bash, given, nobody, null, none), "XDG_RUNTIME_DIR") != null);
    // One given what is no JSON says so.
    try std.testing.expect(std.mem.find(u8, try run(std.testing.allocator, io, a, .bash, "{", nobody, root, none), "could not be read") != null);
    // A hook not told the session's process says so.
    try std.testing.expect(std.mem.find(u8, try run(std.testing.allocator, io, a, .bash, given, null, root, none), "CLAUDE_PID") != null);
}

test "a session has one watcher: one started while the first is only starting leaves" {
    if (!Watch.supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp: Outside = try .init(io);
    defer tmp.deinit(io);
    var dir = try tmp.open(io);
    defer dir.close(io);
    var claude = try Watch.standIn(std.testing.allocator, io);
    defer claude.deinit(io);
    var path_buffer: [Watch.max_path]u8 = undefined;
    const path = Watch.socketPath(&path_buffer, tmp.where(), claude.processId().?).?;
    // The first has the lock, and no socket yet.
    var name_buffer: [64]u8 = undefined;
    const lock = try dir.createFile(io, try std.mem.print(&name_buffer, "{d}.sock.lock", .{claude.processId().?}), .{ .lock = .exclusive });
    defer lock.close(io);
    try Watch.serve(std.testing.allocator, io, path, tmp.where(), claude.processId().?);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
}

test "a Bash command's changed files come back with their errors, through the session's watcher" {
    if (!Watch.supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    // The test's temporary directory makes too long a socket path.
    var own: Outside = try .init(io);
    defer own.deinit(io);
    const sockets = own.where();
    // A `sleep` stands for the session's claude: the watcher serves while it runs.
    var claude = try Watch.standIn(std.testing.allocator, io);
    defer claude.deinit(io);
    const self = claude.processId().?;
    var path_buffer: [Watch.max_path]u8 = undefined;
    const path = Watch.socketPath(&path_buffer, sockets, self).?;
    // Held when the watcher starts, so a change to it is named at the next question.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "aside.zig", .data = "fn f() void {}\n" });
    var serving = try io.concurrent(Watch.serve, .{ gpa, io, path, root, self });
    defer serving.cancel(io) catch {};
    // Wait for the socket to answer.
    var waited: usize = 0;
    while (try Watch.ask(io, a, path, .present) == null) : (waited += 1) {
        if (waited == 200) return error.WatcherDidNotStart;
        try io.sleep(.fromMilliseconds(25), .awake);
    }
    const given = try a.print("{{\"cwd\":\"{s}\"}}", .{root});
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f() void {\n    const x = 1;\n}\n" });
    const told = try run(gpa, io, a, .bash, given, self, sockets, .{ .program = null });
    try std.testing.expect(std.mem.find(u8, told, "bad.zig:\n  ✘ [Line 2:11] unused local constant (zig)") != null);
    // Nothing changed since: no error to tell.
    try std.testing.expect(std.mem.find(u8, try run(gpa, io, a, .bash, given, self, sockets, .{ .program = null }), "✘") == null);
    // A file that cannot be taken is said, and keeps no other from being checked.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f() void {\n    const xyz = 1;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "aside.zig", .data = "const x = " ++ @as([300]u8, @splat('(')) ++ "1" ++ @as([300]u8, @splat(')')) ++ ";\n" });
    const both = try run(gpa, io, a, .bash, given, self, sockets, .{ .program = null });
    try std.testing.expect(std.mem.find(u8, both, "bad.zig:\n  ✘ [Line 2:11] unused local constant (zig)") != null);
    try std.testing.expect(std.mem.find(u8, both, "comlink could not check aside.zig: SourceTooComplex.") != null);
    // A session that moved to another tree is told its first command there was not checked, and
    // the ones after are.
    var moved: Outside = try .init(io);
    defer moved.deinit(io);
    var there = try moved.open(io);
    defer there.close(io);
    try there.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try there.writeFile(io, .{ .sub_path = "far.zig", .data = "fn f() void {}\n" });
    const from_there = try a.print("{{\"cwd\":\"{s}\"}}", .{moved.where()});
    try std.testing.expect(std.mem.find(u8, try run(gpa, io, a, .bash, from_there, self, sockets, .{ .program = null }), "was not watched yet") != null);
    try there.writeFile(io, .{ .sub_path = "far.zig", .data = "fn f() void {\n    const x = 1;\n}\n" });
    try std.testing.expect(std.mem.find(u8, try run(gpa, io, a, .bash, from_there, self, sockets, .{ .program = null }), "\nfar.zig:\n  ✘ [Line 2:11] unused local constant (zig)") != null);
    // An Edit's own file is the server's to check.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f() void {\n    const y = 22;\n}\n" });
    try std.testing.expectEqualStrings("", try run(gpa, io, a, .edit, try a.print("{{\"cwd\":\"{s}\",\"tool_input\":{{\"file_path\":\"{s}/bad.zig\"}}}}", .{ root, root }), self, sockets, .{ .program = null }));
    try std.testing.expect(std.mem.find(u8, try run(gpa, io, a, .bash, given, self, sockets, .{ .program = null }), "✘") == null);
    // However long what it became is: the hook's input carries it.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f() void {\n    const z = 333;\n}\n" });
    const long = try a.alloc(u8, 9 << 20);
    @memset(long, 'x');
    const edited = try std.mem.concat(a, u8, &.{ "{\"cwd\":\"", root, "\",\"tool_input\":{\"file_path\":\"", root, "/bad.zig\"},\"tool_response\":\"", long, "\"}" });
    try std.testing.expectEqualStrings("", try run(gpa, io, a, .edit, edited, self, sockets, .{ .program = null }));
    try std.testing.expect(std.mem.find(u8, try run(gpa, io, a, .bash, given, self, sockets, .{ .program = null }), "✘") == null);
}
