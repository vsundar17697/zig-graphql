const std = @import("std");
const ast = @import("ast.zig");
const field_merge = @import("field_merge.zig");

pub const Error = field_merge.Error || error{
    UnknownOperation,
    UndefinedVariable,
    DuplicateVariable,
    InvalidVariablesObject,
    InvalidVariableValue,
    AmbiguousOperation,
    UnknownFragment,
    FragmentCycle,
    DuplicateFragment,
    DuplicateOperation,
    MissingDirectiveArgument,
    InvalidDirectiveArgumentType,
    DocumentTooComplex,
};

/// Selections after fragment expansion. Nested spreads grow exponentially, so
/// the text size alone bounds nothing.
pub const max_expanded_selections = 5000;
/// Values of all arguments once each variable stands wherever it is used: a
/// large one in many fields is a small request and a great deal of memory.
/// Four times what one request may bring.
pub const max_expanded_values = 4 * 65535;
/// Each root field costs at least one statement.
pub const max_root_fields = 64;

pub const ResolvedOperation = struct {
    operation_type: ast.OperationType,
    root_fields: []const ast.Field,
    variable_definitions: []const ast.VariableDefinition = &.{},
    validation_fields: ?[]const ast.Field = null,
    /// Declared variables with neither a value nor a default.
    unset_variables: []const []const u8 = &.{},
};

/// Selects one operation from `document` (by `operation_name`, or the sole
/// operation if there's exactly one and no name was given -- the
/// graphql-over-HTTP operation-selection rule), then resolves its selection
/// tree into a flat, fragment-free, directive-free `ast.Field` tree:
/// fragment spreads are expanded in place (with cycle detection),
/// `@skip`/`@include` are evaluated against `variables` and stripped, and
/// every `$variable` reference in an argument value is substituted with its
/// coerced value, using the declaration’s default for omitted variables. This is what makes
/// `graphql_parser/to_ir.zig` need no awareness of fragments, directives, or
/// variables at all -- see docs/decisions/0014-graphql-post-endpoint.md.
pub fn resolveOperation(
    allocator: std.mem.Allocator,
    document: *const ast.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
) Error!ResolvedOperation {
    return resolveOperationWithInputs(allocator, document, operation_name, variables, null);
}

pub const InputCoercion = struct {
    context: *const anyopaque,
    coerceNamed: *const fn (*const anyopaque, std.mem.Allocator, []const u8, ast.Value) Error!ast.Value,
    polymorphic: ?field_merge.Polymorphic = null,
};

pub fn resolveOperationWithInputs(
    allocator: std.mem.Allocator,
    document: *const ast.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
    inputs: ?InputCoercion,
) Error!ResolvedOperation {
    const operation = try selectOperation(document, operation_name);

    const supplied = if (variables) |value| switch (value) {
        .object => |object| object,
        .null => std.json.ObjectMap.empty,
        else => return Error.InvalidVariablesObject,
    } else std.json.ObjectMap.empty;
    var coerced: std.StringHashMapUnmanaged(?ast.Value) = .{};
    defer coerced.deinit(allocator);
    var sizes: std.StringHashMapUnmanaged(usize) = .{};
    defer sizes.deinit(allocator);
    for (operation.variable_definitions) |def| {
        const entry = try coerced.getOrPut(allocator, def.name);
        if (entry.found_existing) return Error.DuplicateVariable;
        const value: ?ast.Value = if (supplied.get(def.name)) |json|
            try jsonValueToAstValue(allocator, json)
        else
            def.default_value;
        // Check the named type even when its value is omitted or its list is empty.
        if (inputs) |schema_inputs| {
            const name = std.mem.trim(u8, def.type_name, "[]!");
            _ = try coerceNamed(allocator, name, .null_, schema_inputs);
        }
        const coerced_value = try coerceVariable(allocator, def.type_name, value orelse .null_, inputs);
        entry.value_ptr.* = if (value == null) null else coerced_value;
        try sizes.put(allocator, def.name, size(coerced_value));
    }

    var unset: std.ArrayListUnmanaged([]const u8) = .empty;
    for (operation.variable_definitions) |def| {
        if (coerced.get(def.name).? == null) try unset.append(allocator, def.name);
    }

    var resolver = Resolver{
        .allocator = allocator,
        .document = document,
        .variables = coerced,
        .sizes = sizes,
        .definitions = operation.variable_definitions,
    };

    const fields = try resolver.resolveSelectionSet(operation.selection_set, &.{}, 0);
    const polymorphic = if (inputs) |schema_inputs| schema_inputs.polymorphic else null;
    const all_fields = try field_merge.merge(allocator, fields, polymorphic);
    const active = if (resolver.has_excluded_fields)
        try field_merge.merge(allocator, try pruneSelections(allocator, fields), polymorphic)
    else
        all_fields;
    if (active.len > max_root_fields) return Error.DocumentTooComplex;
    return .{
        .operation_type = operation.operation_type,
        .root_fields = active,
        .variable_definitions = operation.variable_definitions,
        .validation_fields = if ((resolver.has_excluded_fields or resolver.has_fragment_types) and inputs != null) fields else null,
        .unset_variables = try unset.toOwnedSlice(allocator),
    };
}

/// How many values `value` holds, itself included.
fn size(value: ast.Value) usize {
    var total: usize = 1;
    switch (value) {
        .list => |items| for (items) |item| {
            total += size(item);
        },
        .object => |fields| for (fields) |field| {
            total += size(field.value);
        },
        else => {},
    }
    return total;
}

/// How many fields `fields` select, with the values their arguments hold: what
/// it costs to plan them once.
pub fn weight(fields: []const ast.Field) usize {
    var total: usize = 0;
    for (fields) |field| {
        total += 1 + weight(field.selection_set);
        for (field.arguments) |argument| total += size(argument.value);
    }
    return total;
}

fn pruneSelections(allocator: std.mem.Allocator, fields: []const ast.Field) Error![]const ast.Field {
    var included: std.ArrayListUnmanaged(ast.Field) = .empty;
    for (fields) |field| {
        if (!field.included) continue;
        var copy = field;
        if (field.selection_set.len != 0) copy.selection_set = try pruneSelections(allocator, field.selection_set);
        try included.append(allocator, copy);
    }
    return included.toOwnedSlice(allocator);
}

pub fn selectOperation(document: *const ast.Document, operation_name: ?[]const u8) Error!*const ast.Operation {
    // Names are unique, and an anonymous operation is alone in its document.
    for (document.operations, 0..) |op, index| {
        const name = op.name orelse {
            if (document.operations.len != 1) return Error.AmbiguousOperation;
            continue;
        };
        for (document.operations[0..index]) |previous| {
            if (previous.name != null and std.mem.eql(u8, previous.name.?, name)) return Error.DuplicateOperation;
        }
    }
    for (document.fragments, 0..) |fragment, index| {
        for (document.fragments[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, fragment.name)) return Error.DuplicateFragment;
        }
    }
    if (operation_name) |name| {
        for (document.operations) |*op| {
            if (op.name != null and std.mem.eql(u8, op.name.?, name)) return op;
        }
        return Error.UnknownOperation;
    }
    if (document.operations.len != 1) return Error.AmbiguousOperation;
    return &document.operations[0];
}

const Resolver = struct {
    allocator: std.mem.Allocator,
    document: *const ast.Document,
    variables: std.StringHashMapUnmanaged(?ast.Value),
    sizes: std.StringHashMapUnmanaged(usize),
    definitions: []const ast.VariableDefinition,
    has_excluded_fields: bool = false,
    has_fragment_types: bool = false,
    remaining: usize = max_expanded_selections,
    remaining_values: usize = max_expanded_values,

    fn spend(self: *Resolver, values: usize) Error!void {
        if (values > self.remaining_values) return Error.DocumentTooComplex;
        self.remaining_values -= values;
    }

    /// `visiting` tracks fragment names being expanded on the current path,
    /// for cycle detection -- without it a self-referential fragment would
    /// recurse until stack overflow rather than a clean error.
    fn resolveSelectionSet(self: *Resolver, selections: []const ast.Selection, visiting: []const []const u8, depth: usize) Error![]ast.Field {
        if (depth >= 64) return Error.SelectionTooDeep;
        var fields: std.ArrayListUnmanaged(ast.Field) = .empty;
        for (selections) |selection| {
            if (self.remaining == 0) return Error.DocumentTooComplex;
            self.remaining -= 1;
            switch (selection) {
                .field => |raw| {
                    const included = try self.directivesAllow(raw.directives);
                    self.has_excluded_fields = self.has_excluded_fields or !included;
                    try fields.append(self.allocator, try self.resolveField(raw, visiting, depth, included));
                },
                .fragment_spread => |spread| {
                    const included = try self.directivesAllow(spread.directives);
                    for (visiting) |name| {
                        if (std.mem.eql(u8, name, spread.name)) return Error.FragmentCycle;
                    }
                    const fragment = self.findFragment(spread.name) orelse return Error.UnknownFragment;

                    const next_visiting = try self.allocator.alloc([]const u8, visiting.len + 1);
                    @memcpy(next_visiting[0..visiting.len], visiting);
                    next_visiting[visiting.len] = spread.name;

                    const expanded = try self.resolveSelectionSet(fragment.selection_set, next_visiting, depth + 1);
                    try self.appendFragment(&fields, expanded, fragment.type_condition, included);
                },
                .inline_fragment => |fragment| {
                    const included = try self.directivesAllow(fragment.directives);
                    const expanded = try self.resolveSelectionSet(fragment.selection_set, visiting, depth + 1);
                    try self.appendFragment(&fields, expanded, fragment.type_condition, included);
                },
            }
        }
        return fields.toOwnedSlice(self.allocator);
    }

    fn appendFragment(self: *Resolver, fields: *std.ArrayListUnmanaged(ast.Field), expanded: []ast.Field, condition: ?[]const u8, included: bool) Error!void {
        self.has_excluded_fields = self.has_excluded_fields or !included;
        self.has_fragment_types = self.has_fragment_types or condition != null;
        for (expanded) |*field| {
            if (!included) field.included = false;
            if (condition) |name| {
                const types = try self.allocator.alloc([]const u8, field.fragment_types.len + 1);
                @memcpy(types[0..field.fragment_types.len], field.fragment_types);
                types[types.len - 1] = name;
                field.fragment_types = types;
            }
        }
        try fields.appendSlice(self.allocator, expanded);
    }

    fn resolveField(self: *Resolver, raw: ast.RawField, visiting: []const []const u8, depth: usize, included: bool) Error!ast.Field {
        return .{
            .alias = raw.alias,
            .name = raw.name,
            .arguments = try self.resolveArguments(raw.arguments),
            .original_arguments = raw.arguments,
            .selection_set = try self.resolveSelectionSet(raw.selection_set, visiting, depth + 1),
            .included = included,
            .selected_children = raw.selection_set.len != 0,
        };
    }

    fn resolveArguments(self: *Resolver, arguments: []const ast.Argument) Error![]const ast.Argument {
        const out = try self.allocator.alloc(ast.Argument, arguments.len);
        for (arguments, out) |arg, *dst| dst.* = .{ .name = arg.name, .value = try self.resolveValue(arg.value) };
        return out;
    }

    fn resolveValue(self: *Resolver, value: ast.Value) Error!ast.Value {
        try self.spend(if (value == .variable) self.sizes.get(value.variable) orelse 1 else 1);
        return switch (value) {
            .variable => |name| try self.resolveVariable(name),
            .list => |items| blk: {
                const out = try self.allocator.alloc(ast.Value, items.len);
                for (items, out) |item, *dst| dst.* = try self.resolveValue(item);
                break :blk .{ .list = out };
            },
            .object => |object_fields| blk: {
                const out = try self.allocator.alloc(ast.ObjectField, object_fields.len);
                var count: usize = 0;
                for (object_fields) |f| {
                    if (f.value == .variable) {
                        const variable = self.variables.get(f.value.variable) orelse return Error.UndefinedVariable;
                        if (variable == null) continue;
                    }
                    out[count] = .{ .name = f.name, .value = try self.resolveValue(f.value) };
                    count += 1;
                }
                break :blk .{ .object = out[0..count] };
            },
            else => value,
        };
    }

    fn resolveVariable(self: *Resolver, name: []const u8) Error!ast.Value {
        return (self.variables.get(name) orelse return Error.UndefinedVariable) orelse .null_;
    }

    /// Evaluates the conditional directives accepted by the executable parser.
    fn directivesAllow(self: *Resolver, directives: []const ast.Directive) Error!bool {
        var allowed = true;
        for (directives) |d| {
            if (std.mem.eql(u8, d.name, "skip")) {
                if (try self.directiveIfArg(d)) allowed = false;
            } else if (std.mem.eql(u8, d.name, "include")) {
                if (!try self.directiveIfArg(d)) allowed = false;
            }
        }
        return allowed;
    }

    fn directiveIfArg(self: *Resolver, directive: ast.Directive) Error!bool {
        if (directive.arguments.len != 1 or !std.mem.eql(u8, directive.arguments[0].name, "if"))
            return Error.MissingDirectiveArgument;
        const argument = directive.arguments[0].value;
        if (argument == .variable) {
            for (self.definitions) |definition| {
                if (!std.mem.eql(u8, definition.name, argument.variable)) continue;
                const has_default = if (definition.default_value) |value| value == .boolean else false;
                if (!std.mem.eql(u8, definition.type_name, "Boolean!") and
                    !(has_default and std.mem.eql(u8, definition.type_name, "Boolean")))
                    return Error.InvalidDirectiveArgumentType;
                break;
            } else return Error.UndefinedVariable;
        }
        return switch (try self.resolveValue(argument)) {
            .boolean => |value| value,
            else => Error.InvalidDirectiveArgumentType,
        };
    }

    fn findFragment(self: *Resolver, name: []const u8) ?*const ast.FragmentDefinition {
        for (self.document.fragments) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }
};

fn coerceVariable(allocator: std.mem.Allocator, declared_type: []const u8, value: ast.Value, inputs: ?InputCoercion) Error!ast.Value {
    const required = std.mem.endsWith(u8, declared_type, "!");
    if (value == .null_) return if (required) Error.InvalidVariableValue else value;
    const type_name = if (required) declared_type[0 .. declared_type.len - 1] else declared_type;
    if (type_name.len == 0) return Error.InvalidVariableValue;
    if (type_name[0] == '[') {
        if (type_name.len < 3 or type_name[type_name.len - 1] != ']') return Error.InvalidVariableValue;
        const inner = type_name[1 .. type_name.len - 1];
        const items = if (value == .list) value.list else &.{value};
        const out = try allocator.alloc(ast.Value, items.len);
        errdefer allocator.free(out);
        for (items, out) |item, *dest| dest.* = try coerceVariable(allocator, inner, item, inputs);
        return .{ .list = out };
    }
    return coerceNamed(allocator, type_name, value, inputs);
}

fn coerceNamed(allocator: std.mem.Allocator, type_name: []const u8, value: ast.Value, inputs: ?InputCoercion) Error!ast.Value {
    if (try coerceBuiltinInput(type_name, fromText(type_name, value))) |builtin| return builtin;
    if (inputs) |input| return input.coerceNamed(input.context, allocator, type_name, value);
    return value;
}

/// A variable's number or truth value that its client keeps as text, as browser
/// storage and form fields do. Hasura takes these, and an application that sends
/// one says so in no document of its own. Only the plain spelling counts.
pub fn fromText(type_name: []const u8, value: ast.Value) ast.Value {
    if (value != .string) return value;
    if (std.mem.eql(u8, type_name, "Int")) return if (wholeNumber(value.string)) |number| .{ .int = number } else value;
    if (!std.mem.eql(u8, type_name, "Boolean")) return value;
    if (std.mem.eql(u8, value.string, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, value.string, "false")) return .{ .boolean = false };
    return value;
}

pub fn wholeNumber(text: []const u8) ?i64 {
    // The parser would skip these.
    if (std.mem.indexOfScalar(u8, text, '_') != null) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

pub fn coerceBuiltinInput(type_name: []const u8, value: ast.Value) Error!?ast.Value {
    const builtin = std.meta.stringToEnum(enum { Int, Float, String, Boolean, ID }, type_name) orelse return null;
    if (value == .null_) return value;
    const valid = switch (builtin) {
        .Int => value == .int and std.math.cast(i32, value.int) != null,
        .Float => value == .int or (value == .float and std.math.isFinite(value.float)) or value == .decimal,
        .String => value == .string,
        .Boolean => value == .boolean,
        .ID => value == .int or value == .string,
    };
    return if (valid) value else Error.InvalidVariableValue;
}

pub fn jsonValueToAstValue(allocator: std.mem.Allocator, value: std.json.Value) Error!ast.Value {
    return switch (value) {
        .null => .null_,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .decimal = s },
        .string => |s| .{ .string = s },
        .array => |arr| blk: {
            const out = try allocator.alloc(ast.Value, arr.items.len);
            for (arr.items, out) |item, *dst| dst.* = try jsonValueToAstValue(allocator, item);
            break :blk .{ .list = out };
        },
        .object => |obj| blk: {
            const out = try allocator.alloc(ast.ObjectField, obj.count());
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                out[i] = .{ .name = entry.key_ptr.*, .value = try jsonValueToAstValue(allocator, entry.value_ptr.*) };
            }
            break :blk .{ .object = out };
        },
    };
}

const parser = @import("parser.zig");

test "resolves a simple document with no fragments/directives/variables unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "{ album { AlbumId Title } }");
    const resolved = try resolveOperation(allocator, &doc, null, null);

    try std.testing.expectEqual(ast.OperationType.query, resolved.operation_type);
    try std.testing.expectEqual(@as(usize, 1), resolved.root_fields.len);
    try std.testing.expectEqualStrings("album", resolved.root_fields[0].name);
    try std.testing.expectEqual(@as(usize, 2), resolved.root_fields[0].selection_set.len);
}

test "expands a fragment spread in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator,
        \\{ album { ...AlbumFields AlbumId } }
        \\fragment AlbumFields on Album { Title }
    );
    const resolved = try resolveOperation(allocator, &doc, null, null);

    const album = resolved.root_fields[0];
    try std.testing.expectEqual(@as(usize, 2), album.selection_set.len);
    try std.testing.expectEqualStrings("Title", album.selection_set[0].name);
    try std.testing.expectEqualStrings("AlbumId", album.selection_set[1].name);
}

test "detects a fragment cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator,
        \\{ album { ...A } }
        \\fragment A on Album { ...B }
        \\fragment B on Album { ...A }
    );
    try std.testing.expectError(Error.FragmentCycle, resolveOperation(allocator, &doc, null, null));
}

test "an unknown fragment spread is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "{ album { ...Nonexistent } }");
    try std.testing.expectError(Error.UnknownFragment, resolveOperation(allocator, &doc, null, null));
}

test "@skip(if: true) removes the field, @skip(if: false) keeps it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "{ album { Title @skip(if: true) AlbumId @skip(if: false) } }");
    const resolved = try resolveOperation(allocator, &doc, null, null);

    try std.testing.expectEqual(@as(usize, 1), resolved.root_fields[0].selection_set.len);
    try std.testing.expectEqualStrings("AlbumId", resolved.root_fields[0].selection_set[0].name);
}

test "@include(if: $var) resolves against a supplied variable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "query($wantTitle: Boolean!) { album { Title @include(if: $wantTitle) AlbumId } }");

    var vars_obj: std.json.ObjectMap = .empty;
    try vars_obj.put(allocator, "wantTitle", .{ .bool = false });
    const resolved = try resolveOperation(allocator, &doc, null, .{ .object = vars_obj });

    try std.testing.expectEqual(@as(usize, 1), resolved.root_fields[0].selection_set.len);
    try std.testing.expectEqualStrings("AlbumId", resolved.root_fields[0].selection_set[0].name);
}

test "substitutes a $variable argument value from the variables object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "query($limit: Int!) { album(limit: $limit) { Title } }");

    var vars_obj: std.json.ObjectMap = .empty;
    try vars_obj.put(allocator, "limit", .{ .integer = 5 });
    const resolved = try resolveOperation(allocator, &doc, null, .{ .object = vars_obj });

    try std.testing.expectEqual(@as(i64, 5), resolved.root_fields[0].arguments[0].value.int);
}

test "falls back to a variable's default value when variables omits it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "query($limit: Int = 10) { album(limit: $limit) { Title } }");
    const resolved = try resolveOperation(allocator, &doc, null, null);

    try std.testing.expectEqual(@as(i64, 10), resolved.root_fields[0].arguments[0].value.int);
}

test "selects a named operation out of a multi-operation document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator,
        \\query GetAlbums { album { Title } }
        \\query GetArtists { artist { Name } }
    );
    const resolved = try resolveOperation(allocator, &doc, "GetArtists", null);

    try std.testing.expectEqualStrings("artist", resolved.root_fields[0].name);
}

test "no operation name with multiple operations is ambiguous" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator,
        \\query GetAlbums { album { Title } }
        \\query GetArtists { artist { Name } }
    );
    try std.testing.expectError(Error.AmbiguousOperation, resolveOperation(allocator, &doc, null, null));
}

test "an unknown operation name is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "query GetAlbums { album { Title } }");
    try std.testing.expectError(Error.UnknownOperation, resolveOperation(allocator, &doc, "Nonexistent", null));
}

test "variable coercion enforces built-ins and list nullability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parser.parse(a, "query($ids: [Int!]!) { album(where: {id: {_in: $ids}}) { id } }");
    for ([_][]const u8{ "{}", "{\"ids\":null}", "{\"ids\":[null]}", "{\"ids\":\"two\"}", "{\"ids\":2147483648}" }) |json| {
        const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        try std.testing.expectError(Error.InvalidVariableValue, resolveOperation(a, &doc, null, vars));
    }
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"ids\":2}", .{});
    const resolved = try resolveOperation(a, &doc, null, vars);
    const values = resolved.root_fields[0].arguments[0].value.object[0].value.object[0].value.list;
    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expectEqual(@as(i64, 2), values[0].int);

    const undefined_variable = try parser.parse(a, "{ album(limit:$limit) { id } }");
    try std.testing.expectError(Error.UndefinedVariable, resolveOperation(a, &undefined_variable, null, null));
}

test "a variable's number or truth value may arrive as text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parser.parse(a, "query($id: Int, $on: Boolean) { album(where: {id: {_eq: $id}, on: {_eq: $on}}) { id } }");
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"-7\",\"on\":\"true\"}", .{});
    const where = (try resolveOperation(a, &doc, null, vars)).root_fields[0].arguments[0].value.object;
    try std.testing.expectEqual(@as(i64, -7), where[0].value.object[0].value.int);
    try std.testing.expect(where[1].value.object[0].value.boolean);
    for ([_][]const u8{ "{\"id\":\"\"}", "{\"id\":\"1.0\"}", "{\"id\":\"1_0\"}", "{\"id\":\"0x1\"}", "{\"id\":\"2147483648\"}", "{\"on\":\"t\"}", "{\"on\":1}" }) |json| {
        const refused = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        try std.testing.expectError(Error.InvalidVariableValue, resolveOperation(a, &doc, null, refused));
    }
}

test "field collection merges fragments and rejects response-key conflicts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parser.parse(a,
        \\query {
        \\  items: album(limit:1,offset:0){title}
        \\  ...More
        \\}
        \\fragment More on query_root {
        \\  items: album(offset:0,limit:1){album_id title}
        \\}
    );
    const merged = try resolveOperation(a, &doc, null, null);
    try std.testing.expectEqual(@as(usize, 1), merged.root_fields.len);
    try std.testing.expectEqual(@as(usize, 2), merged.root_fields[0].selection_set.len);
    for ([_][]const u8{
        "{item:album(limit:1){title} item:album(limit:2){title}}",
        "{album{value:title value:album_id}}",
        "query($a:Int=1,$b:Int=1){item:album(limit:$a){title} item:album(limit:$b){title}}",
    }) |source| {
        const conflict = try parser.parse(a, source);
        try std.testing.expectError(error.ConflictingFields, resolveOperation(a, &conflict, null, null));
    }
}

test "conditional selections are checked before they are pruned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const valid = try parser.parse(a, "{album{title} album @skip(if:true){album_id}}");
    const result = try resolveOperation(a, &valid, null, null);
    try std.testing.expectEqual(@as(usize, 1), result.root_fields[0].selection_set.len);
    try std.testing.expectEqualStrings("title", result.root_fields[0].selection_set[0].name);
    const conflict = try parser.parse(a, "{item:album(limit:1){title} item:album(limit:2) @skip(if:true){title}}");
    try std.testing.expectError(error.ConflictingFields, resolveOperation(a, &conflict, null, null));
    const invalid = try parser.parse(a, "query($flag:Boolean){album @include(if:$flag){title}}");
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"flag\":true}", .{});
    try std.testing.expectError(error.InvalidDirectiveArgumentType, resolveOperation(a, &invalid, null, vars));
}

test "omitted variables leave input fields unset while explicit null keeps the field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parser.parse(a, "mutation($label:String){update_album(where:{},_set:{title:$label,artist_id:1}){affected_rows}}");
    const omitted = try resolveOperation(a, &doc, null, null);
    const input = omitted.root_fields[0].arguments[1].value.object;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("artist_id", input[0].name);
    const variables = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"label\":null}", .{});
    const explicit = try resolveOperation(a, &doc, null, variables);
    try std.testing.expect(explicit.root_fields[0].arguments[1].value.object[0].value == .null_);
}

test "expansion budget rejects an exponential fragment chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    try source.appendSlice(a, "{ album { ...F0 } }");
    for (0..30) |i| try source.print(a, " fragment F{d} on album {{ ...F{d} ...F{d} }}", .{ i, i + 1, i + 1 });
    try source.appendSlice(a, " fragment F30 on album { id }");
    const document = try parser.parse(a, source.items);
    try std.testing.expectError(Error.DocumentTooComplex, resolveOperation(a, &document, null, null));

    var roots: std.ArrayListUnmanaged(u8) = .empty;
    try roots.appendSlice(a, "{");
    for (0..max_root_fields + 1) |i| try roots.print(a, " r{d}: album {{ id }}", .{i});
    try roots.appendSlice(a, "}");
    const wide = try parser.parse(a, roots.items);
    try std.testing.expectError(Error.DocumentTooComplex, resolveOperation(a, &wide, null, null));
}

test "expansion and root-field budgets allow the limit and reject one more" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The root field counts as one selection.
    for ([_]usize{ max_expanded_selections - 1, max_expanded_selections }, [_]bool{ true, false }) |children, allowed| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        try source.appendSlice(a, "{ album {");
        for (0..children) |_| try source.appendSlice(a, " title");
        try source.appendSlice(a, " } }");
        const document = try parser.parse(a, source.items);
        if (allowed) {
            _ = try resolveOperation(a, &document, null, null);
        } else try std.testing.expectError(Error.DocumentTooComplex, resolveOperation(a, &document, null, null));
    }

    var roots: std.ArrayListUnmanaged(u8) = .empty;
    try roots.appendSlice(a, "{");
    for (0..max_root_fields) |i| try roots.print(a, " r{d}: album {{ id }}", .{i});
    try roots.appendSlice(a, " }");
    const widest = try parser.parse(a, roots.items);
    _ = try resolveOperation(a, &widest, null, null);
}

test "a large variable in many fields, and long arguments in two orders, are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.json.Array = .init(a);
    for (0..10_000) |_| try items.append(.{ .integer = 1 });
    var variables: std.json.ObjectMap = .empty;
    try variables.put(a, "ids", .{ .array = items });
    for ([_]usize{ 20, 30 }) |uses| {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        try text.appendSlice(a, "query($ids: [Int!]) { t {");
        for (0..uses) |index| try text.print(a, " a{d}: b(where: {{ id: {{ _in: $ids }} }}) {{ id }}", .{index});
        try text.appendSlice(a, " } }");
        const document = try parser.parse(a, text.items);
        const resolved = resolveOperation(a, &document, null, .{ .object = variables });
        if (uses == 20) _ = try resolved else try std.testing.expectError(Error.DocumentTooComplex, resolved);
    }

    // The same values in the same order are compared once each, in another
    // order as their product.
    for ([_]bool{ false, true }) |reversed| {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        try text.appendSlice(a, "{ t(w: {");
        for (0..3000) |index| try text.print(a, " c{d}: 1", .{index});
        try text.appendSlice(a, " }) { id } t(w: {");
        for (0..3000) |index| try text.print(a, " c{d}: 1", .{if (reversed) 2999 - index else index});
        try text.appendSlice(a, " }) { id } }");
        const document = try parser.parse(a, text.items);
        const resolved = resolveOperation(a, &document, null, null);
        if (reversed) try std.testing.expectError(Error.DocumentTooComplex, resolved) else try std.testing.expectEqual(1, (try resolved).root_fields.len);
    }

    // A few in any order are one field, however deep; other values are not.
    const same = try parser.parse(a, "{ t(a: 1, w: {b: {c: 1, d: [2]}, e: 3}) { id } t(w: {e: 3, b: {d: [2], c: 1}}, a: 1) { id } }");
    try std.testing.expectEqual(1, (try resolveOperation(a, &same, null, null)).root_fields.len);
    const other = try parser.parse(a, "{ t(w: {b: {c: 1, d: [2]}}) { id } t(w: {b: {d: [3], c: 1}}) { id } }");
    try std.testing.expectError(Error.ConflictingFields, resolveOperation(a, &other, null, null));
}
