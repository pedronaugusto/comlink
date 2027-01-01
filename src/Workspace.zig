//! What the files say: each file comlink reads, its current generation (one text and everything
//! made from it, in a region of its own), and the imports between files. An edit makes a new
//! generation and frees the old one whole; nothing of a generation is freed piece by piece.
//! Queries (definition, references) build a `glint.Project` over the parses they reach: a view
//! made of lookups in the store, never a re-parse.
const std = @import("std");
const diff = @import("diff.zig");
const aegis = @import("aegis");
const glint = @import("glint");
const gantry = @import("gantry");
const outline = @import("outline.zig");
const Encoding = @import("position.zig").Encoding;
const Lines = @import("position.zig").Lines;
const Names = @import("Names.zig");
const words = @import("words.zig");
const seam = @import("input.zig");
const Style = @import("uri.zig").Style;
const host = @import("uri.zig").host;
const Workspace = @This();

pub const Name = Names.Name;
/// glint's parse of one file: tokens, tree and ZIR.
pub const Parse = @typeInfo(@FieldType(glint.Project.Source, "file")).pointer.child;

/// A file comlink knows of, read or not: its path, its current generation, and whether an editor
/// holds it open.
pub const File = struct {
    path: Name,
    /// The text read last and what was made from it; null before a read, or for a file that
    /// could not be read.
    current: ?GenerationId = null,
    /// The version the editor gave, while it holds the file open; null for a file read from disk.
    version: ?i32 = null,
    /// The module whose import table resolves this file's module names, if one reached it.
    module: ?u32 = null,
    /// What the disk said of the file when its text was read from there; null for a text an
    /// editor or a build gave, which the disk does not change.
    stamp: ?Stamp = null,
    /// The question that last looked at the file on disk (`Workspace.question`): each looks at a
    /// file once, so no text changes under it. Null: no question has.
    looked: ?u32 = null,
    /// What the disk said of an open document when its text was the disk's; null where it never was.
    disk: ?Stamp = null,
    /// Whether an open document's text is not the one its file on disk held when they were last
    /// compared: the disk does not change it, and no compiled type is read for it.
    edited: bool = false,
    /// The editor's text of an open document where the current generation is not made from it, on
    /// `gpa`: another program wrote the file since, or comlink cannot take the text. What its next
    /// edit is counted in.
    given: ?[]const u8 = null,
    /// Whether comlink cannot take the newest text an editor or a build gave the file (`lose`): it has
    /// none to answer from.
    lost: bool = false,
};

/// A moment on the calendar clock, which a file's times are of.
pub const Moment = aegis.units.Instant(.real, .nanosecond, i96);

/// A file on disk as a read found it: one whose stamp moved is read again.
pub const Stamp = struct {
    mtime: std.Io.Timestamp,
    /// When the file last changed in any way: what a copy that keeps `mtime` still moves.
    ctime: std.Io.Timestamp,
    size: u64,
    inode: std.Io.File.INode,

    /// No file's: a file held with it is read at the next question.
    const none: Stamp = .{ .mtime = .zero, .ctime = .zero, .size = std.math.maxInt(u64), .inode = 0 };

    pub fn of(stat: std.Io.File.Stat) Stamp {
        return .{ .mtime = stat.mtime, .ctime = stat.ctime, .size = stat.size, .inode = stat.inode };
    }

    /// When the file last changed, as either of its times has it.
    fn changed(stamp: Stamp) Moment {
        const written: Moment = .fromTimestamp(stamp.mtime, .exact);
        const moved: Moment = .fromTimestamp(stamp.ctime, .exact);
        return if (written.compare(moved) == .gt) written else moved;
    }

    /// Whether the file may have changed at `time` or later.
    fn since(stamp: Stamp, time: std.Io.Timestamp) bool {
        return stamp.changed().compare(.fromTimestamp(time, .exact)) != .lt;
    }
};

/// One text of a file and everything made from it, in `region`.
pub const Generation = struct {
    /// The generation's memory: its parse, its model and its tables.
    region: aegis.Region,
    /// The parse, held in the store until the generation ends.
    parse: *const Parse,
    /// Each `@import` the text spells, once per spelling, and the file it resolves to, resolved
    /// again when the build's modules change.
    imports: []Import,
    /// Each name the text spells (its identifiers), once: the runs of the reference index that
    /// hold this generation's spots.
    spelled: []const Name = &.{},
    /// The text's positions, once an answer was written with them (`linesOf`).
    lines: ?Lines = null,
};

/// An `@import` and where it leads: null for a spelling no file answers (`builtin`, a module the
/// build does not name).
pub const Import = struct { spelling: []const u8, target: ?FileId };

/// A place a name is spelled: a file, by its path, and the token.
pub const Spot = struct { path: Name, token: u32 };

/// A directory the session has open, and the compiled types of the package there.
pub const Folder = struct {
    /// Canonical, in `names`: a package below it may be used by the ones around it, up to here.
    root: []const u8,
    /// The binaries of the package's last compile (`compiling`), the caller's: a query about a file
    /// of the folder's reads its types from them first. Empty: the types are the ones the source
    /// writes.
    compiled: []const *const glint.Compiled = &.{},
    /// When the build that gave `compiled` began: it does not hold a file changed on disk since.
    /// Null where no build of the server's gave them.
    compiled_began: ?std.Io.Timestamp = null,
    /// The newest change on disk that kept a query from the compiled types: what a new build is for.
    behind: ?Moment = null,
    /// The files whose text on disk the compiled types do not hold: a save no completed build has
    /// compiled yet. A query whose project holds one, or a document with edits not saved
    /// (`File.edited`), reads no compiled type, as the compilation's lines and names are not that
    /// text's.
    stale: std.AutoHashMapUnmanaged(FileId, void) = .empty,
};

const Files = aegis.handle.SlotPool(File, File, .{ .generation = u32 });
const Spots = aegis.handle.RunPool(Spot, Spot);
const Generations = aegis.handle.SlotPool(Generation, Generation, .{ .generation = u32 });
pub const FileId = Files.Key;
pub const GenerationId = Generations.Key;

/// A module of the configured build: its root file and the module each import name reaches.
pub const Module = struct {
    root: ?Name,
    imports: []const Binding,
    pub const Binding = struct { name: []const u8, module: u32 };
};

/// The parse options every generation and every project shares: the store finds a held parse
/// only under the options it was read with.
pub const project_options: glint.Project.Options = .{};

/// The largest file read; past it a file is not read at all.
pub const max_file = project_options.limits.bytes;

gpa: std.mem.Allocator,
io: std.Io,
names_region: aegis.Region,
names: Names,
files: Files,
generations: Generations,
/// Each path's file.
paths: std.AutoHashMapUnmanaged(Name, FileId) = .empty,
/// Every parse a generation holds, found by its bytes when a project is made.
store: glint.Project.Store,
/// The reference index: one run of spots per name, each a place a current generation spells it.
spots: Spots,
runs: std.AutoHashMapUnmanaged(Name, Spots.Run) = .empty,
/// The question being answered, counted by `begin`.
question: u32 = 0,
/// The packages read whole for a question (`readPackage`), each by its directory, with that question.
whole: std.AutoHashMapUnmanaged(Name, u32) = .empty,
/// The file `error.PackageFileNotRead` is about.
missed: ?Name = null,
/// The file Zig's standard library starts at, `std`'s root.
std_root: ?Name = null,
/// Zig's language reference on disk (`doc/langref.html` beside its library), where its builtins are
/// described; null where none is known of.
langref: ?Name = null,
/// The builtins, read once something asks what one is (`builtins`), on `language_arena`.
language: ?words.Builtins = null,
language_arena: std.heap.ArenaAllocator,
/// The configured build's modules, replaced whole when the build is read again.
modules: []const Module = &.{},
modules_arena: std.heap.ArenaAllocator,
/// The files read before anything of a module imported them, now in one: their imports are resolved
/// again before the workspace is asked anything (`resolveJoined`).
joined: std.ArrayList(FileId) = .empty,
/// The directories the session has open, the server's (`openFolder`); none for a session with none.
folders: std.ArrayList(*Folder) = .empty,

pub const InitError = Names.InitError || error{ OutOfMemory, InvalidInstance, InstanceExhausted };

/// The workspace's fixed parts reserve address space, each up to its limit, and commit pages only
/// as they fill.
pub fn init(self: *Workspace, gpa: std.mem.Allocator, io: std.Io) InitError!void {
    var domain = aegis.handle.Domain.init(0xc0b1_14c0);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .names_region = try aegis.Region.reserve(.init(Names.limit)),
        .names = undefined,
        .files = undefined,
        .generations = undefined,
        .spots = undefined,
        .store = .init(gpa),
        .modules_arena = .init(gpa),
        .language_arena = .init(gpa),
    };
    errdefer self.names_region.deinit();
    self.names = try Names.init(gpa, &self.names_region);
    errdefer self.names.deinit();
    self.files = try Files.init(try aegis.Region.reserve(.init(1 << 30)), try domain.issue());
    errdefer self.files.deinit(noCleanup(File));
    self.generations = try Generations.init(try aegis.Region.reserve(.init(1 << 30)), try domain.issue());
    errdefer self.generations.deinit(noCleanup(Generation));
    self.spots = .init(try aegis.Region.reserve(.init(1 << 34)), try aegis.Region.reserve(.init(1 << 30)));
}

fn noCleanup(comptime T: type) fn (*T) void {
    return struct {
        fn cleanup(_: *T) void {}
    }.cleanup;
}

pub fn deinit(self: *Workspace) void {
    // Every generation's parse goes back to its region before the regions end.
    var each = self.paths.valueIterator();
    while (each.next()) |id| {
        const owner = self.record(id.*);
        if (owner.given) |old| self.gpa.free(old);
        self.retire(owner);
    }
    self.store.deinit();
    self.runs.deinit(self.gpa);
    self.spots.deinit();
    self.paths.deinit(self.gpa);
    self.generations.deinit(noCleanup(Generation));
    self.files.deinit(noCleanup(File));
    self.names.deinit();
    self.names_region.deinit();
    self.modules_arena.deinit();
    self.language_arena.deinit();
    self.folders.deinit(self.gpa);
    self.joined.deinit(self.gpa);
    self.whole.deinit(self.gpa);
    self.* = undefined;
}

/// The file at the absolute path `path`, known from now on; nothing is read. A path is kept in
/// one spelling (`canonical`), so every way of writing it names the one file.
pub fn file(self: *Workspace, file_path: []const u8) (Names.InternError || Files.InsertError)!FileId {
    const spelled = try canonical(self.gpa, file_path);
    defer self.gpa.free(spelled);
    const name = try self.names.intern(spelled);
    const found = try self.paths.getOrPut(self.gpa, name);
    if (found.found_existing) return found.value_ptr.*;
    errdefer self.paths.removeByPtr(found.key_ptr);
    var fresh: File = .{ .path = name };
    found.value_ptr.* = try self.files.insert(&fresh);
    return found.value_ptr.*;
}

/// The file at `path` if comlink knows of it, under any spelling of the path.
pub fn find(self: *Workspace, file_path: []const u8) std.mem.Allocator.Error!?FileId {
    const spelled = try canonical(self.gpa, file_path);
    defer self.gpa.free(spelled);
    return self.paths.get(self.names.find(spelled) orelse return null);
}

/// The one spelling the workspace keeps for a path: resolved, so `C:/x/a.zig` from a URI and
/// `C:\x\a.zig` from an import on Windows, or `/w/./a.zig` and `/w/a.zig` anywhere, name one
/// file. Every path the workspace takes in comes through `file`.
pub fn canonical(a: std.mem.Allocator, file_path: []const u8) std.mem.Allocator.Error![]u8 {
    return canonicalIn(host, a, file_path);
}

fn canonicalIn(style: Style, a: std.mem.Allocator, file_path: []const u8) std.mem.Allocator.Error![]u8 {
    return switch (style) {
        .posix => std.Io.Dir.path.resolveAllocPosix(a, &.{file_path}),
        .windows => std.Io.Dir.path.resolveAllocWindows(a, &.{file_path}),
    };
}

/// Opens the directory at `given`, an absolute path, as `folder`, which stays the caller's and where it
/// is until `closeFolder`.
pub fn openFolder(self: *Workspace, folder: *Folder, given: []const u8) (std.mem.Allocator.Error || Names.InternError)!void {
    const root = try canonical(self.gpa, given);
    defer self.gpa.free(root);
    try self.folders.ensureUnusedCapacity(self.gpa, 1);
    folder.* = .{ .root = self.names.get(try self.names.intern(root)) };
    self.folders.appendAssumeCapacity(folder);
}

/// Closes a folder opened, the files of it staying known.
pub fn closeFolder(self: *Workspace, folder: *Folder) void {
    for (self.folders.items, 0..) |each, index| if (each == folder) {
        _ = self.folders.orderedRemove(index);
        break;
    };
    folder.stale.deinit(self.gpa);
    folder.* = undefined;
}

/// The innermost folder open that holds the file at `file_path`, which is canonical (`path`); null for
/// one in none.
pub fn folderOf(self: *const Workspace, file_path: []const u8) ?*Folder {
    var found: ?*Folder = null;
    for (self.folders.items) |each| {
        if (!under(host, each.root, file_path)) continue;
        if (found == null or found.?.root.len < each.root.len) found = each;
    }
    return found;
}

/// The project's root in the spelling its files are kept in (`canonical`), so a root given as `D:/w`
/// holds the files an import names (`D:\w\b.zig`). No root ("") stays none.
fn projectRoot(a: std.mem.Allocator, given: []const u8) std.mem.Allocator.Error![]const u8 {
    return if (given.len == 0) given else canonical(a, given);
}

/// The record of a file comlink knows of.
pub fn record(self: *Workspace, id: FileId) *File {
    return self.files.get(id) catch aegis.assert.never("a file id comes from `file`, and files are never removed");
}

/// The path of a file comlink knows of.
pub fn path(self: *Workspace, id: FileId) []const u8 {
    return self.names.get(self.record(id).path);
}

/// The current generation of `id`, if it was read.
pub fn current(self: *Workspace, id: FileId) ?*Generation {
    const at = self.record(id).current orelse return null;
    return self.generations.get(at) catch aegis.assert.never("a file's current generation is live until `retire` clears it");
}

/// The positions of the file's current text, counted in the session's `encoding`: made once for
/// each text. The file was read (`ensureRead`).
pub fn linesOf(self: *Workspace, id: FileId, encoding: Encoding) std.mem.Allocator.Error!Lines {
    const generation = self.current(id) orelse aegis.assert.never("an answer's file is read before its places are written");
    if (generation.lines) |made| if (made.encoding == encoding) return made;
    const lines: Lines = try .init(generation.region.allocator(), generation.parse.source, encoding);
    generation.lines = lines;
    return lines;
}

pub const UpdateError = std.mem.Allocator.Error || aegis.Region.Error || Names.InternError || Generations.InsertError || Files.InsertError || Parse.InitError || glint.binding.Error || gantry.ImportsError || error{ InvalidInstance, OutOfMemory };

/// Makes `text` the file's current generation and frees the one before: its parse, its imports
/// and its tables in one region of their own. Nothing still reads the old generation (the
/// caller's to promise).
pub fn update(self: *Workspace, id: FileId, text: []const u8) UpdateError!void {
    try self.generate(id, text);
    try self.resolveJoined();
}

fn generate(self: *Workspace, id: FileId, text: []const u8) UpdateError!void {
    // A generation's parse, model and tables grow in a bump region, so a reservation of some
    // multiple of the text holds them; address space is not memory.
    var generation: Generation = .{ .region = try aegis.Region.reserve(.init(64 * 1024 * 1024 + 96 * text.len)), .parse = undefined, .imports = &.{} };
    const key = self.generations.insert(&generation) catch |err| {
        generation.region.deinit();
        return err;
    };
    errdefer {
        var back: Generation = undefined;
        self.generations.remove(key, &back) catch aegis.assert.never("the generation just inserted is live");
        back.region.deinit();
    }
    // The region stays in its slot from here on: the parse's allocator points at it.
    const kept = self.generations.get(key) catch aegis.assert.never("the generation just inserted is live");
    const a = kept.region.allocator();
    kept.parse = try self.store.hold(a, text, kindOf(self.path(id)), project_options);
    errdefer self.store.remove(kept.parse);
    kept.imports = try self.importsOf(a, id, kept.parse.source);
    kept.spelled = try self.spell(a, &kept.parse.tree);
    const owner = self.record(id);
    self.retire(owner);
    // A spot added before a failure is taken back: the index never names a generation that is
    // not current.
    errdefer self.unindex(owner.path, kept.spelled);
    try self.addSpots(owner.path, &kept.parse.tree);
    owner.current = key;
    owner.stamp = null;
    owner.lost = false;
}

/// `update`, with a text no editor gave: false where comlink cannot take it, which leaves the file
/// with none, as an answer from the one before would be about another.
pub fn replace(self: *Workspace, id: FileId, text: []const u8) UpdateError!bool {
    self.update(id, text) catch |err| switch (err) {
        error.SourceTooLarge, error.SourceTooComplex, error.InvalidIdentifier => {
            self.lose(id);
            return false;
        },
        else => |other| return other,
    };
    return true;
}

/// The editor's `text` of the open document `id`, at `version`: one with edits not saved, until
/// `savedAs`, or until a question finds the file on disk holds the same (`begin`). A text comlink
/// cannot take leaves the document with nothing to answer from, and the text its next edit is
/// counted in.
pub fn give(self: *Workspace, id: FileId, text: []const u8, version: i32) UpdateError!void {
    const owner = self.record(id);
    owner.version = version;
    owner.edited = true;
    return self.take(id, text);
}

/// Notes that the editor gave the open document `id` a text comlink could not read, at `version`
/// where that was read: the document has none, nor one its next edit could be counted in, until it
/// is given whole.
pub fn giveUnread(self: *Workspace, id: FileId, version: ?i32) void {
    const owner = self.record(id);
    owner.version = version orelse owner.version orelse 0;
    owner.edited = true;
    if (owner.given) |old| self.gpa.free(old);
    owner.given = null;
    self.lose(id);
}

/// Makes the editor's `text` the document's current generation, or, where comlink cannot take it,
/// keeps it as the text given.
fn take(self: *Workspace, id: FileId, text: []const u8) UpdateError!void {
    const owner = self.record(id);
    // `text` may be made from what was given before, or be it, which goes only once it is taken.
    const before = owner.given;
    owner.given = null;
    defer if (before) |old| self.gpa.free(old);
    self.update(id, text) catch |err| {
        const kept = self.gpa.dupe(u8, text) catch null; // With no memory for it, the document has no text at all.
        self.lose(id);
        self.record(id).given = kept;
        return err;
    };
}

/// `give`, as the editor opens the document: one the file on disk holds as it is has no edits.
pub fn opened(self: *Workspace, id: FileId, text: []const u8, version: i32) ReadError!void {
    try self.give(id, text, version);
    try self.compare(id);
}

/// Notes that the open document `id` has no edits where its file on disk holds the text the editor
/// gave: an editor that loaded the file again, or whose edits came back to it.
fn compare(self: *Workspace, id: FileId) ReadError!void {
    switch (try self.onDisk(id)) {
        .given => |stamp| {
            const owner = self.record(id);
            owner.edited = false;
            owner.disk = stamp;
        },
        .other, .none => {},
    }
}

/// What the file of the open document `id` holds: the text the editor gave, or another; none where
/// there is no file (a document of a directory not made yet).
fn onDisk(self: *Workspace, id: FileId) ReadError!union(enum) { given: Stamp, other, none } {
    const text = self.textGiven(id) orelse return .none;
    // Looked at before it is read: a change made between the two is seen at the next question.
    const stamp: Stamp = if (seam.stat(self.io, std.Io.Dir.cwd(), self.path(id))) |stat| .of(stat) else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .none,
    };
    if (stamp.size != text.len) return .other;
    const bytes = seam.file(self.io, self.path(id), self.gpa, .fromRaw(max_file)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return .other, // Not to be read now: looked at again at the next question.
    };
    defer self.gpa.free(bytes);
    return if (std.mem.eql(u8, bytes, text)) .{ .given = stamp } else .other;
}

/// Notes that the open document `id` was saved: it has no edits, whatever another program had
/// written there before. A file that holds another text by now, one a program run on the save wrote
/// (`zig fmt`), is read at the next question, as any change of it from here on is.
pub fn savedAs(self: *Workspace, id: FileId) ReadError!void {
    if (self.record(id).given) |text| self.take(id, text) catch |err| switch (err) {
        // Said when the editor gave it.
        error.SourceTooLarge, error.SourceTooComplex, error.InvalidIdentifier => {},
        else => |other| return other,
    };
    const disk: ?Stamp = switch (try self.onDisk(id)) {
        .given => |stamp| stamp,
        .other => Stamp.none,
        .none => null,
    };
    const owner = self.record(id);
    owner.edited = false;
    owner.disk = disk;
}

/// The text the editor holds of the open document `id`, which its edits are counted in, whether
/// comlink could take it or not; null for a document not open, and for one whose text could not be
/// read (`giveUnread`).
pub fn textGiven(self: *Workspace, id: FileId) ?[]const u8 {
    return self.record(id).given orelse (self.current(id) orelse return null).parse.source;
}

/// Whether what is read of the open document `id` is not the text its editor holds, since another
/// program wrote the file: a place in the one is no place in the other, so no edit is made from it.
pub fn apart(self: *Workspace, id: FileId) bool {
    return self.record(id).given != null;
}

/// Lets go of the text of a file an editor or a build gives where comlink cannot take its newest: an
/// answer from the text before would be about another.
fn lose(self: *Workspace, id: FileId) void {
    const owner = self.record(id);
    self.retire(owner);
    owner.stamp = null;
    owner.lost = true;
}

/// Reads an open document with no unsaved edit again where another program (a Bash command, git)
/// wrote its file since: whoever asks reads the file on disk, not the text the editor was left with.
fn follow(self: *Workspace, id: FileId) ReadError!void {
    const owner = self.record(id);
    const known = owner.disk orelse return;
    const stamp: Stamp = if (seam.stat(self.io, std.Io.Dir.cwd(), self.path(id))) |stat| .of(stat) else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return, // Gone, or not to be read now: the editor's text is what there is.
    };
    if (std.meta.eql(known, stamp)) return;
    const bytes = seam.file(self.io, self.path(id), self.gpa, .fromRaw(max_file)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer self.gpa.free(bytes);
    // With no current generation the text given is one comlink could not take, or the disk's was.
    const before: ?[]const u8 = if (self.current(id)) |generation| generation.parse.source else null;
    if (before == null or !std.mem.eql(u8, before.?, bytes)) {
        if (owner.given == null) owner.given = try self.gpa.dupe(u8, before orelse return);
        _ = try self.replace(id, bytes);
    }
    const now = self.record(id);
    now.disk = stamp;
    // The file is again what the editor holds.
    if (now.given) |text| if (!now.lost and std.mem.eql(u8, text, bytes)) {
        self.gpa.free(text);
        now.given = null;
    };
}

/// The name an identifier's text spells: `@"..."` read as what it quotes.
pub fn identifierText(a: std.mem.Allocator, text: []const u8) error{ OutOfMemory, InvalidIdentifier }![]const u8 {
    if (!std.mem.startsWith(u8, text, "@\"")) return text;
    return std.zig.string_literal.parseAlloc(a, text[1..]) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidLiteral => error.InvalidIdentifier,
    };
}

/// The name the token spells, as the index keys it: an identifier's, `@"..."` read as what it
/// quotes, so `T.void` meets `const @"void"`; a string's where it may be a member's name given to
/// a builtin (`@field(x, "count")`: right after a parenthesis or a comma, one identifier); null
/// for any other token.
fn nameOf(a: std.mem.Allocator, tree: *const std.zig.Ast, token: usize) glint.binding.Error!?[]const u8 {
    const tags = tree.tokens.items(.tag);
    const text = tree.tokenSlice(@intCast(token)); // safe: a tree's tokens are counted in u32
    switch (tags[token]) {
        .identifier => return try identifierText(a, text),
        .string_literal => {
            if (token == 0 or (tags[token - 1] != .comma and tags[token - 1] != .l_paren)) return null;
            const inner = text[1 .. text.len - 1];
            for (inner) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return null;
            return if (inner.len == 0) null else inner;
        },
        else => return null,
    }
}

/// Each name `tree`'s tokens spell (`nameOf`), once, interned.
fn spell(self: *Workspace, a: std.mem.Allocator, tree: *const std.zig.Ast) UpdateError![]const Name {
    var seen: std.AutoHashMapUnmanaged(Name, void) = .empty;
    defer seen.deinit(self.gpa);
    for (0..tree.tokens.len) |token| {
        const spelling = try nameOf(a, tree, token) orelse continue;
        try seen.put(self.gpa, try self.names.intern(spelling), {});
    }
    const out = try a.alloc(Name, seen.count());
    var each = seen.keyIterator();
    var at: usize = 0;
    while (each.next()) |spelling| : (at += 1) out[at] = spelling.*;
    return out;
}

/// Adds a spot for each name of `tree` (`nameOf`), the file at `file_path`'s, to its name's run: the
/// spots grouped by name first, so each run grows once.
fn addSpots(self: *Workspace, file_path: Name, tree: *const std.zig.Ast) UpdateError!void {
    const Pair = struct { name: u32, token: u32 };
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(self.gpa);
    var quoted: std.heap.ArenaAllocator = .init(self.gpa);
    defer quoted.deinit();
    for (0..tree.tokens.len) |token| {
        const spelling = try nameOf(quoted.allocator(), tree, token) orelse continue;
        try pairs.append(self.gpa, .{ .name = self.names.find(spelling).?.raw(), .token = @intCast(token) }); // safe: as in `nameOf`
    }
    std.mem.sortUnstable(Pair, pairs.items, {}, struct {
        fn less(_: void, left: Pair, right: Pair) bool {
            return left.name < right.name or (left.name == right.name and left.token < right.token);
        }
    }.less);
    var start: usize = 0;
    while (start < pairs.items.len) {
        var end = start + 1;
        while (end < pairs.items.len and pairs.items[end].name == pairs.items[start].name) end += 1;
        const found = try self.runs.getOrPut(self.gpa, .fromRaw(pairs.items[start].name));
        if (!found.found_existing) found.value_ptr.* = .{ .start = @fromBackingInt(0), .len = 0 };
        const before = found.value_ptr.len;
        const run = self.spots.realloc(found.value_ptr.*, before + @as(u32, @intCast(end - start))) catch |err| {
            if (!found.found_existing) self.runs.removeByPtr(found.key_ptr);
            return err;
        };
        found.value_ptr.* = run;
        for (self.spots.slice(run)[before..], pairs.items[start..end]) |*spot, pair| spot.* = .{ .path = file_path, .token = pair.token };
        start = end;
    }
}

/// Takes the spots of the file at `file_path` out of the runs of the names in `spelled`.
fn unindex(self: *Workspace, file_path: Name, spelled: []const Name) void {
    for (spelled) |spelling| {
        const run = self.runs.getPtr(spelling) orelse continue;
        const items = self.spots.slice(run.*);
        var kept: u32 = 0;
        for (items) |spot| {
            if (spot.path.eql(file_path)) continue;
            items[kept] = spot;
            kept += 1;
        }
        run.* = self.spots.realloc(run.*, kept) catch aegis.assert.never("shrinking a run is in place and allocates nothing");
        if (kept == 0) _ = self.runs.remove(spelling);
    }
}

/// The spots of every current generation that spell `spelling`.
pub fn spotsOf(self: *Workspace, spelling: []const u8) []const Spot {
    const run = self.runs.get(self.names.find(spelling) orelse return &.{}) orelse return &.{};
    return self.spots.slice(run);
}

/// A `.zon` file is read as ZON, every other as Zig.
fn kindOf(file_path: []const u8) Parse.Kind {
    return if (std.mem.endsWith(u8, file_path, ".zon")) .zon else .zig;
}

/// Frees the file's current generation, if it has one.
fn retire(self: *Workspace, owner: *File) void {
    const old = owner.current orelse return;
    owner.current = null;
    // The parse goes back to the region while the region is still in its slot, where its
    // allocator points; then the region leaves the slot and ends.
    const leaving = self.generations.get(old) catch aegis.assert.never("a file's current generation is live until `retire` clears it");
    self.unindex(owner.path, leaving.spelled);
    self.store.remove(leaving.parse);
    var gone: Generation = undefined;
    self.generations.remove(old, &gone) catch aegis.assert.never("a file's current generation is live until `retire` clears it");
    gone.region.deinit();
}

/// Forgets the editor's text of a file it closed: the file is read from disk again when a query
/// reaches it.
pub fn close(self: *Workspace, id: FileId) void {
    const owner = self.record(id);
    if (owner.given) |old| self.gpa.free(old);
    owner.given = null;
    owner.version = null;
    owner.stamp = null;
    owner.disk = null;
    owner.edited = false;
    owner.lost = false;
    owner.looked = null;
    self.retire(owner);
}

pub const ReadError = UpdateError || std.Io.Cancelable;

/// Begins a question: every file read from disk is looked at again, one that changed since read
/// again and one that is gone let go, so the question is answered from the disk as it is now (a
/// Bash command, git and other programs write files no editor tells of). The texts then stay as
/// they are until the next question.
pub fn begin(self: *Workspace) ReadError!void {
    return self.look(.every);
}

/// `begin`, for a question about one document, which an editor asks at every key: the open documents
/// are looked at, and a file on disk only as the answer reaches it (`ensureRead`).
pub fn beginDocument(self: *Workspace) ReadError!void {
    return self.look(.open);
}

fn look(self: *Workspace, files: enum { every, open }) ReadError!void {
    self.question +%= 1;
    var held: std.ArrayList(FileId) = .empty;
    defer held.deinit(self.gpa);
    var each = self.paths.valueIterator();
    while (each.next()) |id| {
        const owner = self.record(id.*);
        if (owner.version != null or (files == .every and owner.stamp != null)) try held.append(self.gpa, id.*);
    }
    for (held.items) |id| {
        const owner = self.record(id);
        if (owner.version == null) {
            _ = try self.ensureRead(id);
        } else if (owner.edited) try self.compare(id) else try self.follow(id);
    }
}

/// The file's text, read from disk when it has none or the disk's changed, looked at once a
/// question; false for a file that could not be read (missing, a directory, past `max_file`, or
/// past glint's limits). A read the caller's task cancels leaves the file as it was.
pub fn ensureRead(self: *Workspace, id: FileId) ReadError!bool {
    const owner = self.record(id);
    // A text an editor or a build gave is the file's until it is closed.
    if (owner.current != null and owner.stamp == null) return true;
    if (owner.lost) return false;
    if (owner.looked == self.question) return owner.current != null;
    const file_path = self.names.get(owner.path);
    const stamp: Stamp = if (seam.stat(self.io, std.Io.Dir.cwd(), file_path)) |stat| .of(stat) else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return self.unread(owner),
    };
    if (owner.stamp) |read| if (std.meta.eql(read, stamp)) {
        owner.looked = self.question;
        return true;
    };
    const bytes = seam.file(self.io, file_path, self.gpa, .fromRaw(max_file)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return self.unread(owner),
    };
    defer self.gpa.free(bytes);
    self.update(id, bytes) catch |err| switch (err) {
        error.SourceTooLarge, error.SourceTooComplex, error.InvalidIdentifier => return self.unread(owner),
        else => |other| return other,
    };
    // Again: the imports it names may have moved the records.
    const read = self.record(id);
    read.stamp = stamp;
    read.looked = self.question;
    return true;
}

/// Lets go of the text of a file this question cannot read.
fn unread(self: *Workspace, owner: *File) bool {
    self.retire(owner);
    owner.stamp = null;
    owner.looked = self.question;
    return false;
}

/// The most `.zig` files a package is read whole with (`readPackage`).
pub const max_package_files = 32_768;

/// Whether a package's directory of this name may hold its files: not Zig's caches and
/// packages, the build's output, or one whose name starts with a dot.
fn holdsSource(directory: []const u8) bool {
    // The file system's root has no name.
    if (std.mem.startsWith(u8, directory, ".")) return false;
    for ([_][]const u8{ "zig-cache", "zig-pkg", "zig-out" }) |each| if (std.mem.eql(u8, directory, each)) return false;
    return true;
}

pub const PackageError = ReadError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error || error{ PackageTooLarge, RootTooLarge, PackageFileNotRead };

/// Reads every `.zig` file of the package `id` is in, and of the packages that one is inside of up
/// to the folder open that holds it, once a question: what a question about every use of a name is answered
/// over, whatever the editor opened and whatever the build names. With them, the files they
/// import by path wherever those are, `.zon` files among them. A file in no package has the files
/// beside it. Fails where a file cannot be read (`missed` names it), as an answer without it would
/// not say so.
pub fn readPackage(self: *Workspace, a: std.mem.Allocator, id: FileId) PackageError!void {
    const own = self.path(id);
    const package = try self.packageOf(a, own);
    try self.readDirectory(a, package orelse std.Io.Dir.path.dirname(own) orelse return, package != null);
}

/// Reads the `.zig` files of `directory`, and with `below` those of the directories in it.
fn readDirectory(self: *Workspace, a: std.mem.Allocator, directory: []const u8, below: bool) PackageError!void {
    const read = try self.whole.getOrPut(self.gpa, try self.names.intern(directory));
    if (read.found_existing and read.value_ptr.* == self.question) return;
    // Named read only once it is: a cancelled read is made again.
    read.value_ptr.* = self.question -% 1;
    const read_name = read.key_ptr.*;
    var dir = std.Io.Dir.cwd().openDir(self.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        // A document of a directory not on disk (yet) has no other files.
        error.FileNotFound, error.NotDir => return self.whole.put(self.gpa, read_name, self.question),
        error.Canceled => return error.Canceled,
        else => return self.miss(directory),
    };
    defer dir.close(self.io);
    var walker = try dir.walkSelectively(self.gpa);
    defer walker.deinit();
    var files: std.ArrayList(FileId) = .empty;
    while (try walker.next(self.io)) |listed| {
        var entry = listed;
        entry.kind = seam.kindOf(self.io, entry.dir, entry.basename, listed.kind) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.SymLinkLoop => continue, // A link to nothing.
            else => return self.miss(try std.Io.Dir.path.join(a, &.{ directory, entry.path })),
        };
        switch (entry.kind) {
            .directory => if (below and holdsSource(entry.basename)) walker.enter(self.io, entry) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |halt| return halt,
                error.FileNotFound => {}, // Deleted since it was listed.
                else => return self.miss(try std.Io.Dir.path.join(a, &.{ directory, entry.path })),
            },
            .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) {
                if (files.items.len == max_package_files) return error.PackageTooLarge;
                const each = try std.Io.Dir.path.join(a, &.{ directory, entry.path });
                const id = try self.file(each);
                if (try self.ensureRead(id)) {
                    try files.append(a, id);
                    continue;
                }
                // One deleted since it was listed is no file of the package; any other holds uses
                // that an answer without it would leave out unsaid.
                _ = seam.stat(self.io, entry.dir, entry.basename) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    error.Canceled => return error.Canceled,
                    else => {},
                };
                return self.miss(each);
            },
            else => {},
        }
    }
    try self.readImported(a, &files);
    try self.whole.put(self.gpa, read_name, self.question);
}

/// Reads the files the ones in `files` import by path, and those they do.
fn readImported(self: *Workspace, a: std.mem.Allocator, files: *std.ArrayList(FileId)) PackageError!void {
    var seen: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    for (files.items) |id| try seen.put(a, id, {});
    var next: usize = 0;
    while (next < files.items.len) : (next += 1) {
        const generation = self.current(files.items[next]) orelse continue;
        for (try a.dupe(Import, generation.imports)) |import| {
            const target = import.target orelse continue;
            if (!std.mem.endsWith(u8, import.spelling, ".zig") and !std.mem.endsWith(u8, import.spelling, ".zon")) continue;
            if ((try seen.getOrPut(a, target)).found_existing) continue;
            // An import of a file that is not there is the compiler's to refuse.
            if (try self.ensureRead(target)) try files.append(a, target);
        }
    }
}

fn miss(self: *Workspace, file_path: []const u8) PackageError {
    self.missed = try self.names.intern(file_path);
    return error.PackageFileNotRead;
}

/// The directory whose files a question about the file at `file_path` is answered over; null in no
/// package. A package is a directory with a `build.zig.zon`, or, where none above the file has
/// one, the outermost with a `build.zig`: a source file may be named that. One inside another up to
/// the folder open that holds it is read with it, as the outer may use the inner; not across a directory that
/// holds no source (`.wt/clone` is no part of what is around it).
pub fn packageOf(self: *Workspace, a: std.mem.Allocator, file_path: []const u8) (std.mem.Allocator.Error || std.Io.Cancelable)!?[]const u8 {
    var package: ?[]const u8 = null;
    var scripted: ?[]const u8 = null;
    const session: ?[]const u8 = if (self.folderOf(file_path)) |folder| folder.root else null;
    var directory = std.Io.Dir.path.dirname(file_path);
    while (directory) |at| : (directory = std.Io.Dir.path.dirname(at)) {
        const in_session = if (session) |root| std.mem.eql(u8, root, at) or within(root, at) else false;
        if (package != null and !in_session) break;
        if (try self.holdsFile(a, at, "build.zig.zon")) package = at;
        if (try self.holdsFile(a, at, "build.zig")) {
            if (package == null) scripted = at else package = at;
        }
        if (session) |root| if (std.mem.eql(u8, root, at) and (package != null or scripted != null)) break;
        if (!holdsSource(std.Io.Dir.path.basename(at))) break;
    }
    return package orelse scripted;
}

fn holdsFile(self: *Workspace, a: std.mem.Allocator, directory: []const u8, name: []const u8) (std.mem.Allocator.Error || std.Io.Cancelable)!bool {
    std.Io.Dir.cwd().access(self.io, try std.Io.Dir.path.join(a, &.{ directory, name }), .{}) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        else => false,
    };
    return true;
}

/// Each `@import` spelling of `source` once, resolved from the file `id`.
fn importsOf(self: *Workspace, a: std.mem.Allocator, id: FileId, source: []const u8) UpdateError![]Import {
    var found = gantry.imports(self.gpa, source, .{ .language = .zig }) catch |err| switch (err) {
        // A literal recovery cannot decode resolves to nothing; the parse reports it.
        error.InvalidEscape, error.InvalidLiteral, error.SourceTooLarge => return &.{},
        else => |other| return other,
    };
    defer found.deinit();
    var out: std.ArrayList(Import) = .empty;
    each: for (found.items()) |spec| {
        // gantry calls an import only a test mentions `test`: the file makes it all the same.
        if (spec.kind != .import and spec.kind != .@"test") continue;
        for (out.items) |seen| if (std.mem.eql(u8, seen.spelling, spec.name)) continue :each;
        const spelling = try a.dupe(u8, spec.name);
        try out.append(a, .{ .spelling = spelling, .target = try self.resolve(id, spelling) });
    }
    return out.items;
}

/// The file an `@import` spelling in `from` names: a path relative to `from`, `std`, or a module
/// of `from`'s module's import table.
pub fn resolve(self: *Workspace, from: FileId, spelling: []const u8) (Names.InternError || Files.InsertError)!?FileId {
    if (std.mem.endsWith(u8, spelling, ".zig") or std.mem.endsWith(u8, spelling, ".zon")) {
        const directory = std.Io.Dir.path.dirname(self.path(from)) orelse return null;
        const joined = try std.Io.Dir.path.resolveAlloc(self.gpa, &.{ directory, spelling });
        defer self.gpa.free(joined);
        const target = try self.file(joined);
        // A file reached by a relative import is its importer's module's.
        try self.join(target, self.record(from).module orelse return target);
        return target;
    }
    if (std.mem.eql(u8, spelling, "std")) {
        const root = self.std_root orelse return null;
        return try self.file(self.names.get(root));
    }
    const module = self.record(from).module orelse return null;
    for (self.modules[module].imports) |binding| {
        if (!std.mem.eql(u8, binding.name, spelling)) continue;
        const root = self.modules[binding.module].root orelse return null;
        const target = try self.file(self.names.get(root));
        try self.join(target, binding.module);
        return target;
    }
    return null;
}

/// Gives the file `module`, where it is in none. One read while nothing of a module imported it has
/// its imports resolved again (`resolveJoined`): a module's names reach nothing without one.
fn join(self: *Workspace, id: FileId, module: u32) std.mem.Allocator.Error!void {
    const reached = self.record(id);
    if (reached.module != null) return;
    if (reached.current != null) try self.joined.append(self.gpa, id);
    reached.module = module;
}

/// Resolves the imports of the files read before their module was known, and so of those they reach.
fn resolveJoined(self: *Workspace) (Names.InternError || Files.InsertError)!void {
    while (self.joined.pop()) |id| try self.resolveAgain(id);
}

/// Takes the build's module table, each root's file given its module, replacing the one before.
pub fn configure(self: *Workspace, modules: []const Module) (std.mem.Allocator.Error || Names.InternError || Files.InsertError)!void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const copied = try a.alloc(Module, modules.len);
    for (copied, modules) |*to, from| {
        const imports = try a.alloc(Module.Binding, from.imports.len);
        for (imports, from.imports) |*binding, given| binding.* = .{ .name = try a.dupe(u8, given.name), .module = given.module };
        to.* = .{ .root = from.root, .imports = imports };
    }
    const roots = try a.alloc(?FileId, copied.len);
    for (roots, copied) |*id, module| id.* = if (module.root) |root| try self.file(self.names.get(root)) else null;
    // Nothing fails from here on: the files and the table change together. A file's module is its
    // place in the table before: none until `indexProject` reaches it again.
    var known = self.paths.valueIterator();
    while (known.next()) |id| self.record(id.*).module = null;
    self.joined.clearRetainingCapacity();
    for (roots, 0..) |root, index| {
        const owner = self.record(root orelse continue);
        // One file may be the root of several, a library and its tests: the one that names the most
        // answers for what the file imports only in its tests.
        if (owner.module) |other| if (copied[other].imports.len > copied[index].imports.len) continue;
        owner.module = @intCast(index); // safe: a build's modules are counted in u32
    }
    self.modules_arena.deinit();
    self.modules_arena = arena;
    self.modules = copied;
}

/// Reads the project's own files, from each module root under `project_root` through their
/// imports, so each knows its module; then every file read before resolves its imports again
/// with the modules known, a dependency's from its module's root on, so each knows its own too.
/// A dependency's files are read only as a query reaches them.
pub fn indexProject(self: *Workspace, given_root: []const u8) ReadError!void {
    const project_root = try projectRoot(self.gpa, given_root);
    defer if (project_root.ptr != given_root.ptr) self.gpa.free(project_root);
    var pending: std.ArrayList(FileId) = .empty;
    defer pending.deinit(self.gpa);
    var seen: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    defer seen.deinit(self.gpa);
    for (self.modules) |module| {
        const root = module.root orelse continue;
        const id = try self.file(self.names.get(root));
        if (!within(project_root, self.path(id)) or (try seen.getOrPut(self.gpa, id)).found_existing) continue;
        try pending.append(self.gpa, id);
    }
    while (pending.pop()) |id| {
        if (!try self.ensureRead(id)) continue;
        try self.resolveAgain(id);
        for (self.current(id).?.imports) |import| {
            const target = import.target orelse continue;
            if (!within(project_root, self.path(target)) or (try seen.getOrPut(self.gpa, target)).found_existing) continue;
            try pending.append(self.gpa, target);
        }
    }
    for (self.modules) |module| {
        const id = try self.file(self.names.get(module.root orelse continue));
        if (!(try seen.getOrPut(self.gpa, id)).found_existing) try pending.append(self.gpa, id);
    }
    while (pending.pop()) |id| {
        try self.resolveAgain(id);
        const generation = self.current(id) orelse continue;
        for (generation.imports) |import| {
            const target = import.target orelse continue;
            if (!(try seen.getOrPut(self.gpa, target)).found_existing) try pending.append(self.gpa, target);
        }
    }
    // Each file reached so far resolved its imports after it had its module.
    self.joined.clearRetainingCapacity();
    // Listed first: resolving an import may add a path.
    var rest: std.ArrayList(FileId) = .empty;
    defer rest.deinit(self.gpa);
    var each = self.paths.valueIterator();
    while (each.next()) |id| if (!seen.contains(id.*)) try rest.append(self.gpa, id.*);
    for (rest.items) |id| try self.resolveAgain(id);
    try self.resolveJoined();
}

/// Whether `file_path` is the project's own: under its root, outside the copies of its
/// dependencies (`zig-pkg`) and its caches. Both paths are canonical (`projectRoot`, `file`).
pub fn within(project_root: []const u8, file_path: []const u8) bool {
    return withinIn(host, project_root, file_path);
}

fn withinIn(style: Style, project_root: []const u8, file_path: []const u8) bool {
    const separators = switch (style) {
        .posix => "/",
        .windows => "\\/",
    };
    if (!under(style, project_root, file_path)) return false;
    var parts = std.mem.tokenizeAny(u8, file_path[project_root.len..], separators);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "zig-pkg") or std.mem.eql(u8, part, ".zig-cache")) return false;
    }
    return true;
}

/// Whether `file_path` is under `directory`, whatever holds it there.
fn under(style: Style, directory: []const u8, file_path: []const u8) bool {
    const separators = switch (style) {
        .posix => "/",
        .windows => "\\/",
    };
    if (!std.mem.startsWith(u8, file_path, directory)) return false;
    const rest = file_path[directory.len..];
    // A root that ends in its separator (`/`, `D:\`) holds what follows it whole.
    const rooted = directory.len > 0 and std.mem.findScalar(u8, separators, directory[directory.len - 1]) != null;
    return rest.len != 0 and (rooted or std.mem.findScalar(u8, separators, rest[0]) != null);
}

/// Each import of the file's current generation resolved as the modules now say.
fn resolveAgain(self: *Workspace, id: FileId) (Names.InternError || Files.InsertError)!void {
    const generation = self.current(id) orelse return;
    for (generation.imports) |*import| import.target = try self.resolve(id, import.spelling);
}

/// A file's parse and where it sits in the project a query made: the project's id for each
/// workspace file, and back.
pub const View = struct {
    project: glint.Project,
    /// The workspace file each project file is, by the project's index.
    files: []const FileId,

    pub fn deinit(self: *View, a: std.mem.Allocator) void {
        self.project.deinit();
        a.free(self.files);
        self.* = undefined;
    }

    /// The project's id of a workspace file it holds.
    pub fn idOf(self: *const View, id: FileId) ?glint.Project.FileId {
        for (self.files, 0..) |each, index| if (std.meta.eql(each, id)) return self.project.fileAt(index) catch aegis.assert.never("the project holds a file for each of the view's, in order");
        return null;
    }

    /// The workspace file a project file is.
    pub fn fileOf(self: *const View, id: glint.Project.FileId) FileId {
        return self.files[@backingInt(id)];
    }
};

pub const ViewError = ReadError || glint.Project.InitError || error{FileNotRead};

/// A project over `roots` and every file their imports reach, each read as it is reached.
pub fn view(self: *Workspace, roots: []const FileId) ViewError!View {
    return self.viewWith(roots, Plain{});
}

/// Each file as its path and bytes, every one checked: what a query reads.
const Plain = struct {
    pub fn input(_: Plain, _: FileId, given: glint.Project.Input) ViewError!glint.Project.Input {
        return given;
    }
};

/// `view`, each file's input as `describe.input(file, given)` makes it from its path and bytes:
/// a lint names it as the package does, and says which it checks.
pub fn viewWith(self: *Workspace, roots: []const FileId, describe: anytype) !View {
    var order: std.ArrayList(FileId) = .empty;
    errdefer order.deinit(self.gpa);
    var seen: std.AutoHashMapUnmanaged(FileId, u32) = .empty;
    defer seen.deinit(self.gpa);
    for (roots) |root| {
        if (!try self.ensureRead(root)) return error.FileNotRead;
        const found = try seen.getOrPut(self.gpa, root);
        if (found.found_existing) continue;
        found.value_ptr.* = @intCast(order.items.len);
        try order.append(self.gpa, root);
    }
    var inputs: std.ArrayList(glint.Project.Input) = .empty;
    defer inputs.deinit(self.gpa);
    var edges: std.ArrayList(glint.Project.Import) = .empty;
    defer edges.deinit(self.gpa);
    var next: usize = 0;
    while (next < order.items.len) : (next += 1) {
        // A cancellation point per file: a request cancelled mid-view stops here.
        try self.io.checkCancel();
        const id = order.items[next];
        const generation = self.current(id).?;
        try inputs.append(self.gpa, try describe.input(id, .{ .name = self.path(id), .bytes = generation.parse.source, .kind = kindOf(self.path(id)) }));
        for (generation.imports) |import| {
            const target = import.target orelse continue;
            const found = try seen.getOrPut(self.gpa, target);
            if (!found.found_existing) {
                if (!try self.ensureRead(target)) {
                    seen.removeByPtr(found.key_ptr);
                    continue;
                }
                found.value_ptr.* = @intCast(order.items.len);
                try order.append(self.gpa, target);
            }
            try edges.append(self.gpa, .{ .from = next, .spelling = import.spelling, .target = found.value_ptr.* });
        }
    }
    var options = project_options;
    // A describer whose bytes are no generation's (`Completed`) reads the store without writing to
    // it: no generation would ever take that parse out again.
    const Describer = switch (@typeInfo(@TypeOf(describe))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(describe),
    };
    if (@hasDecl(Describer, "unshared")) options.base = &self.store else options.store = &self.store;
    options.files = order.items.len;
    var project = try glint.Project.init(self.gpa, inputs.items, edges.items, options);
    errdefer project.deinit();
    return .{ .project = project, .files = try order.toOwnedSlice(self.gpa) };
}

/// A span of a file: where a definition or a reference is. `written`: a member access found it
/// through a type the source writes (a parameter's, a field's or a variable's), where the
/// compilation gave none; an editor says so beside the answer.
pub const Location = struct { file: FileId, start: u32, end: u32, written: bool = false };

/// The view's reader of types for a query: those of the compile of the folder the first file is in
/// first, else the type a parameter,
/// field or variable writes (`Typed.Types.compiled_or_written`), so a member of `self` is found
/// in code no compile has reached. A view holding a file the compilation does not hold as it
/// is (`stale`, edited, or changed on disk since the build began) reads written types alone. Ended
/// with `deinit`.
fn reader(self: *Workspace, projected: *const View, a: std.mem.Allocator) glint.Typed {
    const compiled: []const *const glint.Compiled = compiled: {
        // A file in no folder, one of Zig's library or a package kept elsewhere, is asked about from the
        // first.
        const folder = self.folderOf(self.path(projected.files[0])) orelse if (self.folders.items.len != 0) self.folders.items[0] else break :compiled &.{};
        for (projected.files) |each| if (folder.stale.contains(each) or self.record(each).edited or self.changedSinceBuilt(folder, each)) break :compiled &.{};
        break :compiled folder.compiled;
    };
    return .{ .project = &projected.project, .gpa = a, .compiled = compiled, .types = .compiled_or_written };
}

/// Whether the file changed on disk since the build that gave the folder's compiled types began, noted
/// in its `behind`.
fn changedSinceBuilt(self: *Workspace, folder: *Folder, id: FileId) bool {
    const owner = self.record(id);
    const stamp = owner.stamp orelse owner.disk orelse return false;
    if (folder.compiled.len == 0 or !stamp.since(folder.compiled_began orelse return false)) return false;
    const changed = stamp.changed();
    if (folder.behind == null or folder.behind.?.compare(changed) == .lt) folder.behind = changed;
    return true;
}

/// A document as a question about what is written in it reads it: the project of it and the files
/// its imports reach, and their types. Pinned: `types` reads `projected`. Ended with `end`.
pub const Reading = struct {
    gpa: std.mem.Allocator,
    projected: View,
    types: glint.Typed,
    /// The document's place in the project.
    here: glint.Project.FileId,

    pub fn end(reading: *Reading) void {
        reading.types.deinit();
        reading.projected.deinit(reading.gpa);
        reading.* = undefined;
    }

    /// The document, or another file of the project.
    pub fn at(reading: *const Reading, id: glint.Project.FileId) *const glint.Project.Source {
        return reading.projected.project.at(id);
    }

    pub fn tree(reading: *const Reading) *const std.zig.Ast {
        return &reading.at(reading.here).file.tree;
    }

    pub fn model(reading: *const Reading) *const Model {
        return &reading.at(reading.here).model;
    }

    /// The declaration `decl` as its file has it.
    pub fn declaration(reading: *const Reading, decl: glint.binding.Decl) Declaration {
        return reading.at(decl.file).model.declarations[@backingInt(decl.index)];
    }
};

/// Reads the document `id`, whose text comlink has, on `a`.
pub fn readDocument(self: *Workspace, reading: *Reading, a: std.mem.Allocator, id: FileId) ViewError!void {
    reading.* = .{ .gpa = self.gpa, .projected = try self.view(&.{id}), .types = undefined, .here = undefined };
    reading.here = reading.projected.idOf(id).?;
    reading.types = self.reader(&reading.projected, a);
}

/// `readDocument`, of a text being written: where it does not parse, it is read as `parsing` makes it
/// parse, with one of `names` at byte `at`, for this one question. Such a text has lines and
/// columns no compilation holds, and reads written types alone. False where none does: nothing
/// is read, and there is nothing to end.
pub fn readAt(self: *Workspace, reading: *Reading, a: std.mem.Allocator, id: FileId, at: usize, names: []const []const u8) ViewError!bool {
    const text = self.current(id).?.parse.source;
    const completed = try parsing(a, text, at, names) orelse return false;
    if (completed.len == text.len) {
        try self.readDocument(reading, a, id);
        return true;
    }
    reading.* = .{
        .gpa = self.gpa,
        .projected = try self.viewWith(&.{id}, Completed{ .id = id, .bytes = completed }),
        .types = undefined,
        .here = undefined,
    };
    reading.here = reading.projected.idOf(id).?;
    reading.types = self.reader(&reading.projected, a);
    reading.types.compiled = &.{};
    return true;
}

/// The token of `tree` the byte offset `at` is in or ends, a name before anything else: a
/// cursor just past a name is on it, even where the next token starts at once (`x;`).
pub fn tokenAt(tree: *const std.zig.Ast, at: usize) ?std.zig.Ast.TokenIndex {
    const starts = tree.tokens.items(.start);
    const tags = tree.tokens.items(.tag);
    if (starts.len == 0) return null;
    // The last token starting at or before `at`.
    var low: usize = 0;
    var high: usize = starts.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (starts[middle] <= at) low = middle else high = middle;
    }
    if (starts[low] > at) return null;
    const token: std.zig.Ast.TokenIndex = @intCast(low);
    if (starts[low] == at and low > 0 and !named(tags[low])) {
        const before = token - 1;
        if (named(tags[before]) and starts[before] + tree.tokenSlice(before).len == at) return before;
    }
    if (at <= starts[low] + tree.tokenSlice(token).len) return token;
    return null;
}

fn named(tag: std.zig.Token.Tag) bool {
    return tag == .identifier or tag == .string_literal;
}

/// Whether `spelling` is a type of the language's (`u8`, `anyerror`), not one of its values (`true`).
pub fn primitiveType(spelling: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null", "undefined" }) |value| if (std.mem.eql(u8, spelling, value)) return false;
    return std.zig.primitives.isPrimitive(spelling);
}

/// Where `token` starts and ends.
pub fn tokenSpan(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) struct { u32, u32 } {
    const start = tree.tokens.items(.start)[token];
    return .{ start, start + @as(u32, @intCast(tree.tokenSlice(token).len)) };
}

/// The declaration the name at byte `at` of `id` names: an identifier, a member access (by
/// binding, else by its holder's type: `reader`), an enum literal or a struct literal's field (a
/// member of its place's type), a declaration's own name, or an `@import` string's file.
pub fn definition(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (ViewError || glint.Typed.Error)!?Location {
    var projected = try self.view(&.{id});
    defer projected.deinit(self.gpa);
    const project = &projected.project;
    const here = projected.idOf(id).?;
    const source = project.at(here);
    const tree = &source.file.tree;
    const token = tokenAt(tree, at) orelse return null;
    const tags = tree.tokens.items(.tag);
    switch (tags[token]) {
        .identifier => {},
        .string_literal => {
            // `@import("x.zig")`: the file it names.
            if (token < 2 or tags[token - 1] != .l_paren or tags[token - 2] != .builtin or !std.mem.eql(u8, tree.tokenSlice(token - 2), "@import")) return null;
            const spelling = std.zig.string_literal.parseAlloc(a, tree.tokenSlice(token)) catch return null;
            const generation = self.current(id).?;
            for (generation.imports) |import| if (std.mem.eql(u8, import.spelling, spelling)) {
                const target = import.target orelse return null;
                return .{ .file = target, .start = 0, .end = 0 };
            };
            return null;
        },
        else => return null,
    }
    const model = &source.model;
    // A declaration's own name is where it is.
    for (model.declarations) |declaration| if (declaration.token == token) {
        const span = tokenSpan(tree, token);
        return .{ .file = id, .start = span[0], .end = span[1] };
    };
    const place = try placeOf(a, tree, model, token) orelse return null;
    var types = self.reader(&projected, a);
    defer types.deinit();
    const before = types.written_reads;
    const found = switch (try namedAt(&types, here, tree, place, try identifierText(a, tree.tokenSlice(token)))) {
        .decl => |decl| decl,
        else => return null,
    };
    const owner = project.at(found.file);
    const declared = owner.model.declarations[@backingInt(found.index)];
    const span = tokenSpan(&owner.file.tree, declared.token);
    return .{ .file = projected.fileOf(found.file), .start = span[0], .end = span[1], .written = types.written_reads != before };
}

/// The largest language reference read: 0.17's is 1 MB.
const max_reference = 16 << 20;

/// Zig's builtins by their names, as its language reference describes them; where that is not to be
/// read, by name alone. Read once.
pub fn builtins(self: *Workspace) (std.mem.Allocator.Error || std.Io.Cancelable)!*const words.Builtins {
    if (self.language == null) {
        const a = self.language_arena.allocator();
        const html: []const u8 = if (self.langref) |name| seam.file(self.io, self.names.get(name), self.gpa, .fromRaw(max_reference)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => "",
        } else "";
        defer if (html.len != 0) self.gpa.free(html);
        const read = try words.described(a, html);
        self.language = if (read.count() != 0) read else try words.named(a);
    }
    return &self.language.?;
}

/// The replacements that make `id`'s text what `zig fmt` writes, by the renderer it runs
/// (`std.zig.Ast.render`) over the parse the generation holds: whole lines, those that differ, so
/// a cursor and folds outside them stay put. None for a formatted text; null for one that does not
/// parse, which `zig fmt` refuses too.
pub fn format(self: *Workspace, a: std.mem.Allocator, id: FileId) std.mem.Allocator.Error!?[]const diff.Replacement {
    const generation = self.current(id) orelse return null;
    const tree = &generation.parse.tree;
    if (tree.errors.len != 0) return null;
    return try diff.lines(a, generation.parse.source, try tree.renderAlloc(a));
}

/// What `hover` shows for a name: its span, and markdown of the declaration it names (its first
/// line, then what the types give the name where it is a value, then its doc comment).
/// `written`: a type came from what the source writes, where the compilation gave none.
pub const Hover = struct { start: u32, end: u32, text: []const u8, written: bool };

/// What the name at byte `at` of `id` is: the declaration it names, and the type the compiled
/// roots give it (else the one the source writes, said so).
pub fn hover(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (ViewError || glint.Typed.Error)!?Hover {
    var reading: Reading = undefined;
    try self.readDocument(&reading, a, id);
    defer reading.end();
    const tree = reading.tree();
    const token = tokenAt(tree, at) orelse return null;
    const span = tokenSpan(tree, token);
    if (tree.tokenTag(token) == .builtin) {
        const known = (try self.builtins()).get(tree.tokenSlice(token)) orelse return null;
        return .{ .start = span[0], .end = span[1], .text = try std.mem.concat(a, u8, &.{ "```zig\n", known.signature, "\n```\n\n", known.text }), .written = false };
    }
    const types = &reading.types;
    const project = types.project;
    const before = types.written_reads;
    const decl = try declarationAt(a, &reading, token) orelse return null;
    const value = try types.declaration(decl);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "```zig\n");
    try out.appendSlice(a, signature(project, decl));
    try out.appendSlice(a, "\n```");
    if (try typeText(a, project, value)) |text| switch (value) {
        // A type or a function is its own declaration: its name says nothing more.
        .container, .function => {},
        else => for ([_][]const u8{ "\n\n`", text, "`" }) |part| try out.appendSlice(a, part),
    };
    if (try docComment(a, project, decl)) |doc| for ([_][]const u8{ "\n\n", doc }) |part| try out.appendSlice(a, part);
    return .{ .start = span[0], .end = span[1], .text = out.items, .written = types.written_reads != before };
}

/// The declaration the identifier `token` of the document names, or is the name of; null for one
/// nothing says, and for any other token.
pub fn declarationAt(a: std.mem.Allocator, reading: *Reading, token: std.zig.Ast.TokenIndex) glint.Typed.Error!?glint.binding.Decl {
    const tree = reading.tree();
    if (tree.tokenTag(token) != .identifier) return null;
    for (reading.model().declarations, 0..) |declared, index| if (declared.token == token)
        return .{ .file = reading.here, .index = @fromBackingInt(@intCast(index)) }; // safe: declarations are counted in u32
    const place = try placeOf(a, tree, reading.model(), token) orelse return null;
    return switch (try namedAt(&reading.types, reading.here, tree, place, try identifierText(a, tree.tokenSlice(token)))) {
        .decl => |decl| decl,
        .none, .unknown => null,
    };
}

/// The first line of `decl`'s source, and `…` where it goes on; a parameter's or a capture's is
/// its name.
pub fn signature(project: *const glint.Project, decl: glint.binding.Decl) []const u8 {
    const owner = project.at(decl.file);
    const tree = &owner.file.tree;
    const declared = owner.model.declarations[@backingInt(decl.index)];
    switch (declared.kind) {
        .parameter, .capture => return declared.name,
        .variable, .function, .field => {},
    }
    const starts = tree.tokens.items(.start);
    const first = starts[tree.firstToken(declared.node)];
    const last = tree.lastToken(declared.node);
    const end = starts[last] + tree.tokenSlice(last).len;
    const text = tree.source[first..end];
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

/// The doc comment above `decl`, its lines without `///`.
pub fn docComment(a: std.mem.Allocator, project: *const glint.Project, decl: glint.binding.Decl) !?[]const u8 {
    const owner = project.at(decl.file);
    const tree = &owner.file.tree;
    const declared = owner.model.declarations[@backingInt(decl.index)];
    switch (declared.kind) {
        .parameter, .capture => return null,
        .variable, .function, .field => {},
    }
    const tags = tree.tokens.items(.tag);
    const first = tree.firstToken(declared.node);
    var top = first;
    while (top > 0 and tags[top - 1] == .doc_comment) top -= 1;
    if (top == first) return null;
    var out: std.ArrayList(u8) = .empty;
    for (top..first) |each| {
        const line = tree.tokenSlice(@intCast(each))["///".len..];
        if (each != top) try out.append(a, '\n');
        try out.appendSlice(a, if (std.mem.startsWith(u8, line, " ")) line[1..] else line);
    }
    return out.items;
}

/// How Zig spells the type of `value`; null where it is unknown. A type function's instance is
/// named as the compilation names it (`Box(root.Point)`).
pub fn typeText(a: std.mem.Allocator, project: *const glint.Project, value: glint.Typed.Value) error{OutOfMemory}!?[]const u8 {
    return switch (value) {
        .unknown => null,
        .primitive => |spelled| spelled,
        .container, .instance => |container| try containerName(a, project, container),
        .function => |function| try std.mem.concat(a, u8, &.{ "fn ", project.at(function.file).model.declarations[@backingInt(function.index)].name }),
        .pointer => |pointer| try wrapped(a, project, switch (pointer.size) {
            .one => "*",
            .many => "[*]",
            .slice => "[]",
            .c => "[*c]",
        }, pointer.child.*),
        .array => |element| try wrapped(a, project, "[_]", element.*),
        .optional => |payload| try wrapped(a, project, "?", payload.*),
        .error_union => |payload| try wrapped(a, project, "!", payload.*),
        .error_set => |set| set,
        .alternatives => |each| {
            var out: std.ArrayList(u8) = .empty;
            for (each, 0..) |alternative, index| {
                if (index != 0) try out.appendSlice(a, " or ");
                try out.appendSlice(a, try typeText(a, project, alternative) orelse "?");
            }
            return out.items;
        },
    };
}

fn wrapped(a: std.mem.Allocator, project: *const glint.Project, prefix: []const u8, inner: glint.Typed.Value) error{OutOfMemory}!?[]const u8 {
    const text = try typeText(a, project, inner) orelse return null;
    return try std.mem.concat(a, u8, &.{ prefix, text });
}

/// A container's name: the compilation's for a type function's instance, else the name of the
/// declaration whose value it is, else its file's (a file is a struct).
fn containerName(a: std.mem.Allocator, project: *const glint.Project, container: glint.Typed.Container) error{OutOfMemory}![]const u8 {
    if (container.made) |made| {
        const spelled = made.compiled.dwarf.entries.items(.name)[made.entry];
        if (spelled.len != 0) return spelled;
    }
    const owner = project.at(container.file);
    const model = &owner.model;
    const tree = &owner.file.tree;
    const scope = model.scopes[@backingInt(container.scope)];
    for (model.declarations) |declared| {
        if (declared.kind != .variable) continue;
        const variable = tree.fullVarDecl(declared.node) orelse continue;
        if (variable.ast.init_node.unwrap() == scope.node) return declared.name;
    }
    const stem = std.Io.Dir.path.stem(owner.input.name);
    return a.dupe(u8, stem);
}

/// One name `completion` offers: what it names, its declaration's first line, its doc comment.
pub const Completion = struct {
    label: []const u8,
    kind: Kind,
    detail: ?[]const u8 = null,
    documentation: ?[]const u8 = null,
    /// A function's parameters by name, empty for one with none, but the one the value before the `.`
    /// is given for: what a call of it is written with.
    parameters: ?[]const []const u8 = null,

    pub const Kind = enum { function, field, variable, constant, type, module, file, enum_member };
};

/// What `completion` offers at a place: the names, and the span of the name being written that
/// the one chosen replaces. `written`: a holder's type came from what the source writes.
pub const Completions = struct {
    start: u32,
    end: u32,
    items: []const Completion,
    written: bool = false,
    words: Words = .none,
    /// Whether a call's arguments follow already.
    called: bool = false,
    /// The text the names were read of, which parses: the document's, or that completed at `end`,
    /// alike up to it. Given with `Words.everywhere` alone.
    whole: ?[:0]const u8 = null,

    /// The language's words that may be written there too: any, beside a name in scope, or a
    /// builtin alone, the span from its `@` on.
    pub const Words = enum { none, everywhere, builtins };
};

/// glint's model of a file: its scopes, declarations and names.
pub const Model = @FieldType(glint.Project.Source, "model");
pub const Declaration = @typeInfo(@FieldType(Model, "declarations")).pointer.child;
const DeclarationId = @FieldType(glint.binding.Decl, "index");
pub const ScopeId = @FieldType(Declaration, "scope");

/// The name written at the cursor where the text has none yet (`x.` before its member), so the
/// place is a name of the tree.
pub const placeholder = "comlink_completion";
/// What may close the expression at the cursor so that the text parses, tried in order after the
/// name: a text that does not parse has no scopes or declarations to offer from.
const closers = [_][]const u8{ "", ";", ")", ");", ",", "}", "};", "))", "));" };

/// The names that may be written at byte `at` of `id`: the members of the value or type before a
/// `.` (by the type the compile gives it, else the one its source writes), an enum literal's
/// tags by the type of its place, the declarations in scope, or the spellings an `@import` takes.
/// The text is completed at the cursor until it parses; a text so completed has lines and columns
/// no compilation holds, and reads written types alone.
pub fn completion(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (ViewError || glint.Typed.Error)!?Completions {
    const text = (self.current(id) orelse return null).parse.source;
    const cursor = @min(at, text.len);
    if (try self.importSpellings(a, id, text, cursor)) |offered| return offered;
    var start = cursor;
    while (start > 0 and nameByte(text[start - 1])) start -= 1;
    var end = cursor;
    while (end < text.len and nameByte(text[end])) end += 1;
    const called = end < text.len and text[end] == '(';
    if (start > 0 and text[start - 1] == '@' and startsBuiltin(&self.current(id).?.parse.tree, start - 1))
        return .{ .start = @intCast(start - 1), .end = @intCast(end), .items = &.{}, .words = .builtins, .called = called }; // safe: a source is under 4 GiB
    var reading: Reading = undefined;
    if (!try self.readAt(&reading, a, id, end, &.{if (start == end) placeholder else ""})) return null;
    defer reading.end();
    const here = reading.here;
    const tree = reading.tree();
    const token = tokenAt(tree, start) orelse return null;
    const tags = tree.tokens.items(.tag);
    if (tags[token] != .identifier or tree.tokens.items(.start)[token] != start) return null;
    const types = &reading.types;
    const before = types.written_reads;
    var offered: Offered = .{ .a = a, .project = types.project, .here = here };
    const member = token > 0 and tags[token - 1] == .period;
    if (member) {
        for (tree.nodes.items(.tag), 0..) |tag, position| {
            const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(position));
            switch (tag) {
                .field_access => if (tree.nodeData(node).node_and_token[1] == token)
                    try offered.members(types, try types.resolve(here, tree.nodeData(node).node_and_token[0])),
                .enum_literal => if (tree.nodeMainToken(node) == token) try offered.tags(types, try types.placeType(here, node)),
                else => {},
            }
        }
    } else try offered.inScope(reading.model(), tree, token);
    return .{ .start = @intCast(start), .end = @intCast(end), .items = offered.items.items, .written = types.written_reads != before, .words = if (member) .none else .everywhere, .called = called, .whole = if (member) null else try a.dupeSentinel(u8, tree.source, 0) };
}

/// Whether the `@` at byte `at` starts a builtin's name, written or not: not one in a string, in a
/// comment or of a quoted name.
fn startsBuiltin(tree: *const std.zig.Ast, at: usize) bool {
    const token = std.sort.lowerBound(std.zig.Ast.ByteOffset, tree.tokens.items(.start), at, struct {
        fn order(wanted: usize, start: std.zig.Ast.ByteOffset) std.math.Order {
            return std.math.order(wanted, start);
        }
    }.order);
    if (token == tree.tokens.len or tree.tokens.items(.start)[token] != at) return false;
    return switch (tree.tokens.items(.tag)[token]) {
        .builtin, .invalid => true,
        else => false,
    };
}

fn nameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// `text` with the first of `names`, then of `closers`, at byte `at` that make it parse; `text`
/// itself where it parses as it is and a name is empty. After the closers, a semicolon past the
/// brackets that follow the byte: an editor writes the closing one with the opening. Null where none
/// does.
fn parsing(a: std.mem.Allocator, text: []const u8, at: usize, names: []const []const u8) std.mem.Allocator.Error!?[:0]const u8 {
    const past = std.mem.findNonePos(u8, text, at, ")]}") orelse text.len;
    for (names) |name| {
        for (closers) |closer| {
            if (try parsed(a, &.{ text[0..at], name, closer, text[at..] })) |whole| return whole;
        }
        if (past != at) if (try parsed(a, &.{ text[0..at], name, text[at..past], ";", text[past..] })) |whole| return whole;
    }
    return null;
}

/// `parts` as one text; null where it does not parse.
fn parsed(a: std.mem.Allocator, parts: []const []const u8) std.mem.Allocator.Error!?[:0]const u8 {
    const candidate = try std.mem.concatWithSentinel(a, u8, parts, 0);
    var tree = try std.zig.Ast.parse(a, candidate, .{ .mode = .zig });
    defer tree.deinit(a);
    return if (tree.errors.len == 0) candidate else null;
}

/// Each file as `Plain` gives it, but `id`, whose bytes are `bytes`.
const Completed = struct {
    id: FileId,
    bytes: []const u8,

    /// Its project reads the workspace's store and keeps the completed text's parse to itself.
    pub const unshared = true;

    pub fn input(self: Completed, each: FileId, given: glint.Project.Input) ViewError!glint.Project.Input {
        var made = given;
        if (std.meta.eql(each, self.id)) made.bytes = self.bytes;
        return made;
    }
};

/// The names a completion has offered, each once.
const Offered = struct {
    a: std.mem.Allocator,
    project: *const glint.Project,
    /// The file being written: its own declarations are offered whether public or not.
    here: glint.Project.FileId,
    items: std.ArrayList(Completion) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// The members of `holder`: a type's declarations (an enum's tags among them), a value's
    /// fields and functions, through one pointer.
    fn members(offered: *Offered, types: *glint.Typed, holder: glint.Typed.Value) Error!void {
        switch (holder) {
            .container => |held_type| try offered.ofContainer(types, held_type, .type),
            .instance => |held_type| try offered.ofContainer(types, held_type, .value),
            .pointer => |pointer| switch (pointer.child.*) {
                .instance => |held_type| try offered.ofContainer(types, held_type, .value),
                else => {},
            },
            .alternatives => |each| for (each) |one| try offered.members(types, one),
            else => {},
        }
    }

    /// The tags of the enum or tagged union an enum literal's place is of.
    fn tags(offered: *Offered, types: *glint.Typed, place: glint.Typed.Value) Error!void {
        const value = switch (place) {
            .optional => |payload| payload.*,
            else => place,
        };
        var held: std.ArrayList(glint.Typed.Container) = .empty;
        try types.containersOf(value, &held);
        for (held.items) |each| switch (types.kindOf(each) orelse continue) {
            .keyword_enum, .keyword_union => for (try offered.inOrder(each)) |index| {
                const decl: glint.binding.Decl = .{ .file = each.file, .index = index };
                if (offered.declaration(decl).kind == .field) try offered.add(decl, .enum_member, false);
            },
            else => {},
        };
    }

    const Error = glint.Typed.Error;

    fn ofContainer(offered: *Offered, types: *glint.Typed, each: glint.Typed.Container, as: enum { type, value }) Error!void {
        const tagged = types.kindOf(each) == .keyword_enum;
        for (try offered.inOrder(each)) |index| {
            const decl: glint.binding.Decl = .{ .file = each.file, .index = index };
            const declared = offered.declaration(decl);
            if (each.file != offered.here and !declared.public and declared.kind != .field) continue;
            const wanted = switch (declared.kind) {
                // An enum's tags are its type's; any other container's fields are its values'.
                .field => if (tagged) as == .type else as == .value,
                .function => true,
                .variable => as == .type,
                .parameter, .capture => false,
            };
            if (wanted) try offered.add(decl, if (declared.kind == .field and tagged) .enum_member else completionKind(offered.project, decl), as == .value);
        }
    }

    /// The declarations of a scope, its fields among them (a scope's names are not), in the order
    /// they are written.
    fn inOrder(offered: *Offered, each: glint.Typed.Container) Error![]const DeclarationId {
        const model = &offered.project.at(each.file).model;
        var out: std.ArrayList(DeclarationId) = .empty;
        for (model.declarations, 0..) |declared, index| if (declared.scope == each.scope)
            try out.append(offered.a, @fromBackingInt(@intCast(index)));
        std.mem.sort(DeclarationId, out.items, model, struct {
            fn less(held: *const Model, left: DeclarationId, right: DeclarationId) bool {
                return held.declarations[@backingInt(left)].token < held.declarations[@backingInt(right)].token;
            }
        }.less);
        return out.items;
    }

    /// The declarations a name at `token` may refer to: each scope's from the innermost out, a
    /// block's only those written before it, and none whose own declaration holds it.
    fn inScope(offered: *Offered, model: *const Model, tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) Error!void {
        var scope: ?ScopeId = model.scopeOf(token);
        while (scope) |current_scope| {
            const each = &model.scopes[@backingInt(current_scope)];
            const ordered = each.kind == .file or each.kind == .container;
            for (try offered.inOrder(.{ .file = offered.here, .scope = current_scope })) |index| {
                const declared = model.declarations[@backingInt(index)];
                if (declared.kind == .field) continue;
                if (!ordered and (declared.token >= token or (tree.firstToken(declared.node) <= token and token <= tree.lastToken(declared.node)))) continue;
                try offered.add(.{ .file = offered.here, .index = index }, completionKind(offered.project, .{ .file = offered.here, .index = index }), false);
            }
            scope = each.parent;
        }
    }

    fn declaration(offered: *const Offered, decl: glint.binding.Decl) Declaration {
        return offered.project.at(decl.file).model.declarations[@backingInt(decl.index)];
    }

    /// `bound`: a value stands before the name, and is a method's first argument.
    fn add(offered: *Offered, decl: glint.binding.Decl, kind: Completion.Kind, bound: bool) Error!void {
        const declared = offered.declaration(decl);
        if ((try offered.seen.getOrPut(offered.a, declared.name)).found_existing) return;
        // The view's project is freed as the completion returns: the item's text is copied out.
        const detail = switch (declared.kind) {
            .parameter, .capture => null,
            .variable, .function, .field => signature(offered.project, decl),
        };
        try offered.items.append(offered.a, .{
            .label = try offered.a.dupe(u8, declared.name),
            .kind = kind,
            .detail = if (detail) |text| try offered.a.dupe(u8, text) else null,
            .documentation = try docComment(offered.a, offered.project, decl),
            .parameters = if (declared.kind == .function) try offered.parametersOf(decl, bound) else null,
        });
    }

    /// The names of a function's parameters, `bound` without the first; empty for one with no name.
    fn parametersOf(offered: *Offered, decl: glint.binding.Decl, bound: bool) std.mem.Allocator.Error![]const []const u8 {
        const names = try parameterNames(offered.a, &offered.project.at(decl.file).file.tree, offered.declaration(decl).node);
        return if (bound and names.len != 0) names[1..] else names;
    }
};

/// The names of the parameters of the function `node` declares, empty for one with no name.
pub fn parameterNames(a: std.mem.Allocator, tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) std.mem.Allocator.Error![]const []const u8 {
    var buffer: [1]std.zig.Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, node) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var each = proto.iterate(tree);
    while (each.next()) |parameter| {
        if (parameter.anytype_ellipsis3) |token| if (tree.tokenTag(token) == .ellipsis3) break;
        try out.append(a, if (parameter.name_token) |token| try a.dupe(u8, tree.tokenSlice(token)) else "");
    }
    return out.items;
}

/// What a declaration is as an editor names it: a `const` of a container a type, of an
/// `@import` a module.
fn completionKind(project: *const glint.Project, decl: glint.binding.Decl) Completion.Kind {
    const owner = project.at(decl.file);
    const tree = &owner.file.tree;
    const declared = owner.model.declarations[@backingInt(decl.index)];
    switch (declared.kind) {
        .function => return .function,
        .field => return .field,
        .parameter, .capture => return .variable,
        .variable => return variableKind(tree, declared.node),
    }
}

/// `completionKind` of the `const` or `var` that `node` declares.
pub fn variableKind(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) Completion.Kind {
    const variable = tree.fullVarDecl(node) orelse return .constant;
    if (tree.tokenTag(variable.ast.mut_token) == .keyword_var) return .variable;
    const value = variable.ast.init_node.unwrap() orelse return .constant;
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.fullContainerDecl(&buffer, value) != null) return .type;
    switch (tree.nodeTag(value)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), "@import")) return .module,
        else => {},
    }
    return .constant;
}

/// Inside an `@import("…")`'s string: `std`, the modules `id`'s module imports, and the Zig files
/// beside it (those on disk and those the workspace knows). Null anywhere else.
fn importSpellings(self: *Workspace, a: std.mem.Allocator, id: FileId, text: []const u8, cursor: usize) (ViewError || glint.Typed.Error)!?Completions {
    const line = if (std.mem.findScalarLast(u8, text[0..cursor], '\n')) |newline| newline + 1 else 0;
    const quote = line + (std.mem.findScalarLast(u8, text[line..cursor], '"') orelse return null);
    if (!std.mem.endsWith(u8, text[0..quote], "@import(")) return null;
    var end = cursor;
    while (end < text.len and text[end] != '"' and text[end] != '\n') end += 1;
    var items: std.ArrayList(Completion) = .empty;
    if (self.std_root) |root| try items.append(a, .{ .label = "std", .kind = .module, .detail = self.names.get(root) });
    if (self.record(id).module) |module| for (self.modules[module].imports) |binding| try items.append(a, .{
        .label = binding.name,
        .kind = .module,
        .detail = if (self.modules[binding.module].root) |root| self.names.get(root) else null,
    });
    const own = self.path(id);
    const directory = std.Io.Dir.path.dirname(own) orelse own;
    var beside: std.array_hash_map.String(void) = .empty;
    // A directory that cannot be listed has no files on disk to offer; the workspace's still are.
    const listed = seam.directoryFiles(self.io, directory, a, ".zig") catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
    for (listed) |each| try beside.put(a, each, {});
    var known = self.paths.keyIterator();
    while (known.next()) |name| {
        const each = self.names.get(name.*);
        const parent = std.Io.Dir.path.dirname(each) orelse continue;
        if (std.mem.eql(u8, parent, directory) and std.mem.endsWith(u8, each, ".zig")) try beside.put(a, each, {});
    }
    const files = beside.keys();
    std.mem.sort([]const u8, files, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    for (files) |each| if (!std.mem.eql(u8, each, own))
        try items.append(a, .{ .label = std.Io.Dir.path.basename(each), .kind = .file, .detail = each });
    return .{ .start = @intCast(quote + 1), .end = @intCast(end), .items = items.items };
}

/// Every place that names the declaration the name at byte `at` of `id` names, over the whole
/// packages of `id` and of the declaration (`readPackage`), the declaration itself first when
/// `declaration` says so. The reference index gives the places that spell its name; the binder,
/// and the reader of types for a member, keeps those that name it, so a name that only matches
/// costs one binding. Apart, as `unsure`, the places in those packages where nothing says
/// what the name names: left out, a use would be missing and nothing would say so. Null where the
/// name is no declaration's, or nothing says whose it is.
pub fn references(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize, declaration: bool) (PackageError || ViewError || glint.Typed.Error)!?References {
    const target = try self.wholeDefinition(a, id, at) orelse return null;
    if (target.start == target.end) return null; // A file, not a declaration.
    const found = try self.namings(a, target, declaration);
    var unsure: std.ArrayList(Location) = .empty;
    for (found.unsure) |each| if (self.readWhole(each.file)) try unsure.append(a, each);
    return .{ .found = found.found, .unsure = unsure.items };
}

/// Whether the file is in a directory this question read whole, not a dependency's or Zig's.
fn readWhole(self: *Workspace, id: FileId) bool {
    var each = self.whole.iterator();
    while (each.next()) |read| if (read.value_ptr.* == self.question and within(self.names.get(read.key_ptr.*), self.path(id))) return true;
    return false;
}

/// `definition`, the packages of `id` and of the declaration read whole first, and the packages
/// under the folders open that depend on the declaration's by path. A declaration in no package
/// is Zig's library's, or beside `id`: the library is not read whole for its uses.
fn wholeDefinition(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (PackageError || ViewError || glint.Typed.Error)!?Location {
    try self.readPackage(a, id);
    const target = try self.definition(a, id, at) orelse return null;
    const package = try self.packageOf(a, self.path(target.file)) orelse return target;
    try self.readPackage(a, target.file);
    try self.readDependents(a, package);
    return target;
}

/// The most entries of the folders open that are searched for the packages that depend on one.
pub const max_root_entries = 200_000;

/// A package's directory, and the packages it depends on by path.
const Manifest = struct { directory: []const u8, paths: []const []const u8 };

/// Reads each package under the folders open, outside `package`, whose `build.zig.zon` names a
/// package in `package` by path, and those that name these. A `package` in no folder is a dependency's:
/// what depends on it is not looked for.
fn readDependents(self: *Workspace, a: std.mem.Allocator, package: []const u8) PackageError!void {
    const searched = for (self.folders.items) |folder| {
        if (std.mem.eql(u8, folder.root, package) or within(folder.root, package)) break true;
    } else false;
    if (!searched) return;
    var manifests: std.ArrayList(Manifest) = .empty;
    var entries: usize = 0;
    for (self.folders.items) |folder| {
        // One the package holds is read with it.
        if (std.mem.eql(u8, folder.root, package) or within(package, folder.root)) continue;
        // One in another folder is searched with that.
        const inner = for (self.folders.items) |other| {
            if (within(other.root, folder.root)) break true;
        } else false;
        if (!inner) try self.manifestsUnder(a, folder.root, &entries, &manifests);
    }
    var used: std.ArrayList([]const u8) = .empty;
    try used.append(a, package);
    var next: usize = 0;
    while (next < used.items.len) : (next += 1) for (manifests.items) |manifest| {
        const known = for (used.items) |each| {
            if (std.mem.eql(u8, each, manifest.directory) or within(each, manifest.directory)) break true;
        } else false;
        if (known) continue;
        for (manifest.paths) |each| if (std.mem.eql(u8, each, used.items[next]) or within(used.items[next], each)) {
            try self.readDirectory(a, manifest.directory, true);
            try used.append(a, manifest.directory);
            break;
        };
    };
}

/// Adds each package under `root_path` that depends on others by path, `entries` counting what is
/// looked at.
fn manifestsUnder(self: *Workspace, a: std.mem.Allocator, root_path: []const u8, entries: *usize, out: *std.ArrayList(Manifest)) PackageError!void {
    var dir = std.Io.Dir.cwd().openDir(self.io, root_path, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return self.miss(root_path),
    };
    defer dir.close(self.io);
    var walker = try dir.walkSelectively(self.gpa);
    defer walker.deinit();
    while (try walker.next(self.io)) |listed| {
        entries.* += 1;
        if (entries.* > max_root_entries) return error.RootTooLarge;
        var entry = listed;
        if (listed.kind == .unknown) entry.kind = seam.kindOf(self.io, entry.dir, entry.basename, listed.kind) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.SymLinkLoop => continue,
            else => return self.miss(try std.Io.Dir.path.join(a, &.{ root_path, entry.path })),
        };
        if (entry.kind == .directory and holdsSource(entry.basename)) {
            walker.enter(self.io, entry) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |halt| return halt,
                error.FileNotFound => {},
                else => return self.miss(try std.Io.Dir.path.join(a, &.{ root_path, entry.path })),
            };
        } else if (std.mem.eql(u8, entry.basename, "build.zig.zon")) {
            const manifest = try std.Io.Dir.path.join(a, &.{ root_path, entry.path });
            const text = seam.file(self.io, manifest, a, .fromRaw(max_file)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return self.miss(manifest),
            };
            const directory = std.Io.Dir.path.dirname(manifest).?;
            const paths = try pathDependencies(a, directory, text);
            if (paths.len != 0) try out.append(a, .{ .directory = directory, .paths = paths });
        }
    }
}

/// Each `.path = "..."` of the manifest `text` in `directory`, as an absolute path; none of one
/// past glint's limits, which is no manifest.
fn pathDependencies(a: std.mem.Allocator, directory: []const u8, text: []const u8) std.mem.Allocator.Error![]const []const u8 {
    const parse = Parse.initWithLowering(a, text, .{}, false, .zon) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SourceTooLarge, error.SourceTooComplex => return &.{},
    };
    const tree = &parse.tree;
    const tags = tree.tokens.items(.tag);
    var out: std.ArrayList([]const u8) = .empty;
    for (tags, 0..) |tag, index| {
        const token: std.zig.Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
        if (tag != .string_literal or token < 3 or tags[token - 1] != .equal or tags[token - 2] != .identifier or tags[token - 3] != .period) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(token - 2), "path")) continue;
        const given = std.zig.string_literal.parseAlloc(a, tree.tokenSlice(token)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => continue, // No manifest Zig reads.
        };
        try out.append(a, try std.Io.Dir.path.resolveAlloc(a, &.{ directory, given }));
    }
    return out.items;
}

/// The places that name a declaration, and those where nothing says what the name names
/// (`unsure`). A place is left out of both only where something says that it names another
/// declaration, or none: what comlink cannot read is `unsure`, never passed over. A parameter, a
/// capture or a function's local is no member: only its own file can name it.
pub const References = struct { found: []const Location, unsure: []const Location };

/// The places that name the declaration at `target`, the declaration first when `declaration`
/// says so.
fn namings(self: *Workspace, a: std.mem.Allocator, target: Location, declaration: bool) (ViewError || glint.Typed.Error)!References {
    const spelling = try identifierText(a, self.current(target.file).?.parse.source[target.start..target.end]);
    // The view reads the files its roots import, which may spell the name as well: made again
    // until it reads none that does.
    var spots = try a.dupe(Spot, self.spotsOf(spelling));
    var projected = while (true) {
        // The files that spell the name, each once, and the declaration's own.
        var candidates: std.array_hash_map.Auto(FileId, void) = .empty;
        try candidates.put(a, target.file, {});
        for (spots) |spot| try candidates.put(a, self.paths.get(spot.path).?, {});
        var made = try self.view(candidates.keys());
        const after = self.spotsOf(spelling);
        if (after.len == spots.len) break made;
        made.deinit(self.gpa);
        spots = try a.dupe(Spot, after);
    };
    defer projected.deinit(self.gpa);
    const project = &projected.project;
    // One reader for every spot: what it learns of one file's types serves the next.
    var types = self.reader(&projected, a);
    defer types.deinit();
    const wanted = declaredAt(&projected, target) orelse return .{ .found = &.{}, .unsure = &.{} };
    const of_container = switch (scopeOf(project, wanted).kind) {
        .file, .container => true,
        else => false,
    };
    const builds = try otherBuilds(a, project, wanted);
    // A file that does not parse declares nothing the binder sees: a name that comes through one
    // is said to name nothing.
    const broken = for (projected.files, 0..) |_, index| {
        if (project.at(@fromBackingInt(@intCast(index))).file.tree.errors.len != 0) break true; // safe: a view's files are counted in u32
    } else false;
    var out: std.ArrayList(Location) = .empty;
    var unsure: std.ArrayList(Location) = .empty;
    if (declaration) try out.append(a, target);
    // Each file's member places by the name token they have, made once per file.
    var places: std.AutoHashMapUnmanaged(u32, std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, Place)) = .empty;
    for (spots) |spot| {
        // A cancellation point per spot: a name spelled in thousands of places is many bindings.
        try self.io.checkCancel();
        const file_id = self.paths.get(spot.path).?;
        const own_file = std.meta.eql(file_id, target.file);
        if (!of_container and !own_file) continue;
        const here = projected.idOf(file_id) orelse continue;
        const source = project.at(here);
        const tree = &source.file.tree;
        const string = tree.tokenTag(spot.token) == .string_literal;
        var start, var end = tokenSpan(tree, spot.token);
        if (own_file and start == target.start) continue;
        if (string) {
            start += 1;
            end -= 1;
        }
        const maybe: Location = .{ .file = file_id, .start = start, .end = end };
        if (tree.errors.len != 0) {
            // Nothing binds in a file that does not parse.
            if (!string) try unsure.append(a, maybe);
            continue;
        }
        if (tree.mode == .zon and !try self.zonTyped(file_id)) continue;
        const place: Place = place: {
            const found = try places.getOrPut(a, @backingInt(here));
            if (!found.found_existing) found.value_ptr.* = try memberPlaces(a, tree);
            if (found.value_ptr.get(spot.token)) |member| break :place member;
            for (source.model.references) |reference| if (reference.token == spot.token) break :place .{ .bound = reference.node };
            // Another declaration's own name, a label, a string: no use, but for an enum's tag
            // and the field of a union tagged by that enum, which are one name written twice.
            for (source.model.declarations, 0..) |declared, index| if (declared.token == spot.token) {
                if (try taggedTogether(a, project, wanted, .{ .file = here, .index = @fromBackingInt(@intCast(index)) })) try unsure.append(a, maybe); // safe: declarations are counted in u32
            };
            continue;
        };
        const before = types.written_reads;
        const decl = switch (try namedAt(&types, here, tree, place, spelling)) {
            .decl => |each| each,
            .none => {
                if (broken) try unsure.append(a, maybe);
                continue;
            },
            .unknown => {
                if (of_container or place == .asm_output) try unsure.append(a, maybe);
                continue;
            },
        };
        // The compiled types are one target's: a value they say is the Linux build's container is
        // another's in another build.
        if (builds.len != 0 and heldBy(project, builds, decl) and !try boundAlone(a, project, here, place)) {
            try unsure.append(a, maybe);
            continue;
        }
        if (!std.meta.eql(decl, wanted)) continue;
        if (place == .reflected) {
            // The string is the name, but its text is not a name's to write over as one.
            try unsure.append(a, maybe);
            continue;
        }
        try out.append(a, .{ .file = file_id, .start = start, .end = end, .written = types.written_reads != before });
    }
    // In the order of the files' names and lines, whatever order they were read in.
    std.mem.sort(Location, out.items[@intFromBool(declaration)..], self, writtenBefore);
    std.mem.sort(Location, unsure.items, self, writtenBefore);
    return .{ .found = out.items, .unsure = unsure.items };
}

/// The declaration whose name is at `at`; null where the file's text declares none there.
fn declaredAt(projected: *const View, at: Location) ?glint.binding.Decl {
    const here = projected.idOf(at.file) orelse return null;
    const source = projected.project.at(here);
    for (source.model.declarations, 0..) |declared, index| if (tokenSpan(&source.file.tree, declared.token)[0] == at.start)
        return .{ .file = here, .index = @fromBackingInt(@intCast(index)) }; // safe: declarations are counted in u32
    return null;
}

fn scopeOf(project: *const glint.Project, decl: glint.binding.Decl) *const glint.Scope {
    const model = &project.at(decl.file).model;
    return &model.scopes[@backingInt(model.declarations[@backingInt(decl.index)].scope)];
}

/// Whether binding alone says what the place names, no type asked.
fn boundAlone(a: std.mem.Allocator, project: *const glint.Project, here: glint.Project.FileId, place: Place) glint.binding.Error!bool {
    return switch (place) {
        .bound => |node| try glint.binding.definition(a, project, here, node) == .decl,
        else => false,
    };
}

/// The containers a build picks one of (`const Impl = switch (os) { .linux => Linux, else =>
/// Darwin }`), of each such choice that a container around `wanted` is one of.
fn otherBuilds(a: std.mem.Allocator, project: *const glint.Project, wanted: glint.binding.Decl) glint.binding.Error![]const glint.binding.Namespace {
    var out: std.ArrayList(glint.binding.Namespace) = .empty;
    for (0..project.sources.len) |index| {
        const here: glint.Project.FileId = @fromBackingInt(@intCast(index)); // safe: a project's files are counted in u32
        const source = project.at(here);
        const tree = &source.file.tree;
        for (source.model.declarations) |declared| {
            if (declared.kind != .variable) continue;
            const init_node = (tree.fullVarDecl(declared.node) orelse continue).ast.init_node.unwrap() orelse continue;
            const first = out.items.len;
            if (tree.fullIf(init_node)) |branch| {
                if (try namespaceOf(a, project, here, branch.ast.then_expr, 0)) |of| try out.append(a, of);
                if (branch.ast.else_expr.unwrap()) |other| if (try namespaceOf(a, project, here, other, 0)) |of| try out.append(a, of);
            } else if (tree.fullSwitch(init_node)) |choice| {
                for (choice.ast.cases) |case| if (try namespaceOf(a, project, here, tree.fullSwitchCase(case).?.ast.target_expr, 0)) |of| try out.append(a, of);
            } else continue;
            if (out.items.len - first < 2 or !heldBy(project, out.items[first..], wanted)) out.shrinkRetainingCapacity(first);
        }
    }
    return out.items;
}

/// The container the expression at `node` is, by binding alone: one written there, a file it
/// imports, or what a name leads to; null for any other, or one that is not read.
fn namespaceOf(a: std.mem.Allocator, project: *const glint.Project, here: glint.Project.FileId, node: std.zig.Ast.Node.Index, depth: usize) glint.binding.Error!?glint.binding.Namespace {
    if (depth == 32) return null; // A chain Zig refuses, or one longer than anyone writes.
    const source = project.at(here);
    const tree = &source.file.tree;
    switch (tree.nodeTag(node)) {
        .identifier, .field_access => {
            const decl = switch (try glint.binding.definition(a, project, here, node)) {
                .decl => |decl| decl,
                else => return null,
            };
            const owner = project.at(decl.file);
            const variable = owner.file.tree.fullVarDecl(owner.model.declarations[@backingInt(decl.index)].node) orelse return null;
            return namespaceOf(a, project, decl.file, variable.ast.init_node.unwrap() orelse return null, depth + 1);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            const token = tree.nodeMainToken(node);
            if (!std.mem.eql(u8, tree.tokenSlice(token), "@import") or tree.tokenTag(token + 2) != .string_literal) return null;
            const spelling = std.zig.string_literal.parseAlloc(a, tree.tokenSlice(token + 2)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidLiteral => return null,
            };
            for (project.imports) |edge| if (edge.from == here and std.mem.eql(u8, edge.spelling, spelling))
                return glint.binding.rootOf(project, edge.target);
            return null;
        },
        else => {
            for (source.model.scopes) |scope| if (scope.kind == .container and scope.node == node) return .{ .file = here, .scope = scope.id };
            return null;
        },
    }
}

/// Whether one of `namespaces` holds `decl`, itself or through the containers around it.
fn heldBy(project: *const glint.Project, namespaces: []const glint.binding.Namespace, decl: glint.binding.Decl) bool {
    const model = &project.at(decl.file).model;
    var at: ?ScopeId = model.declarations[@backingInt(decl.index)].scope;
    while (at) |scope| : (at = model.scopes[@backingInt(scope)].parent) for (namespaces) |each| {
        if (std.meta.eql(each, .{ .file = decl.file, .scope = scope })) return true;
    };
    return false;
}

/// Whether one is an enum's tag and the other the field of a union tagged by that enum, or by one
/// that is not read.
fn taggedTogether(a: std.mem.Allocator, project: *const glint.Project, one: glint.binding.Decl, other: glint.binding.Decl) glint.binding.Error!bool {
    for ([_][2]glint.binding.Decl{ .{ one, other }, .{ other, one } }) |pair| {
        const tag, const field = pair;
        const keyword_of, _ = containerOf(project, tag) orelse continue;
        const union_keyword, const argument = containerOf(project, field) orelse continue;
        if (keyword_of != .keyword_enum or union_keyword != .keyword_union) continue;
        const by = argument orelse continue;
        const of = try namespaceOf(a, project, field.file, by, 0) orelse return true;
        return std.meta.eql(of, .{ .file = tag.file, .scope = scopeOf(project, tag).id });
    }
    return false;
}

/// The keyword of the container `decl` is a field of, and its argument (`union(E)`'s `E`).
fn containerOf(project: *const glint.Project, decl: glint.binding.Decl) ?struct { std.zig.Token.Tag, ?std.zig.Ast.Node.Index } {
    const source = project.at(decl.file);
    if (source.model.declarations[@backingInt(decl.index)].kind != .field) return null;
    const scope = scopeOf(project, decl);
    if (scope.kind != .container) return null;
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    const container = source.file.tree.fullContainerDecl(&buffer, scope.node) orelse return null;
    return .{ source.file.tree.tokenTag(container.ast.main_token), container.ast.arg.unwrap() };
}

/// Whether a file gives the ZON file `id` a type where it imports it (`const c: Config =
/// @import("c.zon")`), so its names are that type's fields. A `const c = @import("c.zon");` alone
/// makes a type of its own.
fn zonTyped(self: *Workspace, id: FileId) Names.InternError!bool {
    var each = self.paths.valueIterator();
    while (each.next()) |importer| {
        const generation = self.current(importer.*) orelse continue;
        const imports_it = for (generation.imports) |import| {
            if (import.target) |target| if (std.meta.eql(target, id)) break true;
        } else false;
        if (!imports_it) continue;
        const tree = &generation.parse.tree;
        const tags = tree.tokens.items(.tag);
        const name = std.Io.Dir.path.basename(self.path(id));
        for (tags, 0..) |tag, index| {
            const token: std.zig.Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
            if (tag != .builtin or index + 2 >= tags.len or !std.mem.eql(u8, tree.tokenSlice(token), "@import")) continue;
            if (std.mem.find(u8, tree.tokenSlice(token + 2), name) == null) continue;
            const untyped = index >= 3 and tags[index - 1] == .equal and tags[index - 2] == .identifier and (tags[index - 3] == .keyword_const or tags[index - 3] == .keyword_var);
            if (!untyped) return true;
        }
    }
    return false;
}

fn writtenBefore(self: *Workspace, left: Location, right: Location) bool {
    return switch (std.mem.order(u8, self.path(left.file), self.path(right.file))) {
        .lt => true,
        .gt => false,
        .eq => left.start < right.start,
    };
}

/// A declaration as the symbol and call queries give it: `outline.Symbol`'s spans and kind in
/// `file`, and the name of the declaration it is written in. A file is one of its own.
pub const Item = struct {
    file: FileId,
    name: []const u8,
    kind: outline.Kind,
    start: u32,
    end: u32,
    name_start: u32,
    name_end: u32,
    container: ?[]const u8 = null,

    fn of(file_id: FileId, symbols_of: []const outline.Symbol, index: u32) Item {
        const symbol = symbols_of[index];
        return .{
            .file = file_id,
            .name = symbol.name,
            .kind = symbol.kind,
            .start = symbol.start,
            .end = symbol.end,
            .name_start = symbol.name_start,
            .name_end = symbol.name_end,
            .container = if (symbol.parent) |parent| symbols_of[parent].name else null,
        };
    }
};

/// What `id`'s text declares; none for a file with no text or one that does not parse.
pub fn outlineOf(self: *Workspace, a: std.mem.Allocator, id: FileId) std.mem.Allocator.Error![]const outline.Symbol {
    const generation = self.current(id) orelse return &.{};
    return outline.of(a, &generation.parse.tree);
}

/// Reads the packages of the open documents and the ones the folders open are in, and names their
/// directories.
fn readOpen(self: *Workspace, a: std.mem.Allocator) PackageError![]const []const u8 {
    var directories: std.array_hash_map.String(void) = .empty;
    var open: std.ArrayList(FileId) = .empty;
    var known = self.paths.valueIterator();
    while (known.next()) |id| if (self.record(id.*).version != null) try open.append(a, id.*);
    for (open.items) |id| {
        try self.readPackage(a, id);
        const own = self.path(id);
        try directories.put(a, try self.packageOf(a, own) orelse std.Io.Dir.path.dirname(own) orelse own, {});
    }
    for (self.folders.items) |folder| if (try self.packageOf(a, try std.Io.Dir.path.join(a, &.{ folder.root, "build.zig" }))) |directory| {
        try self.readDirectory(a, directory, true);
        try directories.put(a, directory, {});
    };
    return directories.keys();
}

/// Every declaration whose name `query` is part of, whatever the case, in the packages of the
/// open documents and in the package at each folder open, where it is one: the names equal to
/// `query` first, then those it starts, then the rest, each in the order of their files and lines.
/// With a dot, what stands before the last one is what the name is written in, from the inside out:
/// containers, functions, then the file without its extension (`Workspace.rename`,
/// `Workspace.Module.Binding`). An empty `query` is part of every name. Null where no document is
/// open and no folder is in a package: there is nothing to search.
pub fn symbols(self: *Workspace, a: std.mem.Allocator, query: []const u8) PackageError!?[]const Item {
    const directories = try self.readOpen(a);
    if (directories.len == 0) return null;
    const dot = std.mem.findScalarLast(u8, query, '.');
    const holders: []const u8 = if (dot) |at| query[0..at] else "";
    const wanted = if (dot) |at| query[at + 1 ..] else query;

    const Ranked = struct { item: Item, rank: u2, path: []const u8 };
    var out: std.ArrayList(Ranked) = .empty;
    var known = self.paths.valueIterator();
    while (known.next()) |id| {
        try self.io.checkCancel();
        const own = self.path(id.*);
        const searched = for (directories) |directory| {
            if (within(directory, own)) break true;
        } else false;
        if (!searched or self.current(id.*) == null) continue;
        const declared = try self.outlineOf(a, id.*);
        for (declared, 0..) |symbol, index| {
            const at = std.ascii.findIgnoreCase(symbol.name, wanted) orelse continue;
            if (!writtenIn(declared, symbol, std.Io.Dir.path.stem(own), holders)) continue;
            try out.append(a, .{ .item = .of(id.*, declared, @intCast(index)), .path = own, .rank = if (at != 0) 2 else if (symbol.name.len != wanted.len) 1 else 0 }); // safe: fewer declarations than nodes
        }
    }
    std.mem.sort(Ranked, out.items, {}, struct {
        fn less(_: void, left: Ranked, right: Ranked) bool {
            if (left.rank != right.rank) return left.rank < right.rank;
            return switch (std.mem.order(u8, left.path, right.path)) {
                .lt => true,
                .gt => false,
                .eq => left.item.start < right.item.start,
            };
        }
    }.less);
    const items = try a.alloc(Item, out.items.len);
    for (items, out.items) |*item, each| item.* = each.item;
    return items;
}

/// Whether what `symbol` is written in, from the inside out and its file last, is named by the
/// parts of `holders` from the last to the first.
fn writtenIn(declared: []const outline.Symbol, symbol: outline.Symbol, stem: []const u8, holders: []const u8) bool {
    if (holders.len == 0) return true;
    var parts = std.mem.splitBackwardsScalar(u8, holders, '.');
    var at = symbol.parent;
    while (parts.next()) |part| {
        const index = at orelse return std.ascii.eqlIgnoreCase(part, stem) and parts.next() == null;
        if (!std.ascii.eqlIgnoreCase(part, declared[index].name)) return false;
        at = declared[index].parent;
    }
    return true;
}

/// The function or test the name at byte `at` of `id` names, itself or through the constants that
/// are another name of it (`const parse = @import("a.zig").parse;`), which the call hierarchy
/// starts at; null where it names anything else.
pub fn callable(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (ViewError || glint.Typed.Error)!?Item {
    var file_id = id;
    var place = at;
    for (0..32) |_| { // Longer than any chain of names is written; Zig refuses a cycle.
        const target = try self.definition(a, file_id, place) orelse {
            // A test's name is no declaration's.
            const declared = try self.outlineOf(a, file_id);
            for (declared, 0..) |symbol, index| if (symbol.kind == .@"test" and symbol.name_start <= place and place <= symbol.name_end)
                return .of(file_id, declared, @intCast(index)); // safe: fewer declarations than nodes
            return null;
        };
        if (target.start == target.end) return null;
        const declared = try self.outlineOf(a, target.file);
        const index: u32 = for (declared, 0..) |symbol, index| {
            if (symbol.name_start == target.start) break @intCast(index); // safe: as above
        } else return null;
        if (declared[index].runs()) return .of(target.file, declared, index);
        // `const f = a.b.c`: what its last name names.
        file_id = target.file;
        place = outline.aliased(&self.current(file_id).?.parse.tree, declared[index]) orelse return null;
    }
    return null;
}

/// The calls between one declaration and the one asked about: `item`, the other one, and the
/// spans of the names called, in the caller's file.
pub const Calls = struct { item: Item, at: []const Span };
/// The calls a type establishes, and those where nothing says what they name (`unsure`).
pub const Calling = struct { found: []const Calls, unsure: []const Calls };
pub const Span = struct { start: u32, end: u32 };

/// Every call of the declaration the name at byte `at` of `id` names, over the whole packages
/// `references` reads and the open documents', by the function or test each is written in, else the
/// declaration or the file whose value it is part of; a call through a constant that is another
/// name of it is one. A place that names the function and does not call it (one that passes it on)
/// is `references`' alone. The calls no type establishes are apart, `unsure`. Null as `references`.
pub fn callers(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (PackageError || ViewError || glint.Typed.Error)!?Calling {
    _ = try self.readOpen(a);
    var out: Gathered = .empty;
    var unsure: Gathered = .empty;
    const Read = struct { declared: []const outline.Symbol, called: std.AutoHashMapUnmanaged(u32, void) };
    var files: std.AutoHashMapUnmanaged(FileId, Read) = .empty;
    const Named = struct { file: FileId, at: u32 };
    var names: std.array_hash_map.Auto(Named, void) = .empty;
    try names.put(a, .{ .file = id, .at = @intCast(at) }, {}); // safe: a source is under 4 GiB
    var next: usize = 0;
    while (next < names.count()) : (next += 1) {
        const name = names.keys()[next];
        const places = try self.references(a, name.file, name.at, false) orelse if (next == 0) return null else continue;
        for ([_][]const Location{ places.found, places.unsure }, [_]*Gathered{ &out, &unsure }) |list, into| for (list) |each| {
            const tree = &self.current(each.file).?.parse.tree;
            const read = try files.getOrPut(a, each.file);
            if (!read.found_existing) {
                read.value_ptr.* = .{ .declared = try self.outlineOf(a, each.file), .called = .empty };
                for (try outline.calls(a, tree)) |token| try read.value_ptr.called.put(a, tree.tokenStart(token), {});
            }
            const declared = read.value_ptr.declared;
            if (read.value_ptr.called.contains(each.start)) {
                const caller: Item = if (outline.holder(declared, each.start)) |index| .of(each.file, declared, index) else self.fileItem(each.file);
                try gather(a, into, caller, .{ .start = each.start, .end = each.end });
            } else if (into == &out) if (outline.innermost(declared, each.start)) |index| {
                if (outline.aliased(tree, declared[index])) |value| if (value == each.start) try names.put(a, .{ .file = each.file, .at = declared[index].name_start }, {});
            };
        };
    }
    return .{ .found = try finish(a, &out), .unsure = try finish(a, &unsure) };
}

/// Every call written in the declaration at byte `at` of `id`, in any that `callers` names one by,
/// or, for null, in none of the file's; those of a function declared in it are left to that one.
/// By the declaration each calls: a call no type establishes is `unsure`, and its `item` is the
/// name where it is called.
pub fn callees(self: *Workspace, a: std.mem.Allocator, id: FileId, at: ?usize) (ViewError || glint.Typed.Error)!Calling {
    var projected = try self.view(&.{id});
    defer projected.deinit(self.gpa);
    const project = &projected.project;
    const here = projected.idOf(id).?;
    const source = project.at(here);
    const tree = &source.file.tree;
    const declared = try outline.of(a, tree);
    const caller: ?u32 = if (at) |place| outline.holder(declared, place) orelse return .{ .found = &.{}, .unsure = &.{} } else null;
    var types = self.reader(&projected, a);
    defer types.deinit();
    const members = try memberPlaces(a, tree);
    var outlines: std.AutoHashMapUnmanaged(FileId, []const outline.Symbol) = .empty;
    var out: Gathered = .empty;
    var unsure: Gathered = .empty;
    for (try outline.calls(a, tree)) |token| {
        const start, const end = tokenSpan(tree, token);
        if (outline.holder(declared, start) != caller) continue;
        try self.io.checkCancel();
        const place: ?Place = members.get(token) orelse for (source.model.references) |reference| {
            if (reference.token == token) break .{ .bound = reference.node };
        } else null;
        const decl_called: ?glint.binding.Decl = if (place) |found| switch (try namedAt(&types, here, tree, found, try identifierText(a, tree.tokenSlice(token)))) {
            .decl => |decl| decl,
            else => null,
        } else null;
        const item: Item = if (decl_called) |decl| item: {
            const owner = project.at(decl.file);
            const target = projected.fileOf(decl.file);
            const name_start, const name_end = tokenSpan(&owner.file.tree, owner.model.declarations[@backingInt(decl.index)].token);
            const read = try outlines.getOrPut(a, target);
            if (!read.found_existing) read.value_ptr.* = try outline.of(a, &owner.file.tree);
            for (read.value_ptr.*, 0..) |symbol, index| if (symbol.name_start == name_start)
                break :item .of(target, read.value_ptr.*, @intCast(index)); // safe: fewer declarations than nodes
            // A parameter, a capture or a local that holds a function.
            break :item .{ .file = target, .name = owner.file.tree.source[name_start..name_end], .kind = .variable, .start = name_start, .end = name_end, .name_start = name_start, .name_end = name_end };
        } else .{ .file = id, .name = tree.tokenSlice(token), .kind = .function, .start = start, .end = end, .name_start = start, .name_end = end };
        try gather(a, if (decl_called == null) &unsure else &out, item, .{ .start = start, .end = end });
    }
    return .{ .found = try finish(a, &out), .unsure = try finish(a, &unsure) };
}

/// A file as the item its own code is in: a call in no declaration of it.
fn fileItem(self: *Workspace, id: FileId) Item {
    const length = self.current(id).?.parse.source.len;
    return .{ .file = id, .name = std.Io.Dir.path.basename(self.path(id)), .kind = .file, .start = 0, .end = @intCast(length), .name_start = 0, .name_end = 0 }; // safe: a source is under 4 GiB
}

const Gathered = std.array_hash_map.Auto(struct { file: FileId, start: u32 }, struct { item: Item, at: std.ArrayList(Span) });

fn gather(a: std.mem.Allocator, out: *Gathered, item: Item, span: Span) std.mem.Allocator.Error!void {
    const found = try out.getOrPut(a, .{ .file = item.file, .start = item.name_start });
    if (!found.found_existing) found.value_ptr.* = .{ .item = item, .at = .empty };
    try found.value_ptr.at.append(a, span);
}

fn finish(a: std.mem.Allocator, out: *const Gathered) std.mem.Allocator.Error![]const Calls {
    const calls = try a.alloc(Calls, out.count());
    for (calls, out.values()) |*each, gathered| each.* = .{ .item = gathered.item, .at = gathered.at.items };
    return calls;
}

/// What `rename` makes of a name: the places to write the new name over, or why it renames none.
pub const Renamed = union(enum) { edits: []const Location, refused: []const u8 };

/// Renames the declaration the name at byte `at` of `id` names to `new_name`: the declaration's
/// own name and every place `references` finds. Refused, with why, where the result could be
/// wrong or is not the project's to change: a `new_name` Zig takes as no declaration's name, a
/// declaration outside the folders open (Zig's library, a dependency), a file spelling the name
/// that does not parse, a declaration `new_name` would collide with or shadow, and, for a
/// container's member, a place spelling the name as a member where no type says what it names.
/// Null where the name is no declaration's.
pub fn rename(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize, new_name: []const u8) (PackageError || ViewError || glint.Typed.Error)!?Renamed {
    const target = try self.wholeDefinition(a, id, at) orelse return null;
    if (try self.refusal(a, id, target)) |why| return .{ .refused = why };
    if (!std.zig.isValidId(new_name) or std.zig.primitives.isPrimitive(new_name) or std.mem.eql(u8, new_name, "_"))
        return .{ .refused = try a.print("`{s}` is no name Zig takes for a declaration", .{new_name}) };
    const spelling = self.current(target.file).?.parse.source[target.start..target.end];
    if (std.mem.eql(u8, spelling, new_name)) return .{ .edits = &.{} };
    var projected = try self.view(&.{target.file});
    defer projected.deinit(self.gpa);
    const owner = projected.project.at(projected.idOf(target.file).?);
    const model = &owner.model;
    const declared = for (model.declarations) |each| {
        if (tokenSpan(&owner.file.tree, each.token)[0] == target.start) break each;
    } else return null;
    if (collision(model, declared, new_name)) |other| {
        const line = std.zig.findLineColumn(owner.file.tree.source, tokenSpan(&owner.file.tree, other.token)[0]).line;
        return .{ .refused = try a.print("`{s}` would collide with the `{s}` declared at line {d}", .{ new_name, new_name, line + 1 }) };
    }
    const found = try self.namings(a, target, true);
    if (found.unsure.len != 0) {
        const first = found.unsure[0];
        const where = std.zig.findLineColumn(self.current(first.file).?.parse.source, first.start);
        return .{ .refused = try a.print("{s}:{d}:{d} spells `{s}` where no type says what it names, and could be a use left behind", .{ self.path(first.file), where.line + 1, where.column + 1, spelling }) };
    }
    return .{ .edits = found.found };
}

/// The identifier at byte `at` of `id`, as it is written; null where there is none.
pub fn nameAt(self: *Workspace, id: FileId, at: usize) ?[]const u8 {
    const tree = &(self.current(id) orelse return null).parse.tree;
    const token = tokenAt(tree, at) orelse return null;
    return if (tree.tokenTag(token) == .identifier) tree.tokenSlice(token) else null;
}

/// The span of the name at byte `at` of `id`, where `rename` could rename the declaration it
/// names, or why not: what `rename` refuses before it knows the new name. Null where the name is
/// no declaration's.
pub const Renaming = union(enum) { name: [2]u32, refused: []const u8 };

pub fn renaming(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (PackageError || ViewError || glint.Typed.Error)!?Renaming {
    const target = try self.wholeDefinition(a, id, at) orelse return null;
    if (try self.refusal(a, id, target)) |why| return .{ .refused = why };
    const tree = &self.current(id).?.parse.tree;
    return .{ .name = tokenSpan(tree, tokenAt(tree, at) orelse return null) };
}

/// Why the declaration at `target` may not be renamed whatever the new name, if it may not.
fn refusal(self: *Workspace, a: std.mem.Allocator, id: FileId, target: Location) (std.mem.Allocator.Error || std.Io.Cancelable)!?[]const u8 {
    if (target.start == target.end) return "an @import's file is renamed by moving the file";
    const allowed = if (self.folders.items.len != 0) for (self.folders.items) |folder| {
        if (within(folder.root, self.path(target.file))) break true;
    } else false else alone: {
        // A session with no folder changes the package the file asked from is in, or its directory.
        const own = self.path(id);
        break :alone within(try self.packageOf(a, own) orelse std.Io.Dir.path.dirname(own) orelse own, self.path(target.file));
    };
    if (!allowed)
        return try a.print("it is declared in {s}, outside the project", .{self.path(target.file)});
    const spelling = identifierText(a, self.current(target.file).?.parse.source[target.start..target.end]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidIdentifier => aegis.assert.never("a file with an identifier Zig refuses is never read"),
    };
    // A file that does not parse binds no name for certain: a use there could be left behind.
    for (self.spotsOf(spelling)) |spot| {
        const each = self.paths.get(spot.path).?;
        if (self.current(each).?.parse.tree.errors.len != 0)
            return try a.print("{s} does not parse, so a use of `{s}` there could be left behind", .{ self.path(each), spelling });
    }
    return null;
}

/// A declaration of `model` named `new_name` that `declared` renamed so would collide with: one
/// of its own scope (a container's member, a block's local), or, where neither is a field, one of
/// a scope that holds its scope or that its scope holds, which Zig refuses as shadowing.
fn collision(model: *const Model, declared: Declaration, new_name: []const u8) ?Declaration {
    for (model.declarations) |other| {
        if (!std.mem.eql(u8, other.name, new_name)) continue;
        if (other.scope == declared.scope) return other;
        if (declared.kind == .field or other.kind == .field) continue;
        if (holds(model, other.scope, declared.scope) or holds(model, declared.scope, other.scope)) return other;
    }
    return null;
}

/// Whether scope `outer` is `inner` or holds it.
fn holds(model: *const Model, outer: ScopeId, inner: ScopeId) bool {
    var at: ?ScopeId = inner;
    while (at) |each| : (at = model.scopes[@backingInt(each)].parent) if (each == outer) return true;
    return false;
}

/// How a name token names a declaration: through the binder (a name the model keeps as a
/// reference, or a member access), or as a member of its place's type: an enum literal, or a
/// struct literal's field name (`init`, the literal). `reflected` is a string that names a member
/// for a builtin (`@field(x, "count")`, the builtin's call), and `asm_output` the variable an
/// assembly's output writes, which no node is.
pub const Place = union(enum) {
    bound: std.zig.Ast.Node.Index,
    enum_literal: std.zig.Ast.Node.Index,
    init: std.zig.Ast.Node.Index,
    reflected: std.zig.Ast.Node.Index,
    asm_output,
};

/// The builtins that take a member's name as a string.
const reflecting = [_][]const u8{ "@field", "@FieldType", "@fieldParentPtr", "@hasDecl", "@hasField", "@offsetOf", "@bitOffsetOf", "@unionInit" };

/// Each member place of `tree` by the name token it has: member accesses, enum literals, struct
/// literals' field names, and the names builtins and assembly take.
pub fn memberPlaces(a: std.mem.Allocator, tree: *const std.zig.Ast) std.mem.Allocator.Error!std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, Place) {
    var out: std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, Place) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, position| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(position)); // safe: a tree's nodes are counted in u32
        switch (tag) {
            .field_access => try out.put(a, tree.nodeData(node).node_and_token[1], .{ .bound = node }),
            .enum_literal => try out.put(a, tree.nodeMainToken(node), .{ .enum_literal = node }),
            // `[name] "=r" (variable)`: the variable is the token before the parenthesis.
            .asm_output => if (tree.nodeData(node).opt_node_and_token[0] == .none) try out.put(a, tree.nodeData(node).opt_node_and_token[1] - 1, .asm_output),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const called = tree.tokenSlice(tree.nodeMainToken(node));
                for (reflecting) |each| {
                    if (std.mem.eql(u8, called, each)) break;
                } else continue;
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                for (tree.builtinCallParams(&buffer, node).?) |argument| if (tree.nodeTag(argument) == .string_literal)
                    try out.put(a, tree.nodeMainToken(argument), .{ .reflected = node });
            },
            else => {
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                const literal = tree.fullStructInit(&buffer, node) orelse continue;
                // `.name = value`: the name is two tokens before the value.
                for (literal.ast.fields) |field| try out.put(a, tree.firstToken(field) - 2, .{ .init = node });
            },
        }
    }
    return out;
}

/// The place a name token is: a member place (an enum literal the model also keeps as a
/// reference is typed by its place, which the binder cannot), else a reference the model keeps.
pub fn placeOf(a: std.mem.Allocator, tree: *const std.zig.Ast, model: *const Model, token: std.zig.Ast.TokenIndex) std.mem.Allocator.Error!?Place {
    if ((try memberPlaces(a, tree)).get(token)) |member| return member;
    for (model.references) |reference| if (reference.token == token) return .{ .bound = reference.node };
    return null;
}

/// The declaration a place names. A literal's member is the member of that name of its place's
/// type (a struct literal's own type, where it writes one; the call's place, for `.init(...)`); a
/// place of no known type is unknown, and so is one whose type is one of several that declare the
/// name apart. `spelling` is the name unquoted (`identifierText`).
pub fn namedAt(types: *glint.Typed, here: glint.Project.FileId, tree: *const std.zig.Ast, place: Place, spelling: []const u8) glint.Typed.Error!glint.binding.Named {
    var value = switch (place) {
        .bound => |node| return types.definition(here, node),
        .reflected => |node| return if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) types.reflected(here, node) else .{ .unknown = .unsupported },
        .asm_output => return .{ .unknown = .unsupported },
        .enum_literal => |node| held: {
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const parent = types.project.at(here).model.parentOf(node) orelse break :held try types.placeType(here, node);
            const call = tree.fullCall(&buffer, parent) orelse break :held try types.placeType(here, node);
            break :held try types.placeType(here, if (call.ast.fn_expr == node) parent else node);
        },
        .init => |node| held: {
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            const literal = tree.fullStructInit(&buffer, node).?;
            break :held if (literal.ast.type_expr.unwrap()) |written_type| try types.resolve(here, written_type) else try types.placeType(here, node);
        },
    };
    while (value == .optional or value == .error_union) value = if (value == .optional) value.optional.* else value.error_union.*;
    var held: std.ArrayList(glint.Typed.Container) = .empty;
    try types.containersOf(value, &held);
    if (held.items.len == 0) return .{ .unknown = .unresolved };
    var one: ?glint.binding.Decl = null;
    for (held.items, 0..) |each, index| {
        const decl = glint.binding.member(types.project, .{ .file = each.file, .scope = each.scope }, spelling);
        if (index != 0 and !std.meta.eql(one, decl)) return .{ .unknown = .unsupported };
        one = decl;
    }
    return .of(one);
}

test "an edit replaces a file's generation, and the parse it held leaves the store" {
    var workspace: Workspace = undefined;
    try workspace.init(std.testing.allocator, std.testing.io);
    defer workspace.deinit();
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, "const b = @import(\"b.zig\");\npub const x = b.y;\n");
    const first = workspace.current(id).?;
    try std.testing.expectEqual(@as(usize, 1), first.imports.len);
    try std.testing.expectEqualStrings("b.zig", first.imports[0].spelling);
    try std.testing.expect(std.meta.eql((try workspace.find("/w/b.zig")).?, first.imports[0].target.?));
    try workspace.update(id, "pub const x = 1;\n");
    try std.testing.expectEqual(@as(usize, 0), workspace.current(id).?.imports.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.generations.len());
    try std.testing.expect(try workspace.find("/w/a.zig") != null);
}

test "a name, a member access through an import and a declaration's own name each find their declaration" {
    var workspace: Workspace = undefined;
    try workspace.init(std.testing.allocator, std.testing.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = try workspace.file("/w/a.zig");
    const b = try workspace.file("/w/b.zig");
    const a_text = "const b = @import(\"b.zig\");\nconst local = 1;\npub const x = b.y + local;\n";
    const b_text = "pub const y = 2;\n";
    try workspace.update(b, b_text);
    try workspace.update(a, a_text);
    // `b.y`: the `y` of b.zig.
    const member = (try workspace.definition(arena.allocator(), a, std.mem.find(u8, a_text, "b.y").? + 2)).?;
    try std.testing.expect(std.meta.eql(member.file, b));
    try std.testing.expectEqualStrings("y", b_text[member.start..member.end]);
    // `local`, the cursor just past it.
    const use = std.mem.findLast(u8, a_text, "local").?;
    const name = (try workspace.definition(arena.allocator(), a, use + "local".len)).?;
    try std.testing.expect(std.meta.eql(name.file, a));
    try std.testing.expectEqual(std.mem.find(u8, a_text, "local").?, name.start);
    // `"b.zig"`: the file.
    const import = (try workspace.definition(arena.allocator(), a, std.mem.find(u8, a_text, "\"b.zig\"").? + 1)).?;
    try std.testing.expect(std.meta.eql(import.file, b));
    // A keyword names nothing.
    try std.testing.expect(try workspace.definition(arena.allocator(), a, 1) == null);
}

test "references are the names and member accesses that bind to the declaration, across files, and no other that spells it" {
    var workspace: Workspace = undefined;
    try workspace.init(std.testing.allocator, std.testing.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = try workspace.file("/w/a.zig");
    const b = try workspace.file("/w/b.zig");
    const b_text = "pub const y = 2;\nconst z = y;\n";
    const a_text = "const b = @import(\"b.zig\");\nconst y = 1;\npub const x = b.y + y;\n";
    try workspace.update(b, b_text);
    try workspace.update(a, a_text);
    const found = (try workspace.references(arena.allocator(), b, std.mem.find(u8, b_text, "y").?, true)).?.found;
    try std.testing.expectEqual(@as(usize, 3), found.len);
    // The declaration, `z = y` in b.zig, and `b.y` in a.zig; a.zig's own `y` binds elsewhere.
    try std.testing.expect(std.meta.eql(found[0].file, b));
    var in_a: usize = 0;
    for (found) |each| if (std.meta.eql(each.file, a)) {
        in_a += 1;
        try std.testing.expectEqual(std.mem.find(u8, a_text, "b.y").? + 2, each.start);
    };
    try std.testing.expectEqual(@as(usize, 1), in_a);
    // An edit that drops the use takes it out of the index.
    try workspace.update(a, "pub const x = 1;\n");
    try std.testing.expectEqual(@as(usize, 2), (try workspace.references(arena.allocator(), b, 10, true)).?.found.len);
    try std.testing.expectEqual(@as(usize, 1), (try workspace.references(arena.allocator(), b, 10, false)).?.found.len);
}

test "a member of a value the compilation never typed is found through the type its source writes, and says so" {
    var workspace: Workspace = undefined;
    try workspace.init(std.testing.allocator, std.testing.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = try workspace.file("/w/a.zig");
    const b = try workspace.file("/w/b.zig");
    const b_text =
        \\pub const Index = struct {
        \\    count: u32 = 0,
        \\    pub fn update(self: *Index) void {
        \\        self.count += 1;
        \\    }
        \\    pub fn twice(self: *Index) void {
        \\        self.update();
        \\        self.update();
        \\    }
        \\};
        \\
    ;
    const a_text =
        \\const b = @import("b.zig");
        \\fn touch(index: *b.Index) void {
        \\    index.update();
        \\}
        \\fn other(thing: anytype) void {
        \\    thing.update();
        \\}
        \\
    ;
    try workspace.update(b, b_text);
    try workspace.update(a, a_text);
    const declared = std.mem.find(u8, b_text, "update").?;
    // `self.update`: the parameter writes `*Index`, so its `update`; the answer says so.
    const member = (try workspace.definition(arena.allocator(), b, std.mem.find(u8, b_text, "self.update").? + "self.".len)).?;
    try std.testing.expect(std.meta.eql(member.file, b));
    try std.testing.expectEqual(declared, member.start);
    try std.testing.expect(member.written);
    // Through an import, `index: *b.Index`.
    const across = (try workspace.definition(arena.allocator(), a, std.mem.find(u8, a_text, "index.update").? + "index.".len)).?;
    try std.testing.expect(std.meta.eql(across.file, b));
    try std.testing.expectEqual(declared, across.start);
    try std.testing.expect(across.written);
    // An `anytype` parameter writes no type: nothing is guessed.
    try std.testing.expect(try workspace.definition(arena.allocator(), a, std.mem.find(u8, a_text, "thing.update").? + "thing.".len) == null);
    // A name binding finds alone needs no written type.
    const field = (try workspace.definition(arena.allocator(), b, std.mem.find(u8, b_text, "*Index").? + 1)).?;
    try std.testing.expect(!field.written);
    // References: the declaration, both `self.update`s and `index.update`; then `thing.update`,
    // which may name it, marked.
    const all = (try workspace.references(arena.allocator(), b, declared, true)).?;
    try std.testing.expectEqual(@as(usize, 1), all.unsure.len);
    try std.testing.expectEqual(std.mem.find(u8, a_text, "thing.update").? + "thing.".len, all.unsure[0].start);
    const found = all.found;
    try std.testing.expectEqual(@as(usize, 4), found.len);
    try std.testing.expect(!found[0].written);
    var in_a: usize = 0;
    for (found[1..]) |each| {
        try std.testing.expect(each.written);
        if (!std.meta.eql(each.file, a)) continue;
        in_a += 1;
        try std.testing.expectEqual(std.mem.find(u8, a_text, "index.update").? + "index.".len, each.start);
    }
    try std.testing.expectEqual(@as(usize, 1), in_a);
}

test "every spelling of a path names one file: an editor's URI and an import's resolved path meet" {
    var workspace: Workspace = undefined;
    try workspace.init(std.testing.allocator, std.testing.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // The editor opened b.zig under one spelling; a.zig's import resolves to another.
    const b = try workspace.file("/w/sub/../b.zig");
    try std.testing.expect(std.meta.eql(b, try workspace.file("/w/./b.zig")));
    try std.testing.expect(std.meta.eql(b, (try workspace.find("/w/b.zig")).?));
    const b_text = "pub const y = 2;\n";
    try workspace.update(b, b_text);
    const a = try workspace.file("/w/a.zig");
    const a_text = "const b = @import(\"b.zig\");\npub const x = b.y;\n";
    try workspace.update(a, a_text);
    // `b.y` reaches the text the editor gave, not a file read from disk.
    const found = (try workspace.definition(arena.allocator(), a, std.mem.find(u8, a_text, "b.y").? + 2)).?;
    try std.testing.expect(std.meta.eql(found.file, b));
    try std.testing.expectEqualStrings("y", b_text[found.start..found.end]);
}

test "a project holds its files however the root and the file spell the path: Windows's separators and drive letter, a root ending in its separator" {
    const a = std.testing.allocator;
    const root = try canonicalIn(.windows, a, "d:/a/comlink/test/fixtures/basic");
    defer a.free(root);
    const cases = [_]struct { []const u8, bool }{
        .{ "D:\\a\\comlink\\test\\fixtures\\basic\\b.zig", true },
        .{ "d:/a/comlink/test/fixtures/basic/sub/c.zig", true },
        .{ "D:\\a\\comlink\\test\\fixtures\\basicx\\b.zig", false },
        .{ "D:\\a\\comlink\\test\\fixtures\\basic\\zig-pkg\\dep\\x.zig", false },
        .{ "d:/a/comlink/test/fixtures/basic/.zig-cache/o/x.zig", false },
        .{ "C:\\a\\comlink\\test\\fixtures\\basic\\b.zig", false },
    };
    for (cases) |case| {
        const held = try canonicalIn(.windows, a, case[0]);
        defer a.free(held);
        std.testing.expectEqual(case[1], withinIn(.windows, root, held)) catch |err| {
            std.debug.print("{s} under {s}\n", .{ held, root });
            return err;
        };
    }
    const drive = try canonicalIn(.windows, a, "d:/");
    defer a.free(drive);
    try std.testing.expect(withinIn(.windows, drive, "D:\\b.zig"));
    try std.testing.expect(withinIn(.posix, "/", "/w/b.zig"));
    try std.testing.expect(!withinIn(.posix, "/w", "/w/zig-pkg/dep/x.zig"));
    try std.testing.expect(withinIn(.posix, "/w", "/w/zig-pkgs/x.zig"));
}

test "a manifest names its path dependencies, and one nested past what a parser's stack holds names none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = try pathDependencies(a, "/w/app", ".{ .name = .app, .dependencies = .{ .lib = .{ .path = \"../lib\" } } }\n");
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    const lib = try std.Io.Dir.path.resolveAlloc(a, &.{"/w/lib"});
    try std.testing.expectEqualStrings(lib, paths[0]);
    const deep = try a.alloc(u8, 1 << 20);
    for (deep, 0..) |*byte, index| byte.* = if (index % 2 == 0) '.' else '{';
    try std.testing.expectEqual(@as(usize, 0), (try pathDependencies(a, "/w/app", deep)).len);
}
