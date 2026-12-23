//! Reads a GraphQL schema written in SDL, as a remote service's snapshot is
//! (ADR 0019), into the same `TypeSystem` the engine builds for its own.
//!
//! Descriptions and directives are read past. Extensions are
//! refused: a snapshot is the whole schema.

const std = @import("std");
const graphql_parser = @import("graphql");
const type_system = @import("types.zig");

const Lexer = graphql_parser.Lexer;
const Token = graphql_parser.Token;
const TypeSystem = type_system.TypeSystem;
const TypeDef = type_system.TypeDef;
const TypeRef = type_system.TypeRef;
const ObjectField = type_system.ObjectField;
const FieldArgument = type_system.FieldArgument;
const InputField = type_system.InputField;

pub const Error = std.mem.Allocator.Error || type_system.Error || error{InvalidSchema};

const builtins = [_][]const u8{ "Int", "Float", "String", "Boolean", "ID" };

const Reader = struct {
    arena: std.mem.Allocator,
    lexer: Lexer,
    depth: usize = 0,
    /// Set for a role's permission, which alone has presets.
    permission: bool = false,
    preset: ?FieldArgument.Preset = null,

    fn peek(self: *Reader) u8 {
        self.lexer.skipIgnored();
        return if (self.lexer.pos < self.lexer.src.len) self.lexer.src[self.lexer.pos] else 0;
    }

    fn next(self: *Reader) Error!Token {
        return self.lexer.next() catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidSchema,
        };
    }

    fn eat(self: *Reader, character: u8) bool {
        if (self.peek() != character) return false;
        self.lexer.pos += 1;
        return true;
    }

    fn expect(self: *Reader, character: u8) Error!void {
        if (!self.eat(character)) return error.InvalidSchema;
    }

    fn name(self: *Reader) Error![]const u8 {
        const token = try self.next();
        if (token.type != .name or std.mem.startsWith(u8, token.text, "__")) return error.InvalidSchema;
        return token.text;
    }

    fn string(self: *Reader) Error!void {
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
            return error.InvalidSchema;
        }
        const token = try self.next();
        if (token.type != .string) return error.InvalidSchema;
    }

    fn description(self: *Reader) Error!void {
        if (self.peek() == '"') try self.string();
    }

    /// Reads past a constant value and answers it as written.
    fn value(self: *Reader) Error![]const u8 {
        _ = self.peek();
        const start = self.lexer.pos;
        try self.skipValue();
        return self.lexer.src[start..self.lexer.pos];
    }

    fn skipValue(self: *Reader) Error!void {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 32) return error.InvalidSchema;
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
                else => return error.InvalidSchema,
            },
        }
    }

    /// Reads past directives, keeping a permission's `@preset`.
    fn directives(self: *Reader) Error!void {
        self.preset = null;
        while (self.eat('@')) {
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
                else if (!std.mem.eql(u8, argument, "static") or !std.mem.eql(u8, text, "false")) return error.InvalidSchema;
            };
            if (!preset) continue;
            if (self.preset != null) return error.InvalidSchema;
            self.preset = .{ .value = written orelse return error.InvalidSchema, .static = static };
        }
    }

    /// Directives where no preset may stand.
    fn plainDirectives(self: *Reader) Error!void {
        try self.directives();
        if (self.preset != null) return error.InvalidSchema;
    }

    fn typeRef(self: *Reader) Error!TypeRef {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 32) return error.InvalidSchema;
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

    fn defaultValue(self: *Reader) Error!?[]const u8 {
        return if (self.eat('=')) try self.value() else null;
    }

    fn arguments(self: *Reader) Error![]const FieldArgument {
        var out: std.ArrayListUnmanaged(FieldArgument) = .empty;
        if (self.eat('(')) while (!self.eat(')')) {
            try self.description();
            const argument = try self.name();
            try self.expect(':');
            const ref = try self.typeRef();
            const default = try self.defaultValue();
            try self.directives();
            const preset = self.preset;
            for (out.items) |previous| {
                if (std.mem.eql(u8, previous.name, argument)) return error.InvalidSchema;
            }
            try out.append(self.arena, .{ .name = argument, .type = ref, .default_value = default, .preset = preset });
        };
        return out.toOwnedSlice(self.arena);
    }

    /// `implements A & B`, then the fields.
    fn objectType(self: *Reader, type_name: []const u8) Error!type_system.ObjectTypeDef {
        var interfaces: std.ArrayListUnmanaged([]const u8) = .empty;
        if (self.peek() == 'i') {
            if (!std.mem.eql(u8, try self.name(), "implements")) return error.InvalidSchema;
            _ = self.eat('&');
            try interfaces.append(self.arena, try self.name());
            while (self.eat('&')) try interfaces.append(self.arena, try self.name());
        }
        try self.plainDirectives();
        try self.expect('{');
        var fields: std.ArrayListUnmanaged(ObjectField) = .empty;
        while (!self.eat('}')) {
            try self.description();
            const field = try self.name();
            const declared = try self.arguments();
            try self.expect(':');
            const ref = try self.typeRef();
            try self.plainDirectives();
            try fields.append(self.arena, .{ .name = field, .type = ref, .arguments = declared });
        }
        if (fields.items.len == 0) return error.InvalidSchema;
        return .{ .name = type_name, .fields = try fields.toOwnedSlice(self.arena), .interfaces = try interfaces.toOwnedSlice(self.arena) };
    }
};

/// The result borrows names and values from `text`.
pub fn read(arena: std.mem.Allocator, text: []const u8) Error!TypeSystem {
    return readAs(arena, text, false);
}

/// A role's permission: a schema whose field arguments may carry `@preset`.
pub fn readPermission(arena: std.mem.Allocator, text: []const u8) Error!TypeSystem {
    return readAs(arena, text, true);
}

fn readAs(arena: std.mem.Allocator, text: []const u8, permission: bool) Error!TypeSystem {
    var reader: Reader = .{ .arena = arena, .lexer = Lexer.init(arena, text), .permission = permission };
    var ts: TypeSystem = .{};
    for (builtins) |name| try ts.register(arena, name, .{ .scalar = name });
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
            if (declared_roots) return error.InvalidSchema;
            declared_roots = true;
            try reader.plainDirectives();
            try reader.expect('{');
            while (!reader.eat('}')) {
                const operation = try reader.name();
                try reader.expect(':');
                const root = try reader.name();
                if (eql(u8, operation, "query")) query = root else if (eql(u8, operation, "mutation")) mutation = root else if (eql(u8, operation, "subscription")) subscription = root else return error.InvalidSchema;
            }
        } else if (eql(u8, keyword, "directive")) {
            try reader.expect('@');
            _ = try reader.name();
            _ = try reader.arguments();
            var word = try reader.name();
            if (eql(u8, word, "repeatable")) word = try reader.name();
            if (!eql(u8, word, "on")) return error.InvalidSchema;
            _ = reader.eat('|');
            _ = try reader.name();
            while (reader.eat('|')) _ = try reader.name();
        } else {
            const name = try reader.name();
            for (builtins) |builtin| {
                if (eql(u8, name, builtin)) return error.InvalidSchema;
            }
            const definition: TypeDef = if (eql(u8, keyword, "type"))
                .{ .object = try reader.objectType(name) }
            else if (eql(u8, keyword, "interface"))
                .{ .interface = try reader.objectType(name) }
            else if (eql(u8, keyword, "scalar")) scalar: {
                try reader.plainDirectives();
                try ts.open_scalars.put(arena, name, {});
                break :scalar .{ .scalar = name };
            } else if (eql(u8, keyword, "union")) members: {
                try reader.plainDirectives();
                try reader.expect('=');
                var members: std.ArrayListUnmanaged([]const u8) = .empty;
                _ = reader.eat('|');
                try members.append(arena, try reader.name());
                while (reader.eat('|')) try members.append(arena, try reader.name());
                break :members .{ .union_ = .{ .name = name, .members = try members.toOwnedSlice(arena) } };
            } else if (eql(u8, keyword, "enum")) values: {
                try reader.plainDirectives();
                try reader.expect('{');
                var values: std.ArrayListUnmanaged([]const u8) = .empty;
                while (!reader.eat('}')) {
                    try reader.description();
                    try values.append(arena, try reader.name());
                    try reader.plainDirectives();
                }
                if (values.items.len == 0) return error.InvalidSchema;
                break :values .{ .enum_ = .{ .name = name, .values = try values.toOwnedSlice(arena) } };
            } else if (eql(u8, keyword, "input")) inputs: {
                try reader.plainDirectives();
                try reader.expect('{');
                var fields: std.ArrayListUnmanaged(InputField) = .empty;
                while (!reader.eat('}')) {
                    try reader.description();
                    const field = try reader.name();
                    try reader.expect(':');
                    const ref = try reader.typeRef();
                    const default = try reader.defaultValue();
                    try reader.directives();
                    try fields.append(arena, .{ .name = field, .type = ref, .default_value = default, .preset = reader.preset });
                }
                break :inputs .{ .input_object = .{ .name = name, .fields = try fields.toOwnedSlice(arena) } };
            } else return error.InvalidSchema;
            try ts.register(arena, name, definition);
        }
    }
    if (!declared_roots) {
        query = "Query";
        if (ts.get("Mutation") != null) mutation = "Mutation";
    }
    ts.query_type_name = query orelse return error.InvalidSchema;
    ts.mutation_type_name = mutation;
    ts.subscription_type_name = subscription;
    for ([_]?[]const u8{ query, mutation, subscription }) |root| {
        const found = ts.get(root orelse continue) orelse return error.InvalidSchema;
        if (found != .object) return error.InvalidSchema;
    }
    try check(&ts);
    return ts;
}

fn named(ref: TypeRef) []const u8 {
    return switch (ref) {
        .named => |name| name,
        .list, .non_null => |inner| named(inner.*),
    };
}

fn accepted(ts: *const TypeSystem, ref: TypeRef) Error!void {
    switch (ts.get(named(ref)) orelse return error.InvalidSchema) {
        .scalar, .enum_, .input_object => {},
        else => return error.InvalidSchema,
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

fn unique(names: []const []const u8) Error!void {
    for (names, 0..) |name, index| {
        for (names[0..index]) |previous| {
            if (std.mem.eql(u8, name, previous)) return error.InvalidSchema;
        }
    }
}

/// Every name refers to something of the kind its place needs.
fn check(ts: *const TypeSystem) Error!void {
    for (ts.types.values()) |definition| switch (definition) {
        .object, .interface => |object| {
            for (object.fields) |field| {
                if ((ts.get(named(field.type)) orelse return error.InvalidSchema) == .input_object) return error.InvalidSchema;
                for (field.arguments) |argument| try accepted(ts, argument.type);
            }
            try unique(object.interfaces);
            for (object.interfaces) |name| {
                if (std.mem.eql(u8, name, object.name)) return error.InvalidSchema;
                const interface = ts.get(name) orelse return error.InvalidSchema;
                if (interface != .interface) return error.InvalidSchema;
                for (interface.interface.fields) |promised| {
                    const given = for (object.fields) |field| {
                        if (std.mem.eql(u8, field.name, promised.name)) break field;
                    } else return error.InvalidSchema;
                    if (!answers(ts, given.type, promised.type)) return error.InvalidSchema;
                }
            }
        },
        .input_object => |input| for (input.fields) |field| try accepted(ts, field.type),
        .union_ => |union_| {
            try unique(union_.members);
            for (union_.members) |member| {
                if ((ts.get(member) orelse return error.InvalidSchema) != .object) return error.InvalidSchema;
            }
        },
        .enum_ => |enumeration| try unique(enumeration.values),
        .scalar => {},
    };
}
