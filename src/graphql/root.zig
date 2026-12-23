//! GraphQL documents: text to tokens to a syntax tree, and which fields of a
//! selection merge. Knows no schema and no database.

pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const field_merge = @import("field_merge.zig");
pub const Document = ast.Document;
pub const parse = parser.parse;

test {
    _ = lexer;
    _ = parser;
    _ = field_merge;
}
