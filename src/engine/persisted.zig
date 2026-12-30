//! GraphQL documents a project declares so that clients can send a hash in
//! place of the text. Declaring one grants nothing: each run is authorized
//! like any other request. Clients cannot add to the set.

const std = @import("std");
const graphql_parser = @import("graphql_parser");

/// Lowercase hex SHA-256 to the document's text.
pub const Documents = std.StringArrayHashMapUnmanaged([]const u8);

pub const max_documents = 1000;
pub const max_bytes = 64 * 1024;

pub const Error = error{ InvalidPersistedDocument, DuplicatePersistedDocument, TooManyPersistedDocuments, OutOfMemory };

pub fn hash(text: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn compile(arena: std.mem.Allocator, declared: []const []const u8, reasons: graphql_parser.Reasons) Error!Documents {
    const top: graphql_parser.Place = .{};
    const listed = top.field("persisted");
    if (declared.len > max_documents) return reasons.refuse(error.TooManyPersistedDocuments, &listed, "expected at most {d} documents", .{max_documents});
    var documents: Documents = .empty;
    for (declared, 0..) |text, index| {
        const at = listed.item(index);
        if (text.len > max_bytes) return reasons.refuse(error.InvalidPersistedDocument, &at, "expected at most {d} bytes", .{max_bytes});
        _ = graphql_parser.readAt(arena, text, &at, reasons) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidPersistedDocument;
        const entry = try documents.getOrPut(arena, try arena.dupe(u8, &hash(text)));
        if (entry.found_existing) return reasons.refuse(error.DuplicatePersistedDocument, &at, "the document is listed twice", .{});
        entry.value_ptr.* = text;
    }
    return documents;
}

test "documents are found by the hash of their exact text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const documents = try compile(a, &.{"{ todo { id } }"}, .none);
    // echo -n '{ todo { id } }' | shasum -a 256
    try std.testing.expectEqualStrings(&hash("{ todo { id } }"), documents.keys()[0]);
    try std.testing.expect(documents.get(&hash("{todo{id}}")) == null);
    try std.testing.expectError(error.InvalidPersistedDocument, compile(a, &.{"{ todo "}, .none));
    try std.testing.expectError(error.DuplicatePersistedDocument, compile(a, &.{ "{ a }", "{ a }" }, .none));
    const many = try a.alloc([]const u8, max_documents + 1);
    @memset(many, "{ a }");
    var why: graphql_parser.Refusal = .{};
    try std.testing.expectError(error.TooManyPersistedDocuments, compile(a, many, .{ .arena = a, .into = &why }));
    try std.testing.expectEqualStrings("expected at most 1000 documents", why.message);
}
