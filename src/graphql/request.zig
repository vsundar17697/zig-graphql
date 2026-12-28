//! What a request asks for: one operation of its document, with the fragments
//! spread, `@skip` and `@include` decided and the variables at hand. It is held
//! against no schema here; see docs/decisions/0014-graphql-post-endpoint.md.

const std = @import("std");
const ast = @import("ast.zig");
const field_merge = @import("field_merge.zig");
const isNumber = @import("lexer.zig").isNumber;
const refusal = @import("refusal.zig");

const Place = refusal.Place;
const Reasons = refusal.Reasons;

pub const Error = field_merge.Error || error{
    UnknownOperation,
    AmbiguousOperation,
    DuplicateOperation,
    UndefinedVariable,
    DuplicateVariable,
    InvalidVariableValue,
    UnknownFragment,
    FragmentCycle,
    DuplicateFragment,
    InvalidDirective,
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

/// An operation ready to run.
pub const ResolvedOperation = struct {
    operation_type: ast.OperationType,
    root_fields: []const ast.Field,
    /// The arguments of v2's `@cached`, where the operation has it.
    cached: ?[]const ast.Argument = null,
};

pub const Variable = struct {
    definition: *const ast.VariableDefinition,
    /// Null where the request gives none and the document no default.
    value: ?ast.Value,
    /// Given by the request, as JSON.
    json: bool,
    used: bool = false,

    /// Whether it stands for null only if told to.
    pub fn defaulted(self: Variable) bool {
        return if (self.definition.default_value) |value| value != .null_ else false;
    }
};

pub const Variables = std.StringHashMapUnmanaged(Variable);

/// An operation whose arguments are as written: a value may be a variable.
pub const Expanded = struct {
    operation: *const ast.Operation,
    variables: Variables,
    fields: []const ast.Field,
    /// Whether a condition leaves out any of the fields.
    excluded: bool,
};

/// The first step to run a document. The next puts the variables in their
/// places, and `finish` is the last.
pub fn expand(reasons: Reasons, document: *const ast.Document, operation_name: ?[]const u8, given: ?std.json.Value) Error!Expanded {
    const start: Place = .{};
    const operation = try selectOperation(reasons, document, operation_name);
    var variables: Variables = .empty;
    const json: std.json.ObjectMap = switch (given orelse .null) {
        .object => |object| object,
        .null => .empty,
        else => return reasons.refuse(error.InvalidVariableValue, &start, "the variables are not an object", .{}),
    };
    for (operation.variable_definitions) |*definition| {
        const entry = try variables.getOrPut(reasons.arena, definition.name);
        if (entry.found_existing)
            return reasons.refuse(error.DuplicateVariable, &start, "multiple definitions for variable \"{s}\"", .{definition.name});
        const own = json.get(definition.name);
        const value = if (own) |value| try fromJson(reasons.arena, value) else definition.default_value;
        entry.value_ptr.* = .{ .definition = definition, .value = value, .json = own != null };
        if (!std.mem.endsWith(u8, definition.type_name, "!")) continue;
        if (value == null)
            return reasons.refuse(error.InvalidVariableValue, &start, "expecting a value for non-nullable variable: \"{s}\"", .{definition.name});
        if (value.? == .null_)
            return reasons.refuse(error.InvalidVariableValue, &start, "null value found for non-nullable type: \"{s}\"", .{definition.type_name});
    }

    try known(reasons, operation.directives, switch (operation.operation_type) {
        .query => .query,
        .mutation => .mutation,
        .subscription => .subscription,
    }, &start);
    var expansion: Expansion = .{ .reasons = reasons, .document = document, .variables = &variables };
    const root = start.field("selectionSet");
    const fields = try expansion.selections(operation.selection_set, &root, null, 0);
    return .{ .operation = operation, .variables = variables, .fields = fields, .excluded = expansion.excluded };
}

/// Merges `fields`, which are those of `expanded` with their arguments checked,
/// and leaves out what a condition does.
pub fn finish(reasons: Reasons, expanded: Expanded, fields: []const ast.Field, polymorphic: ?*const field_merge.Polymorphic) Error!ResolvedOperation {
    const root: Place = .{ .step = .{ .name = "$.selectionSet" } };
    // All of them, since two fields may not differ under one name even where
    // only one is wanted.
    var merged = try field_merge.merge(reasons, fields, polymorphic, &root);
    if (expanded.excluded) merged = try field_merge.merge(reasons, try included(reasons.arena, fields), polymorphic, &root);
    if (merged.len > max_root_fields)
        return reasons.refuse(error.DocumentTooComplex, &root, "the request selects more than {d} fields at its root", .{max_root_fields});
    return .{ .operation_type = expanded.operation.operation_type, .root_fields = merged };
}

fn included(allocator: std.mem.Allocator, fields: []const ast.Field) Error![]const ast.Field {
    var out: std.ArrayListUnmanaged(ast.Field) = .empty;
    for (fields) |field| {
        if (!field.included) continue;
        var copy = field;
        if (field.selection_set.len != 0) copy.selection_set = try included(allocator, field.selection_set);
        try out.append(allocator, copy);
    }
    return out.toOwnedSlice(allocator);
}

/// `expand` and `finish` for a caller that has no schema to hold the document
/// against. Whoever reads the fields finds what does not fit.
pub fn resolveOperation(
    allocator: std.mem.Allocator,
    document: *const ast.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
) Error!ResolvedOperation {
    const reasons: Reasons = .{ .arena = allocator };
    const expanded = try expand(reasons, document, operation_name, variables);
    const unchecked: Unchecked = .{ .arena = allocator, .variables = &expanded.variables };
    return finish(reasons, expanded, try unchecked.fields(expanded.fields), null);
}

/// Puts each variable's value in its place, whatever the place.
const Unchecked = struct {
    arena: std.mem.Allocator,
    variables: *const Variables,

    fn fields(self: Unchecked, asked: []const ast.Field) Error![]const ast.Field {
        const out = try self.arena.dupe(ast.Field, asked);
        for (out) |*field| {
            field.arguments = try self.named(ast.Argument, field.arguments);
            field.selection_set = try self.fields(field.selection_set);
        }
        return out;
    }

    /// Without those whose variable was given no value, as though they were not
    /// written.
    fn named(self: Unchecked, comptime T: type, entries: []const T) Error![]T {
        const out = try self.arena.alloc(T, entries.len);
        var count: usize = 0;
        for (entries) |entry| {
            out[count] = .{ .name = entry.name, .value = try self.value(entry.value) orelse continue };
            count += 1;
        }
        return out[0..count];
    }

    fn value(self: Unchecked, written: ast.Value) Error!?ast.Value {
        switch (written) {
            .variable => |name| return (self.variables.get(name) orelse return error.UndefinedVariable).value,
            .list => |items| {
                const out = try self.arena.alloc(ast.Value, items.len);
                for (items, out) |item, *slot| slot.* = try self.value(item) orelse .null_;
                return .{ .list = out };
            },
            .object => |entries| return .{ .object = try self.named(ast.ObjectField, entries) },
            else => return written,
        }
    }
};

/// How many values `value` holds, itself included.
pub fn size(value: ast.Value) usize {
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

/// The operation a request names, or the only one of its document.
pub fn selectOperation(reasons: Reasons, document: *const ast.Document, operation_name: ?[]const u8) Error!*const ast.Operation {
    const start: Place = .{};
    // Names are unique, and an operation without one is alone in its document.
    for (document.operations, 0..) |operation, index| {
        const name = operation.name orelse if (document.operations.len == 1) continue else return ambiguous(reasons);
        for (document.operations[0..index]) |earlier| if (std.mem.eql(u8, earlier.name.?, name))
            return reasons.refuse(error.DuplicateOperation, &start, "multiple definitions for operation \"{s}\"", .{name});
    }
    for (document.fragments, 0..) |fragment, index| {
        for (document.fragments[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, fragment.name))
            return reasons.refuse(error.DuplicateFragment, &start, "multiple definitions for fragment \"{s}\"", .{fragment.name});
    }
    const wanted = operation_name orelse return if (document.operations.len == 1) &document.operations[0] else ambiguous(reasons);
    for (document.operations) |*operation| {
        const name = operation.name orelse
            return reasons.refuse(error.UnknownOperation, &start, "operationName cannot be used when an anonymous operation exists in the document", .{});
        if (std.mem.eql(u8, name, wanted)) return operation;
    }
    return reasons.refuse(error.UnknownOperation, &start, "no such operation found in the document: \"{s}\"", .{wanted});
}

fn ambiguous(reasons: Reasons) Error {
    return reasons.refuse(error.AmbiguousOperation, &.{}, "exactly one operation has to be present in the document when operationName is not specified", .{});
}

const Expansion = struct {
    reasons: Reasons,
    document: *const ast.Document,
    variables: *Variables,
    excluded: bool = false,
    left: usize = max_expanded_selections,

    /// The fragments being spread, from the innermost out: one that spreads
    /// itself would never end.
    const Within = struct { name: []const u8, outer: ?*const Within };

    fn selections(self: *Expansion, asked: []const ast.Selection, at: *const Place, within: ?*const Within, depth: usize) Error![]ast.Field {
        if (depth >= field_merge.max_depth)
            return self.reasons.refuse(error.SelectionTooDeep, at, "the request is deeper than {d} levels", .{field_merge.max_depth});
        var out: std.ArrayListUnmanaged(ast.Field) = .empty;
        try out.ensureTotalCapacityPrecise(self.reasons.arena, @min(asked.len, self.left));
        for (asked) |selection| {
            if (self.left == 0)
                return self.reasons.refuse(error.DocumentTooComplex, at, "the request selects more than {d} fields", .{max_expanded_selections});
            self.left -= 1;
            switch (selection) {
                .field => |field| {
                    const place = at.field(field.name);
                    const inside = place.field("selectionSet");
                    const wanted = try self.wants(field.directives, .field, at);
                    try out.append(self.reasons.arena, .{
                        .alias = field.alias,
                        .name = field.name,
                        .arguments = field.arguments,
                        .written = field.arguments,
                        .selection_set = try self.selections(field.selection_set, &inside, within, depth + 1),
                        .included = wanted,
                        .selected_children = field.selection_set.len != 0,
                    });
                },
                .fragment_spread => |spread| {
                    const wanted = try self.wants(spread.directives, .fragment, at);
                    try self.unlessWithin(within, spread.name, at);
                    const fragment = for (self.document.fragments) |fragment| {
                        if (std.mem.eql(u8, fragment.name, spread.name)) break fragment;
                    } else return self.reasons.refuse(error.UnknownFragment, at, "reference to undefined fragment \"{s}\"", .{spread.name});
                    const place = at.field(spread.name);
                    const inside = place.field("selectionSet");
                    const fields = try self.selections(fragment.selection_set, &inside, &.{ .name = spread.name, .outer = within }, depth + 1);
                    try self.append(&out, fields, fragment.type_condition, wanted);
                },
                .inline_fragment => |fragment| {
                    const wanted = try self.wants(fragment.directives, .fragment, at);
                    const fields = try self.selections(fragment.selection_set, at, within, depth + 1);
                    try self.append(&out, fields, fragment.type_condition, wanted);
                },
            }
        }
        return out.toOwnedSlice(self.reasons.arena);
    }

    fn unlessWithin(self: *Expansion, within: ?*const Within, name: []const u8, at: *const Place) Error!void {
        // As v2 names them, from the outermost in.
        var names: []const u8 = "";
        var outer = within;
        while (outer) |fragment| : (outer = fragment.outer) {
            names = if (names.len == 0) fragment.name else try std.fmt.allocPrint(self.reasons.arena, "{s} and {s}", .{ fragment.name, names });
            if (std.mem.eql(u8, fragment.name, name))
                return self.reasons.refuse(error.FragmentCycle, at, "the fragment definition(s) {s} form a cycle", .{names});
        }
    }

    fn append(self: *Expansion, out: *std.ArrayListUnmanaged(ast.Field), fields: []ast.Field, condition: ?[]const u8, wanted: bool) Error!void {
        for (fields) |*field| {
            field.included = field.included and wanted;
            if (condition) |name|
                field.fragment_types = try std.mem.concat(self.reasons.arena, []const u8, &.{ field.fragment_types, &.{name} });
        }
        try out.appendSlice(self.reasons.arena, fields);
    }

    /// Whether `@skip` and `@include` let through what they stand on.
    fn wants(self: *Expansion, directives: []const ast.Directive, on: Location, at: *const Place) Error!bool {
        try known(self.reasons, directives, on, at);
        var wanted = true;
        for (directives) |directive| {
            if (try self.holds(directive, at) == std.mem.eql(u8, directive.name, "skip")) wanted = false;
        }
        self.excluded = self.excluded or !wanted;
        return wanted;
    }

    fn holds(self: *Expansion, directive: ast.Directive, at: *const Place) Error!bool {
        const place = at.field(directive.name);
        const arguments = place.field("args");
        const wanted = arguments.field("if");
        var written: ?ast.Value = null;
        for (directive.arguments) |argument| {
            if (!std.mem.eql(u8, argument.name, "if"))
                return self.reasons.refuse(error.InvalidDirective, &place, "'{s}' has no argument named '{s}'", .{ directive.name, argument.name });
            written = argument.value;
        }
        var value = written orelse return self.reasons.refuse(error.InvalidDirective, &wanted, "missing required field 'if'", .{});
        var json = false;
        if (value == .variable) {
            const variable = try find(self.reasons, self.variables, value.variable);
            const declared = variable.definition.type_name;
            if (!std.mem.eql(u8, declared, "Boolean!") and !(variable.defaulted() and std.mem.eql(u8, declared, "Boolean")))
                return self.reasons.refuse(error.InvalidDirective, &wanted, "variable '{s}' is declared as '{s}', but used where 'Boolean!' is expected", .{ value.variable, declared });
            json = variable.json;
            value = variable.value orelse .null_;
            if (json) value = fromText(.boolean, value);
        }
        if (value == .boolean) return value.boolean;
        return self.reasons.refuse(error.InvalidDirective, &wanted, "expected a boolean for type 'Boolean', but found {s}", .{value.kind(json)});
    }
};

/// The variable a value names, which is used from now on.
pub fn find(reasons: Reasons, variables: *Variables, name: []const u8) Error!Variable {
    const variable = variables.getPtr(name) orelse
        return reasons.refuse(error.UndefinedVariable, &.{}, "unbound variable \"{s}\"", .{name});
    variable.used = true;
    return variable.*;
}

const Location = enum { query, mutation, subscription, field, fragment };

/// Refuses directives no schema of this server has, those that may not stand
/// `on` this, and two of one name or with two arguments of one name.
fn known(reasons: Reasons, directives: []const ast.Directive, on: Location, at: *const Place) Error!void {
    for (directives, 0..) |directive, index| {
        const which = std.meta.stringToEnum(enum { skip, include, cached }, directive.name) orelse
            return reasons.refuse(error.InvalidDirective, at, "directive '{s}' is not defined in the schema", .{directive.name});
        const allowed = switch (on) {
            .query => which == .cached,
            .mutation, .subscription => false,
            .field, .fragment => which != .cached,
        };
        if (!allowed) return reasons.refuse(error.InvalidDirective, at, "directive '{s}' is not allowed on {s}", .{ directive.name, switch (on) {
            .query => "a query",
            .mutation => "a mutation",
            .subscription => "a subscription",
            .field => "a field",
            .fragment => "an inline fragment",
        } });
        for (directives[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, directive.name))
            return reasons.refuse(error.InvalidDirective, at, "the following directives are used more than once: ['{s}']", .{directive.name});
        const place = at.field(directive.name);
        const arguments = place.field("args");
        for (directive.arguments, 0..) |argument, position| for (directive.arguments[0..position]) |earlier| if (std.mem.eql(u8, earlier.name, argument.name))
            return reasons.refuse(error.InvalidDirective, &arguments.field(argument.name), "'{s}' is given more than once", .{argument.name});
    }
}

/// A variable's number or truth value that its client keeps as text, as browser
/// storage and form fields do. Hasura takes these, and an application that sends
/// one says so in no document of its own. Only the plain spelling counts.
pub fn fromText(wanted: enum { int, float, boolean }, value: ast.Value) ast.Value {
    if (value != .string) return value;
    const text = value.string;
    switch (wanted) {
        // The parser would skip a `_`.
        .int => if (std.mem.indexOfScalar(u8, text, '_') == null)
            if (std.fmt.parseInt(i64, text, 10)) |number| return .{ .int = number } else |_| {},
        .float => if (isNumber(text)) return .{ .decimal = text },
        .boolean => for ([_]bool{ true, false }) |truth| if (std.mem.eql(u8, text, if (truth) "true" else "false")) return .{ .boolean = truth },
    }
    return value;
}

pub fn fromJson(allocator: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error!ast.Value {
    return switch (value) {
        .null => .null_,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .decimal = s },
        .string => |s| .{ .string = s },
        .array => |array| blk: {
            const out = try allocator.alloc(ast.Value, array.items.len);
            for (array.items, out) |item, *slot| slot.* = try fromJson(allocator, item);
            break :blk .{ .list = out };
        },
        .object => |object| blk: {
            const out = try allocator.alloc(ast.ObjectField, object.count());
            for (object.keys(), object.values(), out) |key, item, *slot| slot.* = .{ .name = key, .value = try fromJson(allocator, item) };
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

test "a variable is declared once, defined, and there where its type has it so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, Error, []const u8 };
    for ([_]Case{
        .{ "query($a: Int!) { t(limit: $a) { id } }", "{}", error.InvalidVariableValue, "expecting a value for non-nullable variable: \"a\"" },
        .{ "query($a: Int!) { t(limit: $a) { id } }", "{\"a\": null}", error.InvalidVariableValue, "null value found for non-nullable type: \"Int!\"" },
        .{ "query($a: Int, $a: Int) { t(limit: $a) { id } }", "{}", error.DuplicateVariable, "multiple definitions for variable \"a\"" },
        .{ "{ t { id @skip(if: $a) } }", "{}", error.UndefinedVariable, "unbound variable \"a\"" },
        .{ "{ t { id } }", "[]", error.InvalidVariableValue, "the variables are not an object" },
    }) |case| {
        const document = try parser.parse(a, case[0]);
        const variables = try std.json.parseFromSliceLeaky(std.json.Value, a, case[1], .{});
        var why: refusal.Refusal = .{};
        try std.testing.expectError(case[2], expand(.{ .arena = a, .into = &why }, &document, null, variables));
        try std.testing.expectEqualStrings(case[3], why.message);
        try std.testing.expectEqualStrings("$", why.path);
    }
}

test "a directive stands where it may, once, with its one argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "query @nope { t { id } }", "$", "directive 'nope' is not defined in the schema" },
        .{ "query @skip(if: true) { t { id } }", "$", "directive 'skip' is not allowed on a query" },
        .{ "mutation @cached { t { id } }", "$", "directive 'cached' is not allowed on a mutation" },
        .{ "query @cached @cached { t { id } }", "$", "the following directives are used more than once: ['cached']" },
        .{ "{ t @cached { id } }", "$.selectionSet", "directive 'cached' is not allowed on a field" },
        .{ "{ t { ... @nope { id } } }", "$.selectionSet.t.selectionSet", "directive 'nope' is not defined in the schema" },
        .{ "{ t { id @skip(if: true) @skip(if: true) } }", "$.selectionSet.t.selectionSet", "the following directives are used more than once: ['skip']" },
        .{ "{ t { id @include } }", "$.selectionSet.t.selectionSet.include.args.if", "missing required field 'if'" },
        .{ "{ t { id @skip(if: 5) } }", "$.selectionSet.t.selectionSet.skip.args.if", "expected a boolean for type 'Boolean', but found an integer" },
        .{ "{ t { id @skip(if: true, if: true) } }", "$.selectionSet.t.selectionSet.skip.args.if", "'if' is given more than once" },
        .{ "query @cached(ttl: 1, ttl: 2) { t { id } }", "$.cached.args.ttl", "'ttl' is given more than once" },
        .{ "{ t { id @skip(if: true, x: 1) } }", "$.selectionSet.t.selectionSet.skip", "'skip' has no argument named 'x'" },
        .{ "{ t { ...F } } fragment F on t { ...G } fragment G on t { ...F }", "$.selectionSet.t.selectionSet.F.selectionSet.G.selectionSet", "the fragment definition(s) F and G form a cycle" },
        .{ "{ t { ...F } }", "$.selectionSet.t.selectionSet", "reference to undefined fragment \"F\"" },
    }) |case| {
        const document = try parser.parse(a, case[0]);
        var why: refusal.Refusal = .{};
        try std.testing.expect(std.meta.isError(expand(.{ .arena = a, .into = &why }, &document, null, null)));
        try std.testing.expectEqualStrings(case[2], why.message);
        try std.testing.expectEqualStrings(case[1], why.path);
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
    try std.testing.expectError(error.InvalidDirective, resolveOperation(a, &invalid, null, vars));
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

test "long arguments in two orders are refused, a few in any order are one field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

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
