//! Permission rules: from their JSON to conditions on the rows of a table, once,
//! when a project is loaded. A rule may name every column and relationship the
//! table has, also those that its role or GraphQL cannot. What compares a column,
//! and with what, `schema.operand` says, as it does of a query's filter. What only
//! the caller's session knows is put in at each request, by `executor.Claims`.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");

const Expression = ndc_ir.Expression;
const Field = schema.ObjectField;
const Place = graphql_parser.Place;
const Value = std.json.Value;
const SessionValue = ndc_ir.SessionValue;

pub const Error = std.mem.Allocator.Error || error{InvalidGrant};

const max_depth = 32;

pub const Compiler = struct {
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    reasons: graphql_parser.Reasons,
    /// Gathers the session variables that rules read. The tenant's is not one of
    /// them: no caller goes without it.
    claims: *std.StringHashMapUnmanaged(void),

    /// One of the rules of a grant, by its name there. It may be left out.
    pub const Part = struct { []const u8, ?Value };

    /// What a place in a rule speaks of.
    const Here = struct {
        table: []const u8,
        /// The rule's own table, which `$` stands for, and how many tables further out.
        own: []const u8,
        out: usize = 0,
        depth: usize = 0,

        fn beneath(self: Here) Here {
            var out = self;
            out.depth += 1;
            return out;
        }

        fn inside(self: Here, table: []const u8) Here {
            return .{ .table = table, .own = self.own, .out = self.out + 1, .depth = self.depth + 1 };
        }
    };

    /// The rows of `table` that satisfy every one of `parts`, of the caller's tenant
    /// only. Null is every row.
    pub fn rows(self: Compiler, table: []const u8, parts: []const Part, at: *const Place) Error!?Expression {
        return ndc_ir.ruled(self.arena, try self.tenant(table), try self.conditions(table, parts, at));
    }

    /// What `parts` say of a row, whoever's it is. Null is nothing.
    pub fn conditions(self: Compiler, table: []const u8, parts: []const Part, at: *const Place) Error!?Expression {
        var terms: std.ArrayListUnmanaged(Expression) = .empty;
        for (parts) |part| {
            const term = try self.rule(table, part[1] orelse continue, &at.field(part[0]));
            if (!isEmpty(term)) try terms.append(self.arena, term);
        }
        return switch (terms.items.len) {
            0 => null,
            1 => terms.items[0],
            else => .{ .and_ = terms.items },
        };
    }

    /// What `given` says of a row of `table`.
    pub fn rule(self: Compiler, table: []const u8, given: Value, at: *const Place) Error!Expression {
        return self.condition(.{ .table = table, .own = table }, given, at);
    }

    /// The rows of the caller's tenant, where tenants share the table.
    pub fn tenant(self: Compiler, table: []const u8) Error!?Expression {
        const column = self.model.collections.get(table).?.tenant orelse return null;
        return .{ .binary_op = .{
            .column = .{ .name = column },
            .operator = .eq,
            .value = .{ .session = .{ .variable = .{ .name = schema.tenant_claim, .scalar = self.fieldOf(table, column).?.scalar_type } } },
        } };
    }

    /// The rows of another table that a rule looks for there. It sees no other
    /// tenant's.
    fn within(self: Compiler, here: Here, given: Value, at: *const Place) Error!?*Expression {
        const asked = try self.condition(here, given, at);
        const found = try ndc_ir.ruled(self.arena, try self.tenant(here.table), if (isEmpty(asked)) null else asked);
        return try self.boxed(found orelse return null);
    }

    fn condition(self: Compiler, here: Here, given: Value, at: *const Place) Error!Expression {
        if (given != .object) return self.refuse(at, "expected an object of conditions, but found {s}", .{kind(given)});
        if (here.depth == max_depth) return self.refuse(at, "the rule is more than {d} levels deep", .{max_depth});
        const terms = try self.arena.alloc(Expression, given.object.count());
        for (given.object.keys(), given.object.values(), terms) |name, value, *term| {
            const place = at.field(name);
            term.* = if (std.mem.eql(u8, name, "_and"))
                .{ .and_ = try self.each(here, value, &place) }
            else if (std.mem.eql(u8, name, "_or"))
                .{ .or_ = try self.each(here, value, &place) }
            else if (std.mem.eql(u8, name, "_not"))
                .{ .not_ = try self.boxed(try self.condition(here.beneath(), value, &place)) }
            else if (std.mem.eql(u8, name, "_exists"))
                try self.exists(here, value, &place)
            else if (self.fieldOf(here.table, name)) |field|
                try self.comparisons(here, .{ .name = name }, field, value, &place)
            else if (self.related(here.table, name)) |target|
                .{ .exists = .{
                    .in_collection = .{ .related = .{ .relationship = name } },
                    .predicate = try self.within(here.inside(target), value, &place),
                } }
            else
                return self.refuse(&place, "'{s}' is no column or relationship of '{s}'", .{ name, here.table });
        }
        return if (terms.len == 1) terms[0] else .{ .and_ = terms };
    }

    fn each(self: Compiler, here: Here, list: Value, at: *const Place) Error![]Expression {
        if (list != .array) return self.refuse(at, "expected a list of conditions, but found {s}", .{kind(list)});
        const out = try self.arena.alloc(Expression, list.array.items.len);
        for (list.array.items, out, 0..) |given, *term, index| term.* = try self.condition(here.beneath(), given, &at.item(index));
        return out;
    }

    /// A row of any table, whether or not the role can read that one.
    fn exists(self: Compiler, here: Here, value: Value, at: *const Place) Error!Expression {
        const table = if (value == .object) value.object.get("_table") else null;
        const where = if (value == .object) value.object.get("_where") else null;
        if (table == null or table.? != .string or where == null or value.object.count() != 2)
            return self.refuse(at, "expected an object of '_table' and '_where'", .{});
        const name = table.?.string;
        if (!self.model.collections.contains(name)) return self.refuse(&at.field("_table"), "'{s}' is no tracked table", .{name});
        return .{ .exists = .{
            .in_collection = .{ .unrelated = .{ .collection = name } },
            .predicate = try self.within(here.inside(name), where.?, &at.field("_where")),
        } };
    }

    fn fieldOf(self: Compiler, table: []const u8, name: []const u8) ?Field {
        return self.model.object_types.get(self.model.collections.get(table).?.object_type).?.fields.get(name);
    }

    fn related(self: Compiler, table: []const u8, name: []const u8) ?[]const u8 {
        const relationships = self.model.relationships.get(table) orelse return null;
        const found = relationships.get(name) orelse return null;
        return if (found.column_mapping.count() == 0) null else found.target_collection;
    }

    fn comparisons(self: Compiler, here: Here, target: ndc_ir.ComparisonTarget, field: Field, given: Value, at: *const Place) Error!Expression {
        if (given != .object or given.object.count() == 0)
            return self.refuse(at, "expected an object of operators, such as {{\"_eq\": …}}, but found {s}", .{kind(given)});
        const terms = try self.arena.alloc(Expression, given.object.count());
        for (given.object.keys(), given.object.values(), terms) |name, value, *term|
            term.* = try self.comparison(here, target, field, name, value, &at.field(name));
        return if (terms.len == 1) terms[0] else .{ .and_ = terms };
    }

    fn comparison(self: Compiler, here: Here, target: ndc_ir.ComparisonTarget, field: Field, name: []const u8, given: Value, at: *const Place) Error!Expression {
        if (std.mem.eql(u8, name, "_is_null")) {
            if (given != .bool) return self.refuse(at, "expected true or false, but found {s}", .{kind(given)});
            const missing: Expression = .{ .unary_op = .{ .column = target, .operator = .is_null } };
            return if (given.bool) missing else .{ .not_ = try self.boxed(missing) };
        }
        if (std.mem.eql(u8, name, "_cast") and target.cast_to.len == 0) return self.casts(here, target.name, field, given, at);
        if (columnOperator(name)) |operator| if (schema.operand(field, operator) != null)
            return .{ .binary_op = .{ .column = target, .operator = operator, .value = .{ .column = try self.another(here, field, given, at) } } };
        if (ndc_ir.binaryOperatorFromName(name)) |operator| if (schema.operand(field, operator)) |operand|
            return .{ .binary_op = .{ .column = target, .operator = operator, .value = try self.compared(operand, given, at) } };
        return self.refuse(at, "'{s}' does not compare {f}", .{ name, typed(field) });
    }

    /// The column that one of type `field` is compared with, written as in v2: its
    /// name for one of the same row, and `["$", name]` for one of the rule's own.
    fn another(self: Compiler, here: Here, field: Field, given: Value, at: *const Place) Error!ndc_ir.OtherColumn {
        const single = [_]Value{given};
        const path = if (given == .array) given.array.items else &single;
        const own = path.len == 2 and path[0] == .string and std.mem.eql(u8, path[0].string, "$");
        if ((path.len != 1 and !own) or path[path.len - 1] != .string)
            return self.refuse(at, "expected the name of a column, or [\"$\", name] for one of the rule's own table", .{});
        const name = path[path.len - 1].string;
        const table = if (own) here.own else here.table;
        const other = self.fieldOf(table, name) orelse return self.refuse(at, "'{s}' is no column of '{s}'", .{ name, table });
        if (!std.mem.eql(u8, other.scalar_type, field.scalar_type) or other.array != field.array)
            return self.refuse(at, "'{s}' is {f}, and only {f} is compared with {f}", .{ name, typed(other), typed(field), typed(field) });
        return .{ .name = name, .out = if (own) here.out else 0 };
    }

    fn casts(self: Compiler, here: Here, name: []const u8, field: Field, given: Value, at: *const Place) Error!Expression {
        if (given != .object or given.object.count() == 0) return self.refuse(at, "expected an object of the types to read it as, but found {s}", .{kind(given)});
        const terms = try self.arena.alloc(Expression, given.object.count());
        for (given.object.keys(), given.object.values(), terms) |scalar, value, *term| {
            const place = at.field(scalar);
            const read = schema.castTo(field, scalar) orelse return self.refuse(&place, "{f} is not read as '{s}'", .{ typed(field), scalar });
            term.* = try self.comparisons(here, .{ .name = name, .cast_to = scalar }, read, value, &place);
        }
        return if (terms.len == 1) terms[0] else .{ .and_ = terms };
    }

    /// What an operator compares with, checked to be that.
    pub fn compared(self: Compiler, operand: schema.Operand, given: Value, at: *const Place) Error!ndc_ir.ComparisonValue {
        const value: SessionValue = switch (operand) {
            .value => |field| try self.checked(field, given, at),
            .any_of => |field| if (try self.sessionName(given, at)) |name| list: {
                if (field.array or schema.isGeoScalar(field.scalar_type)) return self.refuse(at, "a session variable cannot hold a list of these, name one for each", .{});
                break :list .{ .variable = .{ .name = name, .scalar = field.scalar_type, .list = true } };
            } else try self.checkedList(field, given, at),
            .within => |field| try self.distance(field, given, at),
        };
        return if (value == .fixed) .{ .scalar = given } else .{ .session = value };
    }

    fn checked(self: Compiler, field: Field, given: Value, at: *const Place) Error!SessionValue {
        if (try self.sessionName(given, at)) |name| return .{ .variable = .{ .name = name, .scalar = field.scalar_type, .list = field.array } };
        if (given == .null) return self.refuse(at, "nothing compares with null, use '_is_null'", .{});
        if (field.array and given == .array) return self.checkedList(.{ .scalar_type = field.scalar_type, .nullable = true }, given, at);
        if (!schema.takes(field, given)) return self.refuse(at, "expected {f}, but found {s}", .{ typed(field), kind(given) });
        if (given == .string and !field.array and !legible(self.model, field.scalar_type, given.string))
            return self.refuse(at, "this text is no {f}", .{typed(field)});
        if (schema.isJsonScalar(field.scalar_type)) try self.plain(given, at);
        return .{ .fixed = given };
    }

    fn checkedList(self: Compiler, field: Field, given: Value, at: *const Place) Error!SessionValue {
        if (given != .array) return self.refuse(at, "expected a list, but found {s}", .{kind(given)});
        const items = try self.arena.alloc(SessionValue, given.array.items.len);
        var fixed = true;
        for (given.array.items, items, 0..) |item, *out, index| {
            out.* = try self.checked(field, item, &at.item(index));
            fixed = fixed and out.* == .fixed;
        }
        return if (fixed) .{ .fixed = given } else .{ .list = items };
    }

    fn distance(self: Compiler, field: Field, given: Value, at: *const Place) Error!SessionValue {
        const number: Field = .{ .scalar_type = "Float", .nullable = false };
        const boolean: Field = .{ .scalar_type = "Boolean", .nullable = false };
        if (given != .object) return self.refuse(at, "expected an object of 'distance' and 'from', but found {s}", .{kind(given)});
        for ([_][]const u8{ "distance", "from" }) |name| if (!given.object.contains(name)) return self.refuse(at, "'{s}' is missing", .{name});
        const parts = try self.arena.alloc(SessionValue.Member, given.object.count());
        var fixed = true;
        for (given.object.keys(), given.object.values(), parts) |name, part, *out| {
            const takes = if (std.mem.eql(u8, name, "distance"))
                number
            else if (std.mem.eql(u8, name, "from"))
                field
            else if (std.mem.eql(u8, name, "use_spheroid") and std.mem.eql(u8, field.scalar_type, "geography"))
                boolean
            else
                return self.refuse(at, "there is no '{s}' here", .{name});
            out.* = .{ .name = name, .value = try self.checked(takes, part, &at.field(name)) };
            fixed = fixed and out.value == .fixed;
        }
        return if (fixed) .{ .fixed = given } else .{ .object = parts };
    }

    /// The session variable that `given` is, which is then one that rules read.
    fn sessionName(self: Compiler, given: Value, at: *const Place) Error!?[]const u8 {
        if (given != .object or given.object.count() != 1) return null;
        const name = given.object.get("session") orelse return null;
        if (name != .string) return null;
        if (!schema.metadata.validSessionClaimName(name.string))
            return self.refuse(at, "'{s}' is no session variable: one starts with 'x-hasura-', and is not the role", .{name.string});
        try self.claims.put(self.arena, name.string, {});
        return name.string;
    }

    /// Refuses JSON with what looks like a session variable inside, which would be
    /// taken as it is written.
    fn plain(self: Compiler, given: Value, at: *const Place) Error!void {
        if (named(given) != null) return self.refuse(at, "a session variable stands for a whole value, not for a part of a JSON one", .{});
        switch (given) {
            .array => |items| for (items.items, 0..) |item, index| try self.plain(item, &at.item(index)),
            .object => |object| for (object.keys(), object.values()) |name, item| try self.plain(item, &at.field(name)),
            else => {},
        }
    }

    pub fn refuse(self: Compiler, at: *const Place, comptime format: []const u8, args: anytype) Error {
        return self.reasons.refuse(error.InvalidGrant, at, format, args);
    }

    fn boxed(self: Compiler, expression: Expression) Error!*Expression {
        const child = try self.arena.create(Expression);
        child.* = expression;
        return child;
    }
};

/// `_ceq` for `_eq`, and so on: v2's operators that compare a column with another.
pub fn columnOperator(name: []const u8) ?ndc_ir.BinaryOperator {
    if (!std.mem.startsWith(u8, name, "_c")) return null;
    const operator = std.meta.stringToEnum(ndc_ir.BinaryOperator, name[2..]) orelse return null;
    return switch (operator) {
        .eq, .neq, .gt, .gte, .lt, .lte => operator,
        else => null,
    };
}

/// Whether every row satisfies it, for want of conditions.
fn isEmpty(given: Expression) bool {
    return given == .and_ and given.and_.len == 0;
}

/// The session variable `name`, as a rule writes it.
pub fn variable(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!Value {
    return member(arena, "session", .{ .string = name });
}

/// The session variable that `given` is written as.
pub fn named(given: Value) ?[]const u8 {
    if (given != .object or given.object.count() != 1) return null;
    const name = given.object.get("session") orelse return null;
    return if (name == .string and std.mem.startsWith(u8, name.string, "x-hasura-")) name.string else null;
}

/// `{name: value}`.
pub fn member(arena: std.mem.Allocator, name: []const u8, value: Value) std.mem.Allocator.Error!Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, name, value);
    return .{ .object = object };
}

/// PostgreSQL reads the text of every type. Where it plainly could not, the rule is
/// refused when it is loaded, not at each request.
fn legible(model: *const schema.SchemaModel, scalar: []const u8, given: []const u8) bool {
    const text = std.mem.trim(u8, given, &std.ascii.whitespace);
    if (schema.isIntegerScalar(scalar)) {
        const number = std.fmt.parseInt(i64, text, 0) catch return false;
        return schema.takes(.{ .scalar_type = scalar, .nullable = false }, .{ .integer = number });
    }
    if (schema.isFloatScalar(scalar) or std.mem.eql(u8, scalar, "numeric")) return if (std.fmt.parseFloat(f64, text)) |_| true else |_| false;
    if (std.mem.eql(u8, scalar, "Boolean")) {
        for ([_][]const u8{ "true", "false", "yes", "no", "on", "off", "1", "0" }) |word|
            if (text.len != 0 and std.ascii.startsWithIgnoreCase(word, text)) return true;
        return false;
    }
    if (std.mem.eql(u8, scalar, "uuid")) {
        var digits: usize = 0;
        for (text) |byte| if (std.ascii.isHex(byte)) {
            digits += 1;
        } else if (std.mem.indexOfScalar(u8, "{-}", byte) == null) return false;
        return digits == 32;
    }
    const labels = model.enum_types.get(scalar) orelse return true;
    for (labels) |label| if (std.mem.eql(u8, label, given)) return true;
    return false;
}

fn typed(field: Field) struct {
    field: Field,

    pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}{s}", .{ self.field.scalar_type, if (self.field.array) "[]" else "" });
    }
} {
    return .{ .field = field };
}

pub fn kind(value: Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "a boolean",
        .integer, .float, .number_string => "a number",
        .string => "a string",
        .array => "a list",
        .object => "an object",
    };
}
