//! Holds a request against a schema: each field, argument and variable once, on
//! one walk, which leaves every value in the form its place takes. A refusal is
//! worded as Hasura v2 words it, since applications read those.
//! See docs/decisions/0049-refusals-say-what-and-where.md.

const std = @import("std");
const graphql = @import("graphql");
const meta_types = @import("meta_types.zig");
const schema = @import("types.zig");

const Argument = graphql.Argument;
const Field = graphql.Field;
const ObjectField = graphql.ObjectField;
const Place = graphql.Place;
const Rule = schema.Rule;
const TypeRef = schema.TypeRef;
const TypeSystem = schema.TypeSystem;
const Value = graphql.Value;
const eql = std.mem.eql;

pub const Error = graphql.RequestError || error{
    UnknownOutputField,
    MissingSelection,
    InvalidFieldArgument,
    InvalidVariablePosition,
    InvalidFragmentType,
};

/// Bounds recursion over the lists and objects of a variable, as the parser does
/// over those of a document.
const max_depth = graphql.parser.max_depth;

/// v2's directive for a query whose answer may be kept.
const cached: schema.ObjectField = .{ .name = "cached", .type = .{ .named = "Boolean" }, .arguments = &.{
    .{ .name = "ttl", .type = .{ .non_null = &.{ .named = "Int" } }, .default_value = "60" },
    .{ .name = "refresh", .type = .{ .non_null = &.{ .named = "Boolean" } }, .default_value = "false" },
} };

/// One operation of `document`, ready to run: its variables, arguments and
/// fields all held against `types`. What does not fit is in `refusal`.
pub fn prepare(
    allocator: std.mem.Allocator,
    document: *const graphql.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
    types: *const TypeSystem,
    refusal: ?*graphql.Refusal,
) Error!graphql.ResolvedOperation {
    const reasons: graphql.Reasons = .{ .arena = allocator, .into = refusal };
    const start: Place = .{};
    var expanded = try graphql.request.expand(reasons, document, operation_name, variables);
    const operation_type = expanded.operation.operation_type;
    const root = switch (operation_type) {
        .query => types.query_type_name,
        .mutation => types.mutation_type_name,
        .subscription => types.subscription_type_name,
    } orelse return reasons.refuse(error.UnknownOutputField, &start, "no {t}s exist", .{operation_type});

    var walk: Walk = .{ .reasons = reasons, .types = types, .variables = &expanded.variables };
    const fields = try walk.fields(root, expanded.fields, &start.field("selectionSet"));
    // The one directive an operation can have.
    const kept: ?[]const Argument = for (expanded.operation.directives) |directive| {
        break try walk.arguments(cached, directive.arguments, &start.field(cached.name));
    } else null;
    var given = expanded.variables.valueIterator();
    while (given.next()) |variable| if (variable.json and !variable.used)
        return reasons.refuse(error.InvalidVariableValue, &start, "unexpected variables in variableValues: {s}", .{variable.definition.name});

    var operation = try graphql.request.finish(reasons, expanded, fields, &types.polymorphic);
    operation.cached = kept;
    if (types.root_names.count() != 0) {
        // Lowering reads generated names; the response keeps the one asked for.
        const generated = try allocator.dupe(Field, operation.root_fields);
        for (generated) |*field| {
            const name = types.root_names.get(field.name) orelse continue;
            if (field.alias == null) field.alias = field.name;
            field.name = name;
        }
        operation.root_fields = generated;
    }
    return operation;
}

/// A value written in metadata, as `ref` takes it.
pub fn coerceValue(allocator: std.mem.Allocator, types: *const TypeSystem, ref: TypeRef, value: Value) Error!Value {
    var none: graphql.request.Variables = .empty;
    var walk: Walk = .{ .reasons = .{ .arena = allocator }, .types = types, .variables = &none };
    return walk.coerce(ref, value, .{ .json = true }, &.{});
}

/// Leaving a condition out of one of these widens what a request reaches, so
/// here a null is no value, and neither is a variable that was given none.
fn isFilter(type_name: []const u8) bool {
    return std.mem.endsWith(u8, type_name, "_bool_exp") or std.mem.endsWith(u8, type_name, "_comparison_exp");
}

const Walk = struct {
    reasons: graphql.Reasons,
    types: *const TypeSystem,
    variables: *graphql.request.Variables,
    left: usize = graphql.request.max_expanded_values,
    depth: usize = 0,

    /// Where a value comes from and what holds for it besides its type.
    const Origin = struct { json: bool, rule: Rule = .none };

    fn fields(self: *Walk, type_name: []const u8, asked: []const Field, at: *const Place) Error![]const Field {
        const out = try self.reasons.arena.dupe(Field, asked);
        for (out) |*field| {
            // From the outermost in: each fragment must be able to apply where it
            // stands, and the field is one of the innermost's.
            var within = type_name;
            var index = field.fragment_types.len;
            while (index > 0) {
                index -= 1;
                const condition = field.fragment_types[index];
                if (!self.types.overlaps(within, condition))
                    return self.reasons.refuse(error.InvalidFragmentType, at, "a fragment on '{s}' never applies to '{s}'", .{ condition, within });
                within = condition;
            }
            const place = at.field(field.name);
            const declared = self.published(within, field.name) orelse
                return self.reasons.refuse(error.UnknownOutputField, &place, "field '{s}' not found in type: '{s}'", .{ field.name, within });
            field.arguments = try self.arguments(declared, field.arguments, &place);

            const answered = declared.type.innermost();
            if (self.typed(answered).isComposite()) {
                const inside = place.field("selectionSet");
                if (field.selection_set.len == 0)
                    return self.reasons.refuse(error.MissingSelection, &inside, "missing selection set for '{s}'", .{answered});
                field.selection_set = try self.fields(answered, field.selection_set, &inside);
            } else if (field.selection_set.len != 0)
                return self.reasons.refuse(error.UnknownOutputField, &place, "unexpected subselection set for non-object field", .{});
        }
        return out;
    }

    /// A type that nothing publishes is a scalar.
    fn typed(self: *const Walk, name: []const u8) schema.TypeDef {
        return self.types.get(name) orelse meta_types.get(name) orelse .{ .scalar = .of(name) };
    }

    fn published(self: *const Walk, type_name: []const u8, name: []const u8) ?schema.ObjectField {
        const definition = self.typed(type_name);
        for (definition.selectable() orelse &.{}) |field| if (eql(u8, field.name, name)) return field;
        if (!std.mem.startsWith(u8, name, "__") or !definition.isComposite()) return null;
        if (eql(u8, name, meta_types.typename.name)) return meta_types.typename;
        if (!eql(u8, type_name, self.types.query_type_name)) return null;
        for (meta_types.root_fields) |field| if (eql(u8, field.name, name)) return field;
        return null;
    }

    fn arguments(self: *Walk, of: schema.ObjectField, written: []const Argument, at: *const Place) Error![]const Argument {
        if (written.len == 0 and of.arguments.len == 0) return &.{};
        const inside = at.field("args");
        const out = try self.reasons.arena.alloc(Argument, written.len);
        var count: usize = 0;
        for (written, 0..) |argument, index| {
            const place = inside.field(argument.name);
            const parameter = declaredAs(of.arguments, argument.name) orelse
                return self.reasons.refuse(error.InvalidFieldArgument, at, "'{s}' has no argument named '{s}'", .{ of.name, argument.name });
            if (declaredAs(written[0..index], argument.name) != null) return self.repeated(error.InvalidFieldArgument, argument.name, &place);
            const value = try self.given(parameter.type, argument.value, parameter.default_value != null, parameter.rule, &place);
            out[count] = .{ .name = argument.name, .value = value orelse if (parameter.rule == .sent) .null_ else continue };
            count += 1;
        }
        try self.complete(of.arguments, out[0..count], &inside);
        return out[0..count];
    }

    /// Refuses what lacks something required.
    fn complete(self: *Walk, declared: anytype, given_: anytype, at: *const Place) Error!void {
        for (declared) |one| {
            if (one.type != .non_null or one.default_value != null or declaredAs(given_, one.name) != null) continue;
            return self.reasons.refuse(error.InvalidFieldArgument, &at.field(one.name), "missing required field '{s}'", .{one.name});
        }
    }

    /// `written` as its place takes it, or null for a variable that was given no
    /// value: what it stands for is then as though it was not written.
    fn given(self: *Walk, ref: TypeRef, written: Value, defaulted: bool, rule: Rule, at: *const Place) Error!?Value {
        if (written != .variable) return try self.coerce(ref, written, .{ .json = false, .rule = rule }, at);
        const variable = try graphql.request.find(self.reasons, self.variables, written.variable);
        const declared = variable.definition.type_name;
        if (!fits(declared, ref, defaulted or variable.defaulted()))
            return self.reasons.refuse(error.InvalidVariablePosition, at, "variable '{s}' is declared as '{s}', but used where '{f}' is expected", .{ written.variable, declared, ref });
        return try self.coerce(ref, variable.value orelse return null, .{ .json = variable.json, .rule = rule }, at);
    }

    fn coerce(self: *Walk, ref: TypeRef, value: Value, origin: Origin, at: *const Place) Error!Value {
        switch (ref) {
            .non_null => |inner| return if (value == .null_) self.mismatch(ref, value, origin, at) else self.coerce(inner.*, value, origin, at),
            .list => |inner| {
                if (value == .null_) return value;
                const innermost = inner.* == .named or (inner.* == .non_null and inner.non_null.* == .named);
                const array = origin.rule == .array and innermost;
                if (array and value == .string) return value;
                try self.enter(at);
                defer self.depth -= 1;
                const items = if (value == .list) value.list else &.{value};
                const out = try self.reasons.arena.alloc(Value, items.len);
                for (items, out, 0..) |item, *slot, index| {
                    try self.spend(1, at);
                    const place = at.item(index);
                    slot.* = if (array and item == .null_)
                        item
                    else if (origin.json)
                        try self.coerce(inner.*, item, origin, &place)
                    else
                        try self.given(inner.*, item, false, origin.rule, &place) orelse .null_;
                }
                return .{ .list = out };
            },
            .named => |name| {
                if (value == .null_) return value;
                switch (self.typed(name)) {
                    .input_object => |input| return self.object(input, value, origin, at),
                    .enum_ => |enum_type| {
                        const word = switch (value) {
                            .enum_ => |word| word,
                            .string => |text| if (origin.json) text else return self.mismatch(ref, value, origin, at),
                            else => return self.mismatch(ref, value, origin, at),
                        };
                        for (enum_type.values) |allowed| if (eql(u8, allowed, word)) return .{ .enum_ = allowed };
                        return self.reasons.refuse(misfit(origin), at, "expected one of the values {f} for type '{s}', but found '{s}'", .{ List{ .names = enum_type.values }, name, word });
                    },
                    .scalar => |takes| return self.scalar(name, takes, value, origin, at),
                    .object, .interface, .union_ => return self.mismatch(ref, value, origin, at),
                }
            },
        }
    }

    fn scalar(self: *Walk, name: []const u8, takes: schema.Takes, value: Value, origin: Origin, at: *const Place) Error!Value {
        const read = if (!origin.json) value else switch (takes) {
            .int => if (value == .float) wholeNumber(value) else graphql.request.fromText(.int, value),
            .float => graphql.request.fromText(.float, value),
            .boolean => graphql.request.fromText(.boolean, value),
            else => value,
        };
        const accepted = switch (takes) {
            .int => read == .int and std.math.cast(i32, read.int) != null and (origin.rule != .count or read.int >= 0),
            .float => read == .int or read == .float or read == .decimal,
            .string => read == .string,
            .boolean => read == .boolean,
            .id => read == .string or read.isWhole(),
            // A bare word is one of a database enum's, say.
            .text => read == .string or read == .enum_,
            .integer => read == .string or read == .int or wholeNumber(read) == .int,
            .number => read == .string or read == .int or read == .float or read == .decimal,
            .list => read == .string or read == .list,
            .object => read == .object,
            .any => true,
        };
        if (!accepted) return self.mismatch(.{ .named = name }, value, origin, at);
        if (read != .list and read != .object) return read;
        if (!origin.json) return self.filled(read, at);
        try self.spend(graphql.request.size(read), at);
        return read;
    }

    /// A list or object whose type says nothing of what is in it. A variable that
    /// was given no value is a null there: without its key, a `_contains` would
    /// match more than was asked.
    fn filled(self: *Walk, written: Value, at: *const Place) Error!Value {
        try self.spend(1, at);
        switch (written) {
            .variable => |name| {
                const value = (try graphql.request.find(self.reasons, self.variables, name)).value orelse return .null_;
                try self.spend(graphql.request.size(value), at);
                return value;
            },
            .list => |items| {
                const out = try self.reasons.arena.alloc(Value, items.len);
                for (items, out) |item, *slot| slot.* = try self.filled(item, at);
                return .{ .list = out };
            },
            .object => |entries| {
                const out = try self.reasons.arena.alloc(ObjectField, entries.len);
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                for (entries, out) |entry, *slot| {
                    if ((try seen.getOrPut(self.reasons.arena, entry.name)).found_existing) return self.repeated(error.InvalidFieldArgument, entry.name, at);
                    slot.* = .{ .name = entry.name, .value = try self.filled(entry.value, at) };
                }
                return .{ .object = out };
            },
            else => return written,
        }
    }

    fn object(self: *Walk, input: schema.InputObjectTypeDef, value: Value, origin: Origin, at: *const Place) Error!Value {
        if (value != .object) return self.mismatch(.{ .named = input.name }, value, origin, at);
        try self.enter(at);
        defer self.depth -= 1;
        const filter = isFilter(input.name);
        const out = try self.reasons.arena.alloc(ObjectField, value.object.len);
        var count: usize = 0;
        for (value.object, 0..) |entry, index| {
            try self.spend(1, at);
            const place = at.field(entry.name);
            const declared = declaredAs(input.fields, entry.name) orelse
                return self.reasons.refuse(misfit(origin), &place, "field '{s}' not found in type: '{s}'", .{ entry.name, input.name });
            if (declaredAs(value.object[0..index], entry.name) != null) return self.repeated(misfit(origin), entry.name, &place);
            const held = if (origin.json)
                try self.coerce(declared.type, entry.value, .{ .json = true, .rule = declared.rule }, &place)
            else
                try self.given(declared.type, entry.value, declared.default_value != null, declared.rule, &place) orelse if (filter or declared.rule == .sent) .null_ else continue;
            if (filter and held == .null_)
                return self.mismatch(declared.type, held, .{ .json = origin.json or entry.value == .variable }, &place);
            out[count] = .{ .name = entry.name, .value = held };
            count += 1;
        }
        try self.complete(input.fields, out[0..count], at);
        return .{ .object = out[0..count] };
    }

    fn repeated(self: *Walk, err: Error, name: []const u8, at: *const Place) Error {
        return self.reasons.refuse(err, at, "'{s}' is given more than once", .{name});
    }

    fn enter(self: *Walk, at: *const Place) Error!void {
        if (self.depth == max_depth) return self.reasons.refuse(error.InvalidVariableValue, at, "the value is deeper than {d} levels", .{max_depth});
        self.depth += 1;
    }

    fn spend(self: *Walk, values: usize, at: *const Place) Error!void {
        if (values > self.left)
            return self.reasons.refuse(error.DocumentTooComplex, at, "the request holds more than {d} values once its variables are in place", .{graphql.request.max_expanded_values});
        self.left -= values;
    }

    /// Refuses `value` where a `ref` is wanted.
    fn mismatch(self: *Walk, ref: TypeRef, value: Value, origin: Origin, at: *const Place) Error {
        const err = misfit(origin);
        const found = value.kind(origin.json);
        const name = switch (ref) {
            .non_null => |inner| return self.mismatch(inner.*, value, origin, at),
            .list => return self.reasons.refuse(err, at, "expected a list, but found {s}", .{found}),
            .named => |name| name,
        };
        const wanted: []const u8 = switch (self.typed(name)) {
            .enum_ => "an enum value",
            .object, .input_object, .interface, .union_ => "an object",
            .scalar => |takes| if (value == .null_)
                return self.reasons.refuse(err, at, "unexpected null value for type '{s}'", .{name})
            else switch (takes) {
                .int => if (origin.rule == .count) "a non-negative 32-bit integer" else "a 32-bit integer",
                .float, .number => "a number",
                .string, .text => "a string",
                .boolean => "a boolean",
                .id => "an ID",
                .integer => "a 64-bit integer",
                .list => "a list",
                .object, .any => "an object",
            },
        };
        return self.reasons.refuse(err, at, "expected {s} for type '{s}', but found {s}", .{ wanted, name, found });
    }
};

/// GraphQL over HTTP has another status for a variable than for the document.
fn misfit(origin: Walk.Origin) error{ InvalidVariableValue, InvalidFieldArgument } {
    return if (origin.json) error.InvalidVariableValue else error.InvalidFieldArgument;
}

fn declaredAs(among: anytype, name: []const u8) ?std.meta.Elem(@TypeOf(among)) {
    for (among) |one| if (eql(u8, one.name, name)) return one;
    return null;
}

/// JSON has one kind of number, so `2.0` is a whole one.
fn wholeNumber(value: Value) Value {
    if (value != .float or @trunc(value.float) != value.float or @abs(value.float) > 1 << 53) return value;
    return .{ .int = @trunc(value.float) };
}

/// Whether a variable of the type `declaration` may stand where `expected` is.
fn fits(declaration: []const u8, expected: TypeRef, defaulted: bool) bool {
    const required = std.mem.endsWith(u8, declaration, "!");
    const bare = if (required) declaration[0 .. declaration.len - 1] else declaration;
    return switch (expected) {
        .non_null => |inner| (required or defaulted) and fits(bare, inner.*, false),
        .list => |inner| bare[0] == '[' and fits(bare[1 .. bare.len - 1], inner.*, false),
        .named => |name| eql(u8, bare, name),
    };
}

/// Names as v2 lists them.
const List = struct {
    names: []const []const u8,

    pub fn format(self: List, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.names, 0..) |name, index| try writer.print("{s}'{s}'", .{ if (index == 0) "[" else ", ", name });
        try writer.writeAll(if (self.names.len == 0) "[]" else "]");
    }
};
