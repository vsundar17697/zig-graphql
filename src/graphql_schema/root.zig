//! Derives a GraphQL type system from `schema.SchemaModel` + the procedure
//! registry, and provides pure consumers of it: SDL text rendering,
//! `__schema`/`__type` introspection execution, and (M4.6) NDC-response ->
//! GraphQL-envelope reshaping. Deliberately outside `http_server` -- see
//! docs/decisions/0013-graphql-type-system.md and
//! docs/decisions/0014-graphql-post-endpoint.md.

const type_system = @import("type_system.zig");
const sdl = @import("sdl.zig");
const introspection = @import("introspection.zig");
const envelope = @import("envelope.zig");

pub const TypeSystem = type_system.TypeSystem;
pub const TypeDef = type_system.TypeDef;
pub const TypeRef = type_system.TypeRef;
pub const ObjectField = type_system.ObjectField;
pub const ObjectTypeDef = type_system.ObjectTypeDef;
pub const InputField = type_system.InputField;
pub const InputObjectTypeDef = type_system.InputObjectTypeDef;
pub const EnumTypeDef = type_system.EnumTypeDef;
pub const UnionTypeDef = type_system.UnionTypeDef;
pub const readSdl = @import("sdl_read.zig").read;
pub const readPermissionSdl = @import("sdl_read.zig").readPermission;
pub const introspected = @import("sdl_introspected.zig");
pub const FieldArgument = type_system.FieldArgument;
pub const collectionArguments = type_system.collectionArguments;
pub const buildTypeSystem = type_system.build;
pub const buildReadOnlyTypeSystem = type_system.buildReadOnly;
pub const buildScopedTypeSystem = type_system.buildScoped;
pub const ScopedWrites = type_system.ScopedWrites;
pub const Error = type_system.Error;

const input_coercion = @import("input_coercion.zig");
pub const resolveOperation = input_coercion.resolveOperation;
pub const coerceValue = input_coercion.coerceValue;
pub const validateArguments = input_coercion.validateArguments;

pub const renderSdl = sdl.render;
pub const renderFederatedSdl = sdl.renderFederated;
pub const Keys = sdl.Keys;
pub const executeIntrospection = introspection.execute;
pub const IntrospectionError = introspection.Error;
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
    _ = sdl;
    _ = introspection;
    _ = envelope;
    _ = @import("sdl_read_test.zig");
}
