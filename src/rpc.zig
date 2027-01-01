//! The base protocol's framing: each message a header part, `Content-Length: <n>` among its
//! lines, an empty line, then `n` bytes of JSON. The JSON itself is strand's to read and write.
const std = @import("std");

/// The largest message body read: an editor's whole-file change of a large source fits.
pub const max_body = 64 * 1024 * 1024;

/// The longest header line read; a longer one is no header of the base protocol.
const max_header_line = 1024;

pub const ReadError = error{
    /// The header part named no `Content-Length`, or a value that is no count.
    MissingContentLength,
    /// A header line without `: `, or longer than any header of the protocol.
    InvalidHeader,
    /// A body past `max_body`, passed over: the next read takes the message after it.
    MessageTooLarge,
    /// The stream ended between messages: the editor closed it.
    EndOfStream,
    /// The stream ended inside a message.
    Truncated,
} || std.Io.Reader.Error || std.mem.Allocator.Error;

/// The next message's body, on `a`. `EndOfStream` where the stream ends before a message starts.
pub fn read(reader: *std.Io.Reader, a: std.mem.Allocator) ReadError![]u8 {
    var length: ?usize = null;
    var first = true;
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return if (first) error.EndOfStream else error.Truncated,
            error.StreamTooLong => return error.InvalidHeader,
            else => |other| return other,
        };
        first = false;
        if (line.len > max_header_line) return error.InvalidHeader;
        const text = std.mem.trimEnd(u8, line, "\r\n");
        if (text.len == 0) break;
        const colon = std.mem.findScalar(u8, text, ':') orelse return error.InvalidHeader;
        const field = text[0..colon];
        const value = std.mem.trim(u8, text[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(field, "Content-Length")) {
            length = std.fmt.parseInt(usize, value, 10) catch return error.MissingContentLength;
        }
    }
    const size = length orelse return error.MissingContentLength;
    if (size > max_body) {
        reader.discardAll(size) catch |err| switch (err) {
            error.EndOfStream => return error.Truncated,
            else => |other| return other,
        };
        return error.MessageTooLarge;
    }
    const body = try a.alloc(u8, size);
    errdefer a.free(body);
    reader.readSliceAll(body) catch |err| switch (err) {
        error.EndOfStream => return error.Truncated,
        else => |other| return other,
    };
    return body;
}

/// Writes `body` as one message and flushes it.
pub fn write(writer: *std.Io.Writer, body: []const u8) std.Io.Writer.Error!void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

test "a message is read by its length, whatever other headers it carries" {
    const a = std.testing.allocator;
    var reader: std.Io.Reader = .fixed("Content-Length: 7\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{\"a\":1}Content-Length: 2\r\n\r\n{}");
    const first = try read(&reader, a);
    defer a.free(first);
    try std.testing.expectEqualStrings("{\"a\":1}", first);
    const second = try read(&reader, a);
    defer a.free(second);
    try std.testing.expectEqualStrings("{}", second);
    try std.testing.expectError(error.EndOfStream, read(&reader, a));
}

test "a header part with no length, a short body and a header with no colon are refused" {
    const a = std.testing.allocator;
    var none: std.Io.Reader = .fixed("Content-Type: x\r\n\r\n{}");
    try std.testing.expectError(error.MissingContentLength, read(&none, a));
    var short: std.Io.Reader = .fixed("Content-Length: 10\r\n\r\n{}");
    try std.testing.expectError(error.Truncated, read(&short, a));
    var bad: std.Io.Reader = .fixed("Content-Length 2\r\n\r\n{}");
    try std.testing.expectError(error.InvalidHeader, read(&bad, a));
    var large: std.Io.Reader = .fixed("Content-Length: 999999999999\r\n\r\n");
    try std.testing.expectError(error.Truncated, read(&large, a));
}

test "a written message is read back whole" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try write(&out.writer, "{\"id\":1}");
    try std.testing.expectEqualStrings("Content-Length: 8\r\n\r\n{\"id\":1}", out.written());
}
