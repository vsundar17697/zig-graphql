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
pub const toJson = to_ir.toJsonValue;
pub const fromJson = @import("graphql").fromJson;
pub const lower = to_ir.lower;
pub const lowerAll = to_ir.lowerAll;
pub const RootQuery = to_ir.RootQuery;
pub const lowerMutation = to_ir.lowerMutation;
pub const lowerMutationAll = to_ir.lowerMutationAll;
pub const lowerMutationAllWithSchema = to_ir.lowerMutationAllWithSchema;
pub const lowerRootField = to_ir.lowerRootField;
pub const streamed = to_ir.streamed;
pub const cursorArgument = to_ir.cursorArgument;
pub const streamCursor = to_ir.streamCursor;
pub const Cursor = to_ir.Cursor;
pub const lowerReturning = to_ir.lowerReturning;
pub const lowerMutationField = to_ir.lowerMutationField;
pub const lowerMutationFieldWithSchema = to_ir.lowerMutationFieldWithSchema;
pub const usesMutationResponse = to_ir.usesMutationResponse;
pub const LowerError = to_ir.Error;
pub const resolveOperation = request_mod.resolveOperation;
pub const resolveOperationWithInputs = request_mod.resolveOperationWithInputs;
pub const coerceBuiltinInput = request_mod.coerceBuiltinInput;
pub const fromText = request_mod.fromText;
pub const wholeNumber = request_mod.wholeNumber;
pub const ResolvedOperation = request_mod.ResolvedOperation;
pub const RequestError = request_mod.Error;

/// Convenience entry point: GraphQL text -> ndc_ir.Query in one call. Only
/// usable for a document with exactly one operation and one root field (the
/// NDC-native producers' contract); see `lowerAll`/`parseRequestToIr` for a
/// `POST /graphql`-style request with multiple root fields, an
/// `operationName`, and/or `variables`.
pub fn parseToIr(
    allocator: @import("std").mem.Allocator,
    src: []const u8,
    schema_model: *const @import("schema").SchemaModel,
) (parser.Error || to_ir.Error)!@import("ndc_ir").Query {
    const document = try parser.parse(allocator, src);
    return to_ir.lower(allocator, document, schema_model);
}

/// Convenience entry point: `mutation { ... }` GraphQL text -> ndc_ir.MutationRequest
/// in one call. No schema needed here -- procedure names are resolved later,
/// inside sql_gen (see docs/decisions/0010-mutation-procedure-naming.md).
pub fn parseToMutationIr(
    allocator: @import("std").mem.Allocator,
    src: []const u8,
) (parser.Error || to_ir.Error)!@import("ndc_ir").MutationRequest {
    const document = try parser.parse(allocator, src);
    return to_ir.lowerMutation(allocator, document);
}

/// The full `POST /graphql` shape: GraphQL text, an optional `operationName`,
/// and an optional `variables` object -> one `ndc_ir.Query` per query-document
/// root field. See docs/decisions/0014-graphql-post-endpoint.md.
pub fn parseRequestToIr(
    allocator: @import("std").mem.Allocator,
    src: []const u8,
    operation_name: ?[]const u8,
    variables: ?@import("std").json.Value,
    schema_model: *const @import("schema").SchemaModel,
) (parser.Error || to_ir.Error)![]const to_ir.RootQuery {
    const document = try parser.parse(allocator, src);
    return to_ir.lowerAll(allocator, document, operation_name, variables, schema_model);
}

test {
    @import("std").testing.refAllDecls(@This());
    _ = lexer;
    _ = ast;
    _ = parser;
    _ = to_ir;
}

pub const aggregateNodeKey = @import("to_ir.zig").aggregateNodeKey;
