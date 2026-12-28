//! A GraphQL schema from any source: as data, read from SDL or an introspection
//! answer, written as SDL, asked through `__schema`, and held against what a
//! request sends. Knows no database.

const types = @import("types.zig");
const sdl = @import("sdl.zig");
const introspection = @import("introspection.zig");
const validate = @import("validate.zig");

pub const Error = types.Error;
pub const TypeRef = types.TypeRef;
pub const FieldArgument = types.FieldArgument;
pub const ObjectField = types.ObjectField;
pub const ObjectTypeDef = types.ObjectTypeDef;
pub const InputField = types.InputField;
pub const InputObjectTypeDef = types.InputObjectTypeDef;
pub const EnumTypeDef = types.EnumTypeDef;
pub const TypeDef = types.TypeDef;
pub const TypeSystem = types.TypeSystem;
pub const UnionTypeDef = types.UnionTypeDef;
pub const Takes = types.Takes;
pub const Rule = types.Rule;

pub const distinct = types.distinct;
pub const readSdl = @import("sdl_read.zig").read;
pub const readPermissionSdl = @import("sdl_read.zig").readPermission;
pub const introspected = @import("sdl_introspected.zig");
pub const renderSdl = sdl.render;
pub const renderFederatedSdl = sdl.renderFederated;
pub const Keys = sdl.Keys;
pub const executeIntrospection = introspection.execute;
pub const IntrospectionError = introspection.Error;
pub const prepare = validate.prepare;
pub const PrepareError = validate.Error;
pub const coerceValue = validate.coerceValue;

test {
    @import("std").testing.refAllDecls(@This());
    _ = introspection;
    _ = validate;
    _ = @import("sdl_read_test.zig");
    _ = @import("validate_test.zig");
}
