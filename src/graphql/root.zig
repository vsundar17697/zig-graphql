//! GraphQL documents: text to tokens to a syntax tree, and which fields of a
//! selection merge. Knows no schema and no database.

pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const field_merge = @import("field_merge.zig");
pub const Document = ast.Document;
pub const parse = parser.parse;
pub const Lexer = lexer.Lexer;
pub const Token = lexer.Token;
pub const Field = ast.Field;
pub const Value = ast.Value;
pub const Argument = ast.Argument;
pub const VariableDefinition = ast.VariableDefinition;
pub const FragmentDefinition = ast.FragmentDefinition;
pub const Selection = ast.Selection;
pub const RawField = ast.RawField;
pub const Operation = ast.Operation;
pub const FragmentSpread = ast.FragmentSpread;
pub const Directive = ast.Directive;
pub const ObjectField = ast.ObjectField;
pub const OperationType = ast.OperationType;

/// One operation of a document as it runs: variables put in, fragments spread,
/// `@skip` and `@include` decided.
pub const request = @import("request.zig");
pub const RequestError = request.Error;
pub const ResolvedOperation = request.ResolvedOperation;
pub const resolveOperation = request.resolveOperation;
pub const resolveOperationWithInputs = request.resolveOperationWithInputs;
pub const fromJson = request.jsonValueToAstValue;
pub const coerceBuiltinInput = request.coerceBuiltinInput;
pub const fromText = request.fromText;
pub const wholeNumber = request.wholeNumber;

test {
    _ = lexer;
    _ = parser;
    _ = field_merge;
    _ = request;
}
