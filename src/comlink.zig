//! comlink, a language server for Zig: the server and the parts it is made of, for the program
//! (`main.zig`) and for tests that drive it.
const std = @import("std");

pub const name = @import("name.zig").name;
/// The base protocol's framing.
pub const rpc = @import("rpc.zig");
/// The protocol's messages.
pub const protocol = @import("protocol.zig");
/// Positions and byte offsets.
pub const position = @import("position.zig");
/// `file:` URIs and paths.
pub const uri = @import("uri.zig");
/// Interned names.
pub const Names = @import("Names.zig");
/// The files, their generations and the queries over them.
pub const Workspace = @import("Workspace.zig");
/// The configured build's modules.
pub const configured = @import("configured.zig");
/// A conversation with a package's build, over Zig's build protocol.
pub const building = @import("building.zig");
/// The package compiled as it is saved, for its types.
pub const compiling = @import("compiling.zig");
/// What the compiler refused, by the file it is shown in.
pub const faults = @import("faults.zig");
/// What a call takes, at the cursor.
pub const signature = @import("signature.zig");
/// A document's names by what they name.
pub const tokens = @import("tokens.zig");
/// The types and parameter names a document leaves out.
pub const hints = @import("hints.zig");
/// Where the type of a value is declared.
pub const type_definition = @import("type_definition.zig");
/// The places of a document that name one thing.
pub const highlight = @import("highlight.zig");
/// What an editor may hide of a document.
pub const folding = @import("folding.zig");
/// What a selection grows to.
pub const selection = @import("selection.zig");
/// The language's keywords, types and builtins.
pub const words = @import("words.zig");
/// What a code action does to a document.
pub const action = @import("action.zig");
/// Quick fixes of what the compiler refuses of a document's names.
pub const fixes = @import("fixes.zig");
/// A file's imports, the missing ones and their order.
pub const importing = @import("importing.zig");
/// A file's tests, and one of them run.
pub const testing = @import("testing.zig");
/// An expression named, and a name written out.
pub const refactor = @import("refactor.zig");
/// What a struct literal or a `switch` leaves out.
pub const filling = @import("filling.zig");
/// The dispatcher.
pub const Server = @import("Server.zig");
/// The Zig comlink reads `std` from.
pub const toolchain = @import("toolchain.zig");
/// Where bytes from outside enter the server.
pub const input = @import("input.zig");
/// The session's watcher, which finds the `.zig` files a Bash command changed.
pub const Watch = @import("Watch.zig");
/// Claude Code's hooks: the guidance as a session starts, and the errors of what Bash changed.
pub const hook = @import("hook.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("changes_test.zig");
    _ = @import("dispatch_test.zig");
    _ = @import("index_test.zig");
    _ = @import("request_fuzz_test.zig");
    _ = @import("compiling_test.zig");
    _ = @import("completion_test.zig");
    _ = @import("rename_test.zig");
    _ = @import("diff.zig");
    _ = @import("outline.zig");
    _ = @import("format_test.zig");
    _ = @import("whole_test.zig");
    _ = @import("plugin_test.zig");
    _ = @import("Watch_test.zig");
}
