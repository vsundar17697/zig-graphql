//! Derives a GraphQL type system from `schema.SchemaModel` + the procedure
//! registry, and provides pure consumers of it: SDL text rendering,
//! `__schema`/`__type` introspection execution, and (M4.6) NDC-response ->
//! GraphQL-envelope reshaping. Deliberately outside `http_server` -- see
//! docs/decisions/0013-graphql-type-system.md and
//! docs/decisions/0014-graphql-post-endpoint.md.

const type_system = @import("type_system.zig");
const graphql_types = @import("graphql_types");
const envelope = @import("envelope.zig");

pub const TypeSystem = graphql_types.TypeSystem;
pub const TypeDef = graphql_types.TypeDef;
pub const TypeRef = graphql_types.TypeRef;
pub const ObjectField = graphql_types.ObjectField;
pub const ObjectTypeDef = graphql_types.ObjectTypeDef;
pub const InputField = graphql_types.InputField;
pub const InputObjectTypeDef = graphql_types.InputObjectTypeDef;
pub const EnumTypeDef = graphql_types.EnumTypeDef;
pub const UnionTypeDef = graphql_types.UnionTypeDef;
pub const readSdl = graphql_types.readSdl;
pub const readPermissionSdl = graphql_types.readPermissionSdl;
pub const introspected = graphql_types.introspected;
pub const FieldArgument = graphql_types.FieldArgument;
pub const collectionArguments = type_system.collectionArguments;
pub const buildTypeSystem = type_system.build;
pub const buildReadOnlyTypeSystem = type_system.buildReadOnly;
pub const buildScopedTypeSystem = type_system.buildScoped;
pub const ScopedWrites = type_system.ScopedWrites;
pub const Error = type_system.Error;

pub const prepare = graphql_types.prepare;
pub const resolveOperation = graphql_types.resolveOperation;
pub const coerceValue = graphql_types.coerceValue;
pub const validateArguments = graphql_types.validateArguments;

pub const renderSdl = graphql_types.renderSdl;
pub const renderFederatedSdl = graphql_types.renderFederatedSdl;
pub const Keys = graphql_types.Keys;
pub const executeIntrospection = graphql_types.executeIntrospection;
pub const IntrospectionError = graphql_types.IntrospectionError;
pub const FieldOutcome = envelope.FieldOutcome;
pub const projectMutationRow = envelope.projectMutationRow;
pub const shape = @import("shape.zig");
pub const reshapeRootField = envelope.reshapeRootField;
pub const returnedRows = envelope.returnedRows;
pub const inSelectionOrder = envelope.inSelectionOrder;
pub const buildQueryEnvelope = envelope.buildQueryEnvelope;
pub const buildRequestErrorEnvelope = envelope.buildRequestErrorEnvelope;

test {
    @import("std").testing.refAllDecls(@This());
    _ = type_system;
    _ = envelope;
    _ = @import("derived_test.zig");
}
