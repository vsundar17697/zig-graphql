//! Reads a GraphQL schema written in SDL, as a remote service's snapshot is
//! (ADR 0019), into the same `TypeSystem` the engine builds for its own.
//!
//! Descriptions and directives are read past. Extensions are
//! refused: a snapshot is the whole schema. A refusal says which type, or
//! which line, does not hold together.

const std = @import("std");
const graphql_parser = @import("graphql");
const type_system = @import("types.zig");

const Lexer = graphql_parser.Lexer;
const Token = graphql_parser.Token;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
const TypeSystem = type_system.TypeSystem;
const TypeDef = type_system.TypeDef;
const TypeRef = type_system.TypeRef;
const ObjectField = type_system.ObjectField;
const FieldArgument = type_system.FieldArgument;
const InputField = type_system.InputField;

pub const Error = std.mem.Allocator.Error || error{InvalidSchema};

/// `Unexpected` is what stands at `mark`, which `readAs` says.
const Failure = Error || error{Unexpected};

const max_depth = 32;

const builtins = [_][]const u8{ "Int", "Float", "String", "Boolean", "ID" };

const Reader = struct {
    arena: std.mem.Allocator,
    lexer: Lexer,
    /// Where the schema is declared.
    at: *const Place,
    reasons: Reasons,
    /// Where what was last looked at starts.
    mark: usize = 0,
    depth: usize = 0,
    /// Set for a role's permission, which alone has presets.
    permission: bool = false,
    preset: ?FieldArgument.Preset = null,

    fn refuse(self: *const Reader, comptime format: []const u8, args: anytype) Error {
        return self.reasons.refuse(error.InvalidSchema, self.at, format, args);
    }

    fn peek(self: *Reader) u8 {
        self.lexer.skipIgnored();
        self.mark = self.lexer.pos;
        return if (self.lexer.pos < self.lexer.src.len) self.lexer.src[self.lexer.pos] else 0;
    }

    fn next(self: *Reader) Failure!Token {
        _ = self.peek();
        return self.lexer.next() catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unexpected,
        };
    }

    fn enter(self: *Reader) Error!void {
        if (self.depth == max_depth) return self.refuse("a type or a value nests over {d} deep", .{max_depth});
        self.depth += 1;
    }

    fn eat(self: *Reader, character: u8) bool {
        if (self.peek() != character) return false;
        self.lexer.pos += 1;
        return true;
    }

    fn expect(self: *Reader, character: u8) Failure!void {
        if (!self.eat(character)) return error.Unexpected;
    }

    fn name(self: *Reader) Failure![]const u8 {
        const token = try self.next();
        if (token.type != .name) return error.Unexpected;
        if (std.mem.startsWith(u8, token.text, "__")) return self.refuse("'{s}' starts with '__', as only the names of GraphQL itself do", .{token.text});
        return token.text;
    }

    fn string(self: *Reader) Failure!void {
        const rest = self.lexer.src[self.lexer.pos..];
        if (std.mem.startsWith(u8, rest, "\"\"\"")) {
            var at: usize = 3;
            while (std.mem.indexOfPos(u8, rest, at, "\"\"\"")) |end| {
                if (rest[end - 1] != '\\') {
                    self.lexer.pos += end + 3;
                    return;
                }
                at = end + 3;
            }
            return error.Unexpected;
        }
        const token = try self.next();
        if (token.type != .string) return error.Unexpected;
    }

    fn description(self: *Reader) Failure!void {
        if (self.peek() == '"') try self.string();
    }

    /// Reads past a constant value and answers it as written.
    fn value(self: *Reader) Failure![]const u8 {
        _ = self.peek();
        const start = self.lexer.pos;
        try self.skipValue();
        return self.lexer.src[start..self.lexer.pos];
    }

    fn skipValue(self: *Reader) Failure!void {
        try self.enter();
        defer self.depth -= 1;
        switch (self.peek()) {
            '"' => try self.string(),
            '[' => {
                self.lexer.pos += 1;
                while (!self.eat(']')) try self.skipValue();
            },
            '{' => {
                self.lexer.pos += 1;
                while (!self.eat('}')) {
                    _ = try self.name();
                    try self.expect(':');
                    try self.skipValue();
                }
            },
            else => switch ((try self.next()).type) {
                .name, .int, .float => {},
                else => return error.Unexpected,
            },
        }
    }

    /// Reads past directives, keeping a permission's `@preset`, which stands
    /// only where a value is sent.
    fn directives(self: *Reader, sent: bool) Failure!void {
        self.preset = null;
        while (self.eat('@')) {
            const mark = self.mark;
            const named_preset = std.mem.eql(u8, try self.name(), "preset");
            const preset = self.permission and named_preset;
            var written: ?[]const u8 = null;
            var static = false;
            if (self.eat('(')) while (!self.eat(')')) {
                const argument = try self.name();
                try self.expect(':');
                const text = try self.value();
                if (!preset) continue;
                if (std.mem.eql(u8, argument, "value") and written == null) written = text else if (std.mem.eql(u8, argument, "static") and std.mem.eql(u8, text, "true"))
                    static = true
                else if (!std.mem.eql(u8, argument, "static") or !std.mem.eql(u8, text, "false"))
                    return self.refuse("@preset takes one 'value', and 'static', which is true or false: not '{s}: {s}'", .{ argument, text });
            };
            if (!preset) continue;
            const where = "@preset {s} {f}";
            if (!sent) return self.refuse(where, .{ "belongs to an argument or a field of an input, and stands elsewhere", self.lexer.position(mark) });
            if (self.preset != null) return self.refuse(where, .{ "stands twice in one place", self.lexer.position(mark) });
            self.preset = .{ .value = written orelse return self.refuse(where, .{ "has no 'value'", self.lexer.position(mark) }), .static = static };
        }
    }

    fn typeRef(self: *Reader) Failure!TypeRef {
        try self.enter();
        defer self.depth -= 1;
        var ref: TypeRef = undefined;
        if (self.eat('[')) {
            const inner = try self.arena.create(TypeRef);
            inner.* = try self.typeRef();
            try self.expect(']');
            ref = .{ .list = inner };
        } else ref = .{ .named = try self.name() };
        if (self.eat('!')) {
            const inner = try self.arena.create(TypeRef);
            inner.* = ref;
            ref = .{ .non_null = inner };
        }
        return ref;
    }

    fn defaultValue(self: *Reader) Failure!?[]const u8 {
        return if (self.eat('=')) try self.value() else null;
    }

    fn arguments(self: *Reader) Failure![]const FieldArgument {
        var out: std.ArrayListUnmanaged(FieldArgument) = .empty;
        if (self.eat('(')) while (!self.eat(')')) {
            try self.description();
            const argument = try self.name();
            for (out.items) |previous| if (std.mem.eql(u8, previous.name, argument))
                return self.refuse("the argument '{s}' is declared twice, {f}", .{ argument, self.lexer.position(self.mark) });
            try self.expect(':');
            const ref = try self.typeRef();
            const default = try self.defaultValue();
            try self.directives(true);
            const preset = self.preset;
            try out.append(self.arena, .{ .name = argument, .type = ref, .default_value = default, .preset = preset });
        };
        return out.toOwnedSlice(self.arena);
    }

    /// `implements A & B`, then the fields.
    fn objectType(self: *Reader, type_name: []const u8) Failure!type_system.ObjectTypeDef {
        var interfaces: std.ArrayListUnmanaged([]const u8) = .empty;
        if (self.peek() == 'i') {
            if (!std.mem.eql(u8, try self.name(), "implements")) return error.Unexpected;
            _ = self.eat('&');
            try interfaces.append(self.arena, try self.name());
            while (self.eat('&')) try interfaces.append(self.arena, try self.name());
        }
        try self.directives(false);
        try self.expect('{');
        var fields: std.ArrayListUnmanaged(ObjectField) = .empty;
        while (!self.eat('}')) {
            try self.description();
            const field = try self.name();
            const declared = try self.arguments();
            try self.expect(':');
            const ref = try self.typeRef();
            try self.directives(false);
            try fields.append(self.arena, .{ .name = field, .type = ref, .arguments = declared });
        }
        if (fields.items.len == 0) return self.refuse("'{s}' has no field", .{type_name});
        return .{ .name = type_name, .fields = try fields.toOwnedSlice(self.arena), .interfaces = try interfaces.toOwnedSlice(self.arena) };
    }
};

/// The schema `text`, which is declared at `at`. The result borrows names and
/// values from it.
pub fn read(arena: std.mem.Allocator, text: []const u8, at: *const Place, reasons: Reasons) Error!TypeSystem {
    return readAs(arena, text, false, at, reasons);
}

/// A role's permission: a schema whose field arguments may carry `@preset`.
pub fn readPermission(arena: std.mem.Allocator, text: []const u8, at: *const Place, reasons: Reasons) Error!TypeSystem {
    return readAs(arena, text, true, at, reasons);
}

fn readAs(arena: std.mem.Allocator, text: []const u8, permission: bool, at: *const Place, reasons: Reasons) Error!TypeSystem {
    var reader: Reader = .{ .arena = arena, .lexer = Lexer.init(arena, text), .permission = permission, .at = at, .reasons = reasons };
    return readAll(&reader) catch |err| switch (err) {
        error.Unexpected => {
            const rest = text[reader.mark..];
            const names = for (rest, 0..) |byte, index| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '_') break index;
            } else rest.len;
            const where = reader.lexer.position(reader.mark);
            if (rest.len == 0) return reader.refuse("unexpected end {f}", .{where});
            const letter = @min(rest.len, std.unicode.utf8ByteSequenceLength(rest[0]) catch 1);
            return reader.refuse("unexpected '{s}' {f}", .{ rest[0..@max(names, letter)], where });
        },
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSchema => error.InvalidSchema,
    };
}

fn readAll(reader: *Reader) Failure!TypeSystem {
    const arena = reader.arena;
    var ts: TypeSystem = .{};
    for (builtins) |name| try ts.types.put(arena, name, .{ .scalar = .of(name) });
    var query: ?[]const u8 = null;
    var mutation: ?[]const u8 = null;
    var subscription: ?[]const u8 = null;
    var declared_roots = false;
    while (true) {
        try reader.description();
        if (reader.peek() == 0) break;
        const keyword = try reader.name();
        const eql = std.mem.eql;
        if (eql(u8, keyword, "schema")) {
            if (declared_roots) return reader.refuse("'schema' stands twice", .{});
            declared_roots = true;
            try reader.directives(false);
            try reader.expect('{');
            while (!reader.eat('}')) {
                const operation = try reader.name();
                const root = if (eql(u8, operation, "query")) &query else if (eql(u8, operation, "mutation")) &mutation else if (eql(u8, operation, "subscription")) &subscription else return error.Unexpected;
                try reader.expect(':');
                root.* = try reader.name();
            }
        } else if (eql(u8, keyword, "directive")) {
            try reader.expect('@');
            _ = try reader.name();
            _ = try reader.arguments();
            var word = try reader.name();
            if (eql(u8, word, "repeatable")) word = try reader.name();
            if (!eql(u8, word, "on")) return error.Unexpected;
            _ = reader.eat('|');
            _ = try reader.name();
            while (reader.eat('|')) _ = try reader.name();
        } else {
            const Kind = enum { type, interface, scalar, @"union", @"enum", input };
            const kind = std.meta.stringToEnum(Kind, keyword) orelse return error.Unexpected;
            const name = try reader.name();
            for (builtins) |builtin| {
                if (eql(u8, name, builtin)) return reader.refuse("'{s}' is a type of GraphQL itself, and is not declared", .{name});
            }
            const definition: TypeDef = switch (kind) {
                .type => .{ .object = try reader.objectType(name) },
                .interface => .{ .interface = try reader.objectType(name) },
                .scalar => scalar: {
                    try reader.directives(false);
                    break :scalar .{ .scalar = .any };
                },
                .@"union" => members: {
                    try reader.directives(false);
                    try reader.expect('=');
                    var members: std.ArrayListUnmanaged([]const u8) = .empty;
                    _ = reader.eat('|');
                    try members.append(arena, try reader.name());
                    while (reader.eat('|')) try members.append(arena, try reader.name());
                    break :members .{ .union_ = .{ .name = name, .members = try members.toOwnedSlice(arena) } };
                },
                .@"enum" => values: {
                    try reader.directives(false);
                    try reader.expect('{');
                    var values: std.ArrayListUnmanaged([]const u8) = .empty;
                    while (!reader.eat('}')) {
                        try reader.description();
                        try values.append(arena, try reader.name());
                        try reader.directives(false);
                    }
                    if (values.items.len == 0) return reader.refuse("'{s}' has no value", .{name});
                    break :values .{ .enum_ = .{ .name = name, .values = try values.toOwnedSlice(arena) } };
                },
                .input => inputs: {
                    try reader.directives(false);
                    try reader.expect('{');
                    var fields: std.ArrayListUnmanaged(InputField) = .empty;
                    while (!reader.eat('}')) {
                        try reader.description();
                        const field = try reader.name();
                        try reader.expect(':');
                        const ref = try reader.typeRef();
                        const default = try reader.defaultValue();
                        try reader.directives(true);
                        try fields.append(arena, .{ .name = field, .type = ref, .default_value = default, .preset = reader.preset });
                    }
                    break :inputs .{ .input_object = .{ .name = name, .fields = try fields.toOwnedSlice(arena) } };
                },
            };
            ts.register(arena, name, definition) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.DuplicateGraphQLTypeName => reader.refuse("'{s}' is declared twice", .{name}),
                error.DuplicateGraphQLFieldName => reader.refuse("'{s}' has two fields '{s}'", .{ name, ts.refused.field }),
            };
        }
    }
    if (!declared_roots) {
        if (ts.get("Query") == null) return reader.refuse("there is no type 'Query', and no 'schema' that names another", .{});
        query = "Query";
        if (ts.get("Mutation") != null) mutation = "Mutation";
    }
    ts.query_type_name = query orelse return reader.refuse("'schema' names no type for 'query'", .{});
    ts.mutation_type_name = mutation;
    ts.subscription_type_name = subscription;
    for ([_]?[]const u8{ query, mutation, subscription }) |given| {
        const root = given orelse continue;
        const found = ts.get(root) orelse return reader.refuse("'schema' names '{s}', which is not declared", .{root});
        if (found != .object) return reader.refuse("operations start at '{s}', which is not declared as a 'type'", .{root});
    }
    try check(reader, &ts);
    return ts;
}

/// The argument or field `member` of `holder` is of a type that can be sent.
fn accepted(reader: *const Reader, ts: *const TypeSystem, holder: []const u8, member: []const u8, ref: TypeRef) Error!void {
    const name = ref.innermost();
    switch (ts.get(name) orelse return reader.refuse("'{s}' in '{s}' is of the type '{s}', which is not declared", .{ member, holder, name })) {
        .scalar, .enum_, .input_object => {},
        else => return reader.refuse("'{s}' in '{s}' is of the type '{s}', which is answered and not sent", .{ member, holder, name }),
    }
}

/// Whether `ref` answers everything `of` promises.
fn answers(ts: *const TypeSystem, ref: TypeRef, of: TypeRef) bool {
    return switch (of) {
        .non_null => |inner| ref == .non_null and answers(ts, ref.non_null.*, inner.*),
        .list => |inner| switch (ref) {
            .non_null => |deeper| answers(ts, deeper.*, of),
            .list => |deeper| answers(ts, deeper.*, inner.*),
            .named => false,
        },
        .named => |name| switch (ref) {
            .non_null => |deeper| answers(ts, deeper.*, of),
            .list => false,
            .named => |mine| ts.includes(name, mine) or implementsName(ts, mine, name),
        },
    };
}

fn implementsName(ts: *const TypeSystem, type_name: []const u8, interface: []const u8) bool {
    const definition = ts.get(type_name) orelse return false;
    if (definition != .interface) return false;
    for (definition.interface.interfaces) |name| {
        if (std.mem.eql(u8, name, interface)) return true;
    }
    return false;
}

fn unique(reader: *const Reader, holder: []const u8, names: []const []const u8) Error!void {
    for (names, 0..) |name, index| {
        for (names[0..index]) |previous| {
            if (std.mem.eql(u8, name, previous)) return reader.refuse("'{s}' lists '{s}' twice", .{ holder, name });
        }
    }
}

/// Every name refers to something of the kind its place needs.
fn check(reader: *const Reader, ts: *const TypeSystem) Error!void {
    for (ts.types.keys(), ts.types.values()) |holder, definition| switch (definition) {
        .object, .interface => |object| {
            for (object.fields) |field| {
                const answered = field.type.innermost();
                const found = ts.get(answered) orelse
                    return reader.refuse("'{s}.{s}' is of the type '{s}', which is not declared", .{ holder, field.name, answered });
                if (found == .input_object)
                    return reader.refuse("'{s}.{s}' is of the type '{s}', which is sent and not answered", .{ holder, field.name, answered });
                for (field.arguments) |argument| try accepted(reader, ts, field.name, argument.name, argument.type);
            }
            try unique(reader, holder, object.interfaces);
            for (object.interfaces) |name| {
                const interface = ts.get(name) orelse return reader.refuse("'{s}' implements '{s}', which is not declared", .{ holder, name });
                if (interface != .interface or std.mem.eql(u8, name, holder))
                    return reader.refuse("'{s}' implements '{s}', which is no other interface", .{ holder, name });
                for (interface.interface.fields) |promised| {
                    const given = for (object.fields) |field| {
                        if (std.mem.eql(u8, field.name, promised.name)) break field;
                    } else return reader.refuse("'{s}' implements '{s}' and has no field '{s}'", .{ holder, name, promised.name });
                    if (!answers(ts, given.type, promised.type))
                        return reader.refuse("'{s}.{s}' is '{f}', and '{f}' in '{s}', which it implements", .{ holder, promised.name, given.type, promised.type, name });
                }
            }
        },
        .input_object => |input| for (input.fields) |field| try accepted(reader, ts, holder, field.name, field.type),
        .union_ => |union_| {
            try unique(reader, holder, union_.members);
            for (union_.members) |member| {
                const found = ts.get(member) orelse return reader.refuse("'{s}' lists '{s}', which is not declared", .{ holder, member });
                if (found != .object) return reader.refuse("'{s}' lists '{s}', which is not declared as a 'type'", .{ holder, member });
            }
        },
        .enum_ => |enumeration| try unique(reader, holder, enumeration.values),
        .scalar => {},
    };
}
