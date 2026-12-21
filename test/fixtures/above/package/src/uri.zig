pub fn toPath(uri: []const u8) []const u8 {
    return uri["file://".len..];
}
