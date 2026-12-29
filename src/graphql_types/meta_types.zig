//! The introspection types the GraphQL specification requires `__schema` to
//! list. They describe the answer, not the project, so they are added only
//! when answering introspection: published SDL and bundle digests skip them.

const std = @import("std");
const type_system = @import("types.zig");

const TypeRef = type_system.TypeRef;
const TypeSystem = type_system.TypeSystem;
const ObjectField = type_system.ObjectField;

fn named(comptime name: []const u8) TypeRef {
    return .{ .named = name };
}

fn required(comptime inner: TypeRef) TypeRef {
    const Holder = struct {
        const value = inner;
    };
    return .{ .non_null = &Holder.value };
}

fn list(comptime inner: TypeRef) TypeRef {
    const Holder = struct {
        const value = inner;
    };
    return .{ .list = &Holder.value };
}

fn field(comptime name: []const u8, comptime of: TypeRef) ObjectField {
    return .{ .name = name, .type = of };
}

fn deprecatable(comptime name: []const u8, comptime of: TypeRef) ObjectField {
    return .{ .name = name, .type = of, .arguments = &.{.{ .name = "includeDeprecated", .type = named("Boolean") }} };
}

const string = named("String");
const boolean = named("Boolean");
const @"type" = named("__Type");

const name_and_description = [_]ObjectField{ field("name", required(string)), field("description", string) };
const deprecation = [_]ObjectField{ field("isDeprecated", required(boolean)), field("deprecationReason", string) };

const objects = [_]type_system.ObjectTypeDef{
    .{ .name = "__Schema", .fields = &.{
        field("description", string),
        field("types", required(list(required(@"type")))),
        field("queryType", required(@"type")),
        field("mutationType", @"type"),
        field("subscriptionType", @"type"),
        field("directives", required(list(required(named("__Directive"))))),
    } },
    .{ .name = "__Type", .fields = &.{
        field("kind", required(named("__TypeKind"))),
        field("name", string),
        field("description", string),
        field("specifiedByURL", string),
        deprecatable("fields", list(required(named("__Field")))),
        field("interfaces", list(required(@"type"))),
        field("possibleTypes", list(required(@"type"))),
        deprecatable("enumValues", list(required(named("__EnumValue")))),
        deprecatable("inputFields", list(required(named("__InputValue")))),
        field("ofType", @"type"),
        field("isOneOf", boolean),
    } },
    .{ .name = "__Field", .fields = &(name_and_description ++ [_]ObjectField{
        deprecatable("args", required(list(required(named("__InputValue"))))),
        field("type", required(@"type")),
    } ++ deprecation) },
    .{ .name = "__InputValue", .fields = &(name_and_description ++ [_]ObjectField{
        field("type", required(@"type")),
        field("defaultValue", string),
    } ++ deprecation) },
    .{ .name = "__EnumValue", .fields = &(name_and_description ++ deprecation) },
    .{ .name = "__Directive", .fields = &(name_and_description ++ [_]ObjectField{
        field("isRepeatable", required(boolean)),
        field("locations", required(list(required(named("__DirectiveLocation"))))),
        deprecatable("args", required(list(required(named("__InputValue"))))),
    }) },
};

const enums = [_]type_system.EnumTypeDef{
    .{ .name = "__TypeKind", .values = &.{ "SCALAR", "OBJECT", "INTERFACE", "UNION", "ENUM", "INPUT_OBJECT", "LIST", "NON_NULL" } },
    .{ .name = "__DirectiveLocation", .values = &.{
        "QUERY",           "MUTATION",         "SUBSCRIPTION",        "FIELD",                  "FRAGMENT_DEFINITION",
        "FRAGMENT_SPREAD", "INLINE_FRAGMENT",  "VARIABLE_DEFINITION", "SCHEMA",                 "SCALAR",
        "OBJECT",          "FIELD_DEFINITION", "ARGUMENT_DEFINITION", "INTERFACE",              "UNION",
        "ENUM",            "ENUM_VALUE",       "INPUT_OBJECT",        "INPUT_FIELD_DEFINITION",
    } },
};

const definitions = blk: {
    var out: [objects.len + enums.len]struct { []const u8, type_system.TypeDef } = undefined;
    for (objects, out[0..objects.len]) |definition, *entry| entry.* = .{ definition.name, .{ .object = definition } };
    for (enums, out[objects.len..]) |definition, *entry| entry.* = .{ definition.name, .{ .enum_ = definition } };
    break :blk out;
};
const by_name: std.StaticStringMap(type_system.TypeDef) = .initComptime(definitions);

pub fn get(name: []const u8) ?type_system.TypeDef {
    return by_name.get(name);
}

/// What the query root answers besides the fields it publishes.
pub const root_fields = [_]ObjectField{
    field("__schema", required(named("__Schema"))),
    .{ .name = "__type", .type = @"type", .arguments = &.{.{ .name = "name", .type = required(string) }} },
};

/// What every object, interface and union answers.
pub const typename = field("__typename", required(string));

/// `types` with the introspection types added. Borrows from `types`.
pub fn added(allocator: std.mem.Allocator, types: *const TypeSystem) std.mem.Allocator.Error!TypeSystem {
    var out = types.*;
    out.types = try types.types.clone(allocator);
    for (definitions) |entry| try out.types.put(allocator, entry[0], entry[1]);
    // A project may use neither, and the types above refer to both.
    for ([_][]const u8{ "String", "Boolean" }) |scalar| {
        if (!out.types.contains(scalar)) try out.types.put(allocator, scalar, .{ .scalar = .of(scalar) });
    }
    return out;
}
