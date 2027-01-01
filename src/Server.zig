//! The dispatcher: each message from the editor in order, the lifecycle held to the protocol,
//! document changes applied to new generations, and each query (definition, references) answered
//! from the workspace by a task of its own, one at a time, which `$/cancelRequest` or an edit
//! cancels. Before `initialize` every request is refused; after `shutdown` every one but `exit`.
const std = @import("std");
const aegis = @import("aegis");
const strand = @import("strand");
const reactor = @import("reactor");
const glint = @import("glint");
const protocol = @import("protocol.zig");
const rpc = @import("rpc.zig");
const outline = @import("outline.zig");
const position = @import("position.zig");
const applied = @import("changes.zig").applied;
const uri = @import("uri.zig");
const name = @import("name.zig").name;
const Workspace = @import("Workspace.zig");
const configured = @import("configured.zig");
const compiling = @import("compiling.zig");
const faults = @import("faults.zig");
const signature = @import("signature.zig");
const tokens = @import("tokens.zig");
const type_definition = @import("type_definition.zig");
const hints = @import("hints.zig");
const highlight = @import("highlight.zig");
const filling = @import("filling.zig");
const refactor = @import("refactor.zig");
const importing = @import("importing.zig");
const fixes = @import("fixes.zig");
const action = @import("action.zig");
const words = @import("words.zig");
const selection = @import("selection.zig");
const folding = @import("folding.zig");
const testing = @import("testing.zig");
const seam = @import("input.zig");
const Policy = glint.Policy;
const Server = @This();
const log = std.log.scoped(.comlink);

/// What the program tells the server: the version `initialize` reports, as the build stamps it,
/// and the Zig it reads `std` and configures builds with.
pub const Options = struct {
    version: []const u8 = "0.0.0",
    /// Zig's library directory (`zig env`'s `lib_dir`): `std` and the test runners are there.
    zig_lib: ?[]const u8 = null,
    /// The program that configures a project's build (`zig build --listen=-`).
    zig: []const u8 = "zig",
    /// bay, which builds a package that declares development dependencies or tools (`bay dev`):
    /// its tests' modules are its development build's.
    bay: []const u8 = "bay",
    /// How long the editor stays quiet before an open document is linted: an edit or a request
    /// before then cancels the lint, which waits its turn again.
    pause: aegis.units.Duration(.millisecond, u32) = .fromRaw(300),
    /// The stack a query's or a lint's task is started on, when the server's `Io` is reactor's
    /// runtime and it reserves `answer_stacks` of this size (`Options.stack_classes`): such a
    /// task reads and lowers every file it reaches, where std's parser and AstGen and glint
    /// recurse to glint's limits (`File.Limits`). Null: `Io.concurrent`, on the stacks the
    /// `Io` gives every task.
    answer_stack: ?aegis.units.Bytes(usize) = null,
};

/// The query or lint tasks at once a runtime reserves `Options.answer_stack` for: the one
/// running, and one cancelled and still ending.
pub const answer_stacks = 2;

/// The modules a build has, or why they were not read.
pub const Configuration = anyerror!configured.Configured;

/// What the dispatcher takes, in the order it arrived: the editor's messages from the reader
/// task, and from the tasks of each folder open its build's modules and its compiles, by the folder's
/// number: one closed since takes none.
pub const Event = union(enum) {
    /// A message's body, on the server's allocator.
    message: []u8,
    /// A message went by unread (why): which, and so which document it was of, is not known.
    lost: anyerror,
    /// The stream ended, or its framing was lost (the error).
    ended: ?anyerror,
    configured: struct { folder: u32, result: Configuration },
    /// A compile of the folder's package began or ended (`compiling`).
    compile: struct { folder: u32, update: compiling.Update },
    /// The query task with this ticket has its answer.
    answered: u64,
    /// The test run with this ticket has ended.
    tested: u64,
};

/// A request answered from the workspace by a task, or an open document's lint, which no one
/// asked and which runs only when no request waits.
pub const Query = enum { definition, references, hover, completion, prepare_rename, rename, formatting, code_action, document_symbol, workspace_symbol, prepare_calls, incoming_calls, outgoing_calls, signature_help, semantic_tokens, inlay_hint, type_definition, document_highlight, folding_range, selection_range, code_lens, execute_command, lint };

/// The query each request is.
const asked_for: std.StaticStringMap(Query) = .initComptime(.{
    .{ "textDocument/definition", .definition },
    .{ "textDocument/references", .references },
    .{ "textDocument/hover", .hover },
    .{ "textDocument/completion", .completion },
    .{ "textDocument/prepareRename", .prepare_rename },
    .{ "textDocument/rename", .rename },
    .{ "textDocument/formatting", .formatting },
    .{ "textDocument/codeAction", .code_action },
    .{ "textDocument/documentSymbol", .document_symbol },
    .{ "workspace/symbol", .workspace_symbol },
    .{ "textDocument/prepareCallHierarchy", .prepare_calls },
    .{ "callHierarchy/incomingCalls", .incoming_calls },
    .{ "callHierarchy/outgoingCalls", .outgoing_calls },
    .{ "textDocument/signatureHelp", .signature_help },
    .{ "textDocument/semanticTokens/full", .semantic_tokens },
    .{ "textDocument/semanticTokens/range", .semantic_tokens },
    .{ "textDocument/inlayHint", .inlay_hint },
    .{ "textDocument/typeDefinition", .type_definition },
    .{ "textDocument/documentHighlight", .document_highlight },
    .{ "textDocument/foldingRange", .folding_range },
    .{ "textDocument/selectionRange", .selection_range },
    .{ "textDocument/codeLens", .code_lens },
    .{ "workspace/executeCommand", .execute_command },
});

/// A query asked and not yet answered: its id, kind and params, on the server's allocator; a
/// lint's id and params empty, its document `file`.
pub const Pending = struct {
    id: []u8,
    query: Query,
    params: []u8,
    file: ?Workspace.FileId = null,

    fn deinit(self: *Pending, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.params);
        self.* = undefined;
    }
};

/// What the editor takes, from the capabilities it names (`protocol.ClientCapabilities`): what comlink
/// announces to it, and how it writes the answers.
pub const Client = struct {
    /// A document's symbols as a tree, else as a list.
    symbol_tree: bool = false,
    /// Signature help; null where it takes none.
    signatures: ?Signatures = null,

    /// Semantic tokens; null where it takes none.
    colours: ?Colours = null,

    /// Inlay hints; null where it takes none.
    hints: ?struct {
        /// Whether it asks for them again when told to (`workspace/inlayHint/refresh`).
        refresh: bool,
    } = null,

    /// Go to type definition.
    type_definition: bool = false,

    /// Document highlight.
    highlights: bool = false,
    /// Whether a completion may be a snippet, its places filled in one after the other.
    snippets: bool = false,
    /// Folding ranges; null where it takes none.
    folds: ?struct {
        /// The most it takes; null for any number.
        limit: ?u32,
        /// Whether it hides whole lines alone.
        lines: bool,
    } = null,
    /// Selection ranges.
    selections: bool = false,
    /// Code actions by their kinds; null where it takes glint's fixes alone.
    actions: ?struct {
        /// Whether it shows one that cannot be made, and why.
        refused: bool,
    } = null,
    /// Whether it takes a document's edits with the version they are counted in.
    versioned: bool = false,
    /// Whether it may have several folders open, and says as they change.
    folders: bool = false,
    /// Whether it shows commands over the lines they are of, and sends those of a server back to it.
    lenses: bool = false,

    pub const Colours = struct {
        range: bool = true,
        full: bool = true,
        /// The kinds it knows: a token of another is not sent.
        kinds: std.EnumSet(tokens.Kind) = .full,
        /// Whether it has no colours of its own beneath these, so the syntax's are sent as well.
        syntax: bool = false,
        /// Whether it asks for them again when told to (`workspace/semanticTokens/refresh`).
        refresh: bool = false,
    };

    pub const Signatures = struct {
        /// A parameter as its place in the signature's label, else as its text.
        offsets: bool = false,
        /// What a doc comment is given as.
        documentation: []const u8 = "plaintext",
    };

    fn of(given: protocol.ClientCapabilities) Client {
        var client: Client = .{};
        if (given.workspace) |all| {
            client.folders = all.workspaceFolders;
            if (all.workspaceEdit) |taken| client.versioned = taken.documentChanges;
        }
        const document_features = given.textDocument orelse return client;
        if (document_features.documentSymbol) |taken| client.symbol_tree = taken.hierarchicalDocumentSymbolSupport;
        if (document_features.signatureHelp) |taken| {
            client.signatures = .{};
            if (taken.signatureInformation) |information| client.signatures = .{
                .offsets = if (information.parameterInformation) |parameter| parameter.labelOffsetSupport else false,
                .documentation = markup(information.documentationFormat),
            };
        }
        if (document_features.semanticTokens) |taken| {
            var colours: Colours = .{
                .range = protocol.ClientCapabilities.takes(taken.requests.range),
                .full = protocol.ClientCapabilities.takes(taken.requests.full),
                .kinds = .empty,
                .syntax = !taken.augmentsSyntaxTokens,
                .refresh = if (given.workspace) |all| (if (all.semanticTokens) |each| each.refreshSupport else false) else false,
            };
            for (taken.tokenTypes) |each| if (std.meta.stringToEnum(tokens.Kind, each)) |kind| colours.kinds.insert(kind);
            if (colours.range or colours.full) client.colours = colours;
        }
        if (document_features.inlayHint != null) client.hints = .{ .refresh = if (given.workspace) |all| (if (all.inlayHint) |each| each.refreshSupport else false) else false };
        client.type_definition = document_features.typeDefinition != null;
        client.highlights = document_features.documentHighlight != null;
        if (document_features.completion) |taken| if (taken.completionItem) |item| {
            client.snippets = item.snippetSupport;
        };
        if (document_features.foldingRange) |taken| client.folds = .{ .limit = taken.rangeLimit, .lines = taken.lineFoldingOnly };
        client.selections = document_features.selectionRange != null;
        client.lenses = document_features.codeLens != null and if (given.workspace) |all| all.executeCommand != null else false;
        if (document_features.codeAction) |taken| if (protocol.ClientCapabilities.takes(taken.codeActionLiteralSupport)) {
            client.actions = .{ .refused = taken.disabledSupport };
        };
        return client;
    }

    /// The first format the editor names that comlink writes; plain text where it names none.
    fn markup(formats: ?[]const []const u8) []const u8 {
        for (formats orelse &.{}) |format| for ([_][]const u8{ "markdown", "plaintext" }) |each| if (std.mem.eql(u8, format, each)) return each;
        return "plaintext";
    }

    /// What comlink answers this editor.
    fn offered(client: Client, encoding: position.Encoding) protocol.ServerCapabilities {
        return .{
            .positionEncoding = @tagName(encoding),
            .signatureHelpProvider = if (client.signatures == null) null else .{},
            .semanticTokensProvider = if (client.colours) |colours| .{
                .legend = .{ .tokenTypes = &tokens.kind_names, .tokenModifiers = &tokens.modifier_names },
                .range = colours.range,
                .full = colours.full,
            } else null,
            .inlayHintProvider = if (client.hints == null) null else true,
            .typeDefinitionProvider = if (client.type_definition) true else null,
            .documentHighlightProvider = if (client.highlights) true else null,
            .workspace = if (client.folders) .{} else null,
            .foldingRangeProvider = if (client.folds == null) null else true,
            .selectionRangeProvider = if (client.selections) true else null,
            .codeLensProvider = if (client.lenses) .{} else null,
            .executeCommandProvider = if (client.lenses) .{ .commands = &.{protocol.run_test} } else null,
            .codeActionProvider = if (client.actions == null) .{} else .{ .codeActionKinds = &.{ "quickfix", "refactor.extract", "refactor.inline", "refactor.rewrite", "source.organizeImports" } },
        };
    }
};

/// What a query task gives back: the whole reply's body on the server's allocator, or why there
/// is none (`error.Canceled` for a cancelled task). A lint's: its notifications, each framed.
pub const Answer = anyerror![]u8;

/// A directory the editor has open: its build, whose modules are read, and its package, compiled for
/// its types and errors as it is saved. Its tasks hold it, so it stays where it is on the server's
/// allocator until they end (`shutFolder`).
const Folder = struct {
    /// Its number, which its tasks' events carry.
    number: u32,
    /// What the workspace knows of it: its root, and the compiled types a query reads.
    open: Workspace.Folder,
    /// Whether it has a build, whose modules are read and which is compiled for its types.
    scripted: bool = false,
    /// Whether it is a package (its `build.zig.zon`), whose documents are linted.
    package: bool = false,
    /// The build's configuration being read, while it is.
    configuring: ?std.Io.Future(void) = null,
    /// Whether a build file was saved while the configuration was being read: it is read once more.
    configure_again: bool = false,
    /// The build's modules, read while a query ran: taken once it ends, so no query sees them change.
    held: ?Configuration = null,
    /// The build's modules the workspace has, among the other folders' (`takeModules`).
    modules: ?configured.Configured = null,
    /// The task that compiles the package as it is saved, while it runs.
    watching: ?std.Io.Future(void) = null,
    /// The saves the package's compiles have yet to take (`compiling.run`), and its one slot.
    saves: std.Io.Queue(compiling.Saved) = undefined,
    saves_slot: [1]compiling.Saved = undefined,
    /// The compiled types the workspace reads, and the newer ones a query was running when they came:
    /// taken, as the build's modules are, once it ends.
    compilation: ?*compiling.Compilation = null,
    fresh: ?*compiling.Compilation = null,
    /// The errors of the package's last compile, and those of a newer one that came while a query ran:
    /// taken once it ends.
    errors: ?compiling.Errors = null,
    fresh_errors: ?compiling.Errors = null,
    /// When the build that gave `fresh` began, and when the last one did, whatever came of it.
    fresh_began: ?std.Io.Timestamp = null,
    build_began: ?std.Io.Timestamp = null,
    /// The files saved since the last build began, which no build has compiled yet.
    uncompiled: std.AutoHashMapUnmanaged(Workspace.FileId, void) = .empty,
    /// The files saved before the running build began, compiled once it ends well.
    building: std.AutoHashMapUnmanaged(Workspace.FileId, void) = .empty,

    /// Ends its tasks. What they put in the queue before then names a folder that may be gone.
    fn halt(folder: *Folder, io: std.Io) void {
        if (folder.configuring) |*task| task.cancel(io);
        folder.configuring = null;
        if (folder.watching) |*task| task.cancel(io);
        folder.watching = null;
        if (folder.held) |result| release(result);
        folder.held = null;
    }

    /// Frees all it holds, its tasks ended.
    fn deinit(folder: *Folder, gpa: std.mem.Allocator) void {
        if (folder.modules) |*modules| modules.deinit();
        if (folder.compilation) |compilation| compilation.destroy();
        if (folder.fresh) |compilation| compilation.destroy();
        if (folder.errors) |errors| errors.deinit();
        if (folder.fresh_errors) |errors| errors.deinit();
        folder.uncompiled.deinit(gpa);
        folder.building.deinit(gpa);
    }

    /// Notes the file saved: the next build compiles it. It ends the one running, if one is, and
    /// begins the next: one, however many come.
    fn saved(folder: *Folder, gpa: std.mem.Allocator, io: std.Io, file: Workspace.FileId) std.mem.Allocator.Error!void {
        try folder.uncompiled.put(gpa, file, {});
        folder.build(io);
    }

    fn build(folder: *Folder, io: std.Io) void {
        _ = folder.saves.putUncancelable(io, &.{.saved}, 0) catch 0;
    }
};

/// A test an editor asked to have run, while it is: all it holds is on `arena`.
const TestRun = struct {
    arena: std.heap.ArenaAllocator,
    ticket: u64,
    /// The request's id.
    id: []const u8,
    asked: testing.Asked,
    task: std.Io.Future(anyerror!testing.Outcome),
};

/// The query whose task is running, and the ticket its `answered` event carries.
pub const Running = struct { pending: Pending, ticket: u64, task: std.Io.Future(Answer) };

gpa: std.mem.Allocator,
io: std.Io,
out: *std.Io.Writer,
options: Options,
workspace: Workspace,
state: enum { waiting, running, shut_down } = .waiting,
encoding: position.Encoding = .@"utf-16",
/// What the editor takes (`initialize`).
client: Client = .{},
/// The directories the editor has open, in the order they were.
folders: std.ArrayList(*Folder) = .empty,
/// The folders opened so far: the number of the last.
folders_opened: u32 = 0,
/// Whether the editor said `initialized`: a folder is started as it is opened from then on.
initialized: bool = false,
events: std.Io.Queue(Event) = undefined,
/// The query running, if one is. One runs at a time, and never beside an edit: a query reads
/// files from disk and grows the index as it goes, so it holds the workspace alone.
running: ?Running = null,
/// The test running, if one is: beside the queries, as it reads nothing of the workspace.
testing_now: ?*TestRun = null,
/// Queries waiting their turn, in the order they came.
waiting: std.ArrayList(Pending) = .empty,
/// Open documents waiting for their lint, each once, in the order they changed: one runs when
/// no query waits.
linting: std.ArrayList(Workspace.FileId) = .empty,
/// Tickets given so far: an `answered` event for a query already cancelled names an old one.
tickets: u64 = 0,
/// The requests comlink sent the editor (`ask`).
asked: u32 = 0,
/// For tests: a query task waits on it before it answers, so a test finds it still running.
gate: ?*aegis.Signal(void) = null,

pub fn init(self: *Server, gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, options: Options) (Workspace.InitError || @import("Names.zig").InternError)!void {
    self.* = .{ .gpa = gpa, .io = io, .out = out, .options = options, .workspace = undefined };
    try self.workspace.init(gpa, io);
    if (options.zig_lib) |lib| {
        const root = try std.Io.Dir.path.join(gpa, &.{ lib, "std", "std.zig" });
        defer gpa.free(root);
        self.workspace.std_root = try self.workspace.names.intern(root);
        // Where Zig's own release holds it; a package manager's may be elsewhere, and is not looked for.
        const reference = try std.Io.Dir.path.join(gpa, &.{ std.Io.Dir.path.dirname(lib) orelse lib, "doc", "langref.html" });
        defer gpa.free(reference);
        self.workspace.langref = try self.workspace.names.intern(reference);
    }
}

pub fn deinit(self: *Server) void {
    for (self.folders.items) |folder| {
        self.workspace.closeFolder(&folder.open);
        folder.deinit(self.gpa);
        self.gpa.destroy(folder);
    }
    self.folders.deinit(self.gpa);
    self.workspace.deinit();
    self.* = undefined;
}

/// Reads and answers messages until `exit`, and returns the status the process ends with: 0
/// after a `shutdown`, else 1. A stream that ends without `exit` ends as an `exit` would.
pub fn run(self: *Server, input: aegis.io.ReadEnd) !u8 {
    var storage: [64]Event = undefined;
    self.events = .init(&storage);
    var reading = try self.io.concurrent(readMessages, .{ self, input });
    defer self.drain();
    defer reading.cancel(self.io);
    return self.serve();
}

/// The dispatcher's loop: each event from `events` in order until the session ends, and the
/// status the process ends with, or `error.Canceled` once it is canceled. `run` feeds it from stdin;
/// a test may feed it itself.
pub fn serve(self: *Server) !u8 {
    defer self.abandon();
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        const event = self.events.getOne(self.io) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => return self.exitStatus(),
        };
        if (try self.step(arena.allocator(), event)) |status| return status;
    }
}

/// Takes one event; the process's status once the session ends.
pub fn step(self: *Server, a: std.mem.Allocator, event: Event) !?u8 {
    switch (event) {
        .message => |body| {
            defer self.gpa.free(body);
            return self.handle(a, body);
        },
        .lost => |why| {
            try self.unread(a, why, @errorName(why));
            return null;
        },
        .ended => |why| {
            // The stream's framing is lost: nothing after it can be read as a message.
            if (why) |err| try self.fail(a, .null, .parse_error, @errorName(err));
            return self.exitStatus();
        },
        .configured => |read| {
            const folder = self.numbered(read.folder) orelse {
                release(read.result);
                return null;
            };
            if (folder.configuring) |*task| task.await(self.io);
            folder.configuring = null;
            if (self.running != null) {
                if (folder.held) |older| release(older);
                folder.held = read.result;
            } else try self.takeConfiguration(a, folder, read.result);
            if (folder.configure_again) {
                folder.configure_again = false;
                try self.readModules(folder);
            }
        },
        .compile => |given| {
            const folder = self.numbered(given.folder) orelse {
                given.update.discard();
                return null;
            };
            try self.compiled(folder, given.update);
            try self.next(a);
        },
        .answered => |ticket| {
            const running = self.running orelse return null;
            if (running.ticket != ticket) return null; // Cancelled before this event was taken.
            self.running = null;
            var done = running;
            defer done.pending.deinit(self.gpa);
            self.buildChanged();
            if (done.pending.query == .lint) try self.published(done.task.await(self.io)) else try self.deliver(a, done.pending.id, done.task.await(self.io), .request_cancelled);
            try self.next(a);
        },
        .tested => |ticket| {
            const ran = self.testing_now orelse return null;
            if (ran.ticket != ticket) return null; // Ended before this event was taken.
            self.testing_now = null;
            defer self.freeTest(ran);
            try self.testEnded(a, ran, ran.task.await(self.io));
        },
    }
    return null;
}

/// The folder with this number; null for one closed.
fn numbered(self: *Server, number: u32) ?*Folder {
    for (self.folders.items) |folder| if (folder.number == number) return folder;
    return null;
}

/// The innermost folder that holds the file at `path`, as the workspace spells it (`Workspace.path`);
/// null for one in none.
fn folderOf(self: *Server, path: []const u8) ?*Folder {
    const open = self.workspace.folderOf(path) orelse return null;
    const folder: *Folder = @alignCast(@fieldParentPtr("open", open));
    return folder;
}

/// Opens the folder `folder_uri` names, once: a build there is read and compiled as soon as the
/// editor has said `initialized`. A URI of no file is no folder.
fn openFolder(self: *Server, a: std.mem.Allocator, folder_uri: []const u8) !void {
    const path = try uri.toPath(a, folder_uri) orelse return;
    const root = try Workspace.canonical(a, path);
    for (self.folders.items) |folder| if (std.mem.eql(u8, folder.open.root, root)) return;
    const folder = try self.gpa.create(Folder);
    errdefer self.gpa.destroy(folder);
    try self.folders.ensureUnusedCapacity(self.gpa, 1);
    folder.* = .{ .number = self.folders_opened + 1, .open = undefined };
    folder.saves = .init(&folder.saves_slot);
    try self.workspace.openFolder(&folder.open, root);
    self.folders.appendAssumeCapacity(folder);
    self.folders_opened = folder.number;
    if (self.initialized) try self.startFolder(a, folder);
}

/// Reads the folder's build and has it compiled, where it has one.
fn startFolder(self: *Server, a: std.mem.Allocator, folder: *Folder) !void {
    if (folder.scripted) return;
    const manifest = try std.Io.Dir.path.join(a, &.{ folder.open.root, Policy.manifest_path });
    folder.package = if (std.Io.Dir.cwd().access(self.io, manifest, .{})) true else |err| switch (err) {
        error.Canceled => |e| return e,
        error.FileNotFound => false,
        else => no: {
            log.warn("{s} cannot be read ({s}): its documents are not linted", .{ manifest, @errorName(err) });
            break :no false;
        },
    };
    for (try self.openIn(a, folder)) |id| try self.queueLint(id, .last);
    const script = try std.Io.Dir.path.join(a, &.{ folder.open.root, "build.zig" });
    std.Io.Dir.cwd().access(self.io, script, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.FileNotFound => return, // No build: no modules.
        else => return log.warn("{s} cannot be read ({s}): no modules", .{ script, @errorName(err) }),
    };
    folder.scripted = true;
    try self.readModules(folder);
    folder.watching = try self.io.concurrent(watchBuild, .{ self, folder });
}

/// Closes the folder `folder_uri` names, while no query runs: its tasks end, its modules are no longer
/// imported from, and what its compile and its lint said of its files is taken back. A document of it
/// that another folder holds is that one's from here on.
fn shutFolder(self: *Server, a: std.mem.Allocator, folder_uri: []const u8) !void {
    const root = try Workspace.canonical(a, try uri.toPath(a, folder_uri) orelse return);
    const index = for (self.folders.items, 0..) |folder, index| {
        if (std.mem.eql(u8, folder.open.root, root)) break index;
    } else return;
    const documents = try self.openIn(a, self.folders.items[index]);
    const folder = self.folders.orderedRemove(index);
    defer self.gpa.destroy(folder);
    defer folder.deinit(self.gpa);
    folder.halt(self.io);
    self.workspace.closeFolder(&folder.open);
    if (folder.modules != null) try self.setModules(a);
    if (folder.errors) |errors| for (errors.files) |file| {
        const id = try self.workspace.find(file.path);
        for (documents) |each| {
            if (std.meta.eql(id, each)) break;
        } else try self.publishCompiled(a, file.path, try uri.fromPath(a, file.path));
    };
    for (documents) |id| try self.publish(a, id, try uri.fromPath(a, self.workspace.path(id)));
    if (folder.package) for ([_][]const u8{ Policy.document_path, Policy.manifest_path }) |each| {
        const path = try std.Io.Dir.path.join(a, &.{ root, each });
        try self.publishCompiled(a, path, try uri.fromPath(a, path));
    };
    if (folder.modules != null or folder.compilation != null) try self.askAgain(a);
}

/// The open documents whose folder `folder` is.
fn openIn(self: *Server, a: std.mem.Allocator, folder: *Folder) std.mem.Allocator.Error![]const Workspace.FileId {
    var out: std.ArrayList(Workspace.FileId) = .empty;
    var files = self.workspace.paths.valueIterator();
    while (files.next()) |id| {
        if (self.workspace.record(id.*).version == null) continue;
        const holder = self.folderOf(self.workspace.path(id.*)) orelse continue;
        if (holder == folder) try out.append(a, id.*);
    }
    return out.items;
}

/// Ends every task and frees every query and configuration still held: the session is over.
fn abandon(self: *Server) void {
    for (self.folders.items) |folder| folder.halt(self.io);
    if (self.running) |*running| {
        if (running.task.cancel(self.io)) |body| self.gpa.free(body) else |err| log.debug("query {s} ended with the session: {s}", .{ running.pending.id, @errorName(err) });
        running.pending.deinit(self.gpa);
        self.running = null;
    }
    if (self.testing_now) |ran| {
        self.testing_now = null;
        if (ran.task.cancel(self.io)) |_| {} else |err| log.debug("a test ended with the session: {t}", .{err});
        self.freeTest(ran);
    }
    for (self.waiting.items) |*pending| pending.deinit(self.gpa);
    self.waiting.deinit(self.gpa);
    self.linting.deinit(self.gpa);
}

/// The reader task: each message from `input`, framed and bounded, to the dispatcher.
fn readMessages(self: *Server, input: aegis.io.ReadEnd) void {
    while (true) {
        const body = rpc.read(input.reader(), self.gpa) catch |err| {
            // Passed over whole: the next message begins where it ended.
            if (err == error.MessageTooLarge) {
                self.events.putOne(self.io, .{ .lost = err }) catch |closed| {
                    log.debug("a message was passed over after the session ended: {s}", .{@errorName(closed)});
                    return;
                };
                continue;
            }
            const why: ?anyerror = switch (err) {
                error.EndOfStream, error.Truncated => null,
                error.ReadFailed => |failed| switch (input.settle(failed)) {
                    // The session has ended, and takes no event more: one put in a full queue would wait for good.
                    error.Canceled => return,
                    error.ReadFailed => null,
                },
                else => err,
            };
            self.events.putOne(self.io, .{ .ended = why }) catch |closed|
                log.debug("the input ended after the session did: {s}", .{@errorName(closed)});
            return;
        };
        self.events.putOne(self.io, .{ .message = body }) catch {
            self.gpa.free(body);
            return;
        };
    }
}

/// Frees what the tasks put that the dispatcher never took: after `serve` returns, as `run`
/// does, and as a test that feeds `serve` must when the session ends before its input does.
/// Every task that puts is over by then, so what is queued is all there is; the queue closes
/// after, and a put that comes anyway fails rather than leaks.
pub fn drain(self: *Server) void {
    var batch: [16]Event = undefined;
    while (true) {
        const taken = self.events.getUncancelable(self.io, &batch, 0) catch
            aegis.assert.never("the events queue closes only once drained");
        if (taken == 0) break;
        for (batch[0..taken]) |event| switch (event) {
            .message => |body| self.gpa.free(body),
            .lost, .ended, .answered, .tested => {},
            .configured => |read| release(read.result),
            .compile => |given| given.update.discard(),
        };
    }
    self.events.close(self.io);
}

/// Frees a configuration no one will take.
fn release(result: Configuration) void {
    var taken = result catch |err| return log.debug("the build's configuration, never taken, failed: {s}", .{@errorName(err)});
    taken.deinit();
}

/// Has the folder's build configured and its modules read, or, where that is under way, once more
/// after it: it may have read a build file before its last save.
fn readModules(self: *Server, folder: *Folder) std.Io.ConcurrentError!void {
    if (folder.configuring != null) {
        folder.configure_again = true;
        return;
    }
    folder.configuring = try self.io.concurrent(configure, .{ self, folder });
}

/// The folder whose build the file `id` is part of: its `build.zig`, its `build.zig.zon`.
fn builtBy(self: *Server, a: std.mem.Allocator, id: Workspace.FileId) !?*Folder {
    for (self.folders.items) |folder| if (folder.scripted) for ([_][]const u8{ "build.zig", Policy.manifest_path }) |each| {
        if (std.mem.eql(u8, self.workspace.path(id), try std.Io.Dir.path.join(a, &.{ folder.open.root, each }))) return folder;
    };
    return null;
}

/// The configuring task: the folder's build configured and its modules read.
fn configure(self: *Server, folder: *Folder) void {
    const result: Configuration = self.readConfiguration(folder.open.root);
    self.events.putOne(self.io, .{ .configured = .{ .folder = folder.number, .result = result } }) catch |err| {
        log.debug("the build's configuration came after the session ended: {s}", .{@errorName(err)});
        release(result);
    };
}

/// The modules of the package's build, as `compiling.command` has it built: a package bay develops
/// has the ones its tests are made of too, which its development build alone names. One that does
/// not configure (no bay here, a tool not to be had) leaves the modules the package ships.
fn readConfiguration(self: *Server, root: []const u8) !configured.Configured {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const shipped: []const []const u8 = &.{ self.options.zig, "build" };
    const listening: []const []const u8 = &.{"--listen=-"};
    const command = try self.buildCommand(a, root);
    if (!std.mem.eql(u8, command[0], self.options.zig)) {
        if (configured.read(self.gpa, self.io, root, try std.mem.concat(a, []const u8, &.{ command, listening }), self.options.zig_lib)) |modules| return modules else |err| switch (err) {
            error.OutOfMemory, error.Canceled => |halt| return halt,
            else => log.warn("the development build did not configure ({s}): the modules read are the ones the package ships", .{@errorName(err)}),
        }
    }
    return configured.read(self.gpa, self.io, root, try std.mem.concat(a, []const u8, &.{ shipped, listening }), self.options.zig_lib);
}

/// The command that builds the package at `root` (`compiling.command`), by the manifest it has.
fn buildCommand(self: *Server, a: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    const manifest_path = try std.Io.Dir.path.join(a, &.{ root, Policy.manifest_path });
    const manifest = seam.file(self.io, manifest_path, a, .fromRaw(Workspace.max_file)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    return compiling.command(a, manifest, self.options.zig, self.options.bay);
}

/// The compiling task: the package's build, once and after each save, until the session ends.
fn watchBuild(self: *Server, folder: *Folder) void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    self.compilePackage(arena.allocator(), folder) catch |err| switch (err) {
        error.Canceled => {},
        else => log.warn("the package is compiled no more ({s}): types stay as they last were", .{@errorName(err)}),
    };
}

/// The cache of the builds comlink makes of the package at `root` (`compiling.Options.cache`).
fn sessionCache(a: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(a, &.{ root, ".zig-cache", "comlink", "cache" });
}

fn compilePackage(self: *Server, a: std.mem.Allocator, folder: *Folder) !void {
    const root = folder.open.root;
    const argv = try self.buildCommand(a, root);
    const cache = try sessionCache(a, root);
    try compiling.run(self.gpa, self.io, .{ .argv = argv, .root = root, .cache = cache }, &folder.saves, Sink{ .server = self, .folder = folder.number });
}

/// Where the compiling task reports: the dispatcher's queue.
const Sink = struct {
    server: *Server,
    folder: u32,

    pub fn update(sink: Sink, given: compiling.Update) void {
        sink.server.events.putOne(sink.server.io, .{ .compile = .{ .folder = sink.folder, .update = given } }) catch |err| {
            log.debug("a compile ended after the session did: {s}", .{@errorName(err)});
            given.discard();
            // The task that asked is the one to end by it.
            if (err == error.Canceled) sink.server.io.recancel();
        };
    }
};

/// Takes word of the compile of the folder's package: the files each compiles, and the types and errors it gave,
/// held until no query runs (`refresh`). The sets describe the newest types; the workspace takes
/// both together.
fn compiled(self: *Server, folder: *Folder, update: compiling.Update) !void {
    switch (update) {
        .started => |began| {
            folder.build_began = began;
            var saved = folder.uncompiled.keyIterator();
            while (saved.next()) |file| try folder.building.put(self.gpa, file.*, {});
            folder.uncompiled.clearRetainingCapacity();
        },
        .built => |built| {
            if (folder.fresh_errors) |older| older.deinit();
            folder.fresh_errors = built.errors;
            // Where nothing of it compiled as far as types, the ones before stay, for the files that
            // are as they were.
            const compilation = built.compilation orelse return self.leaveUncompiled(folder);
            if (folder.fresh) |older| older.destroy();
            folder.fresh = compilation;
            folder.fresh_began = folder.build_began;
            folder.building.clearRetainingCapacity();
        },
        .failed => try self.leaveUncompiled(folder),
    }
}

/// What the build that ended was to compile is not compiled: it waits for the next.
fn leaveUncompiled(self: *Server, folder: *Folder) !void {
    var saved = folder.building.keyIterator();
    while (saved.next()) |file| try folder.uncompiled.put(self.gpa, file.*, {});
    folder.building.clearRetainingCapacity();
}

/// Asks for a build of each folder where a query found a file changed on disk since its last one
/// began, as a save does: once for a change, whatever becomes of its build.
fn buildChanged(self: *Server) void {
    for (self.folders.items) |folder| {
        const changed = folder.open.behind orelse continue;
        folder.open.behind = null;
        if (folder.build_began) |began| if (changed.compare(.fromTimestamp(began, .exact)) == .lt) continue;
        folder.build(self.io);
    }
}

/// Gives the workspace the newest compiled types of each folder and the files they do not hold as
/// they are: only while no query runs, so none sees them change. A newer compile's errors are
/// published then.
fn refresh(self: *Server, a: std.mem.Allocator) !void {
    var typed = false;
    for (self.folders.items) |folder| {
        if (folder.fresh) |compilation| {
            typed = true;
            if (folder.compilation) |older| older.destroy();
            folder.compilation = compilation;
            folder.fresh = null;
            folder.open.compiled = compilation.roots;
            folder.open.compiled_began = folder.fresh_began;
        }
        const stale = &folder.open.stale;
        stale.clearRetainingCapacity();
        inline for (.{ &folder.uncompiled, &folder.building }) |set| {
            var each = set.keyIterator();
            while (each.next()) |file| try stale.put(self.gpa, file.*, {});
        }
        if (folder.fresh_errors) |errors| {
            const before = folder.errors;
            folder.errors = errors;
            folder.fresh_errors = null;
            defer if (before) |older| older.deinit();
            try self.publishErrors(a, if (before) |older| older.files else &.{}, errors.files);
        }
    }
    if (typed) try self.askAgain(a);
}

/// Publishes the diagnostics of each file a compile found errors in, and of each the one before
/// did: an open document's with what else is said of it, and another's alone, as it is on disk.
fn publishErrors(self: *Server, a: std.mem.Allocator, before: []const faults.File, now: []const faults.File) !void {
    for (before) |file| {
        for (now) |each| {
            if (std.mem.eql(u8, each.path, file.path)) break;
        } else try self.publishCompiled(a, file.path, try uri.fromPath(a, file.path));
    }
    for (now) |file| try self.publishCompiled(a, file.path, try uri.fromPath(a, file.path));
}

/// Publishes what the last compile says of the file at `path`, its document's own diagnostics with
/// it where that is open.
fn publishCompiled(self: *Server, a: std.mem.Allocator, path: []const u8, document_uri: []const u8) !void {
    if (try self.workspace.find(path)) |id| if (self.workspace.record(id).version != null) return self.publish(a, id, document_uri);
    try self.notify(a, "textDocument/publishDiagnostics", protocol.PublishDiagnosticsParams{ .uri = document_uri, .diagnostics = try self.compileErrors(a, path, null) });
}

/// The errors the last compile of each folder gave in the file at `path`, in `now`, the text its editor
/// holds, or in the one compiled where that is null: each where its lines are, and none whose lines
/// were edited. One several give, of a file more than one of them compiles, is given once.
fn compileErrors(self: *Server, a: std.mem.Allocator, path: []const u8, now: ?[]const u8) ![]const protocol.Diagnostic {
    var out: std.ArrayList(protocol.Diagnostic) = .empty;
    for (self.folders.items) |folder| {
        const errors = folder.errors orelse continue;
        const file = for (errors.files) |each| {
            if (std.mem.eql(u8, each.path, path)) break each;
        } else continue;
        const text = now orelse file.text;
        const lines: position.Lines = try .init(a, text, self.encoding);
        for (try faults.moved(a, file.shown, file.text, text)) |fault| {
            const range = lines.range(fault.start, fault.end);
            if (repeats(out.items, range, fault.message)) continue;
            try out.append(a, .{ .range = range, .source = errors.source, .message = fault.message, .relatedInformation = try self.notesOf(a, fault.notes) });
        }
    }
    return out.items;
}

/// Whether one of `given` says the same on the same line.
fn repeats(given: []const protocol.Diagnostic, range: protocol.Range, message: []const u8) bool {
    for (given) |each| if (each.range.start.line == range.start.line and std.mem.eql(u8, each.message, message)) return true;
    return false;
}

/// What the compiler says beside an error, each where it says it: a place in another file is the
/// one compiled. One of no place is left to the message it is beside.
fn notesOf(self: *Server, a: std.mem.Allocator, given: []const faults.Note) !?[]const protocol.Diagnostic.Related {
    var out: std.ArrayList(protocol.Diagnostic.Related) = .empty;
    for (given) |note| {
        const place = note.place orelse continue;
        // Counted in the line the compiler sent; one it did not send is counted as it is.
        const character = if (place.source_line) |line| position.position(line, place.column, self.encoding).character else place.column;
        const at: position.Position = .{ .line = place.line, .character = character };
        try out.append(a, .{ .location = .{ .uri = try uri.fromPath(a, place.path), .range = .{ .start = at, .end = at } }, .message = note.message });
    }
    return if (out.items.len == 0) null else out.items;
}

/// Takes the modules of the folder's build: each import name resolves through them from here on, and
/// the project's own files are read so each knows its module. A build that gave none to take is said
/// in the log and is no failure of the caller's, which may be in the middle of a document's edit.
fn takeConfiguration(self: *Server, a: std.mem.Allocator, folder: *Folder, result: Configuration) (std.mem.Allocator.Error || std.Io.Cancelable)!void {
    const taken = result catch |err|
        return log.warn("the build did not configure ({s}): imports of its modules stay as they last resolved", .{@errorName(err)});
    if (folder.modules) |*older| older.deinit();
    folder.modules = taken;
    self.takeModules(a, taken.modules) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |halt| return halt,
        else => log.warn("the build's modules could not all be taken ({s}): some imports of them resolve to nothing", .{@errorName(err)}),
    };
    self.askAgain(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.debug("the editor was not asked to ask again: {t}", .{err}),
    };
}

fn takeModules(self: *Server, a: std.mem.Allocator, fresh: @FieldType(configured.Configured, "modules")) !void {
    // A generated root (an options step's file) is its text, never read from disk.
    for (fresh) |given| if (given.contents) |contents| {
        if (try self.workspace.replace(try self.workspace.file(given.root.?), contents)) continue;
        log.warn("{s}, which the build generates, is past what comlink parses: nothing in it is answered about", .{given.root.?});
    };
    try self.setModules(a);
}

/// Gives the workspace the modules of every folder's build as one table, each folder's after the
/// one's before, and reads the folders' own files again for theirs.
fn setModules(self: *Server, a: std.mem.Allocator) !void {
    var modules: std.ArrayList(Workspace.Module) = .empty;
    for (self.folders.items) |folder| {
        const taken = folder.modules orelse continue;
        const first = modules.items.len;
        for (taken.modules) |given| {
            const bindings = try a.alloc(Workspace.Module.Binding, given.imports.len);
            for (bindings, given.imports) |*binding, import| binding.* = .{ .name = import.name, .module = @intCast(first + import.module) }; // safe: builds' modules are counted in u32
            try modules.append(a, .{ .root = if (given.root) |root| try self.workspace.names.intern(root) else null, .imports = bindings });
        }
    }
    try self.workspace.configure(modules.items);
    for (self.folders.items) |folder| if (folder.modules != null) try self.workspace.indexProject(folder.open.root);
}

fn exitStatus(self: *const Server) u8 {
    return if (self.state == .shut_down) 0 else 1;
}

/// Answers one message; the process's status once it is `exit`.
pub fn handle(self: *Server, a: std.mem.Allocator, body: []const u8) !?u8 {
    const envelope = protocol.read(protocol.Envelope, a, body) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try self.unread(a, err, "the message is not a JSON-RPC message");
        return null;
    };
    const method = envelope.method orelse return null; // A reply to nothing comlink asked.
    if (envelope.id) |id| {
        // A reply carries the id as it came, which only JSON can be written back as.
        _ = protocol.readExact(strand.json.Raw, a, id.bytes) catch {
            try self.fail(a, .null, .invalid_request, "the request's id is not Unicode");
            return null;
        };
        try self.request(a, id, method, envelope.params);
        return null;
    }
    if (std.mem.eql(u8, method, "exit")) return self.exitStatus();
    if (self.state != .running) return null;
    self.notification(a, method, envelope.params) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // A notification has no reply: a malformed one changes nothing.
        else => {},
    };
    // What the notification stopped or queued runs now, however it ended.
    try self.next(a);
    return null;
}

/// Refuses a message comlink could not read, `reason` said. It may have been an edit of any document:
/// none keeps the text it had (`loseDocuments`).
fn unread(self: *Server, a: std.mem.Allocator, why: anyerror, reason: []const u8) !void {
    try self.fail(a, .null, .parse_error, reason);
    if (self.state != .running) return;
    try self.settle(a, .content_modified);
    try self.loseDocuments(a, why);
    try self.next(a);
}

fn request(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, method: []const u8, params: strand.json.Raw) !void {
    if (std.mem.eql(u8, method, "initialize")) {
        if (self.state != .waiting) return self.fail(a, id, .invalid_request, "initialize was already received");
        const given = protocol.read(protocol.InitializeParams, a, params.bytes) catch
            return self.fail(a, id, .invalid_params, "initialize's params are malformed");
        const offered: []const []const u8 = if (given.capabilities.general) |general| general.positionEncodings orelse &.{} else &.{};
        self.encoding = .chosen(offered);
        self.client = .of(given.capabilities);
        self.state = .running;
        // Every folder open, to an editor that names them; else the one root it names.
        const named: []const protocol.WorkspaceFolder = given.workspaceFolders orelse &.{};
        if (named.len != 0) {
            for (named) |folder| try self.openFolder(a, folder.uri);
        } else if (given.rootUri) |root| try self.openFolder(a, root);
        for (self.folders.items) |folder| log.info("initialize: folder {s}", .{folder.open.root});
        log.info("initialize: positions in {t}", .{self.encoding});
        return self.reply(a, id, protocol.InitializeResult{
            .capabilities = self.client.offered(self.encoding),
            .serverInfo = .{ .name = name, .version = self.options.version },
        });
    }
    switch (self.state) {
        .waiting => return self.fail(a, id, .server_not_initialized, "initialize comes first"),
        .shut_down => return self.fail(a, id, .invalid_request, "the server was shut down"),
        .running => {},
    }
    if (std.mem.eql(u8, method, "shutdown")) {
        // Nothing is answered after a shutdown: what is still asked is cancelled.
        try self.settle(a, .request_cancelled);
        try self.endTest(a, "the server was shut down");
        self.linting.clearRetainingCapacity();
        self.state = .shut_down;
        return self.reply(a, id, @as(?u8, null));
    }
    const query = asked_for.get(method) orelse return self.fail(a, id, .method_not_found, method);
    {
        const kept_id = try self.gpa.dupe(u8, id.bytes);
        errdefer self.gpa.free(kept_id);
        const kept_params = try self.gpa.dupe(u8, params.bytes);
        errdefer self.gpa.free(kept_params);
        try self.waiting.append(self.gpa, .{ .id = kept_id, .query = query, .params = kept_params });
    }
    // In line, it is the queue's to free. A lint gives way to a request.
    if (self.running) |running| if (running.pending.query == .lint) try self.stop(a, .request_cancelled);
    return self.next(a);
}

/// Starts the first waiting query when none runs, and takes the build's modules first if they
/// came while one ran.
fn next(self: *Server, a: std.mem.Allocator) !void {
    if (self.running != null) return;
    for (self.folders.items) |folder| if (folder.held) |result| {
        folder.held = null;
        try self.takeConfiguration(a, folder, result);
    };
    try self.refresh(a);
    var pending = while (self.waiting.items.len != 0) {
        var first = self.waiting.orderedRemove(0);
        if (first.query != .execute_command) break first;
        defer first.deinit(self.gpa);
        try self.execute(a, first);
    } else return self.nextLint();
    self.tickets += 1;
    const task = self.startAnswer(pending) catch |err| {
        defer pending.deinit(self.gpa);
        return self.fail(a, .{ .bytes = pending.id }, .internal_error, @errorName(err));
    };
    self.running = .{ .pending = pending, .ticket = self.tickets, .task = task };
}

/// Starts `pending`'s task under the current ticket, on `Options.answer_stack` when one is set.
fn startAnswer(self: *Server, pending: Pending) std.Io.ConcurrentError!std.Io.Future(Answer) {
    const args: std.meta.ArgsTuple(@TypeOf(answer)) = .{ self, pending, self.tickets };
    const size = self.options.answer_stack orelse return self.io.concurrent(answer, args);
    return reactor.concurrent(self.io, answer, args, .{ .stack_size = size });
}

/// Starts the first open document's lint, when nothing else is asked.
fn nextLint(self: *Server) !void {
    if (self.state != .running or self.linting.items.len == 0) return;
    const file = self.linting.orderedRemove(0);
    var pending: Pending = .{ .id = try self.gpa.alloc(u8, 0), .query = .lint, .params = &.{}, .file = file };
    errdefer pending.deinit(self.gpa);
    pending.params = try self.gpa.alloc(u8, 0);
    self.tickets += 1;
    const task = self.startAnswer(pending) catch |err| {
        pending.deinit(self.gpa);
        return log.warn("{s} was not linted: {s}", .{ self.workspace.path(file), @errorName(err) });
    };
    self.running = .{ .pending = pending, .ticket = self.tickets, .task = task };
}

/// Puts an open document's lint in line, once: at the end after an edit, first again when a
/// lint of it gave way.
fn queueLint(self: *Server, file: Workspace.FileId, where: enum { last, first }) !void {
    const folder = self.folderOf(self.workspace.path(file)) orelse return;
    if (!folder.package) return;
    for (self.linting.items) |queued| if (std.meta.eql(queued, file)) return;
    switch (where) {
        .last => try self.linting.append(self.gpa, file),
        .first => try self.linting.insert(self.gpa, 0, file),
    }
}

/// Writes what a lint found, each notification framed.
fn published(self: *Server, given: Answer) !void {
    const framed = given catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A cancelled lint writes nothing.
        error.Canceled => return,
        else => return log.warn("the lint did not finish: {s}", .{@errorName(err)}),
    };
    defer self.gpa.free(framed);
    try self.out.writeAll(framed);
    try self.out.flush();
}

/// The query task: the reply's body, then word to the dispatcher that it is ready. A task
/// cancelled before it tells is not waited for: its canceller takes the answer.
fn answer(self: *Server, pending: Pending, ticket: u64) Answer {
    const body = self.compose(pending);
    if (body) |_| {} else |err| if (err == error.Canceled) return body;
    self.events.putOne(self.io, .{ .answered = ticket }) catch |err| switch (err) {
        // Cancelled once composed: the canceller takes the answer from the task.
        error.Canceled => return body,
        // The session is over: `abandon` takes it.
        error.Closed => return body,
    };
    return body;
}

fn compose(self: *Server, pending: Pending) Answer {
    if (self.gate) |gate| _ = try gate.wait(self.io);
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    switch (pending.query) {
        // Asked at every key, of one document.
        .signature_help, .semantic_tokens, .inlay_hint, .document_highlight, .folding_range, .selection_range, .code_lens, .code_action => try self.workspace.beginDocument(),
        else => try self.workspace.begin(),
    }
    switch (pending.query) {
        .lint => return self.lint(a, pending.file.?),
        .definition => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", definition),
        .hover => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", hover),
        .completion => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", completion),
        .code_action => return self.told(a, pending, protocol.CodeActionParams, "the params are no code action params", codeActions),
        .formatting => return self.told(a, pending, protocol.DocumentFormattingParams, "the params are no formatting params", formatting),
        .prepare_rename => return self.allowed(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", prepareRename),
        .rename => return self.allowed(a, pending, protocol.RenameParams, "the params are no rename params", rename),
        .references => return self.told(a, pending, protocol.ReferenceParams, "the params are no reference params", references),
        .document_symbol => {
            const malformed = "the params are no document symbol params";
            if (self.client.symbol_tree) return self.told(a, pending, protocol.DocumentSymbolParams, malformed, symbolTree);
            return self.told(a, pending, protocol.DocumentSymbolParams, malformed, symbolList);
        },
        .workspace_symbol => return self.told(a, pending, protocol.WorkspaceSymbolParams, "the params are no workspace symbol params", workspaceSymbols),
        .prepare_calls => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", prepareCalls),
        .incoming_calls => return self.told(a, pending, protocol.CallsParams, "the params hold no call hierarchy item", incomingCalls),
        .outgoing_calls => return self.told(a, pending, protocol.CallsParams, "the params hold no call hierarchy item", outgoingCalls),
        .signature_help => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", signatureHelp),
        .semantic_tokens => return self.told(a, pending, protocol.SemanticTokensParams, "the params are no semantic tokens params", semanticTokens),
        .inlay_hint => return self.told(a, pending, protocol.InlayHintParams, "the params are no inlay hint params", inlayHints),
        .type_definition => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", typeDefinition),
        .document_highlight => return self.told(a, pending, protocol.TextDocumentPositionParams, "the params are no text document position", documentHighlight),
        .selection_range => return self.told(a, pending, protocol.SelectionRangeParams, "the params are no selection range params", selectionRanges),
        .code_lens => return self.told(a, pending, protocol.DocumentSymbolParams, "the params name no document", codeLenses),
        // Taken as its turn comes (`next`): it holds no workspace.
        .execute_command => aegis.assert.never("a command is executed by the dispatcher"),
        .folding_range => return self.told(a, pending, protocol.DocumentSymbolParams, "the params name no document", foldingRanges),
    }
}

/// The reply to `pending`, whose params are a `Params`, as `call` answers it; `malformed` for params that
/// are none.
fn told(self: *Server, a: std.mem.Allocator, pending: Pending, Params: type, malformed: []const u8, comptime call: anytype) Answer {
    const id: strand.json.Raw = .{ .bytes = pending.id };
    const given = protocol.read(Params, a, pending.params) catch return self.encode(failure(id, .invalid_params, malformed));
    return self.answered(a, id, call(self, a, given));
}

/// `told`, of a `call` that may refuse, and says why.
fn allowed(self: *Server, a: std.mem.Allocator, pending: Pending, Params: type, malformed: []const u8, comptime call: anytype) Answer {
    const id: strand.json.Raw = .{ .bytes = pending.id };
    const given = protocol.read(Params, a, pending.params) catch return self.encode(failure(id, .invalid_params, malformed));
    const found = call(self, a, given) catch |err| return self.answered(a, id, @as(anyerror!?u8, err));
    return switch (found) {
        .answer => |result| self.answered(a, id, @as(anyerror!@TypeOf(result), result)),
        .refused => |why| self.encode(failure(id, .request_failed, why)),
    };
}

/// The reply to a query that found `found`, or why it failed.
fn answered(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, found: anytype) Answer {
    const result = found catch |err| switch (@as(anyerror, err)) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return self.encode(try self.unanswered(a, id, err)),
    };
    return self.encode(protocol.Reply(@TypeOf(result)){ .id = id, .result = result });
}

const unfound = "nothing comlink can read says which declaration this names, so its uses cannot be told from other places that spell it";

/// Why a query about a whole package failed, as whoever asked reads it.
fn unanswered(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, err: anyerror) std.mem.Allocator.Error!protocol.Failure {
    return switch (err) {
        error.PackageTooLarge => failure(id, .request_failed, std.fmt.comptimePrint("the package holds more than {d} .zig files, so they cannot all be read, and an answer could be missing some", .{Workspace.max_package_files})),
        error.RootTooLarge => failure(id, .request_failed, std.fmt.comptimePrint("the folders open hold more than {d} files and directories, so the packages that use this one cannot all be found", .{Workspace.max_root_entries})),
        error.DocumentNotRead => failure(id, .request_failed, "the document cannot be read, so nothing in it can be answered about"),
        error.DeclarationNotFound => failure(id, .request_failed, unfound),
        error.NoPackage => failure(id, .request_failed, "no document is open and no folder is in a package, so there is nothing to search: open a file of the package first"),
        error.DocumentApart => failure(id, .content_modified, "the file changed on disk since the editor read it, so an edit made from it would not fit the editor's text: load the file again, then ask again"),
        error.DocumentNotParsed => failure(id, .content_modified, "the document does not parse as it is written now: what was answered of it before stands until it does"),
        error.ItemMoved => failure(id, .content_modified, "the file changed since the item was prepared: ask textDocument/prepareCallHierarchy again"),
        error.PackageFileNotRead => failure(id, .request_failed, try a.print("{s} cannot be read, and an answer could be missing what it holds", .{self.workspace.names.get(self.workspace.missed.?)})),
        else => failure(id, .internal_error, @errorName(err)),
    };
}

/// Writes a query's answer, or why it has none: `cancelled` for a task cancelled before it
/// answered.
fn deliver(self: *Server, a: std.mem.Allocator, id: []const u8, given: Answer, cancelled: protocol.Code) !void {
    const body = given catch |err| switch (err) {
        error.Canceled => return self.fail(a, .{ .bytes = id }, cancelled, switch (cancelled) {
            .content_modified => "the document changed before the answer",
            else => "the request was cancelled",
        }),
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.fail(a, .{ .bytes = id }, .internal_error, @errorName(err)),
    };
    defer self.gpa.free(body);
    try rpc.write(self.out, body);
}

/// `$/cancelRequest`: a waiting query is refused at once; the running one is cancelled at its
/// next cancellation point, and its answer is written if it had one by then. An id already
/// answered, or never asked, changes nothing.
fn cancel(self: *Server, a: std.mem.Allocator, id: []const u8) !void {
    for (self.waiting.items, 0..) |pending, at| if (std.mem.eql(u8, pending.id, id)) {
        var gone = self.waiting.orderedRemove(at);
        defer gone.deinit(self.gpa);
        return self.deliver(a, gone.id, error.Canceled, .request_cancelled);
    };
    if (self.testing_now) |ran| if (std.mem.eql(u8, ran.id, id)) return self.endTest(a, "the request was cancelled");
    const running = self.running orelse return;
    if (std.mem.eql(u8, running.pending.id, id)) try self.stop(a, .request_cancelled);
}

/// Cancels the running query and refuses every waiting one, each answered with `why`, before a
/// document's notification or a shutdown: a query never reads the workspace while the dispatcher
/// writes it, and a waiting one's position was counted in text an edit replaces
/// (`content_modified`).
fn settle(self: *Server, a: std.mem.Allocator, why: protocol.Code) !void {
    try self.stop(a, why);
    while (self.waiting.items.len > 0) {
        var gone = self.waiting.orderedRemove(0);
        defer gone.deinit(self.gpa);
        try self.deliver(a, gone.id, error.Canceled, why);
    }
    for (self.folders.items) |folder| if (folder.held) |result| {
        folder.held = null;
        try self.takeConfiguration(a, folder, result);
    };
}

/// Cancels the running query, if one is, and writes what it gave: its answer, or `why`.
fn stop(self: *Server, a: std.mem.Allocator, why: protocol.Code) !void {
    var done = self.running orelse return;
    self.running = null;
    defer done.pending.deinit(self.gpa);
    if (done.pending.query == .lint) {
        // A lint cancelled writes nothing, though it finished: it waits its turn again.
        if (done.task.cancel(self.io)) |framed| self.gpa.free(framed) else |err| log.debug("a lint gave way: {s}", .{@errorName(err)});
        return self.queueLint(done.pending.file.?, .first);
    }
    try self.deliver(a, done.pending.id, done.task.cancel(self.io), why);
}

/// An open document's lint, as the package's gate judges it: by the one policy its `glint.json`
/// and its `build.zig.zon` give (`glint.Policy`). After the pause, the document's AstGen errors
/// with glint's findings for the version it read, a finding the gate fails on an error and one it
/// reports a warning; and before them each of the two files' problems, an empty list clearing a
/// file's earlier ones, a deleted `glint.json`'s among them. The document's name no version and
/// offer no fix where another program wrote its file since (`Workspace.apart`): they are of the
/// file, not of the editor's text. Nothing for a document no longer open, outside the package, one
/// the gate does not read, or one whose text comlink cannot take.
fn lint(self: *Server, a: std.mem.Allocator, file: Workspace.FileId) Answer {
    try self.io.sleep(self.options.pause.toIoDuration(), .awake);
    var framed: std.Io.Writer.Allocating = .init(self.gpa);
    errdefer framed.deinit();
    const folder = self.folderOf(self.workspace.path(file)) orelse return framed.toOwnedSlice();
    const root = folder.open.root;
    const version = self.workspace.record(file).version orelse return framed.toOwnedSlice();
    if (self.workspace.current(file) == null) return framed.toOwnedSlice();
    const relative = try packagePath(a, root, self.workspace.path(file)) orelse return framed.toOwnedSlice();
    const manifest = try readPackageFile(self.io, a, root, Policy.manifest_path) orelse return framed.toOwnedSlice();
    const glint_json = try readPackageFile(self.io, a, root, Policy.document_path);
    var said: Policy.Diagnostics = .init(self.gpa);
    defer said.deinit();
    var problems: std.ArrayList(Policy.Diagnostics.Problem) = .empty;
    var findings: std.ArrayList(protocol.Diagnostic) = .empty;
    if (Policy.read(self.gpa, glint_json, manifest, .{ .diagnostics = &said })) |chosen| {
        var policy = chosen;
        defer policy.deinit();
        const opened: Opened = .{ .file = file, .version = version, .relative = relative, .root = root };
        if (try self.lintFindings(a, &policy, &said, opened, &findings)) |why| try problems.append(a, .{ .kind = .refusal, .file = .manifest, .message = why });
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConfiguration => {}, // `said` holds each refusal.
    }
    try problems.appendSlice(a, said.items());
    // Each of the two files, its problems or none: a `glint.json` that is not there may have been
    // deleted with problems still shown on it.
    const configuration = [_]struct { Policy.Diagnostics.File, []const u8 }{
        .{ .document, Policy.document_path },
        .{ .manifest, Policy.manifest_path },
    };
    for (configuration) |each| {
        const which, const path_in_package = each;
        var flagged: std.ArrayList(protocol.Diagnostic) = .empty;
        for (problems.items) |problem| if (problem.file == which) try flagged.append(a, .{
            .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } },
            .severity = if (problem.kind == .refusal) 1 else 3,
            .source = "glint",
            .message = problem.message,
        });
        const path = try std.Io.Dir.path.join(a, &.{ root, path_in_package });
        try frame(a, &framed.writer, .{ .uri = try uri.fromPath(a, path), .diagnostics = flagged.items });
    }
    const generation = self.workspace.current(file).?;
    const document_uri = try uri.fromPath(a, self.workspace.path(file));
    var all: std.ArrayList(protocol.Diagnostic) = .empty;
    try all.appendSlice(a, try self.refusals(a, file, generation.parse, document_uri));
    try all.appendSlice(a, findings.items);
    try frame(a, &framed.writer, .{ .uri = document_uri, .version = if (self.workspace.apart(file)) null else version, .diagnostics = all.items });
    return framed.toOwnedSlice();
}

/// The document a lint reads: its version as read, and its path in the package at `root`.
const Opened = struct { file: Workspace.FileId, version: i32, relative: []const u8, root: []const u8 };

/// Adds glint's findings in `opened` by `policy` to `out`: none where the policy does not read the
/// file, where it is refused once the packages' rules are read (`said` holds why), or where the
/// file is its upstream's unchanged copy, whose verification answers for all of it. Returned: why
/// the rules the packages declare could not be read, null where they were.
fn lintFindings(self: *Server, a: std.mem.Allocator, policy: *Policy, said: *Policy.Diagnostics, opened: Opened, out: *std.ArrayList(protocol.Diagnostic)) !?[]const u8 {
    const file = opened.file;
    if (try policy.selects(opened.relative, Builds{ .io = self.io, .a = a, .root = opened.root }) == null) return null;
    var describe: Describe = .{ .server = self, .a = a, .root = opened.root, .policy = policy, .target = file };
    var projected = try self.workspace.viewWith(&.{file}, &describe);
    defer projected.deinit(self.gpa);
    const declared = glint.packageRules(a, &projected.project) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |halt| return halt,
        else => return try a.print("the packages' lint_rules could not be read ({t}): two packages declare one rule id, or more rules than ids", .{err}),
    };
    // The rules compiled into the package's own linter are that program's: none here.
    policy.resolve(declared, &.{}, .{ .diagnostics = said }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConfiguration => return null,
    };
    const text = self.workspace.current(file).?.parse.source;
    const lines = try self.workspace.linesOf(file, self.encoding);
    for (policy.vendored()) |entry| {
        if (std.mem.eql(u8, entry.path, opened.relative) and entry.unchanged(text)) return null;
    }
    const target = projected.idOf(file).?;
    var report = glint.run(self.gpa, &projected.project, .{
        .config = policy.config(),
        .files = &.{.{ .file = target, .config = try policy.forFile(a, opened.relative) }},
        .io = self.io,
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |halt| return halt,
        else => {
            log.warn("{s}: glint did not finish ({s})", .{ opened.relative, @errorName(err) });
            return null;
        },
    };
    defer report.deinit();
    for (report.diagnostics) |d| {
        if (d.span.file != target) continue;
        try out.append(a, .{
            .range = lines.range(d.span.start, d.span.end),
            .severity = if (policy.fails(d.rule, d.level, false)) 1 else 2,
            .code = try a.dupe(u8, d.name),
            .source = "glint",
            .message = try a.dupe(u8, d.message),
            .data = if (d.fix.len == 0 or self.workspace.apart(file)) null else .{ .version = opened.version, .edits = try fixEdits(a, lines, d.fix) },
        });
    }
    return null;
}

/// A finding's edits in the editor's positions, copied out of the report. Of edits that
/// overlap, the first is kept, as `glint.Fix.apply` keeps it.
fn fixEdits(a: std.mem.Allocator, lines: position.Lines, fix: []const glint.Report.Edit) ![]const protocol.TextEdit {
    var kept: std.ArrayList(glint.Report.Edit) = .empty;
    for (fix) |each| {
        for (kept.items) |held| {
            if (each.start < held.end and held.start < each.end) break;
        } else try kept.append(a, each);
    }
    const out = try a.alloc(protocol.TextEdit, kept.items.len);
    // The report's memory goes with it.
    for (out, kept.items) |*edit, each| edit.* = .{ .range = lines.range(each.start, each.end), .newText = try a.dupe(u8, each.text) };
    return out;
}

/// Each file of a lint's project as the gate gives it to glint: named by its path in the
/// package, checked only for the document linted, with what the policy says it is and the
/// package whose manifest is nearest above it. A file outside the package keeps its path, with `/`
/// between its parts, as the policy's patterns are written.
const Describe = struct {
    server: *Server,
    a: std.mem.Allocator,
    root: []const u8,
    policy: *const Policy,
    target: Workspace.FileId,
    /// Each directory's package, null where it has no readable manifest.
    manifests: std.StringHashMapUnmanaged(?glint.Package) = .empty,

    pub fn input(describe: *Describe, file: Workspace.FileId, given: glint.Project.Input) !glint.Project.Input {
        const named = try packagePath(describe.a, describe.root, given.name) orelse outside: {
            const whole = try describe.a.dupe(u8, given.name);
            if (uri.host == .windows) std.mem.replaceScalar(u8, whole, '\\', '/');
            break :outside whole;
        };
        return describe.policy.input(named, given.bytes, std.meta.eql(file, describe.target), try describe.packageOf(given.name));
    }

    /// The package of the nearest manifest above `path`; none inside Zig's library.
    fn packageOf(describe: *Describe, path: []const u8) !glint.Package {
        if (describe.server.options.zig_lib) |lib| if (try packagePath(describe.a, lib, path) != null) return .{};
        var directory = std.Io.Dir.path.dirname(path);
        while (directory) |at| : (directory = std.Io.Dir.path.dirname(at)) {
            if (try describe.packageAt(at)) |found| return found;
        }
        return .{};
    }

    /// The package `directory`'s own manifest names, read once; null where it has none glint reads.
    fn packageAt(describe: *Describe, directory: []const u8) !?glint.Package {
        const entry = try describe.manifests.getOrPut(describe.a, directory);
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = null;
        const bytes = try readPackageFile(describe.server.io, describe.a, directory, Policy.manifest_path) orelse return null;
        entry.value_ptr.* = glint.Package.read(describe.a, bytes) catch |err| switch (err) {
            error.InvalidManifest => null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return entry.value_ptr.*;
    }
};

/// The file system's answer to `Policy.selects`: whether a directory of the package is a
/// build of its own.
const Builds = struct {
    io: std.Io,
    a: std.mem.Allocator,
    root: []const u8,
    pub fn nested(builds: Builds, directory: []const u8) !bool {
        for ([_][]const u8{ "build.zig.zon", "build.zig" }) |script| {
            const path = try std.Io.Dir.path.join(builds.a, &.{ builds.root, directory, script });
            if (std.Io.Dir.cwd().access(builds.io, path, .{})) return true else |err| switch (err) {
                error.FileNotFound => {},
                else => |other| return other,
            }
        }
        return false;
    }
};

/// `path`'s place in the package at `root`, `/` between its parts; null outside it.
fn packagePath(a: std.mem.Allocator, root: []const u8, path: []const u8) !?[]const u8 {
    const base = try a.dupe(u8, std.mem.trimEnd(u8, root, if (uri.host == .windows) "/\\" else "/"));
    const whole = try a.dupe(u8, path);
    if (uri.host == .windows) for ([_][]u8{ base, whole }) |each| std.mem.replaceScalar(u8, each, '\\', '/');
    if (!std.mem.startsWith(u8, whole, base) or whole.len <= base.len + 1 or whole[base.len] != '/') return null;
    return whole[base.len + 1 ..];
}

/// A file of the package's, its bytes; null where it is not there.
fn readPackageFile(io: std.Io, a: std.mem.Allocator, root: []const u8, name_in_package: []const u8) !?[]const u8 {
    const path = try std.Io.Dir.path.join(a, &.{ root, name_in_package });
    return seam.file(io, path, a, .fromRaw(Workspace.max_file)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => |other| other,
    };
}

/// A publishDiagnostics notification, framed, for a task to hand over whole.
fn frame(a: std.mem.Allocator, out: *std.Io.Writer, params: protocol.PublishDiagnosticsParams) !void {
    var body: std.Io.Writer.Allocating = .init(a);
    try protocol.write(&body.writer, a, protocol.Notification(protocol.PublishDiagnosticsParams){ .method = "textDocument/publishDiagnostics", .params = params });
    try rpc.write(out, body.written());
}

fn references(self: *Server, a: std.mem.Allocator, given: protocol.ReferenceParams) ![]const protocol.Location {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.references(a, id, at, given.context.includeDeclaration) orelse
        // No name there: nothing to find uses of. A name whose declaration is not found has uses
        // an empty list would deny.
        return if (self.workspace.nameAt(id, at) == null) &.{} else error.DeclarationNotFound;
    const out = try a.alloc(protocol.Location, found.found.len + found.unsure.len);
    for (out[0..found.found.len], found.found) |*each, place| each.* = try self.location(a, place);
    for (out[found.found.len..], found.unsure) |*each, place| {
        each.* = try self.location(a, place);
        each.unsure = true;
    }
    return out;
}

/// The document's text, read; null for one that is no file. `error.DocumentNotRead` for a file
/// that cannot be: an empty answer would say it holds nothing.
fn textOf(self: *Server, a: std.mem.Allocator, document_uri: []const u8) !?struct { Workspace.FileId, []const u8 } {
    const id = try self.document(a, document_uri) orelse return null;
    if (!try self.workspace.ensureRead(id)) return error.DocumentNotRead;
    return .{ id, self.workspace.current(id).?.parse.source };
}

fn symbolTree(self: *Server, a: std.mem.Allocator, given: protocol.DocumentSymbolParams) ![]const protocol.DocumentSymbol {
    const id, _ = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const lines = try self.workspace.linesOf(id, self.encoding);
    const declared = try self.workspace.outlineOf(a, id);
    // A declaration's children come after it: built from the last, each has its own whole.
    const children = try a.alloc(std.ArrayList(protocol.DocumentSymbol), declared.len);
    @memset(children, .empty);
    var roots: std.ArrayList(protocol.DocumentSymbol) = .empty;
    var index = declared.len;
    while (index > 0) {
        try self.io.checkCancel();
        index -= 1;
        const symbol = declared[index];
        std.mem.reverse(protocol.DocumentSymbol, children[index].items);
        try (if (symbol.parent) |parent| &children[parent] else &roots).append(a, .{
            .name = symbol.name,
            .kind = symbolKind(symbol.kind),
            .range = lines.range(symbol.start, symbol.end),
            .selectionRange = lines.range(symbol.name_start, symbol.name_end),
            .children = children[index].items,
        });
    }
    std.mem.reverse(protocol.DocumentSymbol, roots.items);
    return roots.items;
}

fn symbolList(self: *Server, a: std.mem.Allocator, given: protocol.DocumentSymbolParams) ![]const protocol.SymbolInformation {
    const id, _ = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const lines = try self.workspace.linesOf(id, self.encoding);
    const declared = try self.workspace.outlineOf(a, id);
    const out = try a.alloc(protocol.SymbolInformation, declared.len);
    for (out, declared) |*each, symbol| {
        try self.io.checkCancel();
        each.* = .{
            .name = symbol.name,
            .kind = symbolKind(symbol.kind),
            .location = .{ .uri = given.textDocument.uri, .range = lines.range(symbol.start, symbol.end) },
            .containerName = if (symbol.parent) |parent| declared[parent].name else null,
        };
    }
    return out;
}

fn workspaceSymbols(self: *Server, a: std.mem.Allocator, given: protocol.WorkspaceSymbolParams) ![]const protocol.SymbolInformation {
    const found = try self.workspace.symbols(a, given.query) orelse return error.NoPackage;
    const out = try a.alloc(protocol.SymbolInformation, found.len);
    for (out, found) |*each, item| each.* = .{
        .name = item.name,
        .kind = symbolKind(item.kind),
        .location = try self.location(a, .{ .file = item.file, .start = item.name_start, .end = item.name_end }),
        .containerName = item.container,
    };
    return out;
}

fn prepareCalls(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !?[]const protocol.CallHierarchyItem {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return null;
    const found = try self.workspace.callable(a, id, position.offset(text, given.position, self.encoding)) orelse return null;
    return try a.dupe(protocol.CallHierarchyItem, &.{try self.callItem(a, found, null)});
}

fn incomingCalls(self: *Server, a: std.mem.Allocator, given: protocol.CallsParams) ![]const protocol.IncomingCall {
    const id, const place = try self.itemPlace(a, given) orelse return &.{};
    // Nothing calls a file or a test.
    const at = place orelse return &.{};
    if (isTest(given.item.name)) return &.{};
    const found = try self.workspace.callers(a, id, at) orelse return error.DeclarationNotFound;
    var out: std.ArrayList(protocol.IncomingCall) = .empty;
    for ([_][]const Workspace.Calls{ found.found, found.unsure }, [_]bool{ false, true }) |list, unsure| for (list) |calls| try out.append(a, .{
        .from = try self.callItem(a, calls.item, if (unsure) "may call it: no type says what the call names" else null),
        .fromRanges = try self.rangesOf(a, calls.item.file, calls.at),
        .unsure = unsure,
    });
    return out.items;
}

fn outgoingCalls(self: *Server, a: std.mem.Allocator, given: protocol.CallsParams) ![]const protocol.OutgoingCall {
    const id, const at = try self.itemPlace(a, given) orelse return &.{};
    const found = try self.workspace.callees(a, id, at);
    var out: std.ArrayList(protocol.OutgoingCall) = .empty;
    for ([_][]const Workspace.Calls{ found.found, found.unsure }, [_]bool{ false, true }) |list, unsure| for (list) |calls| try out.append(a, .{
        .to = try self.callItem(a, calls.item, if (unsure) "called here: no type says where it is declared" else null),
        .fromRanges = try self.rangesOf(a, id, calls.at),
        .unsure = unsure,
    });
    return out.items;
}

/// Where the call hierarchy item an editor gives back is: its file, and the byte its name starts
/// at, null for the file itself, which any text of it is. `error.ItemMoved` where the text no
/// longer holds the name there: the file changed since the item was made, and the place is another
/// declaration's.
fn itemPlace(self: *Server, a: std.mem.Allocator, given: protocol.CallsParams) !?struct { Workspace.FileId, ?usize } {
    const id, const text = try self.textOf(a, given.item.uri) orelse return null;
    if (given.item.kind == symbolKind(.file)) return .{ id, null };
    const start = position.offset(text, given.item.selectionRange.start, self.encoding);
    const end = position.offset(text, given.item.selectionRange.end, self.encoding);
    if (end <= start) return error.ItemMoved;
    // A test is named as it is written, and its place is what it is named after: `"pairs"`, `add`.
    const held = text[start..end];
    const same = if (isTest(given.item.name)) std.mem.endsWith(u8, given.item.name, held) else std.mem.eql(u8, given.item.name, held);
    return if (same) .{ id, start } else error.ItemMoved;
}

/// Whether an item's name is a test's: the keyword, alone or before what it is named after.
fn isTest(item_name: []const u8) bool {
    if (!std.mem.startsWith(u8, item_name, "test")) return false;
    return item_name.len == "test".len or !(std.ascii.isAlphanumeric(item_name["test".len]) or item_name["test".len] == '_');
}

/// `item` as an editor shows it, `doubt` beside it where there is one, else what holds it.
fn callItem(self: *Server, a: std.mem.Allocator, item: Workspace.Item, doubt: ?[]const u8) !protocol.CallHierarchyItem {
    const lines = try self.workspace.linesOf(item.file, self.encoding);
    return .{
        .name = item.name,
        .kind = symbolKind(item.kind),
        .detail = doubt orelse item.container,
        .uri = try uri.fromPath(a, self.workspace.path(item.file)),
        .range = lines.range(item.start, item.end),
        .selectionRange = lines.range(item.name_start, item.name_end),
    };
}

fn rangesOf(self: *Server, a: std.mem.Allocator, file: Workspace.FileId, spans: []const Workspace.Span) ![]const position.Range {
    const lines = try self.workspace.linesOf(file, self.encoding);
    const out = try a.alloc(position.Range, spans.len);
    for (out, spans) |*each, span| {
        try self.io.checkCancel();
        each.* = lines.range(span.start, span.end);
    }
    return out;
}

/// LSP's SymbolKind. It has none for a test, which is a function that runs.
fn symbolKind(kind: outline.Kind) protocol.SymbolKind {
    return switch (kind) {
        .file => 1,
        .module => 2,
        .method => 6,
        .field => 8,
        .enumeration => 10,
        .function, .@"test" => 12,
        .variable => 13,
        .constant => 14,
        .enum_member => 22,
        .structure => 23,
    };
}

fn notification(self: *Server, a: std.mem.Allocator, method: []const u8, params: strand.json.Raw) !void {
    if (std.mem.eql(u8, method, "$/cancelRequest")) {
        const given = try protocol.read(protocol.CancelParams, a, params.bytes);
        return self.cancel(a, given.id.bytes);
    }
    // Each of these writes the workspace: a document's text, what is known of its file, or its folders.
    const writes = for ([_][]const u8{ "textDocument/didOpen", "textDocument/didChange", "textDocument/didSave", "textDocument/didClose", "workspace/didChangeWorkspaceFolders" }) |each| {
        if (std.mem.eql(u8, method, each)) break true;
    } else false;
    if (writes) try self.settle(a, .content_modified);
    if (std.mem.eql(u8, method, "initialized")) {
        self.initialized = true;
        for (self.folders.items) |folder| try self.startFolder(a, folder);
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWorkspaceFolders")) {
        const given = try protocol.read(protocol.DidChangeWorkspaceFoldersParams, a, params.bytes);
        for (given.event.removed) |folder| try self.shutFolder(a, folder.uri);
        for (given.event.added) |folder| try self.openFolder(a, folder.uri);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didOpen")) {
        const given = protocol.read(protocol.DidOpenParams, a, params.bytes) catch |err| return self.unreadable(a, params, .opened, err);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        self.workspace.opened(id, given.textDocument.text, given.textDocument.version) catch |err| return self.untaken(a, id, given.textDocument.uri, err);
        return self.publish(a, id, given.textDocument.uri);
    }
    if (std.mem.eql(u8, method, "textDocument/didChange")) {
        const given = protocol.read(protocol.DidChangeParams, a, params.bytes) catch |err| return self.unreadable(a, params, .changed, err);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        // One not open whose edits come was opened by a message that could not be read.
        const held = if (self.workspace.record(id).version == null) null else self.workspace.textGiven(id);
        const before = held orelse whole: {
            // The text these were counted in was never read: only one given whole says what is there now.
            for (given.contentChanges) |change| if (change.range == null) break :whole "";
            self.workspace.giveUnread(id, given.textDocument.version);
            return self.untaken(a, id, given.textDocument.uri, error.TextBeforeNotRead);
        };
        const text = try applied(a, before, given.contentChanges, self.encoding);
        self.workspace.give(id, text, given.textDocument.version) catch |err| return self.untaken(a, id, given.textDocument.uri, err);
        return self.publish(a, id, given.textDocument.uri);
    }
    if (std.mem.eql(u8, method, "textDocument/didSave")) {
        // The file on disk is the document's text now: the next build compiles it.
        const given = try protocol.read(protocol.DidSaveParams, a, params.bytes);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        if (self.workspace.record(id).version != null) try self.workspace.savedAs(id);
        // Another folder that compiles it as a dependency builds again once a query finds it changed
        // (`Workspace.Folder.behind`); a file in no folder may be any's.
        if (self.folderOf(self.workspace.path(id))) |folder| try folder.saved(self.gpa, self.io, id) else for (self.folders.items) |folder| try folder.saved(self.gpa, self.io, id);
        if (try self.builtBy(a, id)) |folder| try self.readModules(folder);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didClose")) {
        const given = try protocol.read(protocol.DidCloseParams, a, params.bytes);
        const id = try self.document(a, given.textDocument.uri) orelse return;
        // What is read of it from now on is the file on disk.
        self.workspace.close(id);
        self.dropLint(id);
        // Of a closed document, what the last compile said of its file on disk is left.
        return self.publishCompiled(a, self.workspace.path(id), given.textDocument.uri);
    }
}

/// Takes a document's text comlink could not read off the notification: the document has none from
/// here on, until the editor gives it whole, as an edit counted in the text before would land in
/// another place. An edit that names no document may be any's.
fn unreadable(self: *Server, a: std.mem.Allocator, params: strand.json.Raw, how: enum { opened, changed }, err: anyerror) !void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const named = protocol.read(protocol.DocumentNamed, a, params.bytes) catch named: {
        // Its version may be what cannot be read.
        const given = protocol.read(protocol.DidCloseParams, a, params.bytes) catch |unnamed| {
            if (unnamed == error.OutOfMemory) return error.OutOfMemory;
            return if (how == .changed) self.loseDocuments(a, err);
        };
        break :named protocol.DocumentNamed{ .textDocument = .{ .uri = given.textDocument.uri } };
    };
    const id = try self.document(a, named.textDocument.uri) orelse return;
    self.workspace.giveUnread(id, named.textDocument.version);
    return self.untaken(a, id, named.textDocument.uri, err);
}

/// Takes the text from every open document, as an edit of any of them may have been lost, `why` said
/// in each one's diagnostics: it has none until the editor gives it whole.
fn loseDocuments(self: *Server, a: std.mem.Allocator, why: anyerror) !void {
    var files = self.workspace.paths.valueIterator();
    while (files.next()) |id| {
        if (self.workspace.record(id.*).version == null) continue;
        self.workspace.giveUnread(id.*, null);
        try self.untaken(a, id.*, try uri.fromPath(a, self.workspace.path(id.*)), why);
    }
}

/// Takes the document's lint out of line, if it is in it.
fn dropLint(self: *Server, id: Workspace.FileId) void {
    for (self.linting.items, 0..) |queued, at| if (std.meta.eql(queued, id)) {
        _ = self.linting.orderedRemove(at);
        return;
    };
}

/// Says in the document's diagnostics that comlink could not take its text: until it is given one
/// it can, a question about it fails rather than be answered from the text before, and it is not
/// linted.
fn untaken(self: *Server, a: std.mem.Allocator, id: Workspace.FileId, document_uri: []const u8, err: anyerror) !void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    }
    self.dropLint(id);
    const at: position.Position = .{ .line = 0, .character = 0 };
    return self.notify(a, "textDocument/publishDiagnostics", protocol.PublishDiagnosticsParams{
        .uri = document_uri,
        .version = self.workspace.record(id).version,
        .diagnostics = &.{.{ .range = .{ .start = at, .end = at }, .message = try a.print("comlink cannot read this text ({s}), and answers nothing about it", .{@errorName(err)}) }},
    });
}

/// The file a document's URI names; null for a URI that names no file (`untitled:`).
fn document(self: *Server, a: std.mem.Allocator, document_uri: []const u8) !?Workspace.FileId {
    const path = try uri.toPath(a, document_uri) orelse return null;
    return try self.workspace.file(path);
}

fn definition(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !?protocol.Location {
    const id = try self.document(a, given.textDocument.uri) orelse return null;
    if (!try self.workspace.ensureRead(id)) return null;
    const text = self.workspace.current(id).?.parse.source;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.definition(a, id, at) orelse return null;
    return try self.location(a, found);
}

/// Where the types of the name at the position are declared.
fn typeDefinition(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) ![]const protocol.Location {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const found = try type_definition.of(&self.workspace, a, id, position.offset(text, given.position, self.encoding));
    const out = try a.alloc(protocol.Location, found.len);
    for (out, found) |*to, each| to.* = try self.location(a, each);
    return out;
}

/// The document's places that name what the name at the position names.
fn documentHighlight(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) ![]const protocol.DocumentHighlight {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const found = try highlight.of(&self.workspace, a, id, position.offset(text, given.position, self.encoding));
    const lines = try self.workspace.linesOf(id, self.encoding);
    const out = try a.alloc(protocol.DocumentHighlight, found.len);
    for (out, found) |*to, each| to.* = .{ .range = lines.range(each.start, each.end), .kind = switch (each.access) {
        .read => 2,
        .write => 3,
    } };
    return out;
}

/// What may be hidden of the document, as the editor hides it: to one that hides whole lines, the
/// line a bracket closes on stays, and one fold starts on a line.
fn foldingRanges(self: *Server, a: std.mem.Allocator, given: protocol.DocumentSymbolParams) ![]const protocol.FoldingRange {
    const id, _ = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const whole_lines = if (self.client.folds) |taken| taken.lines else false;
    const limit: usize = if (self.client.folds) |taken| taken.limit orelse std.math.maxInt(u32) else std.math.maxInt(u32);
    const lines = try self.workspace.linesOf(id, self.encoding);
    var folds: std.ArrayList(folding.Fold) = .empty;
    var last_line: ?u32 = null;
    for (try folding.of(a, &self.workspace.current(id).?.parse.tree)) |fold| {
        const range = lines.range(fold.start, fold.end);
        if (whole_lines and fold.kind == .bracket and range.end.line == range.start.line + 1) continue; // Nothing between.
        if (whole_lines and last_line == range.start.line) continue;
        last_line = range.start.line;
        try folds.append(a, fold);
    }
    const kept = try folding.limited(a, folds.items, limit);
    const out = try a.alloc(protocol.FoldingRange, kept.len);
    for (out, kept) |*to, fold| {
        const range = lines.range(fold.start, fold.end);
        to.* = .{
            .startLine = range.start.line,
            .startCharacter = if (whole_lines) null else range.start.character,
            .endLine = if (whole_lines and fold.kind == .bracket) range.end.line - 1 else range.end.line,
            .endCharacter = if (whole_lines) null else range.end.character,
            .kind = switch (fold.kind) {
                .comment => "comment",
                .imports => "imports",
                .bracket, .string => null,
            },
        };
    }
    return out;
}

/// What a selection at each position grows to, in the positions' order.
fn selectionRanges(self: *Server, a: std.mem.Allocator, given: protocol.SelectionRangeParams) !?[]const protocol.SelectionRange {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return null;
    const lines = try self.workspace.linesOf(id, self.encoding);
    const parts: selection.Parts = try .init(a, &self.workspace.current(id).?.parse.tree);
    const out = try a.alloc(protocol.SelectionRange, given.positions.len);
    for (out, given.positions) |*to, at| {
        try self.io.checkCancel();
        const spans = try parts.around(a, position.offset(text, at, self.encoding));
        // The outermost first, each the next one's parent.
        var parent: ?*const protocol.SelectionRange = null;
        var index = spans.len;
        while (index > 1) {
            index -= 1;
            const each = try a.create(protocol.SelectionRange);
            each.* = .{ .range = lines.range(spans[index].start, spans[index].end), .parent = parent };
            parent = each;
        }
        to.* = .{ .range = lines.range(spans[0].start, spans[0].end), .parent = parent };
    }
    return out;
}

/// The document's tests, each with the command that runs it, where a build says how they are built.
fn codeLenses(self: *Server, a: std.mem.Allocator, given: protocol.DocumentSymbolParams) ![]const protocol.CodeLens {
    const id, _ = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    const folder = self.folderOf(self.workspace.path(id)) orelse return &.{};
    if (!folder.scripted) return &.{};
    const tree = &self.workspace.current(id).?.parse.tree;
    const lines = try self.workspace.linesOf(id, self.encoding);
    const tests = try testing.of(a, tree);
    const out = try a.alloc(protocol.CodeLens, tests.len);
    for (out, tests) |*lens, each| {
        const start = tree.tokenStart(each.token);
        const arguments = try a.dupe(protocol.RunTest, &.{.{ .uri = given.textDocument.uri, .@"test" = each.name }});
        lens.* = .{
            .range = lines.range(start, start + @as(u32, @intCast(tree.tokenSlice(each.token).len))), // safe: `test`
            .command = .{ .title = "Run test", .arguments = arguments },
        };
    }
    return out;
}

/// `workspace/executeCommand`: starts the test asked for, ending one still running, or says why not.
/// Its reply comes once the test ends (`testEnded`).
fn execute(self: *Server, a: std.mem.Allocator, pending: Pending) !void {
    const id: strand.json.Raw = .{ .bytes = pending.id };
    const given = protocol.read(protocol.ExecuteCommandParams, a, pending.params) catch
        return self.fail(a, id, .invalid_params, "the params name no command");
    if (!std.mem.eql(u8, given.command, protocol.run_test))
        return self.fail(a, id, .invalid_params, try a.print("comlink has no command {s}", .{given.command}));
    if (given.arguments.len != 1) return self.fail(a, id, .invalid_params, "the command takes one argument");
    const wanted_test = protocol.read(protocol.RunTest, a, given.arguments[0].bytes) catch
        return self.fail(a, id, .invalid_params, "the command's argument names no test");
    const file = try self.document(a, wanted_test.uri) orelse return self.fail(a, id, .request_failed, "the document is no file, so no build has its tests");
    const folder = self.folderOf(self.workspace.path(file)) orelse
        return self.fail(a, id, .request_failed, "the file is in no folder open, so no build says how its tests are built");
    if (!folder.scripted) return self.fail(a, id, .request_failed, "the folder has no build.zig, so nothing says how its tests are built");
    const record = self.workspace.record(file);
    if (record.version != null and record.edited)
        return self.fail(a, id, .request_failed, "the document has edits that are not saved, and the build would run the test without them: save it first");
    const argv = self.buildCommand(a, folder.open.root) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |halt| return halt,
        else => return self.fail(a, id, .request_failed, try a.print("the package's manifest cannot be read ({t})", .{err})),
    };
    try self.endTest(a, "another test was asked for");
    self.testing_now = self.startTest(argv, folder.open.root, self.workspace.path(file), wanted_test.@"test", pending.id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ConcurrencyUnavailable => return self.fail(a, id, .internal_error, @errorName(err)),
    };
}

/// Starts the test `test_name` of `file` for the request `id`, by the build `argv` of the package at `package`.
fn startTest(self: *Server, argv: []const []const u8, package: []const u8, file: []const u8, test_name: []const u8, id: []const u8) (std.mem.Allocator.Error || std.Io.ConcurrentError)!*TestRun {
    const ran = try self.gpa.create(TestRun);
    errdefer self.gpa.destroy(ran);
    ran.arena = .init(self.gpa);
    errdefer ran.arena.deinit();
    const kept = ran.arena.allocator();
    const root = try kept.dupe(u8, package);
    self.tickets += 1;
    ran.ticket = self.tickets;
    ran.id = try kept.dupe(u8, id);
    ran.asked = .{
        // Its strings are the options' and literals (`compiling.command`).
        .argv = try kept.dupe([]const u8, argv),
        .root = root,
        .cache = try sessionCache(kept, root),
        .file = try kept.dupe(u8, file),
        .name = try kept.dupe(u8, test_name),
    };
    ran.task = try self.io.concurrent(runTest, .{ self, ran });
    return ran;
}

/// The test's task: its build and its run, then word to the dispatcher.
fn runTest(self: *Server, ran: *TestRun) anyerror!testing.Outcome {
    const outcome = testing.run(self.gpa, ran.arena.allocator(), self.io, ran.asked);
    if (outcome) |_| {} else |err| if (err == error.Canceled) return outcome;
    self.events.putOne(self.io, .{ .tested = ran.ticket }) catch |err| switch (err) {
        // Whoever ends the test takes the outcome from the task: no word is waited for.
        error.Canceled => self.io.recancel(),
        // The session is over.
        error.Closed => {},
    };
    return outcome;
}

/// Tells what came of the test: that it passed, was skipped or failed in a message the editor shows,
/// all a failed one wrote in its log, and why it did not run as the request's error.
fn testEnded(self: *Server, a: std.mem.Allocator, ran: *const TestRun, given: anyerror!testing.Outcome) !void {
    const id: strand.json.Raw = .{ .bytes = ran.id };
    const outcome = given catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.fail(a, id, .request_failed, try a.print("{s} was not run: {t}", .{ ran.asked.name, err })),
    };
    switch (outcome) {
        .refused => |why| return self.fail(a, id, .request_failed, try a.print("{s} was not run: {s}", .{ ran.asked.name, why })),
        .passed => try self.notify(a, "window/showMessage", protocol.MessageParams{ .type = 3, .message = try a.print("{s} passed", .{ran.asked.name}) }),
        .skipped => try self.notify(a, "window/showMessage", protocol.MessageParams{ .type = 3, .message = try a.print("{s} was skipped", .{ran.asked.name}) }),
        .failed => |failed| {
            const said = try a.print("{s} {s}", .{ ran.asked.name, failed.why });
            if (failed.wrote.len != 0) try self.notify(a, "window/logMessage", protocol.MessageParams{ .type = 1, .message = try a.print("{s}\n{s}", .{ said, failed.wrote }) });
            try self.notify(a, "window/showMessage", protocol.MessageParams{ .type = 1, .message = std.mem.trimEnd(u8, try a.print("{s}\n{s}", .{ said, firstLines(failed.wrote) }), "\n") });
        },
    }
    return self.reply(a, id, @as(?u8, null));
}

/// The first lines of what a test wrote, as many as a message shows.
fn firstLines(wrote: []const u8) []const u8 {
    var end: usize = 0;
    var lines = std.mem.splitScalar(u8, wrote, '\n');
    for (0..8) |_| {
        const line = lines.next() orelse break;
        // Past what a message shows, a line is left to the log.
        if (end + line.len > 1024) break;
        end = @min(wrote.len, end + line.len + 1);
    }
    return std.mem.trimEnd(u8, wrote[0..end], "\n");
}

/// Ends the test running, if one is, with its build and its program, and answers its request with why.
fn endTest(self: *Server, a: std.mem.Allocator, why: []const u8) !void {
    const ran = self.testing_now orelse return;
    self.testing_now = null;
    defer self.freeTest(ran);
    const id: strand.json.Raw = .{ .bytes = ran.id };
    if (ran.task.cancel(self.io)) |outcome| return self.testEnded(a, ran, outcome) else |err| {
        log.debug("a test was ended: {t}", .{err});
        return self.fail(a, id, .request_cancelled, why);
    }
}

fn freeTest(self: *Server, ran: *TestRun) void {
    ran.arena.deinit();
    self.gpa.destroy(ran);
}

fn hover(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !?protocol.Hover {
    const id = try self.document(a, given.textDocument.uri) orelse return null;
    if (!try self.workspace.ensureRead(id)) return null;
    const text = self.workspace.current(id).?.parse.source;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.hover(a, id, at) orelse return null;
    return .{ .contents = .{ .value = found.text }, .range = .{
        .start = position.position(text, found.start, self.encoding),
        .end = position.position(text, found.end, self.encoding),
    }, .writtenType = found.written };
}

/// The signatures of what the call at the position calls, and which parameter the argument there is.
fn signatureHelp(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !?protocol.SignatureHelp {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return null;
    const found = try signature.help(&self.workspace, a, id, position.offset(text, given.position, self.encoding)) orelse return null;
    // Asked by an editor it was not announced to, it is written the plainest way.
    const style = self.client.signatures orelse Client.Signatures{};
    const written = try a.alloc(protocol.SignatureInformation, found.signatures.len);
    for (written, found.signatures) |*to, each| {
        // An editor shows the first parameter for one past the last (LSP 3.17, `activeParameter`):
        // where the argument is none's, no parameter is given for it to show. A variadic one's is `...`.
        const taken = found.active < each.parameters.len or each.variadic;
        to.* = .{
            .label = each.label,
            .documentation = if (each.documentation) |text_of| .{ .kind = style.documentation, .value = text_of } else null,
            .parameters = if (taken) try parametersOf(a, each, style.offsets) else null,
        };
    }
    const first = found.signatures[0];
    const last: u32 = @intCast(first.parameters.len -| 1); // safe: fewer than a source's bytes, under 4 GiB
    return .{ .signatures = written, .activeParameter = if (first.parameters.len == 0) null else @min(found.active, last) };
}

fn parametersOf(a: std.mem.Allocator, given: signature.Signature, offsets: bool) ![]const protocol.ParameterInformation {
    const out = try a.alloc(protocol.ParameterInformation, given.parameters.len);
    for (out, given.parameters) |*to, each| to.* = .{ .label = if (offsets) .{ .offsets = .{
        position.position(given.label, each.start, .@"utf-16").character,
        position.position(given.label, each.end, .@"utf-16").character,
    } } else .{ .text = given.label[each.start..each.end] } };
    return out;
}

/// The document's names by what they name, or those the range asked for meets. A text that does not
/// parse is answered ContentModified, which leaves an editor the colours it has.
fn semanticTokens(self: *Server, a: std.mem.Allocator, given: protocol.SemanticTokensParams) !?protocol.SemanticTokens {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return null;
    const from = if (given.range) |range| position.offset(text, range.start, self.encoding) else 0;
    const to = if (given.range) |range| position.offset(text, range.end, self.encoding) else text.len;
    const style = self.client.colours orelse Client.Colours{};
    const found = try tokens.of(&self.workspace, a, id, from, to, style.syntax) orelse return error.DocumentNotParsed;
    const lines = try self.workspace.linesOf(id, self.encoding);
    var data: std.ArrayList(u32) = try .initCapacity(a, found.len * 5);
    var before: position.Position = .{ .line = 0, .character = 0 };
    for (found) |token| {
        if (!style.kinds.contains(token.kind)) continue;
        const range = lines.range(token.start, token.end);
        data.appendSliceAssumeCapacity(&.{
            range.start.line - before.line,
            if (range.start.line == before.line) range.start.character - before.character else range.start.character,
            range.end.character - range.start.character,
            @backingInt(token.kind),
            @bitCast(token.modifiers),
        });
        before = range.start;
    }
    return .{ .data = data.items };
}

/// The types and parameter names the part of the document asked for leaves out.
fn inlayHints(self: *Server, a: std.mem.Allocator, given: protocol.InlayHintParams) ![]const protocol.InlayHint {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return &.{};
    // Of a text its editor does not hold, the places are others.
    if (self.workspace.apart(id)) return error.DocumentApart;
    const found = try hints.of(&self.workspace, a, id, position.offset(text, given.range.start, self.encoding), position.offset(text, given.range.end, self.encoding));
    const lines = try self.workspace.linesOf(id, self.encoding);
    const out = try a.alloc(protocol.InlayHint, found.len);
    for (out, found) |*to, hint| to.* = switch (hint.kind) {
        .type => .{ .position = lines.of(hint.at), .label = try std.mem.concat(a, u8, &.{ ": ", hint.text }), .kind = 1 },
        .parameter => .{ .position = lines.of(hint.at), .label = try std.mem.concat(a, u8, &.{ hint.text, ":" }), .kind = 2, .paddingRight = true },
    };
    return out;
}

/// What may be written at the position, each an edit of the text the editor holds.
fn completion(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !?protocol.CompletionList {
    const id = try self.document(a, given.textDocument.uri) orelse return null;
    if (!try self.workspace.ensureRead(id)) return null;
    if (self.workspace.apart(id)) return error.DocumentApart;
    const text = self.workspace.current(id).?.parse.source;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.completion(a, id, at) orelse return null;
    const range: protocol.Range = .{
        .start = position.position(text, found.start, self.encoding),
        .end = position.position(text, found.end, self.encoding),
    };
    var items: std.ArrayList(protocol.CompletionItem) = try .initCapacity(a, found.items.len);
    for (found.items) |offered| {
        // A function is written with a place for each argument, where none are written yet.
        const names: ?[]const []const u8 = if (self.client.snippets and !found.called) offered.parameters else null;
        items.appendAssumeCapacity(.{
            .label = offered.label,
            .kind = kindNumber(offered.kind),
            .detail = offered.detail,
            .documentation = if (offered.documentation) |text_of| .{ .value = text_of } else null,
            .insertTextFormat = if (names == null) null else 2,
            .textEdit = .{ .range = range, .newText = if (names) |each| try words.call(a, offered.label, each) else offered.label },
        });
    }
    var more = false;
    switch (found.words) {
        .none => {},
        .everywhere => {
            try self.offerWords(a, range, &items);
            more = try self.offerImports(a, id, found, at, range, &items);
        },
        .builtins => try self.offerBuiltins(a, range, found.called, &items),
    }
    return .{ .isIncomplete = more, .items = items.items, .writtenType = found.written };
}

/// Adds the names other files declare that begin as the one written does, after everything that needs
/// no import, each with the edit that imports it; whether a letter more may bring others.
fn offerImports(self: *Server, a: std.mem.Allocator, id: Workspace.FileId, found: Workspace.Completions, at: usize, range: protocol.Range, items: *std.ArrayList(protocol.CompletionItem)) !bool {
    const offers = try importing.completing(&self.workspace, a, id, found, at);
    const text = self.workspace.current(id).?.parse.source;
    for (offers.items) |offer| {
        const names: ?[]const []const u8 = if (self.client.snippets and !found.called) offer.parameters else null;
        const start = position.position(text, offer.edit.start, self.encoding);
        try items.append(a, .{
            .label = offer.name,
            .kind = kindNumber(offer.kind),
            .detail = offer.declared,
            .sortText = try std.mem.concat(a, u8, &.{ "~~", offer.name }),
            .insertTextFormat = if (names == null) null else 2,
            .textEdit = .{ .range = range, .newText = if (names) |each| try words.call(a, offer.name, each) else offer.name },
            .additionalTextEdits = try a.dupe(protocol.TextEdit, &.{.{ .range = .{ .start = start, .end = start }, .newText = offer.edit.text }}),
        });
    }
    return offers.more;
}

/// LSP's CompletionItemKind of what a name is.
fn kindNumber(kind: Workspace.Completion.Kind) u8 {
    return switch (kind) {
        .function => 3,
        .field => 5,
        .variable => 6,
        .module => 9,
        .file => 17,
        .enum_member => 20,
        .constant => 21,
        .type => 22,
    };
}

/// Adds the language's words, after every name the program declares, and the shapes of code to an
/// editor that fills them in.
fn offerWords(self: *Server, a: std.mem.Allocator, range: protocol.Range, items: *std.ArrayList(protocol.CompletionItem)) !void {
    for (words.everywhere) |word| try items.append(a, .{
        .label = word.label,
        .kind = switch (word.kind) {
            .keyword => 14,
            .type => 22,
        },
        .sortText = try std.mem.concat(a, u8, &.{ "~", word.label }),
        .textEdit = .{ .range = range, .newText = word.label },
    });
    if (!self.client.snippets) return;
    for (words.shapes) |shape| try items.append(a, .{
        .label = shape.label,
        .kind = 15,
        .detail = shape.detail,
        .sortText = try std.mem.concat(a, u8, &.{ "~", shape.label }),
        .insertTextFormat = 2,
        .textEdit = .{ .range = range, .newText = shape.body },
    });
}

/// Adds Zig's builtins, each with its signature and the first paragraph its reference says of it.
fn offerBuiltins(self: *Server, a: std.mem.Allocator, range: protocol.Range, called: bool, items: *std.ArrayList(protocol.CompletionItem)) !void {
    const builtins = try self.workspace.builtins();
    for (builtins.keys(), builtins.values()) |label, builtin| {
        const signature_text = try words.oneLine(a, builtin.signature);
        const described = !std.mem.eql(u8, signature_text, label);
        const filled = self.client.snippets and !called and described;
        var names: std.ArrayList([]const u8) = .empty;
        if (filled) for (try words.parameters(a, signature_text)) |span| try names.append(a, words.parameterName(signature_text[span.start..span.end]));
        try items.append(a, .{
            .label = label,
            .kind = 3,
            .detail = if (described) signature_text else null,
            .documentation = .{ .value = builtin.summary },
            .insertTextFormat = if (filled) 2 else null,
            .textEdit = .{ .range = range, .newText = if (filled) try words.call(a, label, names.items) else label },
        });
    }
}

/// A diagnostic the editor sent with a request, as it came and as comlink reads it.
const Sent = struct { raw: strand.json.Raw, seen: protocol.CodeActionParams.Seen };

/// What may be done at the range asked for: a quick fix for each glint finding the editor sends that
/// has one, made for the document's current version, and whose range meets the range; and to an editor
/// that takes actions of a kind, what comlink makes itself, of the kinds asked for.
fn codeActions(self: *Server, a: std.mem.Allocator, given: protocol.CodeActionParams) ![]const protocol.CodeAction {
    var out: std.ArrayList(protocol.CodeAction) = .empty;
    const id = try self.document(a, given.textDocument.uri) orelse return out.items;
    const version = self.workspace.record(id).version orelse return out.items;
    var sent: std.ArrayList(Sent) = .empty;
    for (given.context.diagnostics) |raw| {
        // Exactly, as the action carries it back as it came.
        const seen = protocol.readExact(protocol.CodeActionParams.Seen, a, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A shape comlink does not read is another server's diagnostic: it has no fix here.
            else => continue,
        };
        if (!precedes(given.range.end, seen.range.start) and !precedes(seen.range.end, given.range.start)) try sent.append(a, .{ .raw = raw, .seen = seen });
    }
    if (wanted(given, .quickfix)) for (sent.items) |each| {
        const fix = each.seen.data orelse continue;
        if (!std.mem.eql(u8, each.seen.source orelse "", "glint") or fix.version != version) continue;
        try out.append(a, .{
            .title = try a.print("Fix: {s}", .{each.seen.message}),
            .diagnostics = try a.dupe(strand.json.Raw, &.{each.raw}),
            .edit = try self.workspaceEdit(a, &.{.{ .uri = given.textDocument.uri, .version = version, .edits = fix.edits }}),
            .isPreferred = true,
        });
    };
    const taken = self.client.actions orelse return out.items;
    // Of a text the editor does not hold, no edit fits.
    if (!try self.workspace.ensureRead(id) or self.workspace.apart(id)) return out.items;
    const made = try self.actionsAt(a, id, given);
    const lines = try self.workspace.linesOf(id, self.encoding);
    for (made) |each| {
        if (each.refused != null and !taken.refused) continue;
        const mended: ?[]const strand.json.Raw = if (each.mends) |mends| for (sent.items) |one| {
            if (std.meta.eql(one.seen.range.start, lines.range(mends.start, mends.start).start) and std.mem.eql(u8, one.seen.message, mends.message)) break try a.dupe(strand.json.Raw, &.{one.raw});
        } else null else null;
        const edits = try a.alloc(protocol.TextEdit, each.edits.len);
        for (edits, each.edits) |*to, edit| to.* = .{ .range = lines.range(edit.start, edit.end), .newText = edit.text };
        try out.append(a, .{
            .title = each.title,
            .kind = @tagName(each.kind),
            .diagnostics = mended,
            .edit = if (each.refused != null) null else try self.workspaceEdit(a, &.{.{ .uri = given.textDocument.uri, .version = version, .edits = edits }}),
            .isPreferred = if (each.preferred) true else null,
            .disabled = if (each.refused) |reason| .{ .reason = reason } else null,
        });
    }
    return out.items;
}

/// What comlink itself makes at the range asked for. One that is about the whole file is given only
/// when someone asks, not as the cursor moves.
fn actionsAt(self: *Server, a: std.mem.Allocator, id: Workspace.FileId, given: protocol.CodeActionParams) ![]const action.Action {
    var made: std.ArrayList(action.Action) = .empty;
    const text = self.workspace.current(id).?.parse.source;
    const from = position.offset(text, given.range.start, self.encoding);
    const to = @max(from, position.offset(text, given.range.end, self.encoding));
    const asked = given.context.only != null or given.context.triggerKind == 1;
    if (asked and wanted(given, .@"source.organizeImports")) {
        const edits = try importing.ordered(a, &self.workspace.current(id).?.parse.tree);
        if (edits.len != 0) try made.append(a, .{ .title = "Sort the imports", .kind = .@"source.organizeImports", .edits = edits });
    }
    if (wanted(given, .@"refactor.extract")) if (try refactor.extract(&self.workspace, a, id, from, to)) |extracted| try made.append(a, extracted);
    if (wanted(given, .@"refactor.rewrite")) if (try filling.of(&self.workspace, a, id, from)) |filled| try made.append(a, filled);
    if (wanted(given, .@"refactor.inline")) if (try refactor.inlined(&self.workspace, a, id, from)) |inlined| try made.append(a, inlined);
    if (wanted(given, .quickfix)) try made.insertSlice(a, 0, try fixes.of(&self.workspace, a, id, from, to));
    return made.items;
}

/// Whether the editor asks for actions of `kind`.
fn wanted(given: protocol.CodeActionParams, kind: action.Kind) bool {
    for (given.context.only orelse return true) |asked| if (kind.answers(asked)) return true;
    return false;
}

/// A document's edits, counted in its `version`; null for one not open.
const Edited = struct { uri: []const u8, version: ?i32, edits: []const protocol.TextEdit };

/// The edits as the editor takes them.
fn workspaceEdit(self: *Server, a: std.mem.Allocator, documents: []const Edited) !protocol.WorkspaceEdit {
    if (self.client.versioned) {
        const out = try a.alloc(protocol.WorkspaceEdit.TextDocumentEdit, documents.len);
        for (out, documents) |*to, each| to.* = .{ .textDocument = .{ .uri = each.uri, .version = each.version }, .edits = each.edits };
        return .{ .documentChanges = out };
    }
    const entries = try a.alloc(protocol.WorkspaceEdit.Changes.Entry, documents.len);
    for (entries, documents) |*to, each| to.* = .{ .key = each.uri, .value = each.edits };
    return .{ .changes = .{ .entries = entries } };
}

/// Whether `left` comes before `right`.
fn precedes(left: protocol.Position, right: protocol.Position) bool {
    return left.line < right.line or (left.line == right.line and left.character < right.character);
}

/// The edits that make the document what `zig fmt` writes; null for one that does not parse.
fn formatting(self: *Server, a: std.mem.Allocator, given: protocol.DocumentFormattingParams) !?[]const protocol.TextEdit {
    const id = try self.document(a, given.textDocument.uri) orelse return null;
    if (!try self.workspace.ensureRead(id)) return null;
    if (self.workspace.apart(id)) return error.DocumentApart;
    const made = try self.workspace.format(a, id) orelse return null;
    const lines = try self.workspace.linesOf(id, self.encoding);
    const edits = try a.alloc(protocol.TextEdit, made.len);
    for (edits, made) |*edit, each| edit.* = .{ .range = lines.range(each.start, each.end), .newText = each.text };
    return edits;
}

/// An answer, or why the request is refused (`RequestFailed`, the reason shown to whoever asked).
fn Refusable(comptime T: type) type {
    return union(enum) { answer: T, refused: []const u8 };
}

fn prepareRename(self: *Server, a: std.mem.Allocator, given: protocol.TextDocumentPositionParams) !Refusable(?protocol.PrepareRename) {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return .{ .answer = null };
    if (self.workspace.apart(id)) return error.DocumentApart;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.renaming(a, id, at) orelse
        return if (self.workspace.nameAt(id, at) == null) .{ .answer = null } else .{ .refused = unfound };
    return switch (found) {
        .refused => |why| .{ .refused = why },
        .name => |span| .{ .answer = .{ .range = .{
            .start = position.position(text, span[0], self.encoding),
            .end = position.position(text, span[1], self.encoding),
        }, .placeholder = text[span[0]..span[1]] } },
    };
}

fn rename(self: *Server, a: std.mem.Allocator, given: protocol.RenameParams) !Refusable(?protocol.WorkspaceEdit) {
    const id, const text = try self.textOf(a, given.textDocument.uri) orelse return .{ .answer = null };
    if (self.workspace.apart(id)) return error.DocumentApart;
    const at = position.offset(text, given.position, self.encoding);
    const found = try self.workspace.rename(a, id, at, given.newName) orelse
        return if (self.workspace.nameAt(id, at) == null) .{ .answer = null } else .{ .refused = unfound };
    const edits = switch (found) {
        .refused => |why| return .{ .refused = why },
        .edits => |each| each,
    };
    // Each file's edits, the files in the order their first edit comes.
    var files: std.array_hash_map.Auto(Workspace.FileId, std.ArrayList(protocol.TextEdit)) = .empty;
    for (edits) |edit| {
        const changes = try files.getOrPutValue(a, edit.file, .empty);
        const lines = try self.workspace.linesOf(edit.file, self.encoding);
        try changes.value_ptr.append(a, .{ .range = lines.range(edit.start, edit.end), .newText = given.newName });
    }
    const entries = try a.alloc(Edited, files.count());
    for (entries, files.keys(), files.values()) |*entry, file_id, changes| {
        if (self.workspace.apart(file_id)) return error.DocumentApart;
        entry.* = .{ .uri = try uri.fromPath(a, self.workspace.path(file_id)), .version = self.workspace.record(file_id).version, .edits = changes.items };
    }
    return .{ .answer = try self.workspaceEdit(a, entries) };
}

fn location(self: *Server, a: std.mem.Allocator, found: Workspace.Location) !protocol.Location {
    // One of many, in an answer of a whole package's: each is where a cancel is taken.
    try self.io.checkCancel();
    const start: position.Position = .{ .line = 0, .character = 0 };
    return .{
        .uri = try uri.fromPath(a, self.workspace.path(found.file)),
        // A file not read is named by its start.
        .range = if (self.workspace.current(found.file) == null) .{ .start = start, .end = start } else (try self.workspace.linesOf(found.file, self.encoding)).range(found.start, found.end),
        .writtenType = found.written,
    };
}

/// Publishes what the compiler refuses of the file's current generation (`refusals`), for the
/// version the editor gave it.
fn publish(self: *Server, a: std.mem.Allocator, id: Workspace.FileId, document_uri: []const u8) !void {
    const generation = self.workspace.current(id) orelse return;
    const diagnostics = try self.refusals(a, id, generation.parse, document_uri);
    try self.notify(a, "textDocument/publishDiagnostics", protocol.PublishDiagnosticsParams{
        .uri = document_uri,
        .version = self.workspace.record(id).version,
        .diagnostics = diagnostics,
    });
    return self.queueLint(id, .last);
}

/// What the compiler refuses of a document: the parse and AstGen errors of its text, what `zig
/// ast-check` prints, and the errors its last compile gave on the lines that are as it read them. One
/// both give, as a file saved with it does, is given once.
fn refusals(self: *Server, a: std.mem.Allocator, id: Workspace.FileId, parse: *const Workspace.Parse, document_uri: []const u8) ![]const protocol.Diagnostic {
    var out: std.ArrayList(protocol.Diagnostic) = .empty;
    try out.appendSlice(a, try diagnose(a, parse, self.workspace.path(id), document_uri, self.encoding));
    const own = out.items.len;
    for (try self.compileErrors(a, self.workspace.path(id), parse.source)) |given| {
        if (!repeats(out.items[0..own], given.range, given.message)) try out.append(a, given);
    }
    return out.items;
}

/// A parse's syntax error, else its lowering's compile errors, as `zig ast-check` prints them.
pub fn diagnose(a: std.mem.Allocator, parse: anytype, path: []const u8, document_uri: []const u8, encoding: position.Encoding) ![]const protocol.Diagnostic {
    const tree = &parse.tree;
    const text = parse.source;
    var out: std.ArrayList(protocol.Diagnostic) = .empty;
    if (tree.errors.len != 0) {
        try out.append(a, try syntaxError(a, tree, document_uri, try .init(a, text, encoding)));
        return out.items;
    }
    const zir = parse.zir orelse return out.items;
    if (!zir.hasCompileErrors()) return out.items;
    var wip: std.zig.ErrorBundle.Wip = try .init(a);
    try wip.addZirErrorMessages(zir, tree.*, text, path);
    const bundle = try wip.toOwnedBundle("");
    const lines: position.Lines = try .init(a, text, encoding);
    for (bundle.getMessages()) |index| {
        const message = bundle.getErrorMessage(index);
        // Each note, where it points, in the same file: AstGen reads one.
        const notes = bundle.getNotes(index);
        const related: ?[]protocol.Diagnostic.Related = if (notes.len == 0) null else try a.alloc(protocol.Diagnostic.Related, notes.len);
        if (related) |each| for (each, notes) |*one, note_index| {
            const note = bundle.getErrorMessage(note_index);
            one.* = .{ .location = .{ .uri = document_uri, .range = rangeOf(bundle, note.src_loc, lines) }, .message = bundle.nullTerminatedString(note.msg) };
        };
        try out.append(a, .{ .range = rangeOf(bundle, message.src_loc, lines), .message = bundle.nullTerminatedString(message.msg), .relatedInformation = related });
    }
    return out.items;
}

/// The syntax error std's AstGen reports of a tree with some: the first, its notes with it. What
/// the parser says after it may only follow from it. A string, a character or a comment cut short
/// or with a control byte in it is said to hold that byte, whatever the parser expected there.
fn syntaxError(a: std.mem.Allocator, tree: *const std.zig.Ast, document_uri: []const u8, lines: position.Lines) !protocol.Diagnostic {
    const first = tree.errors[0];
    const token = first.token + @intFromBool(first.token_is_prev);
    const start = tree.tokenStart(token);
    const written = tree.source[start..];
    if (tree.tokenTag(token) == .invalid) for ([_][]const u8{ "\"", "'", "/", "\\\\" }) |opening| {
        if (!std.mem.startsWith(u8, written, opening)) continue;
        const slice = tree.tokenSlice(token);
        const at = for (slice, 0..) |byte, index| {
            if (byte != '\n' and std.ascii.isControl(byte)) break index;
        } else slice.len;
        return .{ .range = lines.range(start + at, start + slice.len), .message = try rendered(a, tree, .{ .tag = .invalid_byte, .token = token, .extra = .{ .offset = at } }) };
    };
    var related: std.ArrayList(protocol.Diagnostic.Related) = .empty;
    for (tree.errors[1..]) |note| {
        if (!note.is_note) break;
        try related.append(a, .{ .location = .{ .uri = document_uri, .range = tokenRange(tree, note, lines) }, .message = try rendered(a, tree, note) });
    }
    return .{
        .range = tokenRange(tree, first, lines),
        .message = try rendered(a, tree, first),
        .relatedInformation = if (related.items.len == 0) null else related.items,
    };
}

/// The token a syntax error names, or the end of the one before what is missing.
fn tokenRange(tree: *const std.zig.Ast, of: std.zig.Ast.Error, lines: position.Lines) protocol.Range {
    const start = tree.tokenStart(of.token);
    const end = start + tree.tokenSlice(of.token).len;
    return lines.range(if (of.token_is_prev) end else start, end);
}

fn rendered(a: std.mem.Allocator, tree: *const std.zig.Ast, of: std.zig.Ast.Error) ![]const u8 {
    var message: std.Io.Writer.Allocating = .init(a);
    try tree.renderError(of, &message.writer);
    return message.written();
}

/// Where an AstGen message points; the file's start for one that points nowhere.
fn rangeOf(bundle: std.zig.ErrorBundle, at: std.zig.ErrorBundle.SourceLocationIndex, lines: position.Lines) protocol.Range {
    if (at == .none) return .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } };
    const span = bundle.getSourceLocation(at);
    return lines.range(span.span_start, span.span_end);
}

fn reply(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, result: anytype) !void {
    try self.send(a, protocol.Reply(@TypeOf(result)){ .id = id, .result = result });
}

fn fail(self: *Server, a: std.mem.Allocator, id: strand.json.Raw, code: protocol.Code, message: []const u8) !void {
    try self.send(a, failure(id, code, message));
}

fn failure(id: strand.json.Raw, code: protocol.Code, message: []const u8) protocol.Failure {
    return .{ .id = id, .@"error" = .{ .code = @backingInt(code), .message = message } };
}

/// A message's body on the server's allocator, for a task to hand the dispatcher.
fn encode(self: *Server, message: anytype) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(self.gpa);
    errdefer body.deinit();
    try protocol.write(&body.writer, self.gpa, message);
    return body.toOwnedSlice();
}

fn notify(self: *Server, a: std.mem.Allocator, method: []const u8, params: anytype) !void {
    try self.send(a, protocol.Notification(@TypeOf(params)){ .method = method, .params = params });
}

/// Asks the editor to ask again for what the newest types and modules may have changed, where it
/// takes that and was answered before them.
fn askAgain(self: *Server, a: std.mem.Allocator) !void {
    if (self.state != .running) return;
    if (self.client.colours) |colours| if (colours.refresh) try self.ask(a, "workspace/semanticTokens/refresh");
    if (self.client.hints) |taken| if (taken.refresh) try self.ask(a, "workspace/inlayHint/refresh");
}

/// Sends a request of comlink's own, under an id no editor's is taken for.
fn ask(self: *Server, a: std.mem.Allocator, method: []const u8) !void {
    self.asked +%= 1;
    try self.send(a, protocol.Request{ .id = try a.print("comlink/{d}", .{self.asked}), .method = method });
}

fn send(self: *Server, a: std.mem.Allocator, message: anytype) !void {
    var body: std.Io.Writer.Allocating = .init(a);
    try protocol.write(&body.writer, a, message);
    try rpc.write(self.out, body.written());
}

test "changes apply in order, a range in the session's units, a change without one the whole text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try applied(a, "const a = 1;\nconst b = 2;\n", &.{
        .{ .range = .{ .start = .{ .line = 1, .character = 6 }, .end = .{ .line = 1, .character = 7 } }, .text = "c" },
        .{ .range = .{ .start = .{ .line = 0, .character = 12 }, .end = .{ .line = 0, .character = 12 } }, .text = " // one" },
    }, .@"utf-16");
    try std.testing.expectEqualStrings("const a = 1; // one\nconst c = 2;\n", text);
    try std.testing.expectEqualStrings("x", try applied(a, "abc", &.{.{ .text = "x" }}, .@"utf-8"));
}

/// A server driven one message and one event at a time, its output kept: no reader task, so a
/// test decides when a query's answer is taken.
const Harness = struct {
    server: Server,
    out: std.Io.Writer.Allocating,
    storage: [64]Event,
    arena: std.heap.ArenaAllocator,
    gate: aegis.Signal(void),

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text = "const x = 1;\nconst y = x;\n";

    /// Initialized, with a.zig open; `gated`: every query waits on the gate until the test opens it (`open`).
    fn init(self: *Harness, gated: bool) !void {
        return self.initAt(gated, null);
    }

    /// `init`, the project at `root` (a `file:` URI), its `initialized` sent: a package there
    /// has its documents linted, at once, without the pause.
    fn initAt(self: *Harness, gated: bool, root: ?[]const u8) !void {
        self.out = .init(gpa);
        self.arena = .init(gpa);
        self.gate = .init();
        // Programs that are none: a test's build is not run.
        try self.server.init(gpa, io, &self.out.writer, .{ .pause = .fromRaw(0), .zig = "/comlink-test/no-zig", .bay = "/comlink-test/no-bay" });
        self.server.events = .init(&self.storage);
        if (gated) self.server.gate = &self.gate;
        if (root) |given| {
            try self.send(try self.arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\",\"capabilities\":{{}}}}}}", .{given}));
            try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        } else try self.send("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"capabilities\":{}}}");
        try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const x = 1;\\nconst y = x;\\n\"}}}");
        self.out.clearRetainingCapacity();
    }

    fn deinit(self: *Harness) void {
        self.server.abandon();
        self.server.drain();
        self.server.deinit();
        self.out.deinit();
        self.arena.deinit();
    }

    /// Opens the gate, once: the queries at it go on and later ones pass. The server's own pointer to
    /// it stays, as a query's task reads that.
    fn open(self: *Harness) void {
        aegis.assert.invariant(self.gate.set(io, {}), "a test opens its gate once");
    }

    fn send(self: *Harness, body: []const u8) !void {
        _ = try self.server.step(self.arena.allocator(), .{ .message = try gpa.dupe(u8, body) });
    }

    /// The folder at `/w` opened, its build never started, as a test tells what its tasks would.
    fn folder(self: *Harness) !*Folder {
        try self.server.openFolder(self.arena.allocator(), "file:///w");
        return self.server.folders.items[0];
    }

    /// Word of a compile of the first folder opened.
    fn compile(self: *Harness, update: compiling.Update) !void {
        _ = try self.server.step(self.arena.allocator(), .{ .compile = .{ .folder = 1, .update = update } });
    }

    /// `y`'s use of `x`: line 1, character 10.
    fn define(self: *Harness, comptime id: []const u8) !void {
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"},\"position\":{\"line\":1,\"character\":10}}}");
    }

    fn cancel(self: *Harness, comptime id: []const u8) !void {
        try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":" ++ id ++ "}}");
    }

    /// Takes the next event, as the dispatcher's loop does.
    fn take(self: *Harness) !void {
        _ = try self.server.step(self.arena.allocator(), try self.server.events.getOne(io));
    }

    /// Every message written since the last check is `expected`'s, in order; a `*` ending one
    /// matches any rest.
    fn expect(self: *Harness, expected: []const []const u8) !void {
        var input: std.Io.Reader = .fixed(self.out.written());
        for (expected) |want| {
            const body = try rpc.read(&input, gpa);
            defer gpa.free(body);
            if (std.mem.endsWith(u8, want, "*")) {
                try std.testing.expectStringStartsWith(body, want[0 .. want.len - 1]);
            } else try std.testing.expectEqualStrings(want, body);
        }
        try std.testing.expectEqual(@as(usize, 0), input.bufferedLen());
        self.out.clearRetainingCapacity();
    }
};

/// A package on disk, and a harness whose project it is: its open documents are linted, the
/// harness's own a.zig, outside it, among them.
const Packaged = struct {
    tmp: aegis.own.OwnedIo(std.testing.TmpDir, cleanTmp),
    arena: std.heap.ArenaAllocator,
    harness: Harness,
    root_uri: []const u8,

    const manifest = ".{ .name = .pkg, .version = \"0.1.0\", .fingerprint = 0x1c0ffee, .paths = .{\"src\"} }\n";

    fn init(self: *Packaged, gated: bool, files: []const [2][]const u8) !void {
        self.tmp = .init(std.testing.tmpDir(.{}));
        errdefer self.tmp.deinit(Harness.io);
        self.arena = .init(Harness.gpa);
        errdefer self.arena.deinit();
        try self.tmp.borrow().dir.createDirPath(Harness.io, "src");
        try self.write("build.zig.zon", manifest);
        for (files) |each| try self.write(each[0], each[1]);
        self.root_uri = try uri.fromPath(self.arena.allocator(), try self.tmp.borrow().dir.realPathFileAlloc(Harness.io, ".", self.arena.allocator()));
        try self.harness.initAt(gated, self.root_uri);
    }

    fn deinit(self: *Packaged) void {
        self.harness.deinit();
        self.arena.deinit();
        self.tmp.deinit(Harness.io);
    }

    fn cleanTmp(tmp: *std.testing.TmpDir, _: std.Io) void {
        tmp.cleanup();
    }

    fn write(self: *Packaged, path: []const u8, text: []const u8) !void {
        try self.tmp.borrow().dir.writeFile(Harness.io, .{ .sub_path = path, .data = text });
    }

    fn uriOf(self: *Packaged, path: []const u8) ![]const u8 {
        return self.arena.allocator().print("{s}/{s}", .{ self.root_uri, path });
    }

    fn id(self: *Packaged, path: []const u8) !Workspace.FileId {
        return (try self.harness.server.document(self.arena.allocator(), try self.uriOf(path))).?;
    }

    /// The document at `path` opened with `text`, at version 1.
    fn open(self: *Packaged, path: []const u8, text: []const u8) !void {
        try self.harness.send(try self.arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":{f}}}}}}}", .{ try self.uriOf(path), std.json.fmt(text, .{}) }));
    }

    /// The document at `path` changed to `version` by `changes`, a JSON array of them.
    fn change(self: *Packaged, path: []const u8, version: i32, changes: []const u8) !void {
        try self.harness.send(try self.arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":{d}}},\"contentChanges\":{s}}}}}", .{ try self.uriOf(path), version, changes }));
    }

    /// Takes events until nothing runs or waits.
    fn settled(self: *Packaged) !void {
        while (self.harness.server.running != null) try self.harness.take();
    }

    /// The document's notification or request `method`, whose `params` hold no more than its URI.
    fn tell(self: *Packaged, head: []const u8, method: []const u8, path: []const u8) !void {
        try self.harness.send(try self.arena.allocator().print("{{\"jsonrpc\":\"2.0\",{s}\"method\":\"{s}\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}}}}}", .{ head, method, try self.uriOf(path) }));
    }
};

const answer_1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"uri\":\"file:///w/a.zig\",\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":7}}}}";

test "queries are answered in the order asked, each once its task ends; a cancel after the answer changes nothing" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    try harness.define("1");
    try harness.define("2");
    try harness.take();
    try harness.take();
    try harness.cancel("1");
    try harness.expect(&.{ answer_1, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":*" });
}

test "a request is answered with its id as it was sent, however many names it holds" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const a = harness.arena.allocator();
    // A thousand names in one object, more than strand writes without an allocator.
    var id: std.Io.Writer.Allocating = .init(a);
    for (0..1000) |i| try id.writer.print("{c}\"k{d}\":0", .{ @as(u8, if (i == 0) '{' else ','), i });
    try id.writer.writeByte('}');
    try harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"none\"}}", .{id.written()}));
    try harness.expect(&.{try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"none\"}}}}", .{id.written()})});
    try harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///w/a.zig\"}},\"position\":{{\"line\":1,\"character\":10}}}}}}", .{id.written()}));
    try harness.take();
    try harness.expect(&.{try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":*", .{id.written()})});
}

test "a request whose id is no Unicode is refused, as no reply can carry it, and the session goes on" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    try harness.define("\"\\ud83d\"");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,*"});
    try harness.define("1");
    try harness.take();
    try harness.expect(&.{answer_1});
}

test "an edit that holds half a surrogate pair is taken, and the edits after it land where the editor counts them" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const change = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":";
    const at = "},\"contentChanges\":[{\"range\":{\"start\":{\"line\":";
    try harness.send(change ++ "2" ++ at ++ "0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"text\":\"// \\ud83d\\n\"}]}}");
    try harness.send(change ++ "3" ++ at ++ "0,\"character\":4},\"end\":{\"line\":0,\"character\":4}},\"text\":\"a\"}]}}");
    try harness.send(change ++ "4" ++ at ++ "2,\"character\":6},\"end\":{\"line\":2,\"character\":7}},\"text\":\"z\"}]}}");
    const file = (try harness.server.workspace.find("/w/a.zig")).?;
    try std.testing.expectEqualStrings("// \u{fffd}a\nconst x = 1;\nconst z = x;\n", harness.server.workspace.current(file).?.parse.source);
    try std.testing.expectEqual(@as(?i32, 4), harness.server.workspace.record(file).version);
}

test "a document of nine megabytes is opened as any other is" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const a = harness.arena.allocator();
    const long = try a.alloc(u8, 9 << 20);
    @memset(long, 'x');
    try harness.send(try std.mem.concat(a, u8, &.{ "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/long.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"//", long, "\"}}}" }));
    const file = (try harness.server.workspace.find("/w/long.zig")).?;
    try std.testing.expectEqual(@as(?i32, 1), harness.server.workspace.record(file).version);
    try std.testing.expectEqual(long.len + 2, harness.server.workspace.current(file).?.parse.source.len);
}

test "a change that cannot be read leaves the document without a text, said so, until one is given whole" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const change = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":";
    const said = ",\"diagnostics\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"severity\":1,\"source\":\"zig\",\"message\":\"comlink cannot read this text (*";
    const diagnosed = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/a.zig\",\"version\":";
    const file = (try harness.server.workspace.find("/w/a.zig")).?;
    try harness.send(change ++ "2},\"contentChanges\":[{\"text\":7}]}}");
    try harness.expect(&.{diagnosed ++ "2" ++ said});
    try std.testing.expect(harness.server.workspace.current(file) == null);
    // Counted in the text that was not read: it is not applied to the one before it.
    try harness.send(change ++ "3},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"text\":\"a\"}]}}");
    try harness.expect(&.{diagnosed ++ "3" ++ said});
    try std.testing.expect(harness.server.workspace.current(file) == null);
    try harness.send(change ++ "4},\"contentChanges\":[{\"text\":\"const w = 1;\\n\"}]}}");
    try harness.expect(&.{diagnosed ++ "4,\"diagnostics\":[]}}"});
    try std.testing.expectEqualStrings("const w = 1;\n", harness.server.workspace.current(file).?.parse.source);
}

test "a change whose range or version does not read, and a message that is no JSON, leave no document with the text before" {
    const change = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":";
    const ranged = change ++ "2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":";
    const cases = [_][]const u8{
        ranged ++ "-1},\"end\":{\"line\":0,\"character\":0}},\"text\":\"a\"}]}}",
        ranged ++ "0.5},\"end\":{\"line\":0,\"character\":0}},\"text\":\"a\"}]}}",
        ranged ++ "0},\"end\":{\"line\":4294967296,\"character\":0}},\"text\":\"a\"}]}}",
        ranged ++ "0}},\"text\":\"a\"}]}}",
        change ++ "4294967296},\"contentChanges\":[{\"text\":\"a\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"version\":2},\"contentChanges\":[{\"text\":\"a\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{",
    };
    for (cases) |body| {
        errdefer std.log.err("after {s}", .{body});
        var harness: Harness = undefined;
        try harness.init(false);
        defer harness.deinit();
        const file = (try harness.server.workspace.find("/w/a.zig")).?;
        try harness.send(body);
        try std.testing.expect(harness.server.workspace.current(file) == null);
        // Counted in the text that was not read: it is not applied to the one before it.
        try harness.send(change ++ "3},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"text\":\"a\"}]}}");
        try std.testing.expect(harness.server.workspace.current(file) == null);
        try harness.send(change ++ "4},\"contentChanges\":[{\"text\":\"const w = 1;\\n\"}]}}");
        try std.testing.expectEqualStrings("const w = 1;\n", harness.server.workspace.current(file).?.parse.source);
    }
}

test "a message past the largest read is passed over, the next one read, and no open document keeps the text before" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const a = harness.arena.allocator();
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/b.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const b = 1;\\n\"}}}");
    const long = try a.alloc(u8, rpc.max_body + 1);
    @memset(long, ' ');
    var stream: std.Io.Writer.Allocating = .init(a);
    try rpc.write(&stream.writer, long);
    try rpc.write(&stream.writer, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/b.zig\",\"version\":3},\"contentChanges\":[{\"text\":\"const c = 1;\\n\"}]}}");
    var input: std.Io.Reader = .fixed(stream.written());
    harness.server.readMessages(.causeless(&input));
    while (true) {
        const event = try harness.server.events.getOne(Harness.io);
        if (event == .ended) break;
        _ = try harness.server.step(a, event);
    }
    const first = (try harness.server.workspace.find("/w/a.zig")).?;
    const second = (try harness.server.workspace.find("/w/b.zig")).?;
    try std.testing.expect(harness.server.workspace.current(first) == null);
    try std.testing.expectEqualStrings("const c = 1;\n", harness.server.workspace.current(second).?.parse.source);
}

test "a change to a document whose opening was lost leaves it without a text, never the file's on disk, until one is given whole" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const change = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/b.zig\",\"version\":";
    try harness.send(change ++ "2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"text\":\"a\"}]}}");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/b.zig\",\"version\":2,*"});
    const file = (try harness.server.workspace.find("/w/b.zig")).?;
    try std.testing.expect(!try harness.server.workspace.ensureRead(file));
    try harness.send(change ++ "3},\"contentChanges\":[{\"text\":\"const w = 1;\\n\"}]}}");
    try std.testing.expectEqualStrings("const w = 1;\n", harness.server.workspace.current(file).?.parse.source);
}

/// A build's one module, generated whole as `contents`, as `configured.read` gives it.
fn generatedModule(contents: []const u8) !configured.Configured {
    var arena: std.heap.ArenaAllocator = .init(Harness.gpa);
    errdefer arena.deinit();
    const Module = @typeInfo(@FieldType(configured.Configured, "modules")).pointer.child;
    const modules = try arena.allocator().alloc(Module, 1);
    modules[0] = .{ .root = "/w/generated/table.zig", .imports = &.{}, .contents = contents };
    return .{ .arena = arena, .modules = modules };
}

/// A text Zig takes and glint's limits refuse: a chain of more operands than one expression may have.
fn pastLimits(a: std.mem.Allocator) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "pub const x = 1");
    for (0..600) |_| try text.appendSlice(a, " + 1");
    try text.appendSlice(a, ";\n");
    return text.items;
}

test "a generated module past glint's limits is left unread, and the session goes on" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const folder = try harness.folder();
    const a = harness.arena.allocator();
    _ = try harness.server.step(a, .{ .configured = .{ .folder = folder.number, .result = try generatedModule(try pastLimits(a)) } });
    const generated = (try harness.server.workspace.find("/w/generated/table.zig")).?;
    try std.testing.expect(harness.server.workspace.current(generated) == null);
    try harness.define("1");
    try harness.take();
    try harness.expect(&.{answer_1});
}

test "an edit applies whatever becomes of the build's modules taken before it" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    const folder = try harness.folder();
    folder.held = try generatedModule(try pastLimits(harness.arena.allocator()));
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"const z = 1;\\n\"}]}}");
    try std.testing.expect(folder.held == null);
    const file = (try harness.server.workspace.find("/w/a.zig")).?;
    try std.testing.expectEqualStrings("const z = 1;\n", harness.server.workspace.current(file).?.parse.source);
}

test "the modules of a package bay develops are its development build's, and the ones it ships where that does not configure" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // The programs are shell scripts.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // Each says it ran, with what, and configures nothing.
    for ([_][]const u8{ "bay", "zig" }) |program| try tmp.dir.writeFile(io, .{
        .sub_path = program,
        .data = try a.print("#!/bin/sh\necho {s} \"$@\" >> ran\n", .{program}),
        .flags = .{ .permissions = .executable_file },
    });
    var out: std.Io.Writer.Allocating = .init(a);
    var server: Server = undefined;
    try server.init(std.testing.allocator, io, &out.writer, .{
        .zig = try std.Io.Dir.path.join(a, &.{ root, "zig" }),
        .bay = try std.Io.Dir.path.join(a, &.{ root, "bay" }),
    });
    defer server.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .pkg, .version = \"0.1.0\", .dev_dependencies = .{} }\n" });
    try std.testing.expectError(error.EndOfStream, server.readConfiguration(root));
    try std.testing.expectEqualStrings("bay dev --listen=-\nzig build --listen=-\n", try tmp.dir.readFileAlloc(io, "ran", a, .limited(1024)));
    try tmp.dir.deleteFile(io, "ran");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = Packaged.manifest });
    try std.testing.expectError(error.EndOfStream, server.readConfiguration(root));
    try std.testing.expectEqualStrings("zig build --listen=-\n", try tmp.dir.readFileAlloc(io, "ran", a, .limited(1024)));
}

test "a file's place in its package has the bytes of its name" {
    if (uri.host == .windows) return error.SkipZigTest; // `\` is no byte of a name there.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("src/a\\b.zig", (try packagePath(a, "/w/pkg/", "/w/pkg/src/a\\b.zig")).?);
    try std.testing.expect(try packagePath(a, "/w/pkg", "/w/pkg\\src/a.zig") == null);
}

test "a cancelled query is answered RequestCancelled: a waiting one at once, the running one at its next cancellation point" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.define("\"two\"");
    try harness.cancel("\"two\"");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":\"two\",\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}"});
    // An id never asked, and one spelled as another type (`"1"` is not `1`), cancel nothing.
    try harness.cancel("9");
    try harness.cancel("\"1\"");
    try harness.expect(&.{});
    try harness.cancel("1");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}"});
    try std.testing.expect(harness.server.running == null);
}

test "an edit cancels the running query and refuses the waiting ones as ContentModified, then applies" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.define("2");
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"const z = 1;\\n\"}]}}");
    try harness.expect(&.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32801,\"message\":\"the document changed before the answer\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32801,\"message\":\"the document changed before the answer\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/a.zig\",\"version\":2,*",
    });
    try std.testing.expectEqualStrings("const z = 1;\n", harness.server.workspace.current((try harness.server.workspace.find("/w/a.zig")).?).?.parse.source);
    // A query asked after the edit runs on the new text.
    harness.open();
    try harness.define("3");
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}"});
}

test "a document's symbols, however many are left, stop at a cancel" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const asked = struct {
        /// Cancelled first, then asked: what is left of it stops at its next cancellation point.
        fn symbols(server: *Server, a: std.mem.Allocator, gate: *aegis.Signal(void)) anyerror!usize {
            if (gate.wait(server.io)) |_| {} else |err| switch (err) {
                error.Canceled => server.io.recancel(),
            }
            return (try server.symbolTree(a, .{ .textDocument = .{ .uri = "file:///w/a.zig" } })).len;
        }
    };
    var task = try Harness.io.concurrent(asked.symbols, .{ &harness.server, harness.arena.allocator(), &harness.gate });
    try std.testing.expectError(error.Canceled, task.cancel(Harness.io));
}

test "a session canceled while it waits for a message ends canceled, not as its editor's exit" {
    var out: std.Io.Writer.Allocating = .init(Harness.gpa);
    defer out.deinit();
    var server: Server = undefined;
    try server.init(Harness.gpa, Harness.io, &out.writer, .{});
    defer server.deinit();
    var storage: [1]Event = undefined;
    server.events = .init(&storage);
    var serving = try Harness.io.concurrent(serve, .{&server});
    try std.testing.expectError(error.Canceled, serving.cancel(Harness.io));
}

test "a read of the messages that is canceled puts nothing, and one that fails ends the input" {
    const cause = struct {
        fn canceled(_: *const anyopaque) ?anyerror {
            return error.Canceled;
        }
    };
    var out: std.Io.Writer.Allocating = .init(Harness.gpa);
    defer out.deinit();
    var server: Server = undefined;
    try server.init(Harness.gpa, Harness.io, &out.writer, .{});
    defer server.deinit();
    var storage: [1]Event = undefined;
    server.events = .init(&storage);
    var input: std.Io.Reader = .failing;
    var taken: [1]Event = undefined;
    server.readMessages(.init(&input, &input, cause.canceled));
    try std.testing.expectEqual(@as(usize, 0), try server.events.get(Harness.io, &taken, 0));
    server.readMessages(.causeless(&input));
    try std.testing.expectEqual(@as(usize, 1), try server.events.get(Harness.io, &taken, 0));
    try std.testing.expectEqual(@as(?anyerror, null), taken[0].ended);
}

test "a session canceled as it looks for a folder's build is told so" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const opened = try harness.folder();
    const fio = try @import("shakedown").FaultIo.init(Harness.gpa, Harness.io, .{});
    defer fio.deinit();
    harness.server.io = fio.io();
    defer harness.server.io = Harness.io;
    // The package's manifest is looked for, then its build.zig.
    for ([_]u32{ 1, 2 }) |n| {
        try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = n } }, .fault = .cancel }});
        try std.testing.expectError(error.Canceled, harness.server.startFolder(harness.arena.allocator(), opened));
        try std.testing.expect(!opened.scripted);
    }
}

test "a request that cannot be started nor refused is let go once" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const out = harness.server.out;
    var closed: std.Io.Writer = .failing;
    harness.server.io = .failing;
    harness.server.out = &closed;
    const asked = harness.define("1");
    harness.server.io = Harness.io;
    harness.server.out = out;
    try std.testing.expectError(error.WriteFailed, asked);
    try std.testing.expectEqual(@as(usize, 0), harness.server.waiting.items.len);
}

test "the build's modules are read again once a build file is saved, and once for all by initialized" {
    var package: Packaged = undefined;
    try package.init(false, &.{.{ "build.zig", "" }});
    defer package.deinit();
    const folder = package.harness.server.folders.items[0];
    while (folder.configuring != null) try package.harness.take();
    try package.harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try std.testing.expect(folder.configuring == null);
    try package.tell("", "textDocument/didSave", "src/a.zig");
    try std.testing.expect(folder.configuring == null);
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |path| {
        try package.tell("", "textDocument/didSave", path);
        try std.testing.expect(folder.configuring != null);
        // Saved while it is read: it is read again after.
        try package.tell("", "textDocument/didSave", path);
        while (folder.configure_again) try package.harness.take();
        try std.testing.expect(folder.configuring != null);
        while (folder.configuring != null) try package.harness.take();
    }
}

test "every caller the call hierarchy names can be asked for its own calls" {
    const source =
        \\fn add(x: u32) u32 {
        \\    return x;
        \\}
        \\const start = add(1);
        \\comptime {
        \\    _ = add(2);
        \\}
        \\test add {
        \\    _ = add(3);
        \\}
        \\test "named" {
        \\    _ = add(4);
        \\}
        \\test {
        \\    _ = add(5);
        \\}
        \\
    ;
    var package: Packaged = undefined;
    try package.init(false, &.{.{ "src/a.zig", source }});
    defer package.deinit();
    const a = package.arena.allocator();
    const server = &package.harness.server;
    try package.open("src/a.zig", source);
    try package.settled();
    const incoming = try server.incomingCalls(a, .{ .item = .{ .uri = try package.uriOf("src/a.zig"), .name = "add", .kind = 12, .selectionRange = .{ .start = .{ .line = 0, .character = 3 }, .end = .{ .line = 0, .character = 6 } } } });
    const callers = [_][]const u8{ "start", "a.zig", "test add", "test \"named\"", "test" };
    try std.testing.expectEqual(callers.len, incoming.len);
    for (callers) |caller| {
        const from = for (incoming) |call| {
            if (std.mem.eql(u8, call.from.name, caller)) break call.from;
        } else return error.CallerNotNamed;
        const item: protocol.CallsParams = .{ .item = .{ .uri = from.uri, .name = from.name, .kind = from.kind, .selectionRange = from.selectionRange } };
        const outgoing = try server.outgoingCalls(a, item);
        try std.testing.expectEqual(@as(usize, 1), outgoing.len);
        try std.testing.expectEqualStrings("add", outgoing[0].to.name);
        // Nothing calls a test or a file.
        if (!std.mem.eql(u8, caller, "start")) try std.testing.expectEqual(@as(usize, 0), (try server.incomingCalls(a, item)).len);
    }
}

test "a text that does not parse has one error, what the parser notes of it beside it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { text: []const u8, message: []const u8, notes: usize, start: u32, end: u32 }{
        .{ .text = "const S = struct { a: u8, const x = 1; b: u8 };\n", .message = "declarations are not allowed between container fields", .notes = 2, .start = 26, .end = 31 },
        .{ .text = "const x = \"cut;\nconst y = 1 1;\n", .message = "string literal contains invalid byte: '\\n'", .notes = 0, .start = 15, .end = 15 },
    };
    for (cases) |case| {
        var parse: Workspace.Parse = try .initWithLowering(std.testing.allocator, case.text, .{}, true, .zig);
        defer parse.deinit();
        const found = try diagnose(a, &parse, "/w/a.zig", "file:///w/a.zig", .@"utf-8");
        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expectEqualStrings(case.message, found[0].message);
        try std.testing.expectEqual(position.Range{ .start = .{ .line = 0, .character = case.start }, .end = .{ .line = 0, .character = case.end } }, found[0].range);
        try std.testing.expectEqual(case.notes, if (found[0].relatedInformation) |notes| notes.len else 0);
    }
}

test "a save stops the running query before it writes the workspace" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"}}}");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32801,\"message\":\"the document changed before the answer\"}}"});
    try std.testing.expect(harness.server.running == null);
}

test "a shutdown cancels what is still asked, then answers" {
    var harness: Harness = undefined;
    try harness.init(true);
    defer harness.deinit();
    try harness.define("1");
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}");
    try harness.expect(&.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}",
    });
}

test "a lint gives way to a request and runs again after it; an edit cancels it; a cancelled lint writes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(Harness.io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .pkg, .version = \"0.1.0\", .fingerprint = 0x1c0ffee, .paths = .{\"src\"} }\n" });
    try tmp.dir.createDirPath(Harness.io, "src");
    const root = try tmp.dir.realPathFileAlloc(Harness.io, ".", Harness.gpa);
    defer Harness.gpa.free(root);
    var harness: Harness = undefined;
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const root_uri = try uri.fromPath(arena.allocator(), root);
    try harness.initAt(true, root_uri);
    defer harness.deinit();
    const file_uri = try arena.allocator().print("{s}/src/a.zig", .{root_uri});
    const glint_json_uri = try arena.allocator().print("{s}/glint.json", .{root_uri});
    const manifest_uri = try arena.allocator().print("{s}/build.zig.zon", .{root_uri});
    // Opened: AstGen's diagnostics at once, and a lint, waiting on the gate, runs.
    try harness.send(try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const x = 1;\\n\"}}}}}}", .{file_uri}));
    try harness.expect(&.{try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":1,\"diagnostics\":[]}}}}", .{file_uri})});
    try std.testing.expect(harness.server.running.?.pending.query == .lint);
    // A request: the lint gives way, writing nothing, and the request runs.
    try harness.define("1");
    try harness.expect(&.{});
    try std.testing.expect(harness.server.running.?.pending.query == .definition);
    // Answered (cancelled here), the lint runs again.
    try harness.cancel("1");
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32800,\"message\":\"the request was cancelled\"}}"});
    try std.testing.expect(harness.server.running.?.pending.query == .lint);
    // An edit cancels it: the new version's AstGen diagnostics alone, and its lint runs.
    try harness.send(try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":2}},\"contentChanges\":[{{\"text\":\"pub const x = 1;\\n\"}}]}}}}", .{file_uri}));
    try harness.expect(&.{try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":2,\"diagnostics\":[]}}}}", .{file_uri})});
    try std.testing.expect(harness.server.running.?.pending.query == .lint);
    // A request makes it give way once more. The gate opened, that is answered and the lints
    // finish: the harness's a.zig, outside the package, with nothing to write, then this one: the
    // problems of glint.json and of the manifest (none), then the document's diagnostics for the
    // version it read. Each event is taken until nothing runs, as a running task always ends with one.
    try harness.define("2");
    harness.open();
    while (harness.server.running != null) try harness.take();
    try harness.expect(&.{
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":*",
        try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[]}}}}", .{glint_json_uri}),
        try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[]}}}}", .{manifest_uri}),
        try arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":2,*", .{file_uri}),
    });
    try std.testing.expect(harness.server.running == null and harness.server.linting.items.len == 0);
}

test "a document closed while another's lint runs leaves that lint running" {
    var package: Packaged = undefined;
    try package.init(true, &.{});
    defer package.deinit();
    try package.open("src/a.zig", "const x = 1;\n");
    try package.open("src/b.zig", "const y = 1;\n");
    // The first in line, which its close takes out of it.
    try package.harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"}}}");
    try std.testing.expectEqual(try package.id("src/a.zig"), package.harness.server.running.?.pending.file.?);
    try package.tell("", "textDocument/didClose", "src/b.zig");
    try std.testing.expectEqual(try package.id("src/a.zig"), package.harness.server.running.?.pending.file.?);
}

test "the package's documents are linted however the editor spells its root" {
    var package: Packaged = undefined;
    try package.init(false, &.{});
    defer package.deinit();
    var harness: Harness = undefined;
    try harness.initAt(false, try package.arena.allocator().print("{s}/src/..", .{package.root_uri}));
    defer harness.deinit();
    while (harness.server.running != null) try harness.take();
    const id = (try harness.server.document(harness.arena.allocator(), try package.uriOf("src/a.zig"))).?;
    try harness.server.workspace.opened(id, "pub const mask = 6 & 2 | 1;\n", 1);
    try harness.server.queueLint(id, .last);
    try harness.server.next(harness.arena.allocator());
    while (harness.server.running != null) try harness.take();
    try std.testing.expect(std.mem.find(u8, harness.out.written(), "\"code\":\"Z034\"") != null);
}

test "a document open in a folder is linted as the folder opens, and what was said of it goes with the folder" {
    var package: Packaged = undefined;
    try package.init(false, &.{});
    defer package.deinit();
    const a = package.arena.allocator();
    try package.open("src/a.zig", "pub const mask = 6 & 2 | 1;\n");
    try package.settled();
    try std.testing.expect(std.mem.find(u8, package.harness.out.written(), "\"code\":\"Z034\"") != null);
    package.harness.out.clearRetainingCapacity();
    const folders = "{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWorkspaceFolders\",\"params\":{{\"event\":{{\"added\":[{s}],\"removed\":[{s}]}}}}}}";
    const folder = try a.print("{{\"uri\":\"{s}\",\"name\":\"pkg\"}}", .{package.root_uri});
    try package.harness.send(try a.print(folders, .{ "", folder }));
    const said_nothing = "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}/{s}\",{s}\"diagnostics\":[]}}}}";
    try package.harness.expect(&.{
        try a.print(said_nothing, .{ package.root_uri, "src/a.zig", "\"version\":1," }),
        try a.print(said_nothing, .{ package.root_uri, "glint.json", "" }),
        try a.print(said_nothing, .{ package.root_uri, "build.zig.zon", "" }),
    });
    try std.testing.expectEqual(null, package.harness.server.running);
    try package.harness.send(try a.print(folders, .{ folder, "" }));
    try package.settled();
    try std.testing.expect(std.mem.find(u8, package.harness.out.written(), "\"code\":\"Z034\"") != null);
}

test "a document whose text cannot be taken is not linted, however it came" {
    var package: Packaged = undefined;
    // A configuration refused, so the lint has no more to say than the document's own errors.
    try package.init(false, &.{.{ "glint.json", "{\"function_limit\":20}" }});
    defer package.deinit();
    try package.open("src/a.zig", "const x = 1;\n");
    // Its lint is running, or waiting.
    try package.change("src/a.zig", 2, "[{\"text\":\"const @\\\"\\\\q\\\" = 1;\\n\"}]");
    try package.settled();
    package.harness.out.clearRetainingCapacity();
    // Another program wrote such a text.
    try package.write("src/b.zig", "const y = 1;\n");
    try package.open("src/b.zig", "const y = 1;\n");
    try package.settled();
    package.harness.out.clearRetainingCapacity();
    try package.write("src/b.zig", "const @\"\\q\" = 1;\n");
    try package.harness.server.queueLint(try package.id("src/b.zig"), .last);
    try package.harness.server.next(package.arena.allocator());
    try package.settled();
    try package.harness.expect(&.{});
}

test "no edit is made for an open document whose file another program wrote: its editor holds another text" {
    var package: Packaged = undefined;
    try package.init(false, &.{});
    defer package.deinit();
    const a = package.arena.allocator();
    const source = "const mask  = 6 & 2 | 1;\n";
    try package.write("src/a.zig", source);
    try package.open("src/a.zig", source);
    try package.settled();
    package.harness.out.clearRetainingCapacity();
    try package.write("src/a.zig", "// Another program's line.\n" ++ source);
    const document_uri = try package.uriOf("src/a.zig");
    try package.harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/formatting\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"options\":{{\"tabSize\":4,\"insertSpaces\":true}}}}}}", .{document_uri}));
    try package.settled();
    try package.harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/prepareRename\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":0,\"character\":6}}}}}}", .{document_uri}));
    try package.settled();
    try package.harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/rename\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":0,\"character\":6}},\"newName\":\"bits\"}}}}", .{document_uri}));
    try package.settled();
    try package.harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/completion\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":0,\"character\":6}}}}}}", .{document_uri}));
    try package.settled();
    const refused = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32801,\"message\":\"the file changed on disk since the editor read it*";
    try package.harness.expect(&.{ try a.print(refused, .{1}), try a.print(refused, .{2}), try a.print(refused, .{3}), try a.print(refused, .{4}) });
    // What the lint says is of the file: for no version of the editor's text, and with no fix.
    try package.harness.server.queueLint(try package.id("src/a.zig"), .last);
    try package.harness.server.next(a);
    try package.settled();
    try std.testing.expect(std.mem.find(u8, package.harness.out.written(), "\"code\":\"Z034\"") != null);
    try std.testing.expect(std.mem.find(u8, package.harness.out.written(), "\"version\"") == null);
    try std.testing.expect(std.mem.find(u8, package.harness.out.written(), "\"data\"") == null);
    package.harness.out.clearRetainingCapacity();
}

test "an edit is counted in the text the editor holds, though comlink could not take that one" {
    var package: Packaged = undefined;
    try package.init(true, &.{});
    defer package.deinit();
    const a = package.arena.allocator();
    try package.open("src/a.zig", "const @\"x\" = 1;\n");
    package.harness.out.clearRetainingCapacity();
    // `@"\x"`, as an editor that closes quotes by itself passes through on the way to `@"\x41"`.
    try package.change("src/a.zig", 2, "[{\"range\":{\"start\":{\"line\":0,\"character\":8},\"end\":{\"line\":0,\"character\":8}},\"text\":\"\\\\\"}]");
    try package.change("src/a.zig", 3, "[{\"range\":{\"start\":{\"line\":0,\"character\":10},\"end\":{\"line\":0,\"character\":10}},\"text\":\"41\"}]");
    const diagnostics_message = "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":{d},\"diagnostics\":{s}";
    try package.harness.expect(&.{
        try a.print(diagnostics_message, .{ try package.uriOf("src/a.zig"), 2, "[{*" }),
        try a.print(diagnostics_message, .{ try package.uriOf("src/a.zig"), 3, "[]}}" }),
    });
    try std.testing.expectEqualStrings("const @\"\\x41\" = 1;\n", package.harness.server.workspace.current(try package.id("src/a.zig")).?.parse.source);
}

test "a document's findings have the severity the gate gives them: glint.json and build.zig.zon say it, and no other file" {
    // One finding under glint's defaults, at gate: Z034, on the `&` of the second line.
    const source = "pub fn mask(a: u32, b: u32) u32 {\n    return a & b | 1;\n}\n";
    const shipping = ".{ .name = .pkg, .version = \"0.1.0\", .fingerprint = 0x1c0ffee, .paths = .{\"src\"} }\n";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const own = std.fmt.bytesToHex(digest, .lower);
    const other: [64]u8 = @splat('0');
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vendored = "{{\"vendored\":[{{\"path\":\"src/a.zig\",\"upstream\":\"theirs\",\"verification\":\"their tests\",\"sha256\":\"{s}\"}}]}}";
    const none = "[]}}";
    // A configuration file's problem is shown at its start.
    const at_start = "[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"severity\":";
    const finding = "[{\"range\":{\"start\":{\"line\":1,\"character\":13},\"end\":{\"line\":1,\"character\":14}},\"severity\":";
    const gated = finding ++ "1,\"code\":\"Z034\",\"source\":\"glint\",*";
    const Case = struct {
        /// `glint.json`; null, the package has none.
        document: ?[]const u8,
        manifest: []const u8 = shipping,
        /// The diagnostics published on each file, as `Harness.expect` compares them.
        on_document: []const u8 = none,
        on_manifest: []const u8 = none,
        on_source: []const u8,
    };
    const cases = [_]Case{
        .{ .document = null, .on_source = gated },
        .{ .document = "{}", .on_source = gated },
        .{
            .document = "{\"rules\":[{\"id\":\"Z034\",\"level\":\"report\"}]}",
            .on_document = at_start ++ "3,\"source\":\"glint\",\"message\":\"Z034 is set to report, *",
            .on_source = finding ++ "2,\"code\":\"Z034\",\"source\":\"glint\",*",
        },
        .{ .document = "{\"profile\":\"none\"}", .on_source = none },
        // An upstream's copy, and a file that no longer is one.
        .{ .document = try a.print(vendored, .{&own}), .on_source = none },
        .{ .document = try a.print(vendored, .{&other}), .on_source = gated },
        // What glint refuses, in either file, is said there, and no rule is run.
        .{ .document = "{\"function_limit\":20}", .on_document = at_start ++ "1,\"source\":\"glint\",\"message\":\"1:*", .on_source = none },
        .{
            .document = null,
            .manifest = ".{ .name = .pkg, .version = \"0.1.0\", .fingerprint = 0x1c0ffee }\n",
            .on_manifest = at_start ++ "1,\"source\":\"glint\",\"message\":\"build.zig.zon:*",
            .on_source = none,
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(Harness.io, "src");
        try tmp.dir.createDirPath(Harness.io, "ci");
        try tmp.dir.writeFile(Harness.io, .{ .sub_path = "build.zig.zon", .data = case.manifest });
        // The gate's own configuration, which holds nothing of the lint's levels.
        try tmp.dir.writeFile(Harness.io, .{ .sub_path = "ci/preflight.json", .data = "{\"glint\":{\"rules\":[{\"id\":\"Q999\",\"level\":\"gate\"}]}}" });
        if (case.document) |text| try tmp.dir.writeFile(Harness.io, .{ .sub_path = "glint.json", .data = text });
        const root_uri = try uri.fromPath(a, try tmp.dir.realPathFileAlloc(Harness.io, ".", a));
        const file_uri = try a.print("{s}/src/a.zig", .{root_uri});
        var harness: Harness = undefined;
        try harness.initAt(false, root_uri);
        defer harness.deinit();
        try harness.send(try a.print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"{s}\"}}}}}}", .{ file_uri, try std.mem.replaceOwned(u8, a, source, "\n", "\\n") }));
        while (harness.server.running != null) try harness.take();
        const published_on = "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",{s}\"diagnostics\":{s}";
        var expected: std.ArrayList([]const u8) = .empty;
        // As the document opens, its parse alone; then its lint.
        try expected.append(a, try a.print(published_on, .{ file_uri, "\"version\":1,", none }));
        // A package with no `glint.json` has none of its problems, and the editor is told so.
        try expected.append(a, try a.print(published_on, .{ try a.print("{s}/glint.json", .{root_uri}), "", case.on_document }));
        try expected.append(a, try a.print(published_on, .{ try a.print("{s}/build.zig.zon", .{root_uri}), "", case.on_manifest }));
        try expected.append(a, try a.print(published_on, .{ file_uri, "\"version\":1,", case.on_source }));
        try harness.expect(expected.items);
    }
}

/// What a build gives: `types` binaries no query of the test reads (none for no types), and `errors`
/// in the one file at `path`, spelled as a compile spells it (`Workspace.canonical`), whose text was `text`.
fn madeBuild(types: usize, path: []const u8, text: []const u8, errors: []const faults.Shown) !compiling.Update {
    var made: compiling.Built = .{ .compilation = null, .errors = .{ .arena = .init(Harness.gpa) } };
    errdefer made.discard();
    const a = made.errors.arena.allocator();
    if (errors.len != 0) made.errors.files = try a.dupe(faults.File, &.{.{ .path = try Workspace.canonical(a, path), .text = text, .shown = errors }});
    if (types != 0) {
        const compilation = try Harness.gpa.create(compiling.Compilation);
        compilation.* = .{ .gpa = Harness.gpa, .loaded = try Harness.gpa.alloc(compiling.Binary, 0), .roots = try Harness.gpa.alloc(*const glint.Compiled, types) };
        made.compilation = compilation;
    }
    return .{ .built = made };
}

test "the compiled types reach the workspace with the files they do not hold as they are: saved since a build began, or in a build that gave none" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const a_file = (try harness.server.workspace.find("/w/a.zig")).?;
    const folder = try harness.folder();
    const stale = &folder.open.stale;
    const save = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\"}}}";
    // An edit, then its save: not compiled yet.
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"const z = 1;\\n\"}]}}");
    try harness.send(save);
    try harness.compile(.{ .started = .zero });
    try std.testing.expect(stale.contains(a_file));
    // The build that began after the save ends: its types hold the file as it is.
    const first = try madeBuild(1, "", "", &.{});
    const roots = first.built.compilation.?.roots.ptr;
    try harness.compile(first);
    try std.testing.expect(!stale.contains(a_file));
    try std.testing.expectEqual(roots, folder.open.compiled.ptr);
    // Saved again, and that build is stopped, or nothing of it compiles: the last types stay,
    // without the file.
    for ([_]compiling.Update{ .failed, try madeBuild(0, "", "", &.{}) }) |ended| {
        try harness.send(save);
        try harness.compile(.{ .started = .zero });
        try harness.compile(ended);
        try std.testing.expect(stale.contains(a_file));
        try std.testing.expectEqual(roots, folder.open.compiled.ptr);
    }
    // The next build holds it.
    try harness.compile(.{ .started = .zero });
    try harness.compile(try madeBuild(1, "", "", &.{}));
    try std.testing.expect(!stale.contains(a_file));
    harness.out.clearRetainingCapacity();
}

test "the compile's errors are shown in the document, move with its lines and leave with them, and a compile without them clears them" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    harness.out.clearRetainingCapacity();
    _ = try harness.folder();
    const note: faults.Note = .{ .place = .{ .path = "/w/b.zig", .line = 4, .column = 2, .span_start = 0, .span_main = 0, .span_end = 0, .source_line = null }, .message = "declared here" };
    const shown = [_]faults.Shown{.{ .start = 0, .end = 5, .message = "expected type 'u8'", .notes = &.{note} }};
    try harness.compile(try madeBuild(0, "/w/a.zig", Harness.text, &shown));
    const head = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/a.zig\",\"version\":";
    const tail = ",\"end\":*";
    try harness.expect(&.{head ++ "1,\"diagnostics\":[{\"range\":{\"start\":{\"line\":0,\"character\":0}" ++ tail});
    // A line above it: the error is on the next line now.
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"text\":\"\\n\"}]}}");
    try harness.expect(&.{head ++ "2,\"diagnostics\":[{\"range\":{\"start\":{\"line\":1,\"character\":0}" ++ tail});
    // Its own line edited: the compiler said nothing of this one.
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/a.zig\",\"version\":3},\"contentChanges\":[{\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":0}},\"text\":\" \"}]}}");
    try harness.expect(&.{head ++ "3,\"diagnostics\":[]}}"});
    // An error in a file no editor has open is published for it, and cleared by the next compile.
    const other = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/c.zig\",\"diagnostics\":[";
    try harness.compile(try madeBuild(0, "/w/c.zig", "const c = 1;\n", &.{.{ .start = 0, .end = 5, .message = "no", .notes = &.{} }}));
    try harness.expect(&.{ head ++ "3,\"diagnostics\":[]}}", other ++ "{\"range\":*" });
    try harness.compile(try madeBuild(0, "", "", &.{}));
    try harness.expect(&.{other ++ "]}}"});
}

test "a feature is announced to an editor that takes it, and written as it takes it" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    try std.testing.expectEqual(null, server.client.offered(.@"utf-8").signatureHelpProvider);
    const taken = try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"signatureHelp\":{\"signatureInformation\":{\"documentationFormat\":[\"html\",\"markdown\"],\"parameterInformation\":{\"labelOffsetSupport\":true}}}}}");
    server.client = .of(taken);
    try std.testing.expect(server.client.offered(.@"utf-8").signatureHelpProvider != null);
    // A label's offsets are UTF-16 units: the string before `b` holds one character of two.
    const id = try server.workspace.file("/w/s.zig");
    try server.workspace.update(id, "/// Two.\nfn f(a: [\"\u{1F600}\".len]u8, b: u8) void {\n    _ = .{ a, b };\n}\ntest {\n    f(.{}, 1);\n}\n");
    const given: protocol.TextDocumentPositionParams = .{ .textDocument = .{ .uri = "file:///w/s.zig" }, .position = .{ .line = 5, .character = 11 } };
    var out: std.Io.Writer.Allocating = .init(a);
    try protocol.write(&out.writer, a, try server.signatureHelp(a, given));
    try std.testing.expectEqualStrings("{\"signatures\":[{\"label\":\"fn f(a: [\\\"\u{1F600}\\\".len]u8, b: u8) void\",\"documentation\":{\"kind\":\"markdown\",\"value\":\"Two.\"},\"parameters\":[{\"label\":[5,20]},{\"label\":[22,27]}]}],\"activeSignature\":0,\"activeParameter\":1}", out.written());
    server.client.signatures = .{ .offsets = false, .documentation = "plaintext" };
    out.clearRetainingCapacity();
    try protocol.write(&out.writer, a, try server.signatureHelp(a, given));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"parameters\":[{\"label\":\"a: [") != null);
}

test "semantic tokens are written by the legend announced, relative to the token before, and an editor is told to ask again" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    _ = try harness.folder();
    server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"semanticTokens\":{\"requests\":{\"range\":false,\"full\":{\"delta\":true}},\"tokenTypes\":[\"variable\",\"type\"],\"tokenModifiers\":[],\"formats\":[\"relative\"],\"augmentsSyntaxTokens\":true}},\"workspace\":{\"semanticTokens\":{\"refreshSupport\":true}}}"));
    const offered = server.client.offered(.@"utf-16").semanticTokensProvider.?;
    try std.testing.expect(offered.full and !offered.range);
    // `const x = 1;` and `const y = x;`: three constants, `x` and `y` declared (1) and read only (2).
    const given: protocol.SemanticTokensParams = .{ .textDocument = .{ .uri = "file:///w/a.zig" } };
    try std.testing.expectEqualStrings("variable", offered.legend.tokenTypes[6]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 6, 1, 6, 3, 1, 6, 1, 6, 3, 0, 4, 1, 6, 2 }, (try server.semanticTokens(a, given)).?.data);
    // A kind the editor does not know is not sent: `f`, a function.
    const id = try server.workspace.file("/w/f.zig");
    try server.workspace.update(id, "fn f() void {}\n");
    try std.testing.expectEqualSlices(u32, &.{ 0, 7, 4, 1, 4 }, (try server.semanticTokens(a, .{ .textDocument = .{ .uri = "file:///w/f.zig" } })).?.data);
    try server.workspace.update(id, "fn f( void {}\n");
    try std.testing.expectError(error.DocumentNotParsed, server.semanticTokens(a, .{ .textDocument = .{ .uri = "file:///w/f.zig" } }));
    try harness.compile(try madeBuild(1, "", "", &.{}));
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":\"comlink/1\",\"method\":\"workspace/semanticTokens/refresh\"}"});
}

test "inlay hints are written as an editor shows them, a parameter's before its argument" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"inlayHint\":{\"dynamicRegistration\":true}}}"));
    try std.testing.expectEqual(true, server.client.offered(.@"utf-16").inlayHintProvider);
    const id = try server.workspace.file("/w/h.zig");
    try server.workspace.update(id, "fn f(all: []const u8) void {\n    f(all[1..]);\n}\n");
    const whole: protocol.Range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 3, .character = 0 } };
    var out: std.Io.Writer.Allocating = .init(a);
    try protocol.write(&out.writer, a, try server.inlayHints(a, .{ .textDocument = .{ .uri = "file:///w/h.zig" }, .range = whole }));
    try std.testing.expectEqualStrings("[{\"position\":{\"line\":1,\"character\":6},\"label\":\"all:\",\"kind\":2,\"paddingRight\":true}]", out.written());
}

test "folds are whole lines to an editor that hides those, and selections nest as LSP writes them" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"foldingRange\":{\"rangeLimit\":5000,\"lineFoldingOnly\":true},\"selectionRange\":{}}}"));
    const offered = server.client.offered(.@"utf-16");
    try std.testing.expectEqual(true, offered.foldingRangeProvider);
    try std.testing.expectEqual(true, offered.selectionRangeProvider);
    const id = try server.workspace.file("/w/f.zig");
    try server.workspace.update(id, "// a\n// b\nfn f() void {\n    g(.{\n        1,\n    });\n}\n");
    var out: std.Io.Writer.Allocating = .init(a);
    try protocol.write(&out.writer, a, try server.foldingRanges(a, .{ .textDocument = .{ .uri = "file:///w/f.zig" } }));
    try std.testing.expectEqualStrings("[{\"startLine\":0,\"endLine\":1,\"kind\":\"comment\"},{\"startLine\":2,\"endLine\":5},{\"startLine\":3,\"endLine\":4}]", out.written());
    server.client.folds.?.lines = false;
    out.clearRetainingCapacity();
    const exact = try server.foldingRanges(a, .{ .textDocument = .{ .uri = "file:///w/f.zig" } });
    try protocol.write(&out.writer, a, exact[1]);
    try std.testing.expectEqualStrings("{\"startLine\":2,\"startCharacter\":13,\"endLine\":6,\"endCharacter\":0}", out.written());

    try server.workspace.update(id, "const x = 1;");
    out.clearRetainingCapacity();
    try protocol.write(&out.writer, a, try server.selectionRanges(a, .{ .textDocument = .{ .uri = "file:///w/f.zig" }, .positions = &.{.{ .line = 0, .character = 6 }} }));
    try std.testing.expectEqualStrings("[{\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":7}},\"parent\":{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":11}},\"parent\":{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":12}}}}}]", out.written());
}

test "a function completes as a snippet to an editor that takes one, and as its name to another" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    const id = try server.workspace.file("/w/s.zig");
    try server.workspace.update(id, "fn add(left: u8, right: u8) void {}\nfn use() void {\n    ad\n}\n");
    const at: protocol.TextDocumentPositionParams = .{ .textDocument = .{ .uri = "file:///w/s.zig" }, .position = .{ .line = 2, .character = 6 } };
    for ([_]bool{ false, true }) |snippets| {
        server.client.snippets = snippets;
        const list = (try server.completion(a, at)).?;
        var shaped = false;
        for (list.items) |item| {
            if (item.kind == 15) shaped = true;
            if (std.mem.eql(u8, item.label, "add")) {
                try std.testing.expectEqualStrings(if (snippets) "add(${1:left}, ${2:right})$0" else "add", item.textEdit.newText);
                try std.testing.expectEqual(if (snippets) @as(?u8, 2) else null, item.insertTextFormat);
            }
            if (std.mem.eql(u8, item.label, "return")) try std.testing.expectEqualStrings("~return", item.sortText.?);
        }
        try std.testing.expectEqual(snippets, shaped);
    }
}

test "a name another file declares completes with its import, after the names in scope, and only once it is begun" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    const id = try server.workspace.file("/w/s.zig");
    try server.workspace.update(try server.workspace.file("/w/shape.zig"), "pub fn measure(width: u8) void {}\nfn mean() void {}\n");
    try server.workspace.update(id, "const std = @import(\"std\");\n\nfn use() void {\n    me\n}\n");
    const at: protocol.TextDocumentPositionParams = .{ .textDocument = .{ .uri = "file:///w/s.zig" }, .position = .{ .line = 3, .character = 6 } };
    for ([_]bool{ false, true }) |snippets| {
        server.client.snippets = snippets;
        const list = (try server.completion(a, at)).?;
        try std.testing.expect(!list.isIncomplete);
        const item = for (list.items) |item| {
            if (std.mem.eql(u8, item.label, "measure")) break item;
        } else return error.NotOffered;
        try std.testing.expectEqualStrings("const measure = @import(\"shape.zig\").measure;", item.detail.?);
        try std.testing.expectEqualStrings(if (snippets) "measure(${1:width})$0" else "measure", item.textEdit.newText);
        try std.testing.expectEqualStrings("~~measure", item.sortText.?);
        try std.testing.expectEqual(1, item.additionalTextEdits.?.len);
        const added = item.additionalTextEdits.?[0];
        try std.testing.expectEqualStrings("\nconst measure = @import(\"shape.zig\").measure;", added.newText);
        try std.testing.expectEqual(protocol.Range{ .start = .{ .line = 0, .character = 27 }, .end = .{ .line = 0, .character = 27 } }, added.range);
        for (list.items) |each| try std.testing.expect(!std.mem.eql(u8, each.label, "mean"));
    }
    // One letter says too little: the editor asks again at the next.
    var earlier = at;
    earlier.position.character = 5;
    const begun = (try server.completion(a, earlier)).?;
    try std.testing.expect(begun.isIncomplete);
    for (begun.items) |each| try std.testing.expectEqual(null, each.additionalTextEdits);
}

test "a compile error's fix carries its diagnostic back, versioned to an editor that takes that" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    const id = try server.workspace.file("/w/s.zig");
    try server.workspace.give(id, "const b = @import(\"b\");\nconst a = @import(\"a\");\nfn f() void {\n    const x = 1;\n}\n", 7);
    const params = "{\"textDocument\":{\"uri\":\"file:///w/s.zig\"},\"range\":{\"start\":{\"line\":3,\"character\":10},\"end\":{\"line\":3,\"character\":10}},\"context\":{\"diagnostics\":[{\"code\":3},{\"range\":{\"start\":{\"line\":3,\"character\":10},\"end\":{\"line\":3,\"character\":11}},\"message\":\"unused local constant\",\"source\":\"zig\"}]";
    // To an editor that takes no kinds, nothing but glint's fixes.
    const plain = try protocol.read(protocol.CodeActionParams, a, params ++ "}}");
    try std.testing.expectEqual(0, (try server.codeActions(a, plain)).len);
    server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"codeAction\":{\"codeActionLiteralSupport\":{\"codeActionKind\":{\"valueSet\":[]}}}},\"workspace\":{\"workspaceEdit\":{\"documentChanges\":true}}}"));
    var out: std.Io.Writer.Allocating = .init(a);
    // As the cursor moves, nothing about the whole file.
    try protocol.write(&out.writer, a, try server.codeActions(a, plain));
    try std.testing.expectEqualStrings("[{\"title\":\"Discard `x`\",\"kind\":\"quickfix\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":3,\"character\":10},\"end\":{\"line\":3,\"character\":11}},\"message\":\"unused local constant\",\"source\":\"zig\"}],\"edit\":{\"documentChanges\":[{\"textDocument\":{\"uri\":\"file:///w/s.zig\",\"version\":7},\"edits\":[{\"range\":{\"start\":{\"line\":3,\"character\":16},\"end\":{\"line\":3,\"character\":16}},\"newText\":\"\\n    _ = x;\"}]}]},\"isPreferred\":true}]", out.written());
    const source = try server.codeActions(a, try protocol.read(protocol.CodeActionParams, a, params ++ ",\"only\":[\"source\"]}}"));
    try std.testing.expectEqual(1, source.len);
    try std.testing.expectEqualStrings("source.organizeImports", source[0].kind);
    try std.testing.expectEqual(null, source[0].diagnostics);
}

test "each folder open has its own build and types, and one closed takes back what its compile said" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"workspace\":{\"workspaceFolders\":true}}"));
    try std.testing.expect(server.client.offered(.@"utf-8").workspace != null);
    try std.testing.expectEqual(null, (Client{}).offered(.@"utf-8").workspace);
    const outer = try harness.folder();
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWorkspaceFolders\",\"params\":{\"event\":{\"added\":[{\"uri\":\"file:///w/in\",\"name\":\"in\"},{\"uri\":\"file:///w/\",\"name\":\"w\"}],\"removed\":[]}}}");
    try std.testing.expectEqual(2, server.folders.items.len);
    const inner = server.folders.items[1];
    try std.testing.expectEqual(outer, server.folderOf(try Workspace.canonical(a, "/w/a.zig")).?);
    try std.testing.expectEqual(inner, server.folderOf(try Workspace.canonical(a, "/w/in/a.zig")).?);
    try std.testing.expectEqual(null, server.folderOf(try Workspace.canonical(a, "/v/a.zig")));

    // Both builds have modules: a name leads where its own folder's build says.
    for ([_]*Folder{ outer, inner }, [_][]const u8{ "/w/root.zig", "/w/in/root.zig" }, [_][]const u8{ "/w/dep.zig", "/w/in/dep.zig" }) |folder, root, dep| {
        try server.workspace.update(try server.workspace.file(dep), "pub const d = 1;\n");
        try server.workspace.update(try server.workspace.file(root), "const dep = @import(\"dep\");\n");
        var made: configured.Configured = .{ .arena = .init(Harness.gpa), .modules = undefined };
        const modules = try made.arena.allocator().alloc(std.meta.Elem(@TypeOf(made.modules)), 2);
        const imports = try made.arena.allocator().alloc(std.meta.Elem(@TypeOf(modules[0].imports)), 1);
        imports[0] = .{ .name = "dep", .module = 1 };
        modules[0] = .{ .root = try Workspace.canonical(made.arena.allocator(), root), .imports = imports };
        modules[1] = .{ .root = try Workspace.canonical(made.arena.allocator(), dep), .imports = &.{} };
        made.modules = modules;
        _ = try server.step(a, .{ .configured = .{ .folder = folder.number, .result = made } });
    }
    for ([_][]const u8{ "/w/root.zig", "/w/in/root.zig" }, [_][]const u8{ "/w/dep.zig", "/w/in/dep.zig" }) |root, dep| {
        const imports = server.workspace.current(try server.workspace.file(root)).?.imports;
        try std.testing.expectEqualStrings(try Workspace.canonical(a, dep), server.workspace.path(imports[0].target.?));
    }

    // An error of the inner's compile, gone with it; what its tasks still say after changes nothing.
    const update = try madeBuild(1, "/w/in/a.zig", "const a = 1;\n", &.{.{ .start = 0, .end = 5, .message = "no", .notes = &.{} }});
    harness.out.clearRetainingCapacity();
    _ = try server.step(a, .{ .compile = .{ .folder = inner.number, .update = update } });
    const published_of = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///w/in/a.zig\",\"diagnostics\":[";
    try harness.expect(&.{published_of ++ "{*"});
    try std.testing.expectEqual(0, outer.open.compiled.len);
    const number = inner.number;
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWorkspaceFolders\",\"params\":{\"event\":{\"added\":[],\"removed\":[{\"uri\":\"file:///w/in\",\"name\":\"in\"},{\"uri\":\"file:///never\",\"name\":\"never\"}]}}}");
    try harness.expect(&.{published_of ++ "]}}"});
    _ = try server.step(a, .{ .compile = .{ .folder = number, .update = try madeBuild(1, "", "", &.{}) } });
    try harness.expect(&.{});
    try std.testing.expectEqual(outer, server.folderOf(try Workspace.canonical(a, "/w/in/a.zig")).?);
}

test "each test has a command over it that runs it, or the sentence that says why it does not" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const server = &harness.server;
    const a = harness.arena.allocator();
    server.options.zig = "/no/such/zig";
    server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"codeLens\":{}},\"workspace\":{\"executeCommand\":{}}}"));
    try std.testing.expect(server.client.offered(.@"utf-8").codeLensProvider != null);
    try std.testing.expectEqualStrings("comlink.runTest", server.client.offered(.@"utf-8").executeCommandProvider.?.commands[0]);
    // An editor that would not send the command back is shown none.
    const shows: Client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"codeLens\":{}}}"));
    try std.testing.expect(shows.offered(.@"utf-8").codeLensProvider == null and shows.offered(.@"utf-8").executeCommandProvider == null);

    const lens = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/codeLens\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/t.zig\"}}}";
    const run_it = "\"method\":\"workspace/executeCommand\",\"params\":{\"command\":\"comlink.runTest\",\"arguments\":[{\"uri\":\"file:///w/t.zig\",\"test\":\"test.x\"}]}}";
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/t.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const a = 1;\\n\\ntest \\\"x\\\" {}\\n\"}}}");
    // Its file on disk holds the same.
    server.workspace.record((try server.workspace.find("/w/t.zig")).?).edited = false;
    harness.out.clearRetainingCapacity();
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":1," ++ run_it);
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32803,\"message\":\"the file is in no folder open,*"});
    const folder = try harness.folder();
    try harness.send(lens);
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}"});
    folder.scripted = true;
    try harness.send(lens);
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"range\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":4}},\"command\":{\"title\":\"Run test\",\"command\":\"comlink.runTest\",\"arguments\":[{\"uri\":\"file:///w/t.zig\",\"test\":\"test.x\"}]}}]}"});

    // Asked for: its reply comes as its task ends, here for want of a build to run.
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":2," ++ run_it);
    while (server.testing_now != null) try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32803,\"message\":\"test.x was not run: *"});
    // Cancelled, it is answered at once, and what its task said is of a test that is gone.
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":3," ++ run_it);
    try harness.cancel("3");
    try std.testing.expectEqual(null, server.testing_now);
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":*"});

    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"workspace/executeCommand\",\"params\":{\"command\":\"rm\"}}");
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"workspace/executeCommand\",\"params\":{\"command\":\"comlink.runTest\"}}");
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/t.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"test \\\"x\\\" {}\\n\"}]}}");
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":6," ++ run_it);
    try harness.expect(&.{
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32602,\"message\":\"comlink has no command rm\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32602,*",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",*",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"error\":{\"code\":-32803,\"message\":\"the document has edits that are not saved*",
    });
}

test "what a failed test wrote is shown by its first lines" {
    try std.testing.expectEqualStrings("a\nb", firstLines("a\nb\n"));
    try std.testing.expectEqualStrings("", firstLines(""));
    try std.testing.expectEqualStrings("1\n2\n3\n4\n5\n6\n7\n8", firstLines("1\n2\n3\n4\n5\n6\n7\n8\n9"));
    try std.testing.expectEqualStrings("a", firstLines(&("a\n".* ++ @as([2000]u8, @splat('b')))));
}

test "a refactoring is one edit of the document's version, or the reason it is refused, as the editor takes them" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const a = harness.arena.allocator();
    const capabilities = "{{\"textDocument\":{{\"codeAction\":{{\"codeActionLiteralSupport\":{{}},\"disabledSupport\":{s}}}}},\"workspace\":{{\"workspaceEdit\":{{\"documentChanges\":true}}}}}}";
    const asking = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/r.zig\"},\"range\":{\"start\":{\"line\":1,\"character\":11},\"end\":{\"line\":1,\"character\":16}},\"context\":{\"diagnostics\":[],\"only\":[\"refactor\"]}}}";
    const open = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/r.zig\",\"languageId\":\"zig\",\"version\":7,\"text\":\"";
    harness.server.client = .of(try protocol.read(protocol.ClientCapabilities, a, try a.print(capabilities, .{"true"})));
    try harness.send(open ++ "fn f(n: u8) u8 {\\n    return n + 1;\\n}\\n\"}}}");
    harness.out.clearRetainingCapacity();
    try harness.send(asking);
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"title\":\"Extract into the constant `value`\",\"kind\":\"refactor.extract\",\"edit\":{\"documentChanges\":[{\"textDocument\":{\"uri\":\"file:///w/r.zig\",\"version\":7},\"edits\":[{\"range\":{\"start\":{\"line\":1,\"character\":4},\"end\":{\"line\":1,\"character\":4}},\"newText\":\"const value = n + 1;\\n    \"},{\"range\":{\"start\":{\"line\":1,\"character\":11},\"end\":{\"line\":1,\"character\":16}},\"newText\":\"value\"}]}]}}]}"});
    // `.{1}` has its type from its place.
    try harness.send(open ++ "fn f() [1]u8 {\\n    return .{1};\\n}\\n\"}}}");
    harness.out.clearRetainingCapacity();
    const refused = try std.mem.replaceOwned(u8, a, asking, "\"character\":16", "\"character\":15");
    try harness.send(refused);
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"title\":\"Extract into a constant\",\"kind\":\"refactor.extract\",\"disabled\":{\"reason\":\"its type comes from where it is written\"}}]}"});
    harness.server.client = .of(try protocol.read(protocol.ClientCapabilities, a, try a.print(capabilities, .{"false"})));
    try harness.send(refused);
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}"});
}

test "a literal is filled where the editor asks to rewrite, and the kinds announced are those it is given" {
    var harness: Harness = undefined;
    try harness.init(false);
    defer harness.deinit();
    const a = harness.arena.allocator();
    harness.server.client = .of(try protocol.read(protocol.ClientCapabilities, a, "{\"textDocument\":{\"codeAction\":{\"codeActionLiteralSupport\":{}}}}"));
    const announced = harness.server.client.offered(.@"utf-8").codeActionProvider.codeActionKinds;
    try std.testing.expectEqual(@typeInfo(action.Kind).@"enum".field_names.len, announced.len);
    for (announced) |kind| try std.testing.expect(std.meta.stringToEnum(action.Kind, kind) != null);
    try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/s.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const S = struct { a: u8 };\\nconst s: S = .{};\\n\"}}}");
    harness.out.clearRetainingCapacity();
    try harness.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"file:///w/s.zig\"},\"range\":{\"start\":{\"line\":1,\"character\":15},\"end\":{\"line\":1,\"character\":15}},\"context\":{\"diagnostics\":[],\"only\":[\"refactor.rewrite\"]}}}");
    try harness.take();
    try harness.expect(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"title\":\"Fill in the fields left out, each `undefined`\",\"kind\":\"refactor.rewrite\",\"edit\":{\"changes\":{\"file:///w/s.zig\":[{\"range\":{\"start\":{\"line\":1,\"character\":15},\"end\":{\"line\":1,\"character\":15}},\"newText\":\" .a = undefined \"}]}}}]}"});
}
