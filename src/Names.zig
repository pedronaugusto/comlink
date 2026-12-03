//! Every name comlink keeps, interned once: paths, declaration names and module names. The
//! bytes go in one append-only region, each name its length (four bytes, little-endian) and then
//! its bytes, and a `Name` is where that starts. One index from a name's hash to its `Name`
//! dedupes them, keyed by the offset and never by an owned string.
const std = @import("std");
const aegis = @import("aegis");
const Names = @This();

/// One interned name: its offset in the region, valid as long as the `Names` it came from.
pub const Name = aegis.handle.Offset(Names, u32);

/// The most bytes all names together hold: a name's offset is a `u32`.
pub const limit = 1 << 30;

/// The index's allocator.
gpa: std.mem.Allocator,
/// The region the bytes grow on, which only `bytes` grows.
region: *aegis.Region,
/// The names' bytes: the region's one tail, never sealed.
bytes: aegis.Region.Tail(u8),
/// Each name once, hashed by its bytes.
index: std.HashMapUnmanaged(Name, void, Indexed, std.hash_map.default_max_load_percentage) = .empty,

const length_bytes = @sizeOf(u32);

/// The index hashes a stored name by its bytes, so a lookup by bytes finds it.
const Indexed = struct {
    names: *const Names,
    pub fn hash(self: Indexed, name: Name) u64 {
        return std.hash.Wyhash.hash(0, self.names.get(name));
    }
    pub fn eql(_: Indexed, left: Name, right: Name) bool {
        return left.eql(right);
    }
};

/// A lookup by bytes in the index.
const ByBytes = struct {
    names: *const Names,
    pub fn hash(_: ByBytes, bytes: []const u8) u64 {
        return std.hash.Wyhash.hash(0, bytes);
    }
    pub fn eql(self: ByBytes, bytes: []const u8, name: Name) bool {
        return std.mem.eql(u8, bytes, self.names.get(name));
    }
};

pub const InitError = error{OutOfMemory} || aegis.Region.Error;

/// Names on `region`, which they own from here on; the index on `gpa`.
pub fn init(gpa: std.mem.Allocator, region: *aegis.Region) InitError!Names {
    return .{ .gpa = gpa, .region = region, .bytes = try region.tail(u8) };
}

/// Frees the index; the region is the caller's to end.
pub fn deinit(self: *Names) void {
    self.index.deinit(self.gpa);
    self.* = undefined;
}

pub const InternError = std.mem.Allocator.Error || aegis.Region.Error || error{NameTooLong};

/// The name `bytes` spell: the one interned before, else one interned now.
pub fn intern(self: *Names, bytes: []const u8) InternError!Name {
    if (bytes.len > limit) return error.NameTooLong;
    const found = try self.index.getOrPutContextAdapted(self.gpa, bytes, ByBytes{ .names = self }, Indexed{ .names = self });
    if (found.found_existing) return found.key_ptr.*;
    errdefer self.index.removeByPtr(found.key_ptr);
    const at = self.bytes.len();
    if (at + length_bytes + bytes.len > limit) return error.NameTooLong;
    errdefer self.bytes.shrink(at);
    var length: [length_bytes]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(bytes.len), .little);
    _ = try self.bytes.appendSlice(&length);
    _ = try self.bytes.appendSlice(bytes);
    found.key_ptr.* = .fromRaw(@intCast(at));
    return found.key_ptr.*;
}

/// The name `bytes` spell if it was interned, without interning it.
pub fn find(self: *const Names, bytes: []const u8) ?Name {
    return self.index.getKeyAdapted(bytes, ByBytes{ .names = self });
}

/// The bytes of `name`, valid as long as the names are.
pub fn get(self: *const Names, name: Name) []const u8 {
    const all = self.bytes.items();
    const at: usize = name.raw();
    const length = std.mem.readInt(u32, all[at..][0..length_bytes], .little);
    return all[at + length_bytes ..][0..length];
}

test "a name is interned once, and its bytes read back" {
    var region = try aegis.Region.reserve(.init(1 << 20));
    defer region.deinit();
    var names = try Names.init(std.testing.allocator, &region);
    defer names.deinit();
    const a = try names.intern("std");
    const b = try names.intern("/home/me/src/main.zig");
    try std.testing.expect(a.eql(try names.intern("std")));
    try std.testing.expect(!a.eql(b));
    try std.testing.expectEqualStrings("std", names.get(a));
    try std.testing.expectEqualStrings("/home/me/src/main.zig", names.get(b));
    try std.testing.expect(names.find("std").?.eql(a));
    try std.testing.expect(names.find("other") == null);
    const empty = try names.intern("");
    try std.testing.expectEqualStrings("", names.get(empty));
}

test "a region past its limit refuses a name and leaves the others as they were" {
    // A reservation is whole pages: a name past the largest page size outgrows one.
    var region = try aegis.Region.reserve(.init(64));
    defer region.deinit();
    var names = try Names.init(std.testing.allocator, &region);
    defer names.deinit();
    const kept = try names.intern("kept");
    const large: [128 * 1024]u8 = @splat('x');
    try std.testing.expectError(error.LimitExceeded, names.intern(&large));
    try std.testing.expect(names.find(&large) == null);
    try std.testing.expectEqualStrings("kept", names.get(kept));
    try std.testing.expect((try names.intern("kept")).eql(kept));
}
