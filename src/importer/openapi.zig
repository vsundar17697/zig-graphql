//! Actions from an OpenAPI 3 document: each operation becomes a declared action
//! and the types it needs. No role is granted, and no credential is written.
//! What cannot be said as an action is reported, never approximated.

const std = @import("std");
const schema = @import("schema");
const engine = @import("engine");
const yaml = @import("yaml.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ActionType = schema.metadata.ActionType;
const Action = schema.metadata.Action;

pub const Note = struct { operation: []const u8, note: []const u8 };

pub const Result = struct {
    action_types: []const ActionType,
    actions: []const Action,
    /// What a generated action does differently, or still needs.
    notes: []const Note,
    /// Operations asked for, or found, that made no action.
    skipped: []const Note,
    /// Names asked for that the document does not have.
    missing: []const []const u8,
};

pub const Error = Allocator.Error || error{ InvalidDocument, InsecureBaseUrl };

/// Ends one operation, saying why.
const Refused = Allocator.Error || error{Refused};

const methods = [_]struct { []const u8, std.http.Method }{
    .{ "get", .GET }, .{ "post", .POST }, .{ "put", .PUT }, .{ "patch", .PATCH }, .{ "delete", .DELETE },
};

const Position = enum { input, output };

fn object(value: ?Value) ?std.json.ObjectMap {
    const present = value orelse return null;
    return if (present == .object) present.object else null;
}

fn text(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn truthy(value: ?Value) bool {
    const present = value orelse return false;
    return present == .bool and present.bool;
}

fn isName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0]) or std.mem.startsWith(u8, name, "__")) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

/// `written` as a GraphQL name.
fn sanitized(arena: Allocator, written: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (written) |byte| {
        const kept: u8 = if (std.ascii.isAlphanumeric(byte)) byte else '_';
        if (kept == '_' and (out.items.len == 0 or out.items[out.items.len - 1] == '_')) continue;
        try out.append(arena, kept);
    }
    while (out.items.len != 0 and out.items[out.items.len - 1] == '_') _ = out.pop();
    if (out.items.len == 0 or std.ascii.isDigit(out.items[0])) try out.insertSlice(arena, 0, "x_");
    return out.items;
}

fn capitalized(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, name);
    if (out.len != 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// A written type, and whether the value may also be null.
const Typed = struct {
    name: []const u8,
    nullable: bool = false,

    fn written(self: Typed, arena: Allocator, required: bool) Allocator.Error![]const u8 {
        return if (required and !self.nullable) std.fmt.allocPrint(arena, "{s}!", .{self.name}) else self.name;
    }
};

const Generator = struct {
    arena: Allocator,
    root: std.json.ObjectMap,
    types: std.ArrayListUnmanaged(ActionType) = .empty,
    /// The schema and position each type name was made from.
    made: std.StringHashMapUnmanaged([]const u8) = .empty,
    notes: std.ArrayListUnmanaged(Note) = .empty,
    operation: []const u8 = "",
    reason: []const u8 = "",

    fn refuse(self: *Generator, comptime format: []const u8, arguments: anytype) Refused {
        self.reason = try std.fmt.allocPrint(self.arena, format, arguments);
        return error.Refused;
    }

    fn note(self: *Generator, comptime format: []const u8, arguments: anytype) Allocator.Error!void {
        try self.notes.append(self.arena, .{ .operation = self.operation, .note = try std.fmt.allocPrint(self.arena, format, arguments) });
    }

    /// What a local `$ref` names, with the last part of the reference.
    fn follow(self: *Generator, value: Value) Refused!struct { value: Value, name: ?[]const u8 } {
        var at = value;
        var name: ?[]const u8 = null;
        for (0..16) |_| {
            const reference = text((object(at) orelse break).get("$ref")) orelse return .{ .value = at, .name = name };
            if (!std.mem.startsWith(u8, reference, "#/")) return self.refuse("the reference {s} is outside the document", .{reference});
            var found: Value = .{ .object = self.root };
            var parts = std.mem.splitScalar(u8, reference[2..], '/');
            while (parts.next()) |part| {
                found = (object(found) orelse return self.refuse("the reference {s} leads nowhere", .{reference})).get(part) orelse
                    return self.refuse("the reference {s} leads nowhere", .{reference});
                name = part;
            }
            at = found;
        }
        return .{ .value = at, .name = name };
    }

    fn scalar(self: *Generator, name: []const u8) Refused!Typed {
        const found = try self.made.getOrPut(self.arena, name);
        if (!found.found_existing) {
            found.value_ptr.* = "";
            try self.types.append(self.arena, .{ .name = name, .kind = .scalar });
        } else if (found.value_ptr.len != 0) return self.refuse("the document has a type named {s}", .{name});
        return .{ .name = name };
    }

    /// A name for the type `key` describes: `wanted`, or one numbered after it.
    /// True where it is new.
    fn claim(self: *Generator, wanted: []const u8, key: []const u8) Refused!struct { name: []const u8, new: bool } {
        var name = wanted;
        for (2..100) |number| {
            for ([_][]const u8{ "Int", "Float", "String", "Boolean", "ID", "JSON", "Int64" }) |reserved| {
                if (std.mem.eql(u8, name, reserved)) break;
            } else {
                const found = try self.made.getOrPut(self.arena, name);
                if (!found.found_existing) {
                    found.value_ptr.* = key;
                    return .{ .name = name, .new = true };
                }
                if (std.mem.eql(u8, found.value_ptr.*, key)) return .{ .name = name, .new = false };
            }
            name = try std.fmt.allocPrint(self.arena, "{s}{d}", .{ wanted, number });
        }
        return self.refuse("too many types are named {s}", .{wanted});
    }

    fn typeOf(self: *Generator, value: Value, position: Position, suggested: []const u8, depth: usize) Refused!Typed {
        if (depth > 32) return self.refuse("its schema nests too deeply", .{});
        const followed = try self.follow(value);
        const declared = object(followed.value) orelse return self.scalar("JSON");
        const name = if (followed.name) |referenced| try capitalized(self.arena, try sanitized(self.arena, referenced)) else suggested;
        var nullable = truthy(declared.get("nullable"));

        var kind = text(declared.get("type"));
        if (declared.get("type")) |listed| if (listed == .array) {
            for (listed.array.items) |item| {
                const written = text(item) orelse continue;
                if (std.mem.eql(u8, written, "null")) nullable = true else if (kind == null) kind = written else return self.scalar("JSON");
            }
        };
        for ([_][]const u8{ "oneOf", "anyOf", "allOf" }) |keyword| {
            const options = declared.get(keyword) orelse continue;
            if (options != .array) return self.scalar("JSON");
            var only: ?Value = null;
            var others: usize = 0;
            for (options.array.items) |option| {
                if (object(option)) |found| if (text(found.get("type"))) |written| if (std.mem.eql(u8, written, "null")) {
                    nullable = true;
                    continue;
                };
                only = option;
                others += 1;
            }
            if (others == 1 and declared.get("properties") == null) {
                var inner = try self.typeOf(only.?, position, name, depth + 1);
                inner.nullable = inner.nullable or nullable;
                return inner;
            }
            if (!std.mem.eql(u8, keyword, "allOf")) return .{ .name = (try self.scalar("JSON")).name, .nullable = nullable };
        }

        const eql = std.mem.eql;
        const has_properties = declared.get("properties") != null or declared.get("allOf") != null;
        if (kind == null and has_properties) kind = "object";
        const stated = kind orelse return .{ .name = (try self.scalar("JSON")).name, .nullable = nullable };
        if (eql(u8, stated, "array")) {
            const item = try self.typeOf(declared.get("items") orelse .null, position, try std.fmt.allocPrint(self.arena, "{s}Item", .{name}), depth + 1);
            return .{ .name = try std.fmt.allocPrint(self.arena, "[{s}]", .{try item.written(self.arena, true)}), .nullable = nullable };
        }
        if (eql(u8, stated, "object")) return self.objectType(followed.value, position, name, nullable, depth);
        if (eql(u8, stated, "string")) {
            if (declared.get("enum")) |values| if (try self.enumeration(values, name)) |made| return .{ .name = made, .nullable = nullable };
            return .{ .name = "String", .nullable = nullable };
        }
        if (eql(u8, stated, "integer")) {
            // `Int` is 32 bits, and a larger answer would be refused.
            if (text(declared.get("format"))) |format| if (eql(u8, format, "int64"))
                return .{ .name = (try self.scalar("Int64")).name, .nullable = nullable };
            return .{ .name = "Int", .nullable = nullable };
        }
        if (eql(u8, stated, "number")) return .{ .name = "Float", .nullable = nullable };
        if (eql(u8, stated, "boolean")) return .{ .name = "Boolean", .nullable = nullable };
        return .{ .name = (try self.scalar("JSON")).name, .nullable = nullable };
    }

    /// The enum's name, or null where a value is no GraphQL name.
    fn enumeration(self: *Generator, listed: Value, suggested: []const u8) Refused!?[]const u8 {
        if (listed != .array) return null;
        var values: std.ArrayListUnmanaged([]const u8) = .empty;
        for (listed.array.items) |item| {
            if (item == .null) continue;
            const written = text(item) orelse return null;
            for ([_][]const u8{ "true", "false", "null" }) |word| if (std.mem.eql(u8, written, word)) return null;
            if (!isName(written)) return null;
            try values.append(self.arena, written);
        }
        if (values.items.len == 0) return null;
        const claimed = try self.claim(suggested, try std.fmt.allocPrint(self.arena, "enum {s}", .{try std.mem.join(self.arena, ",", values.items)}));
        if (claimed.new) try self.types.append(self.arena, .{ .name = claimed.name, .kind = .@"enum", .values = values.items });
        return claimed.name;
    }

    const Properties = struct {
        all: std.json.ObjectMap = .empty,
        required: std.StringHashMapUnmanaged(void) = .empty,
    };

    fn properties(self: *Generator, value: Value, into: *Properties, depth: usize) Refused!void {
        if (depth > 16) return self.refuse("its schema nests too deeply", .{});
        const declared = object((try self.follow(value)).value) orelse return;
        if (declared.get("allOf")) |parts| if (parts == .array) {
            for (parts.array.items) |part| try self.properties(part, into, depth + 1);
        };
        if (object(declared.get("properties"))) |found| {
            for (found.keys(), found.values()) |key, property| try into.all.put(self.arena, key, property);
        }
        if (declared.get("required")) |names| if (names == .array) {
            for (names.array.items) |item| if (text(item)) |key| try into.required.put(self.arena, key, {});
        };
    }

    fn objectType(self: *Generator, value: Value, position: Position, name: []const u8, nullable: bool, depth: usize) Refused!Typed {
        var found: Properties = .{};
        try self.properties(value, &found, 0);
        // A map, or any object: its keys are not fields.
        var usable: usize = 0;
        for (found.all.keys()) |key| usable += @intFromBool(isName(key));
        if (usable == 0) return .{ .name = (try self.scalar("JSON")).name, .nullable = nullable };

        const wanted = if (position == .input and !std.mem.endsWith(u8, name, "Input"))
            try std.fmt.allocPrint(self.arena, "{s}Input", .{name})
        else
            name;
        const key = try std.fmt.allocPrint(self.arena, "{t} {s}", .{ position, try std.json.Stringify.valueAlloc(self.arena, value, .{}) });
        const claimed = try self.claim(wanted, key);
        if (!claimed.new) return .{ .name = claimed.name, .nullable = nullable };
        const index = self.types.items.len;
        try self.types.append(self.arena, .{ .name = claimed.name, .kind = if (position == .input) .input else .object });

        var fields: std.ArrayListUnmanaged(ActionType.Field) = .empty;
        for (found.all.keys(), found.all.values()) |property, declared| {
            const meta = object(declared);
            if (meta) |given| {
                if (position == .input and truthy(given.get("readOnly"))) continue;
                if (position == .output and truthy(given.get("writeOnly"))) continue;
            }
            const required = found.required.contains(property);
            if (!isName(property)) {
                // The body is sent, and the answer read, under the names given.
                if (required and position == .input) return self.refuse("the required property {s} is not a GraphQL name", .{property});
                try self.note("the property {s} of {s} is not a GraphQL name and is left out", .{ property, claimed.name });
                continue;
            }
            const typed = try self.typeOf(declared, position, try std.fmt.allocPrint(self.arena, "{s}{s}", .{ name, try capitalized(self.arena, property) }), depth + 1);
            try fields.append(self.arena, .{ .name = property, .type = try typed.written(self.arena, required) });
        }
        if (fields.items.len == 0) return self.refuse("the type {s} has no field a client may see", .{claimed.name});
        self.types.items[index].fields = fields.items;
        return .{ .name = claimed.name, .nullable = nullable };
    }

    /// The `application/json` schema under `content`.
    fn jsonSchema(content: ?Value) ?Value {
        const listed = object(content) orelse return null;
        for (listed.keys(), listed.values()) |media, entry| {
            const essence = std.mem.trim(u8, media[0 .. std.mem.indexOfScalar(u8, media, ';') orelse media.len], " ");
            if (!std.mem.eql(u8, essence, "application/json") and !std.mem.endsWith(u8, essence, "+json")) continue;
            return (object(entry) orelse continue).get("schema");
        }
        return null;
    }

    const Parameter = struct { name: []const u8, location: []const u8, required: bool, schema: Value };

    fn parameters(self: *Generator, path_item: std.json.ObjectMap, declared: std.json.ObjectMap) Refused![]const Parameter {
        var out: std.ArrayListUnmanaged(Parameter) = .empty;
        for ([_]?Value{ path_item.get("parameters"), declared.get("parameters") }) |listed| {
            const items = listed orelse continue;
            if (items != .array) continue;
            for (items.array.items) |item| {
                const found = object((try self.follow(item)).value) orelse continue;
                const parameter: Parameter = .{
                    .name = text(found.get("name")) orelse continue,
                    .location = text(found.get("in")) orelse continue,
                    .required = truthy(found.get("required")),
                    .schema = found.get("schema") orelse .null,
                };
                // The operation's own replaces the path's.
                for (out.items) |*earlier| {
                    if (std.mem.eql(u8, earlier.name, parameter.name) and std.mem.eql(u8, earlier.location, parameter.location)) {
                        earlier.* = parameter;
                        break;
                    }
                } else try out.append(self.arena, parameter);
            }
        }
        return out.items;
    }

    fn argumentName(self: *Generator, taken: *std.StringHashMapUnmanaged(void), wanted: []const u8) Allocator.Error![]const u8 {
        const base = try sanitized(self.arena, wanted);
        var name = base;
        var number: usize = 2;
        while ((try taken.getOrPut(self.arena, name)).found_existing) : (number += 1)
            name = try std.fmt.allocPrint(self.arena, "{s}_{d}", .{ base, number });
        return name;
    }

    fn one(self: *Generator, base_url: []const u8, name: []const u8, path: []const u8, method: std.http.Method, path_item: std.json.ObjectMap, declared: std.json.ObjectMap) Refused!Action {
        const title = try capitalized(self.arena, name);
        var arguments: std.ArrayListUnmanaged(ActionType.Field) = .empty;
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        var query: std.json.ArrayHashMap([]const u8) = .{};
        var headers: std.json.ArrayHashMap([]const u8) = .{};
        var segments: std.StringHashMapUnmanaged([]const u8) = .empty;

        for (try self.parameters(path_item, declared)) |parameter| {
            const eql = std.mem.eql;
            const in_header = eql(u8, parameter.location, "header");
            if (!in_header and !eql(u8, parameter.location, "path") and !eql(u8, parameter.location, "query")) {
                if (parameter.required) return self.refuse("the required {s} parameter {s} cannot be sent", .{ parameter.location, parameter.name });
                continue;
            }
            if (in_header) {
                // As OpenAPI has it, these are not parameters.
                var reserved = false;
                for ([_][]const u8{ "accept", "content-type", "authorization" }) |word| reserved = reserved or std.ascii.eqlIgnoreCase(parameter.name, word);
                if (reserved) continue;
                // An absent one would be sent as the word `null`.
                if (!parameter.required) {
                    try self.note("the optional header {s} is left out", .{parameter.name});
                    continue;
                }
            }
            const required = parameter.required or eql(u8, parameter.location, "path");
            const typed = try self.typeOf(parameter.schema, .input, try std.fmt.allocPrint(self.arena, "{s}{s}", .{ title, try capitalized(self.arena, try sanitized(self.arena, parameter.name)) }), 0);
            // A list or an object would be sent as JSON text.
            var structured = std.mem.startsWith(u8, typed.name, "[") or eql(u8, typed.name, "JSON");
            for (self.types.items) |made| structured = structured or (made.kind == .input and eql(u8, made.name, typed.name));
            if (structured) {
                if (required) return self.refuse("the parameter {s} is not a single value", .{parameter.name});
                try self.note("the parameter {s} is not a single value and is left out", .{parameter.name});
                continue;
            }
            const argument = try self.argumentName(&taken, parameter.name);
            try arguments.append(self.arena, .{ .name = argument, .type = try typed.written(self.arena, required) });
            const value = try std.fmt.allocPrint(self.arena, "{{{{$body.input{s}.{s}}}}}", .{ if (required) "" else "?", argument });
            if (eql(u8, parameter.location, "path")) {
                try segments.put(self.arena, parameter.name, value);
            } else if (in_header) {
                try headers.map.put(self.arena, parameter.name, value);
            } else try query.map.put(self.arena, parameter.name, value);
        }

        var url: std.ArrayListUnmanaged(u8) = .empty;
        try url.appendSlice(self.arena, "{{$base_url}}");
        var rest = path;
        while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
            const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return self.refuse("the path {s} is not written whole", .{path});
            const placeholder = rest[open + 1 .. close];
            try url.appendSlice(self.arena, rest[0..open]);
            try url.appendSlice(self.arena, segments.get(placeholder) orelse return self.refuse("the path parameter {s} is not declared", .{placeholder}));
            rest = rest[close + 1 ..];
        }
        try url.appendSlice(self.arena, rest);

        var request: schema.metadata.RequestTransform = .{
            .method = @tagName(method),
            .url = url.items,
            .query_params = query,
            .add_headers = headers,
            .remove_body = true,
        };
        if (declared.get("requestBody")) |given| {
            const body = object((try self.follow(given)).value) orelse return self.refuse("the request body is not described", .{});
            const required = truthy(body.get("required"));
            if (!method.requestHasBody()) {
                if (required) return self.refuse("a {t} request cannot carry its required body", .{method});
                try self.note("the optional body of a {t} request is left out", .{method});
            } else if (jsonSchema(body.get("content"))) |described| {
                const typed = try self.typeOf(described, .input, try std.fmt.allocPrint(self.arena, "{s}Body", .{title}), 0);
                const argument = try self.argumentName(&taken, "body");
                // Sent whole, so it is asked for even where the service would take none.
                try arguments.append(self.arena, .{ .name = argument, .type = try typed.written(self.arena, true) });
                request.body = try std.fmt.allocPrint(self.arena, "{{{{$body.input.{s}}}}}", .{argument});
                request.remove_body = false;
            } else if (required) return self.refuse("the request body is not JSON", .{}) else try self.note("the optional body is not JSON and is left out", .{});
        }
        engine.transform.check(self.arena, request) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.refuse("the path {s} cannot be written as a template", .{path});
        };

        const responses = object(declared.get("responses")) orelse return self.refuse("it declares no response", .{});
        const answered = for ([_][]const u8{ "200", "201", "202", "2XX" }) |status| {
            const response = object((try self.follow(responses.get(status) orelse continue)).value) orelse continue;
            if (jsonSchema(response.get("content"))) |described| break described;
        } else return self.refuse("no successful response is JSON", .{});
        const output = try self.typeOf(answered, .output, try std.fmt.allocPrint(self.arena, "{s}Result", .{title}), 0);

        const security = declared.get("security") orelse self.root.get("security");
        if (security) |listed| if (listed == .array and listed.array.items.len != 0)
            try self.note("the service asks for credentials: add `headers` with `value_from_env`", .{});

        return .{
            .name = name,
            .operation = if (method == .GET) .query else .mutation,
            .arguments = arguments.items,
            .output = try output.written(self.arena, true),
            .url = base_url,
            .request_transform = request,
        };
    }
};

fn read(arena: Allocator, document: []const u8) Error!std.json.ObjectMap {
    const trimmed = std.mem.trimStart(u8, document, " \t\r\n");
    const value = if (std.mem.startsWith(u8, trimmed, "{"))
        std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidDocument
    else
        yaml.parse(arena, document, null) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidDocument;
    if (value != .object) return error.InvalidDocument;
    const version = text(value.object.get("openapi")) orelse return error.InvalidDocument;
    if (!std.mem.startsWith(u8, version, "3.")) return error.InvalidDocument;
    return value.object;
}

/// Actions for the operations of `document` named in `wanted`, or all of them,
/// each calling `base_url`.
pub fn actions(arena: Allocator, document: []const u8, base_url: []const u8, wanted: []const []const u8) Error!Result {
    if (!engine.validation.secureUrl(base_url)) return error.InsecureBaseUrl;
    const base = std.mem.trimEnd(u8, base_url, "/");
    var generator: Generator = .{ .arena = arena, .root = try read(arena, document) };
    const paths = object(generator.root.get("paths")) orelse return error.InvalidDocument;
    var out: std.ArrayListUnmanaged(Action) = .empty;
    var skipped: std.ArrayListUnmanaged(Note) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    for (paths.keys(), paths.values()) |path, item| {
        const path_item = object(item) orelse continue;
        for (methods) |method| {
            const declared = object(path_item.get(method[0])) orelse continue;
            const identifier = text(declared.get("operationId")) orelse
                try std.fmt.allocPrint(arena, "{s} {s}", .{ method[0], path });
            if (wanted.len != 0) {
                for (wanted) |candidate| {
                    if (std.mem.eql(u8, candidate, identifier)) break;
                } else continue;
            }
            try seen.put(arena, identifier, {});
            var name = try sanitized(arena, identifier);
            // These prefixes are a table's writes.
            for ([_][]const u8{ "insert_", "update_", "delete_" }) |prefix| {
                if (std.mem.startsWith(u8, name, prefix)) name = try std.fmt.allocPrint(arena, "call_{s}", .{name});
            }
            generator.operation = identifier;
            if (names.contains(name)) {
                try skipped.append(arena, .{ .operation = identifier, .note = "another operation has its name" });
                continue;
            }
            // A refused operation leaves no type behind it.
            const types_before = generator.types.items.len;
            const notes_before = generator.notes.items.len;
            const made_before = try generator.made.clone(arena);
            const action = generator.one(base, name, path, method[1], path_item, declared) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Refused => {
                    generator.types.shrinkRetainingCapacity(types_before);
                    generator.notes.shrinkRetainingCapacity(notes_before);
                    generator.made = made_before;
                    try skipped.append(arena, .{ .operation = identifier, .note = generator.reason });
                    continue;
                },
            };
            if (!std.mem.eql(u8, name, identifier)) try generator.note("the action is named {s}", .{name});
            try names.put(arena, name, {});
            try out.append(arena, action);
        }
    }
    var missing: std.ArrayListUnmanaged([]const u8) = .empty;
    for (wanted) |name| if (!seen.contains(name)) try missing.append(arena, name);
    return .{
        .action_types = generator.types.items,
        .actions = out.items,
        .notes = generator.notes.items,
        .skipped = skipped.items,
        .missing = missing.items,
    };
}

const sample =
    \\openapi: 3.0.3
    \\security: [{key: []}]
    \\paths:
    \\  /pets/{pet-id}:
    \\    parameters:
    \\      - {name: pet-id, in: path, required: true, schema: {type: integer}}
    \\    get:
    \\      operationId: getPet
    \\      parameters:
    \\        - {name: with.toys, in: query, schema: {type: boolean}}
    \\        - {name: tags, in: query, schema: {type: array, items: {type: string}}}
    \\        - {name: X-Trace, in: header, required: true, schema: {type: string}}
    \\      responses:
    \\        "200":
    \\          content:
    \\            application/json:
    \\              schema: {$ref: "#/components/schemas/Pet"}
    \\    delete:
    \\      operationId: delete_pet
    \\      responses:
    \\        "204": {description: gone}
    \\  /pets:
    \\    post:
    \\      requestBody:
    \\        required: true
    \\        content:
    \\          application/json:
    \\            schema: {$ref: "#/components/schemas/Pet"}
    \\      responses:
    \\        "201":
    \\          content:
    \\            application/json:
    \\              schema: {type: array, items: {$ref: "#/components/schemas/Pet"}}
    \\components:
    \\  schemas:
    \\    Pet:
    \\      type: object
    \\      required: [id, name]
    \\      properties:
    \\        id: {type: integer, format: int64, readOnly: true}
    \\        name: {type: string}
    \\        kind: {type: string, enum: [cat, dog]}
    \\        friend: {$ref: "#/components/schemas/Pet"}
    \\        extra: {type: object}
    \\
;

test "operations become actions, and what cannot is said" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try actions(arena, sample, "https://pets.example/v1/", &.{});

    try std.testing.expectEqual(2, result.actions.len);
    const get = result.actions[0];
    try std.testing.expectEqualStrings("getPet", get.name);
    try std.testing.expectEqualStrings("Pet", get.output[0 .. get.output.len - 1]);
    try std.testing.expectEqualStrings("https://pets.example/v1", get.url);
    try std.testing.expectEqualStrings("{{$base_url}}/pets/{{$body.input.pet_id}}", get.request_transform.?.url.?);
    try std.testing.expectEqualStrings("{{$body.input?.with_toys}}", get.request_transform.?.query_params.?.map.get("with.toys").?);
    try std.testing.expect(get.request_transform.?.remove_body);
    try std.testing.expectEqual(0, get.roles.len);
    const post = result.actions[1];
    try std.testing.expectEqualStrings("post_pets", post.name);
    try std.testing.expectEqualStrings("{{$body.input.body}}", post.request_transform.?.body.?);
    try std.testing.expectEqualStrings("PetInput!", post.arguments[0].type);

    for (result.action_types) |made| {
        if (std.mem.eql(u8, made.name, "PetInput")) {
            // What the service alone writes is not asked for.
            try std.testing.expectEqualStrings("name", made.fields[0].name);
            try std.testing.expectEqualStrings("PetInput", made.fields[2].type);
        }
        if (std.mem.eql(u8, made.name, "Pet")) try std.testing.expectEqualStrings("Int64!", made.fields[0].type);
    }
    try std.testing.expectEqual(1, result.skipped.len);
    try std.testing.expectEqualStrings("delete_pet", result.skipped[0].operation);

    const asked = try actions(arena, sample, "https://pets.example", &.{ "getPet", "absent" });
    try std.testing.expectEqual(1, asked.actions.len);
    try std.testing.expectEqualStrings("absent", asked.missing[0]);
    try std.testing.expectError(error.InsecureBaseUrl, actions(arena, sample, "http://pets.example", &.{}));
    try std.testing.expectError(error.InvalidDocument, actions(arena, "swagger: \"2.0\"\n", "https://pets.example", &.{}));
}
