//! What the files say: each file comlink reads, its current generation (one text and everything
//! made from it, in a region of its own), and the imports between files. An edit makes a new
//! generation and frees the old one whole; nothing of a generation is freed piece by piece.
//! Queries (definition, references) build a `glint.Project` over the parses they reach: a view
//! made of lookups in the store, never a re-parse.
const std = @import("std");
const aegis = @import("aegis");
const glint = @import("glint");
const gantry = @import("gantry");
const gantry_zig = @import("gantry.zig");
const Names = @import("Names.zig");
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
    /// Whether a read of the file from disk failed: nothing reads it again until it is opened.
    unreadable: bool = false,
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
};

/// An `@import` and where it leads: null for a spelling no file answers (`builtin`, a module the
/// build does not name).
pub const Import = struct { spelling: []const u8, target: ?FileId };

const Files = aegis.handle.SlotPool(File, File, .{ .generation = u32 });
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
/// The file Zig's standard library starts at, `std`'s root.
std_root: ?Name = null,
/// The configured build's modules, replaced whole when the build is read again.
modules: []const Module = &.{},
modules_arena: std.heap.ArenaAllocator,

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
        .store = .init(gpa),
        .modules_arena = .init(gpa),
    };
    errdefer self.names_region.deinit();
    self.names = try Names.init(gpa, &self.names_region);
    errdefer self.names.deinit();
    self.files = try Files.init(try aegis.Region.reserve(.init(1 << 30)), try domain.issue());
    errdefer self.files.deinit(noCleanup(File));
    self.generations = try Generations.init(try aegis.Region.reserve(.init(1 << 30)), try domain.issue());
}

fn noCleanup(comptime T: type) fn (*T) void {
    return struct {
        fn cleanup(_: *T) void {}
    }.cleanup;
}

pub fn deinit(self: *Workspace) void {
    // Every generation's parse goes back to its region before the regions end.
    var each = self.paths.valueIterator();
    while (each.next()) |id| self.retire(self.files.get(id.*) catch unreachable);
    self.store.deinit();
    self.paths.deinit(self.gpa);
    self.generations.deinit(noCleanup(Generation));
    self.files.deinit(noCleanup(File));
    self.names.deinit();
    self.names_region.deinit();
    self.modules_arena.deinit();
    self.* = undefined;
}

/// The file at the absolute path `path`, known from now on; nothing is read.
pub fn file(self: *Workspace, file_path: []const u8) (Names.InternError || Files.InsertError)!FileId {
    const name = try self.names.intern(file_path);
    const found = try self.paths.getOrPut(self.gpa, name);
    if (found.found_existing) return found.value_ptr.*;
    errdefer self.paths.removeByPtr(found.key_ptr);
    var fresh: File = .{ .path = name };
    found.value_ptr.* = try self.files.insert(&fresh);
    return found.value_ptr.*;
}

/// The file at `path` if comlink knows of it.
pub fn find(self: *const Workspace, file_path: []const u8) ?FileId {
    return self.paths.get(self.names.find(file_path) orelse return null);
}

/// The record of a file comlink knows of.
pub fn record(self: *Workspace, id: FileId) *File {
    return self.files.get(id) catch unreachable;
}

/// The path of a file comlink knows of.
pub fn path(self: *Workspace, id: FileId) []const u8 {
    return self.names.get(self.record(id).path);
}

/// The current generation of `id`, if it was read.
pub fn current(self: *Workspace, id: FileId) ?*Generation {
    const at = self.record(id).current orelse return null;
    return self.generations.get(at) catch unreachable;
}

pub const UpdateError = std.mem.Allocator.Error || aegis.Region.Error || Names.InternError || Generations.InsertError || Files.InsertError || Parse.InitError || glint.binding.Error || gantry.ImportsError || error{ InvalidInstance, OutOfMemory };

/// Makes `text` the file's current generation and frees the one before: its parse, its imports
/// and its tables in one region of their own. Nothing still reads the old generation (the
/// caller's to promise).
pub fn update(self: *Workspace, id: FileId, text: []const u8) UpdateError!void {
    // A generation's parse, model and tables grow in a bump region, so a reservation of some
    // multiple of the text holds them; address space is not memory.
    var generation: Generation = .{ .region = try aegis.Region.reserve(.init(64 * 1024 * 1024 + 96 * text.len)), .parse = undefined, .imports = &.{} };
    const key = self.generations.insert(&generation) catch |err| {
        generation.region.deinit();
        return err;
    };
    errdefer {
        var back: Generation = undefined;
        self.generations.remove(key, &back) catch unreachable;
        back.region.deinit();
    }
    // The region stays in its slot from here on: the parse's allocator points at it.
    const kept = self.generations.get(key) catch unreachable;
    const a = kept.region.allocator();
    kept.parse = try self.store.hold(a, text, .zig, project_options);
    errdefer self.store.remove(kept.parse);
    kept.imports = try self.importsOf(a, id, kept.parse.source);
    const owner = self.record(id);
    self.retire(owner);
    owner.current = key;
    owner.unreadable = false;
}

/// Frees the file's current generation, if it has one.
fn retire(self: *Workspace, owner: *File) void {
    const old = owner.current orelse return;
    owner.current = null;
    // The parse goes back to the region while the region is still in its slot, where its
    // allocator points; then the region leaves the slot and ends.
    self.store.remove((self.generations.get(old) catch unreachable).parse);
    var gone: Generation = undefined;
    self.generations.remove(old, &gone) catch unreachable;
    gone.region.deinit();
}

/// Forgets the editor's text of a file it closed: the file is read from disk again when a query
/// reaches it.
pub fn close(self: *Workspace, id: FileId) void {
    const owner = self.record(id);
    owner.version = null;
    self.retire(owner);
}

/// The file's text from disk, read when it has no current generation; false for a file that
/// could not be read (missing, a directory, past `max_file`).
pub fn ensureRead(self: *Workspace, id: FileId) UpdateError!bool {
    const owner = self.record(id);
    if (owner.current != null) return true;
    if (owner.unreadable) return false;
    const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, self.names.get(owner.path), self.gpa, .limited(max_file)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            owner.unreadable = true;
            return false;
        },
    };
    defer self.gpa.free(bytes);
    try self.update(id, bytes);
    return true;
}

/// Each `@import` spelling of `source` once, resolved from the file `id`.
fn importsOf(self: *Workspace, a: std.mem.Allocator, id: FileId, source: []const u8) UpdateError![]Import {
    var found = gantry.imports(self.gpa, source, .{ .frontend = gantry_zig.frontend }) catch |err| switch (err) {
        // A literal recovery cannot decode resolves to nothing; the parse reports it.
        error.InvalidEscape, error.InvalidLiteral, error.SourceTooLarge => return &.{},
        else => |other| return other,
    };
    defer found.deinit();
    var out: std.ArrayList(Import) = .empty;
    each: for (found.items()) |spec| {
        if (spec.kind != .import) continue;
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
        const directory = std.fs.path.dirname(self.path(from)) orelse return null;
        const joined = try std.fs.path.resolveAlloc(self.gpa, &.{ directory, spelling });
        defer self.gpa.free(joined);
        const target = try self.file(joined);
        // A file reached by a relative import is its importer's module's.
        const module = self.record(from).module;
        const reached = self.record(target);
        if (reached.module == null) reached.module = module;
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
        const reached = self.record(target);
        if (reached.module == null) reached.module = binding.module;
        return target;
    }
    return null;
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
    for (copied, 0..) |module, index| {
        const root = module.root orelse continue;
        self.record(try self.file(self.names.get(root))).module = @intCast(index);
    }
    self.modules_arena.deinit();
    self.modules_arena = arena;
    self.modules = copied;
}

/// Reads the project's own files, from each module root under `project_root` through their
/// imports, so each knows its module; then every file read before resolves its imports again
/// with the modules known. A dependency's files are read only as a query reaches them.
pub fn indexProject(self: *Workspace, project_root: []const u8) UpdateError!void {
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
    var each = self.paths.valueIterator();
    while (each.next()) |id| if (!seen.contains(id.*)) try self.resolveAgain(id.*);
}

/// Whether `file_path` is the project's own: under its root, outside the copies of its
/// dependencies (`zig-pkg`) and its caches.
fn within(project_root: []const u8, file_path: []const u8) bool {
    if (!std.mem.startsWith(u8, file_path, project_root)) return false;
    const rest = file_path[project_root.len..];
    if (rest.len == 0 or !std.fs.path.isSep(rest[0])) return false;
    return std.mem.find(u8, rest, "/zig-pkg/") == null and std.mem.find(u8, rest, "/.zig-cache/") == null;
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
        for (self.files, 0..) |each, index| if (std.meta.eql(each, id)) return self.project.fileAt(index) catch unreachable;
        return null;
    }

    /// The workspace file a project file is.
    pub fn fileOf(self: *const View, id: glint.Project.FileId) FileId {
        return self.files[@backingInt(id)];
    }
};

pub const ViewError = UpdateError || glint.Project.InitError || error{FileNotRead};

/// A project over `root` and every file its imports reach, each read as it is reached.
pub fn view(self: *Workspace, root: FileId) ViewError!View {
    var order: std.ArrayList(FileId) = .empty;
    errdefer order.deinit(self.gpa);
    var seen: std.AutoHashMapUnmanaged(FileId, u32) = .empty;
    defer seen.deinit(self.gpa);
    if (!try self.ensureRead(root)) return error.FileNotRead;
    try order.append(self.gpa, root);
    try seen.put(self.gpa, root, 0);
    var inputs: std.ArrayList(glint.Project.Input) = .empty;
    defer inputs.deinit(self.gpa);
    var edges: std.ArrayList(glint.Project.Import) = .empty;
    defer edges.deinit(self.gpa);
    var next: usize = 0;
    while (next < order.items.len) : (next += 1) {
        const id = order.items[next];
        const generation = self.current(id).?;
        try inputs.append(self.gpa, .{ .name = self.path(id), .bytes = generation.parse.source, .kind = .zig });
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
    options.store = &self.store;
    options.files = order.items.len;
    var project = try glint.Project.init(self.gpa, inputs.items, edges.items, options);
    errdefer project.deinit();
    return .{ .project = project, .files = try order.toOwnedSlice(self.gpa) };
}

/// A span of a file: where a definition or a reference is.
pub const Location = struct { file: FileId, start: u32, end: u32 };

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

fn tokenSpan(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) struct { u32, u32 } {
    const start = tree.tokens.items(.start)[token];
    return .{ start, start + @as(u32, @intCast(tree.tokenSlice(token).len)) };
}

/// The declaration the name at byte `at` of `id` names, as binding alone finds it: an identifier,
/// a member access, a declaration's own name, or an `@import` string's file.
pub fn definition(self: *Workspace, a: std.mem.Allocator, id: FileId, at: usize) (ViewError || glint.binding.Error)!?Location {
    var projected = try self.view(id);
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
    const node = nodeOf(tree, model, token) orelse return null;
    const bound = try glint.binding.definition(a, project, here, node);
    const found = switch (bound) {
        .decl => |decl| decl,
        else => return null,
    };
    const owner = project.at(found.file);
    const declared = owner.model.declarations[@backingInt(found.index)];
    const span = tokenSpan(&owner.file.tree, declared.token);
    return .{ .file = projected.fileOf(found.file), .start = span[0], .end = span[1] };
}

/// The node a name token is: a reference the model keeps, else the member access it ends.
fn nodeOf(tree: *const std.zig.Ast, model: *const @FieldType(glint.Project.Source, "model"), token: std.zig.Ast.TokenIndex) ?std.zig.Ast.Node.Index {
    for (model.references) |reference| if (reference.token == token) return reference.node;
    const node_tags = tree.nodes.items(.tag);
    for (node_tags, 0..) |tag, index| {
        if (tag != .field_access) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(index));
        if (tree.nodeData(node).node_and_token[1] == token) return node;
    }
    return null;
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
    try std.testing.expectEqualStrings("/w/b.zig", workspace.path(first.imports[0].target.?));
    try workspace.update(id, "pub const x = 1;\n");
    try std.testing.expectEqual(@as(usize, 0), workspace.current(id).?.imports.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.generations.len());
    try std.testing.expect(workspace.find("/w/a.zig") != null);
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
