//! GraphQL text -> ndc_ir.Query, via a lexer/parser producing a GraphQL AST and a
//! schema-aware lowering pass. See docs/architecture.md: this and query_builder are
//! the two producers that must both target the exact same ndc_ir.Query shape.

const lexer = @import("graphql").lexer;
pub const ast = @import("graphql").ast;
const parser = @import("graphql").parser;
const to_ir = @import("to_ir.zig");
const request_mod = @import("graphql").request;
pub const selectOperation = request_mod.selectOperation;
pub const weight = request_mod.weight;
pub const max_expanded_values = request_mod.max_expanded_values;

pub const Lexer = lexer.Lexer;
pub const Token = lexer.Token;
pub const Document = ast.Document;
pub const OperationType = ast.OperationType;
pub const Field = ast.Field;
pub const Value = ast.Value;
pub const Argument = ast.Argument;
pub const ObjectField = ast.ObjectField;
pub const Directive = ast.Directive;
pub const FragmentSpread = ast.FragmentSpread;
pub const Operation = ast.Operation;
pub const RawField = ast.RawField;
pub const Selection = ast.Selection;
pub const FragmentDefinition = ast.FragmentDefinition;
pub const VariableDefinition = ast.VariableDefinition;
pub const parse = parser.parse;
pub const read = parser.read;
pub const readAt = parser.readAt;
pub const Refusal = @import("graphql").Refusal;
pub const Reasons = @import("graphql").Reasons;
pub const Place = @import("graphql").Place;
pub const toJson = to_ir.toJsonValue;
pub const fromJson = @import("graphql").fromJson;
pub const lower = to_ir.lower;
pub const lowerMutation = to_ir.lowerMutation;
pub const lowerRootField = to_ir.lowerRootField;
pub const streamed = to_ir.streamed;
pub const cursorArgument = to_ir.cursorArgument;
pub const streamCursor = to_ir.streamCursor;
pub const Cursor = to_ir.Cursor;
pub const lowerReturning = to_ir.lowerReturning;
pub const lowerMutationField = to_ir.lowerMutationField;
pub const usesMutationResponse = to_ir.usesMutationResponse;
pub const LowerError = to_ir.Error;
pub const resolveOperation = request_mod.resolveOperation;
pub const ResolvedOperation = request_mod.ResolvedOperation;
pub const RequestError = request_mod.Error;

/// The text of a query of one root, held to no type system: see `lower`.
pub fn parseToIr(
    allocator: @import("std").mem.Allocator,
    src: []const u8,
    schema_model: *const @import("schema").SchemaModel,
) (parser.Error || to_ir.Error)!@import("ndc_ir").Query {
    return to_ir.lower(allocator, try parser.parse(allocator, src), schema_model);
}

/// Likewise the text of a mutation.
pub fn parseToMutationIr(
    allocator: @import("std").mem.Allocator,
    src: []const u8,
) (parser.Error || to_ir.Error)!@import("ndc_ir").MutationRequest {
    return to_ir.lowerMutation(allocator, try parser.parse(allocator, src), null, null);
}

test {
    @import("std").testing.refAllDecls(@This());
    _ = lexer;
    _ = ast;
    _ = parser;
    _ = to_ir;
}

pub const aggregateNodeKey = @import("to_ir.zig").aggregateNodeKey;
