const std = @import("std");
const parser = @import("graphql");
const schema = @import("types.zig");

const Error = parser.RequestError;

/// One operation of `document`, ready to run: its variables, arguments and
/// fields all held against `types`. The two steps below are for a caller that
/// has work between them.
pub fn prepare(
    allocator: std.mem.Allocator,
    document: *const parser.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
    types: *const schema.TypeSystem,
) ArgumentError!parser.ResolvedOperation {
    return validateArguments(allocator, try resolveOperation(allocator, document, operation_name, variables, types), types);
}

/// The first step: variables are coerced, but a value written in the document
/// is not checked until `validateArguments`.
pub fn resolveOperation(
    allocator: std.mem.Allocator,
    document: *const parser.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
    types: *const schema.TypeSystem,
) Error!parser.ResolvedOperation {
    return parser.resolveOperationWithInputs(allocator, document, operation_name, variables, .{
        .context = types,
        .coerceNamed = coerceNamed,
        .polymorphic = .{ .context = types, .is = isPolymorphic },
    });
}

pub const ArgumentError = Error || error{ MissingSelection, InvalidFieldArgument, UnknownOutputField, InvalidVariablePosition, InvalidFragmentType, UnsetFilterVariable };

/// A value written in metadata, as `ref` takes it.
pub fn coerceValue(allocator: std.mem.Allocator, types: *const schema.TypeSystem, ref: schema.TypeRef, value: parser.Value) Error!parser.Value {
    return coerce(allocator, types, ref, value, 0, true);
}

fn isPolymorphic(context: *const anyopaque, name: []const u8) bool {
    const types: *const schema.TypeSystem = @ptrCast(@alignCast(context));
    return types.polymorphic.contains(name);
}

fn isFilter(type_name: []const u8) bool {
    return std.mem.endsWith(u8, type_name, "_bool_exp") or std.mem.endsWith(u8, type_name, "_comparison_exp");
}

/// Validates resolved arguments against the generated schema and applies input
/// coercion before lowering. Introspection has its own execution schema.
pub fn validateArguments(
    allocator: std.mem.Allocator,
    operation: parser.ResolvedOperation,
    types: *const schema.TypeSystem,
) ArgumentError!parser.ResolvedOperation {
    const root = switch (operation.operation_type) {
        .query => types.query_type_name,
        .mutation => types.mutation_type_name orelse return error.UnknownOutputField,
        .subscription => types.subscription_type_name orelse return error.UnknownOutputField,
    };
    if (operation.validation_fields) |fields| {
        _ = try validateFields(allocator, types, root, fields, operation, 0);
    }
    var validated = operation;
    const root_fields = try validateFields(allocator, types, root, operation.root_fields, operation, 0);
    validated.root_fields = root_fields;
    if (types.root_names.count() != 0) {
        // Lowering reads generated names; the response keeps the one asked for.
        const generated = try allocator.dupe(parser.Field, root_fields);
        for (generated) |*field| {
            const name = types.root_names.get(field.name) orelse continue;
            if (field.alias == null) field.alias = field.name;
            field.name = name;
        }
        validated.root_fields = generated;
    }
    return validated;
}

fn validateFields(
    allocator: std.mem.Allocator,
    types: *const schema.TypeSystem,
    type_name: []const u8,
    fields: []const parser.Field,
    operation: parser.ResolvedOperation,
    depth: usize,
) ArgumentError![]const parser.Field {
    if (depth >= 64) return error.InvalidFieldArgument;
    const definition = types.get(type_name) orelse return error.UnknownOutputField;
    if (!definition.isComposite()) return error.UnknownOutputField;
    const out = try allocator.dupe(parser.Field, fields);
    for (out) |*field| {
        // Innermost first: each fragment must be able to apply where it stands,
        // and the field is one of the innermost's.
        var within = type_name;
        var index = field.fragment_types.len;
        while (index > 0) {
            index -= 1;
            const condition = field.fragment_types[index];
            if (!types.overlaps(within, condition)) return error.InvalidFragmentType;
            within = condition;
        }
        if (std.mem.eql(u8, field.name, "__typename")) {
            if (field.arguments.len != 0 or field.hasSelection()) return error.InvalidFieldArgument;
            continue;
        }
        if (depth == 0 and std.mem.eql(u8, type_name, types.query_type_name) and
            (std.mem.eql(u8, field.name, "__schema") or std.mem.eql(u8, field.name, "__type"))) continue;
        const scope = types.get(within) orelse return error.InvalidFragmentType;
        const declared = for (scope.selectable() orelse return error.UnknownOutputField) |candidate| {
            if (std.mem.eql(u8, candidate.name, field.name)) break candidate;
        } else return error.UnknownOutputField;
        const args = try allocator.dupe(parser.Argument, field.arguments);
        for (args, 0..) |*arg, i| {
            for (args[0..i]) |previous| {
                if (std.mem.eql(u8, previous.name, arg.name)) return error.InvalidFieldArgument;
            }
            const ref = for (declared.arguments) |parameter| {
                if (std.mem.eql(u8, parameter.name, arg.name)) break parameter.type;
            } else if (std.mem.eql(u8, field.name, "count") and std.mem.eql(u8, arg.name, "column") and
                (std.mem.endsWith(u8, within, "_aggregate") or std.mem.endsWith(u8, within, "_aggregate_fields")))
                schema.TypeRef{ .named = "String" }
            else
                return error.InvalidFieldArgument;

            if (i < field.original_arguments.len) {
                try validateVariablePosition(types, operation, ref, field.original_arguments[i].value, 0);
            }
            arg.value = coerce(allocator, types, ref, arg.value, 0, false) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidFieldArgument,
            };
        }
        for (declared.arguments) |parameter| {
            if (parameter.type != .non_null or parameter.default_value != null) continue;
            for (args) |arg| {
                if (std.mem.eql(u8, arg.name, parameter.name)) break;
            } else return error.InvalidFieldArgument;
        }
        field.arguments = args;
        const result = types.get(namedType(declared.type));
        if (result != null and result.?.isComposite() and !field.hasSelection()) return error.MissingSelection;
        if (field.hasSelection()) {
            const child = namedType(declared.type);
            field.selection_set = try validateFields(allocator, types, child, field.selection_set, operation, depth + 1);
        }
    }
    return out;
}

fn validateVariablePosition(types: *const schema.TypeSystem, operation: parser.ResolvedOperation, expected: schema.TypeRef, value: parser.Value, depth: usize) ArgumentError!void {
    if (depth >= 64) return error.InvalidFieldArgument;
    if (value == .variable) {
        for (operation.variable_definitions) |def| {
            if (!std.mem.eql(u8, def.name, value.variable)) continue;
            const non_null_default = if (def.default_value) |default| default != .null_ else false;
            if (!variableTypeMatches(def.type_name, expected, non_null_default)) return error.InvalidVariablePosition;
            return;
        }
        return error.UndefinedVariable;
    }
    switch (expected) {
        .non_null => |inner| try validateVariablePosition(types, operation, inner.*, value, depth + 1),
        .list => |inner| {
            if (value == .list) {
                for (value.list) |item| try validateVariablePosition(types, operation, inner.*, item, depth + 1);
            } else {
                try validateVariablePosition(types, operation, inner.*, value, depth + 1);
            }
        },
        .named => |name| {
            if (value != .object) return;
            const definition = types.get(name) orelse return;
            if (definition != .input_object) return;
            for (value.object, 0..) |entry, i| {
                for (value.object[0..i]) |previous| {
                    if (std.mem.eql(u8, previous.name, entry.name)) return error.InvalidFieldArgument;
                }
                // Leaving a filter value out would drop the condition and
                // widen what the request reaches.
                if (entry.value == .variable and isFilter(name)) {
                    for (operation.unset_variables) |unset| {
                        if (std.mem.eql(u8, unset, entry.value.variable)) return error.UnsetFilterVariable;
                    }
                }
                for (definition.input_object.fields) |field| {
                    if (!std.mem.eql(u8, field.name, entry.name)) continue;
                    try validateVariablePosition(types, operation, field.type, entry.value, depth + 1);
                    break;
                } else return error.InvalidFieldArgument;
            }
        },
    }
}

fn variableTypeMatches(declaration: []const u8, expected: schema.TypeRef, non_null_default: bool) bool {
    const required = std.mem.endsWith(u8, declaration, "!");
    const bare = if (required) declaration[0 .. declaration.len - 1] else declaration;
    return switch (expected) {
        .non_null => |inner| (required or non_null_default) and variableTypeMatches(bare, inner.*, false),
        .list => |inner| bare.len >= 3 and bare[0] == '[' and bare[bare.len - 1] == ']' and
            variableTypeMatches(bare[1 .. bare.len - 1], inner.*, false),
        .named => |name| std.mem.eql(u8, bare, name),
    };
}

fn namedType(ref: schema.TypeRef) []const u8 {
    return switch (ref) {
        .named => |name| name,
        .list, .non_null => |inner| namedType(inner.*),
    };
}

fn coerceNamed(context: *const anyopaque, allocator: std.mem.Allocator, name: []const u8, value: parser.Value) Error!parser.Value {
    const types: *const schema.TypeSystem = @ptrCast(@alignCast(context));
    return coerce(allocator, types, .{ .named = name }, value, 0, true);
}

fn coerce(allocator: std.mem.Allocator, types: *const schema.TypeSystem, ref: schema.TypeRef, value: parser.Value, depth: usize, from_json: bool) Error!parser.Value {
    if (depth >= 64) return Error.InvalidVariableValue;
    switch (ref) {
        .non_null => |inner| {
            if (value == .null_) return Error.InvalidVariableValue;
            return coerce(allocator, types, inner.*, value, depth + 1, from_json);
        },
        .list => |inner| {
            if (value == .null_) return value;
            const items = if (value == .list) value.list else &.{value};
            const out = try allocator.alloc(parser.Value, items.len);
            for (items, out) |item, *dest| dest.* = try coerce(allocator, types, inner.*, item, depth + 1, from_json);
            return .{ .list = out };
        },
        .named => |name| {
            // A literal in a document is held to its type, as the GraphQL specification has it.
            if (try parser.coerceBuiltinInput(name, if (from_json) parser.fromText(name, value) else value)) |builtin| return builtin;
            const definition = types.get(name) orelse return Error.InvalidVariableValue;
            if (definition == .object) return Error.InvalidVariableValue;
            if (value == .null_) return value;
            switch (definition) {
                .object, .interface, .union_ => unreachable,
                .scalar => |scalar| {
                    if (std.mem.eql(u8, scalar, "numeric") or std.mem.eql(u8, scalar, "money")) return switch (value) {
                        .int, .float, .decimal => value,
                        .string => |text| blk: {
                            const number = text.len != 0 and (text[0] == '-' or std.ascii.isDigit(text[0])) and
                                (try std.json.validate(allocator, text));
                            // `money` also reads its own spelling, such as "$1.50".
                            if (!number and std.mem.eql(u8, scalar, "numeric")) return Error.InvalidVariableValue;
                            break :blk value;
                        },
                        else => Error.InvalidVariableValue,
                    };
                    if (std.mem.eql(u8, scalar, "bigint") or std.mem.eql(u8, scalar, "smallint")) return switch (value) {
                        .int => value,
                        .float => |number| if (@trunc(number) == number) value else Error.InvalidVariableValue,
                        .string => |text| .{ .int = parser.wholeNumber(text) orelse return Error.InvalidVariableValue },
                        else => Error.InvalidVariableValue,
                    };
                    if (std.mem.eql(u8, scalar, "uuid") and (value != .string or !isUuid(value.string))) return Error.InvalidVariableValue;
                    if (std.mem.eql(u8, scalar, "oid") and value != .string) return Error.InvalidVariableValue;
                    // PostgreSQL parses the value and reports what it cannot.
                    // `_int4` and the like take a list as well as their text form.
                    if (!std.mem.eql(u8, scalar, "json") and !std.mem.eql(u8, scalar, "jsonb") and !std.mem.eql(u8, scalar, "geometry") and !std.mem.eql(u8, scalar, "geography") and !types.open_scalars.contains(scalar) and
                        (value == .object or (value == .list and !std.mem.startsWith(u8, scalar, "_")))) return Error.InvalidVariableValue;
                    return value;
                },
                .enum_ => |enum_type| {
                    const candidate = switch (value) {
                        .enum_ => |text| text,
                        .string => |text| if (from_json) text else return Error.InvalidVariableValue,
                        else => return Error.InvalidVariableValue,
                    };
                    for (enum_type.values) |allowed| {
                        if (std.mem.eql(u8, allowed, candidate)) return .{ .enum_ = allowed };
                    }
                    return Error.InvalidVariableValue;
                },
                .input_object => |input| return coerceObject(allocator, types, input, value, depth + 1, from_json),
            }
        },
    }
}

fn coerceObject(allocator: std.mem.Allocator, types: *const schema.TypeSystem, input: schema.InputObjectTypeDef, value: parser.Value, depth: usize, from_json: bool) Error!parser.Value {
    if (value != .object) return Error.InvalidVariableValue;
    const out = try allocator.alloc(parser.ObjectField, value.object.len);
    for (value.object, out, 0..) |provided, *dest, i| {
        for (out[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, provided.name)) return Error.InvalidVariableValue;
        }
        const type_ref = for (input.fields) |field| {
            if (std.mem.eql(u8, field.name, provided.name)) break field.type;
        } else return Error.InvalidVariableValue;
        // As in Hasura, null is not a value to compare with.
        if (provided.value == .null_ and std.mem.endsWith(u8, input.name, "_comparison_exp")) return Error.InvalidVariableValue;
        const nullable = for (input.fields) |field| {
            if (std.mem.eql(u8, field.name, provided.name)) break field.null_elements;
        } else false;
        const expected = if (nullable) try nullableElements(allocator, type_ref) else type_ref;
        dest.* = .{ .name = provided.name, .value = try coerce(allocator, types, expected, provided.value, depth, from_json) };
    }
    for (input.fields) |field| {
        if (field.type != .non_null or field.default_value != null) continue;
        for (out) |provided| {
            if (std.mem.eql(u8, field.name, provided.name)) break;
        } else return Error.InvalidVariableValue;
    }
    return .{ .object = out };
}

/// `ref` with every scalar element allowed to be null.
fn nullableElements(allocator: std.mem.Allocator, ref: schema.TypeRef) Error!schema.TypeRef {
    switch (ref) {
        .named => return ref,
        .non_null => |inner| {
            const relaxed = try allocator.create(schema.TypeRef);
            relaxed.* = try nullableElements(allocator, inner.*);
            return .{ .non_null = relaxed };
        },
        .list => |inner| {
            const relaxed = try allocator.create(schema.TypeRef);
            const element = if (inner.* == .non_null and inner.non_null.* == .named) inner.non_null.* else inner.*;
            relaxed.* = try nullableElements(allocator, element);
            return .{ .list = relaxed };
        },
    }
}

fn isUuid(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value, 0..) |byte, i| switch (i) {
        8, 13, 18, 23 => if (byte != '-') return false,
        else => if (!std.ascii.isHex(byte)) return false,
    };
    return true;
}

test "schema variable coercion validates nested fields, required keys, and enums" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types: schema.TypeSystem = .{};
    try types.types.put(a, "direction", .{ .enum_ = .{ .name = "direction", .values = &.{"asc"} } });
    try types.types.put(a, "Options", .{ .input_object = .{ .name = "Options", .fields = &.{
        .{ .name = "order", .type = .{ .non_null = &.{ .list = &.{ .named = "direction" } } } },
    } } });
    const doc = try parser.parse(a, "query($opts: Options!) { album(opts: $opts) { id } }");
    for ([_][]const u8{ "{\"opts\":{}}", "{\"opts\":{\"order\":\"desc\"}}", "{\"opts\":{\"order\":\"asc\",\"extra\":true}}" }) |json| {
        const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        try std.testing.expectError(Error.InvalidVariableValue, resolveOperation(a, &doc, null, vars, &types));
    }
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"opts\":{\"order\":\"asc\"}}", .{});
    const resolved = try resolveOperation(a, &doc, null, vars, &types);
    try std.testing.expectEqualStrings("asc", resolved.root_fields[0].arguments[0].value.object[0].value.list[0].enum_);
}
