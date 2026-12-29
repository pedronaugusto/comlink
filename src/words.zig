//! The language's own words: its keywords, its types and values, its builtins with what the
//! language reference says of each, and the shapes of code an editor can fill in. What a program
//! declares is `Workspace`'s.
const std = @import("std");

/// A builtin as the language reference has it.
pub const Builtin = struct {
    /// `@intCast(int: anytype) anytype`; its name alone where no reference was read.
    signature: []const u8,
    /// What the reference says of it, in markdown, and the first paragraph of that.
    text: []const u8,
    summary: []const u8,
};

/// Each builtin by its name (`@intCast`), in the reference's order.
pub const Builtins = std.array_hash_map.String(Builtin);

/// The builtins `html`, a Zig's `langref.html`, describes, on `a`: each heading that names one, the
/// signature after it and the prose up to the next heading. Of a text that is no such reference,
/// what there is of it.
pub fn described(a: std.mem.Allocator, html: []const u8) std.mem.Allocator.Error!Builtins {
    var out: Builtins = .empty;
    var at: usize = 0;
    while (std.mem.findPos(u8, html, at, "<h3 ")) |heading| {
        const closed = std.mem.findPos(u8, html, heading, "</h3>") orelse break;
        at = closed + "</h3>".len;
        const title = std.mem.trimStart(u8, try markdown(a, html[heading..closed]), " \n");
        if (!std.mem.startsWith(u8, title, "@")) continue;
        const name = title[0 .. std.mem.findAny(u8, title, " \n") orelse title.len];
        const end = @min(std.mem.findPos(u8, html, at, "<h3 ") orelse html.len, std.mem.findPos(u8, html, at, "<h2 ") orelse html.len);
        const opened = std.mem.findPos(u8, html[0..end], at, "<pre>") orelse continue;
        const past = std.mem.findPos(u8, html[0..end], opened, "</pre>") orelse continue;
        const signature = std.mem.trim(u8, try plain(a, html[opened..past]), " \n");
        if (!std.mem.startsWith(u8, signature, name)) continue;
        const text = std.mem.trim(u8, try markdown(a, html[past + "</pre>".len .. end]), " \n");
        try out.put(a, name, .{ .signature = signature, .text = text, .summary = text[0 .. std.mem.find(u8, text, "\n\n") orelse text.len] });
        at = end;
    }
    return out;
}

/// The builtins the Zig comlink is built with has, where there is no reference to read: their names
/// and how many arguments each takes.
pub fn named(a: std.mem.Allocator) std.mem.Allocator.Error!Builtins {
    var out: Builtins = .empty;
    for (std.zig.BuiltinFn.list.keys(), std.zig.BuiltinFn.list.values()) |name, known| {
        const said = if (known.param_count) |count| try a.print("Takes {d} argument{s}.", .{ count, if (count == 1) "" else "s" }) else "Takes any number of arguments.";
        try out.put(a, name, .{ .signature = name, .text = said, .summary = said });
    }
    return out;
}

/// The text of `html`, its tags left out.
fn plain(a: std.mem.Allocator, html: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < html.len) switch (html[at]) {
        '<' => at = if (std.mem.findScalarPos(u8, html, at, '>')) |end| end + 1 else html.len,
        else => at = try character(a, html, at, &out),
    };
    return out.items;
}

/// `html`'s prose as markdown: its paragraphs, lists and code. An example's listing is left out, as a
/// page is where it is read.
fn markdown(a: std.mem.Allocator, html: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < html.len) {
        if (html[at] == '<') {
            const end = std.mem.findScalarPos(u8, html, at, '>') orelse break;
            const tag = html[at + 1 .. end];
            const name = tag[0 .. std.mem.findAny(u8, tag, " \n") orelse tag.len];
            at = end + 1;
            const skipped: ?[]const u8 = if (std.mem.eql(u8, name, "figure")) "</figure>" else if (std.mem.eql(u8, name, "table")) "</table>" else null;
            if (skipped) |closing| {
                at = if (std.mem.findPos(u8, html, at, closing)) |found| found + closing.len else html.len;
                try broken(a, &out, "\n\n");
                continue;
            }
            for ([_]struct { []const u8, []const u8 }{ .{ "p", "\n\n" }, .{ "/p", "\n\n" }, .{ "ul", "\n\n" }, .{ "/ul", "\n\n" }, .{ "li", "\n- " }, .{ "pre", "\n\n" }, .{ "/pre", "\n\n" }, .{ "h4", "\n\n" }, .{ "/h4", "\n\n" } }) |each| {
                if (std.mem.eql(u8, name, each[0])) try broken(a, &out, each[1]);
            }
            for ([_][]const u8{ "code", "/code", "kbd", "/kbd", "samp", "/samp" }) |each| if (std.mem.eql(u8, name, each)) try out.append(a, '`');
            continue;
        }
        if (std.ascii.isWhitespace(html[at])) {
            at += 1;
            const last = if (out.items.len == 0) '\n' else out.items[out.items.len - 1];
            if (last != ' ' and last != '\n') try out.append(a, ' ');
            continue;
        }
        at = try character(a, html, at, &out);
    }
    return out.items;
}

/// Ends the line being written with `with`: a blank line, or a list's next item. What stands there
/// already is not written twice.
fn broken(a: std.mem.Allocator, out: *std.ArrayList(u8), with: []const u8) std.mem.Allocator.Error!void {
    out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.items, " \n").len);
    if (out.items.len != 0) return out.appendSlice(a, with);
    try out.appendSlice(a, std.mem.trimStart(u8, with, "\n"));
}

/// The character of `html` at byte `at`, an entity as what it stands for; the byte past it.
fn character(a: std.mem.Allocator, html: []const u8, at: usize, out: *std.ArrayList(u8)) std.mem.Allocator.Error!usize {
    if (html[at] == '&') for ([_]struct { []const u8, []const u8 }{ .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&amp;", "&" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&mdash;", "—" } }) |entity| {
        if (!std.mem.startsWith(u8, html[at..], entity[0])) continue;
        try out.appendSlice(a, entity[1]);
        return at + entity[0].len;
    };
    try out.append(a, html[at]);
    return at + 1;
}

/// `text` with each run of spaces and line breaks one space.
pub fn oneLine(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, text, " \n\t\r");
    while (parts.next()) |part| {
        if (out.items.len != 0) try out.append(a, ' ');
        try out.appendSlice(a, part);
    }
    return out.items;
}

pub const Span = struct { start: u32, end: u32 };

/// Where each parameter of `signature` is in it: what stands between its first parenthesis and the
/// one that closes it, at each comma not within another bracket. None for one with no parentheses.
pub fn parameters(a: std.mem.Allocator, signature: []const u8) std.mem.Allocator.Error![]const Span {
    var out: std.ArrayList(Span) = .empty;
    const opened = std.mem.findScalar(u8, signature, '(') orelse return &.{};
    var depth: usize = 0;
    var start = opened + 1;
    for (signature[opened..], opened..) |byte, at| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => {},
        }
        const ends = (byte == ',' and depth == 1) or depth == 0;
        if (!ends) continue;
        const first = at - std.mem.trimStart(u8, signature[start..at], " \n").len;
        const given = std.mem.trimEnd(u8, signature[first..at], " \n");
        if (given.len != 0) try out.append(a, .{ .start = @intCast(first), .end = @intCast(first + given.len) }); // safe: a signature is under 4 GiB
        if (depth == 0) break;
        start = at + 1;
    }
    return out.items;
}

/// The name of the parameter written `text`: `T` of `comptime T: type`; empty for `...`.
pub fn parameterName(text: []const u8) []const u8 {
    var name = text[0 .. std.mem.findScalar(u8, text, ':') orelse text.len];
    if (std.mem.findScalarLast(u8, name, ' ')) |space| name = name[space + 1 ..];
    return if (std.mem.eql(u8, name, "...")) "" else name;
}

/// A call of `name` as an LSP snippet: a place for each of `names`, then the end of the call.
pub fn call(a: std.mem.Allocator, name: []const u8, names: []const []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try escape(a, name, &out);
    try out.append(a, '(');
    for (names, 1..) |each, number| {
        if (number != 1) try out.appendSlice(a, ", ");
        try out.appendSlice(a, try a.print("${{{d}:", .{number}));
        try escape(a, each, &out);
        try out.append(a, '}');
    }
    try out.appendSlice(a, ")$0");
    return out.items;
}

/// Adds `text` as a snippet holds it: `$`, `}` and `\` after a `\` (LSP 3.17, "Snippet Syntax").
fn escape(a: std.mem.Allocator, text: []const u8, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    for (text) |byte| {
        if (byte == '$' or byte == '}' or byte == '\\') try out.append(a, '\\');
        try out.append(a, byte);
    }
}

/// A word that may be written wherever a name may.
pub const Word = struct {
    label: []const u8,
    kind: Kind,

    /// What an editor marks it as.
    pub const Kind = enum { keyword, type };
};

/// The keywords, the language's values and types, and the integer types most written.
pub const everywhere = all: {
    const keywords = std.zig.Token.keywords.keys();
    const primitives = std.zig.primitives.names.keys();
    const integers = [_][]const u8{ "u1", "u8", "u16", "u32", "u64", "u128", "i8", "i16", "i32", "i64", "i128" };
    var out: [keywords.len + primitives.len + integers.len]Word = undefined;
    @setEvalBranchQuota(100_000);
    var count = 0;
    for (keywords) |each| {
        out[count] = .{ .label = each, .kind = .keyword };
        count += 1;
    }
    for (primitives) |each| {
        // `anyframe` is a keyword too.
        if (std.zig.Token.keywords.has(each)) continue;
        const value = for ([_][]const u8{ "true", "false", "null", "undefined" }) |one| {
            if (std.mem.eql(u8, one, each)) break true;
        } else false;
        out[count] = .{ .label = each, .kind = if (value) .keyword else .type };
        count += 1;
    }
    for (integers) |each| {
        out[count] = .{ .label = each, .kind = .type };
        count += 1;
    }
    const made = out[0..count].*;
    break :all made;
};

/// A shape of code, as an LSP snippet.
pub const Shape = struct { label: []const u8, detail: []const u8, body: []const u8 };

pub const shapes = [_]Shape{
    .{ .label = "fn", .detail = "a function", .body = "fn ${1:name}(${2}) ${3:void} {\n    $0\n}" },
    .{ .label = "test", .detail = "a test", .body = "test \"${1:name}\" {\n    $0\n}" },
    .{ .label = "import", .detail = "a file or a module by its name", .body = "const ${1:name} = @import(\"${2:name.zig}\");$0" },
    .{ .label = "struct", .detail = "a struct", .body = "const ${1:Name} = struct {\n    $0\n};" },
    .{ .label = "enum", .detail = "an enum", .body = "const ${1:Name} = enum {\n    $0\n};" },
    .{ .label = "union", .detail = "a tagged union", .body = "const ${1:Name} = union(enum) {\n    $0\n};" },
    .{ .label = "if", .detail = "if a condition holds", .body = "if (${1:condition}) {\n    $0\n}" },
    .{ .label = "if value", .detail = "if an optional holds a value", .body = "if (${1:optional}) |${2:value}| {\n    $0\n}" },
    .{ .label = "for", .detail = "each item", .body = "for (${1:items}) |${2:item}| {\n    $0\n}" },
    .{ .label = "for index", .detail = "each item and its index", .body = "for (${1:items}, 0..) |${2:item}, ${3:index}| {\n    $0\n}" },
    .{ .label = "while", .detail = "while a condition holds", .body = "while (${1:condition}) {\n    $0\n}" },
    .{ .label = "while value", .detail = "while an optional holds a value", .body = "while (${1:optional}) |${2:value}| {\n    $0\n}" },
    .{ .label = "switch", .detail = "a branch for each value", .body = "switch (${1:value}) {\n    $0\n}" },
    .{ .label = "catch switch", .detail = "a branch for each error", .body = "catch |err| switch (err) {\n    $0\n}" },
};

const t = std.testing;

test "the reference's builtins are read with their signatures and what is said of them" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try described(a,
        \\<h3 id="Struct">struct</h3><p>No builtin.</p>
        \\<h3 id="min"><a href="#toc-min">@min</a> <a class="hdr" href="#min">§</a></h3>
        \\
        \\  <pre><code><span class="tok-builtin">@min</span>(...) T</code></pre>
        \\  <p>
        \\  The smaller of <code>a &lt; b</code>
        \\  &amp; more.
        \\  </p>
        \\  <figure><pre><code>const x = 1;</code></pre></figure>
        \\  <p>See also:</p><ul>
        \\<li><a href="#max">@max</a></li>
        \\</ul>
        \\<h3 id="cut"><a>@cut</a></h3><pre><code>@cut(a: u8
        \\<h2 id="Build-Mode">Build Mode</h2>
        \\<h3 id="unclosed"
    );
    try t.expectEqual(1, found.count());
    const min = found.get("@min").?;
    try t.expectEqualStrings("@min(...) T", min.signature);
    try t.expectEqualStrings("The smaller of `a < b` & more.", min.summary);
    try t.expectEqualStrings("The smaller of `a < b` & more.\n\nSee also:\n- @max", min.text);
}

test "each word is offered once" {
    var seen: std.array_hash_map.String(void) = .empty;
    defer seen.deinit(t.allocator);
    for (everywhere) |word| try seen.put(t.allocator, word.label, {});
    try t.expectEqual(everywhere.len, seen.count());
    try t.expect(seen.contains("anyframe") and seen.contains("anyerror") and seen.contains("u8"));
}

test "with no reference the builtins are the compiler's own names" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const found = try named(arena.allocator());
    try t.expectEqual(std.zig.BuiltinFn.list.keys().len, found.count());
    try t.expectEqualStrings("Takes 1 argument.", found.get("@alignCast").?.text);
}

test "a signature's parameters are told apart at its own commas, and make a snippet's places" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signature = "@select(comptime T: type, pred: @Vector(len, bool), a: @Vector(len, T)) @Vector(len, T)";
    var names: std.ArrayList([]const u8) = .empty;
    for (try parameters(a, signature)) |span| try names.append(a, parameterName(signature[span.start..span.end]));
    try t.expectEqualStrings("@select(${1:T}, ${2:pred}, ${3:a})$0", try call(a, "@select", names.items));
    try t.expectEqual(0, (try parameters(a, "@src() std.lang.SourceLocation")).len);
    try t.expectEqual(0, (try parameters(a, "@src")).len);
    try t.expectEqualStrings("", parameterName("..."));
    try t.expectEqualStrings("@\"a\\$b\\}\"()$0", try call(a, "@\"a$b}\"", &.{}));
}

test "any bytes for a reference are read to their end" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = "<h3 id=\"a\">@a</h3><pre>@a(x: u8) u8</pre><p>Of &lt;<code>x</code>.</p><ul><li>one</li></ul><figure>";
    for (0..whole.len) |cut| {
        _ = try described(a, whole[0..cut]);
        _ = try described(a, whole[cut..]);
    }
}
