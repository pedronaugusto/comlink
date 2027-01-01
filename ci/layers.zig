//! Source layers, lowest first. Every production source has one place.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "texts and words", .patterns = &.{
        "src/Names.zig",
        "src/action.zig",
        "src/diff.zig",
        "src/folding.zig",
        "src/name.zig",
        "src/outline.zig",
        "src/position.zig",
        "src/rpc.zig",
        "src/selection.zig",
        "src/uri.zig",
        "src/words.zig",
    } },
    .{ .name = "what enters", .patterns = &.{
        "src/faults.zig",
        "src/input.zig",
        "src/protocol.zig",
        "src/toolchain.zig",
    } },
    .{ .name = "builds", .patterns = &.{
        "src/Watch.zig",
        "src/building.zig",
        "src/configured.zig",
        "src/testing.zig",
    } },
    .{ .name = "the workspace", .patterns = &.{"src/Workspace.zig"} },
    .{ .name = "questions of a document", .patterns = &.{
        "src/compiling.zig",
        "src/highlight.zig",
        "src/hints.zig",
        "src/signature.zig",
        "src/tokens.zig",
        "src/type_definition.zig",
    } },
    .{ .name = "changes to a document", .patterns = &.{
        "src/changes.zig",
        "src/filling.zig",
        "src/fixes.zig",
        "src/importing.zig",
        "src/refactor.zig",
    } },
    .{ .name = "sessions", .patterns = &.{
        "src/Server.zig",
        "src/hook.zig",
    } },
    .{ .name = "the server's parts", .patterns = &.{"src/comlink.zig"} },
    .{ .name = "the program", .patterns = &.{"src/main.zig"} },
};

/// Roots besides `main.zig`: none.
pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{.{ .name = "comlink", .path = "src/comlink.zig" }};

pub const references: []const gantry.rules.ReferenceRule = &.{
    .{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{
        "aegis",
        "builtin",
        "comlink_options",
        "conduit",
        "ensign",
        "gantry",
        "glint",
        "lookout",
        "plugin.json",
        "reactor",
        "shakedown",
        "std",
        "strand",
        "test_paths",
    } },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

/// The program, the parts its tests drive, and the seam bytes from outside enter by.
pub const required = [_][]const u8{
    "src/main.zig",
    "src/comlink.zig",
    "src/input.zig",
};
