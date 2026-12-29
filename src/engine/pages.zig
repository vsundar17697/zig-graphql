//! Keyset pages of a table: a `<table>_page` query root that lowers to the
//! ordinary planner as a filter, a total order and a limit, so a role's grants
//! apply to it exactly as to `<table>`. A cursor is a signed position in that
//! order, bound to the caller, the filter and the order it came from.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const commands = @import("commands.zig");
const roles_mod = @import("roles.zig");

const Field = graphql_parser.Field;
const Value = graphql_parser.Value;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
const Argument = graphql_parser.ast.Argument;
const ObjectField = graphql_parser.ast.ObjectField;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;

pub const suffix = "_page";
pub const max_size = 1000;
/// Short enough to travel in a query string.
const max_cursor = 8192;
const hidden = "_pggql_key_";

/// The table `name` is a page of, if `pages` lists it.
pub fn table(pages: []const []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    const wanted = name[0 .. name.len - suffix.len];
    for (pages) |listed| if (std.mem.eql(u8, listed, wanted)) return listed;
    return null;
}

/// Adds `<table>_page` to the operator's schema and to each role that can read
/// the table and its whole primary key.
pub fn publish(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *graphql_schema.TypeSystem, registry: *roles_mod.Registry, pages: []const []const u8, reasons: Reasons) !void {
    const top: Place = .{};
    const listed = top.field("pages");
    for (pages, 0..) |name, index| {
        const at = listed.item(index);
        const collection = model.collections.get(name) orelse return reasons.refuse(error.UnpageableTable, &at, "'{s}' is no tracked table", .{name});
        const key = collection.primary_key;
        if (key.len == 0) return reasons.refuse(error.UnpageableTable, &at, "'{s}' has no primary key to order its pages by", .{name});
        if (!try add(arena, types, name, key, &at, reasons)) return reasons.refuse(error.UnpageableTable, &at, "the schema does not show the whole primary key of '{s}'", .{name});
        var roles = registry.iterator();
        while (roles.next()) |entry| {
            _ = try add(arena, &entry.value_ptr.type_system, name, key, &at, reasons);
            // Allocated by `roles.compile` for this project alone, and not yet served.
            if (entry.value_ptr.backend) |backend| _ = try add(arena, &@constCast(backend).type_system, name, key, &at, reasons);
        }
    }
}

fn add(arena: std.mem.Allocator, types: *graphql_schema.TypeSystem, name: []const u8, key: []const []const u8, at: *const Place, reasons: Reasons) !bool {
    const root = types.get(types.query_type_name) orelse return false;
    const list = for (root.object.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) break field;
    } else return false;
    const row = types.get(name) orelse return false;
    for (key) |column| {
        for (row.object.fields) |field| {
            if (std.mem.eql(u8, field.name, column)) break;
        } else return false;
    }
    const page = try std.fmt.allocPrint(arena, "{s}" ++ suffix, .{name});
    if (types.types.contains(page) or for (root.object.fields) |field| {
        if (std.mem.eql(u8, field.name, page)) break true;
    } else false) return reasons.refuse(error.SchemaCollision, at, "the schema has a '{s}' already", .{page});
    for ([_][]const u8{ "Int", "String" }) |scalar|
        if (!types.types.contains(scalar)) try types.types.put(arena, scalar, graphql_schema.scalarOf(scalar));

    const item = try arena.create(graphql_schema.TypeRef);
    item.* = .{ .named = name };
    const required = try arena.create(graphql_schema.TypeRef);
    required.* = .{ .non_null = item };
    const items = try arena.create(graphql_schema.TypeRef);
    items.* = .{ .list = required };
    try types.types.put(arena, page, .{ .object = .{ .name = page, .fields = try arena.dupe(graphql_schema.ObjectField, &.{
        .{ .name = "items", .type = .{ .non_null = items } },
        .{ .name = "nextCursor", .type = .{ .named = "String" } },
        .{ .name = "previousCursor", .type = .{ .named = "String" } },
    }) } });

    var arguments: std.ArrayListUnmanaged(graphql_schema.FieldArgument) = .empty;
    try arguments.appendSlice(arena, &.{
        .{ .name = "first", .type = .{ .named = "Int" } },
        .{ .name = "after", .type = .{ .named = "String" } },
        .{ .name = "last", .type = .{ .named = "Int" } },
        .{ .name = "before", .type = .{ .named = "String" } },
    });
    for (list.arguments) |argument| {
        if (std.mem.eql(u8, argument.name, "where") or std.mem.eql(u8, argument.name, "order_by"))
            try arguments.append(arena, argument);
    }
    const fields = try arena.alloc(graphql_schema.ObjectField, root.object.fields.len + 1);
    @memcpy(fields[0..root.object.fields.len], root.object.fields);
    const result = try arena.create(graphql_schema.TypeRef);
    result.* = .{ .named = page };
    fields[root.object.fields.len] = .{ .name = page, .type = .{ .non_null = result }, .arguments = arguments.items };
    try types.types.put(arena, types.query_type_name, .{ .object = .{ .name = types.query_type_name, .fields = fields } });
    return true;
}

const Direction = enum {
    asc_nulls_last,
    asc_nulls_first,
    desc_nulls_first,
    desc_nulls_last,

    fn parse(text: []const u8) ?Direction {
        if (std.mem.eql(u8, text, "asc")) return .asc_nulls_last;
        if (std.mem.eql(u8, text, "desc")) return .desc_nulls_first;
        return std.meta.stringToEnum(Direction, text);
    }

    fn reversed(self: Direction) Direction {
        return switch (self) {
            .asc_nulls_last => .desc_nulls_first,
            .desc_nulls_first => .asc_nulls_last,
            .asc_nulls_first => .desc_nulls_last,
            .desc_nulls_last => .asc_nulls_first,
        };
    }
};

const Key = struct {
    /// A column, or what an extension measures from one.
    column: []const u8,
    direction: Direction,
    /// The measure's `to` and `by`.
    given: []ObjectField = &.{},

    /// `{column: {operator: value}}`, of the measure where it is one.
    fn compare(self: Key, arena: std.mem.Allocator, operator: []const u8, value: Value) !Value {
        const all = try arena.alloc(ObjectField, self.given.len + 1);
        @memcpy(all[0..self.given.len], self.given);
        all[self.given.len] = .{ .name = operator, .value = value };
        return object(arena, self.column, .{ .object = all });
    }

    fn turned(self: Key) Key {
        var out = self;
        out.direction = self.direction.reversed();
        return out;
    }
};

pub const Codec = struct {
    /// The first signs; any verifies, so a key can be replaced without
    /// breaking the cursors already handed out.
    keys: []const []const u8,
    lifetime_seconds: u32,
    now: i64,
};

pub const Error = error{ InvalidPage, InvalidCursor, ExpiredCursor, CursorTooLarge };

pub const Planned = struct {
    query: ndc_ir.Query,
    /// The selection rows are shaped with: the caller's, under the table.
    items: Field,
    size: usize,
    backward: bool,
    /// Whether the page was asked for from a cursor, so there is a way back.
    resumed: bool,
    keys: []const Key,
    table: []const u8,
    scope: [64]u8,
};

fn passed(field: Field, name: []const u8) ?Value {
    for (field.arguments) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return if (entry.value == .null_) null else entry.value;
    }
    return null;
}

/// The caller's order, then the primary key, so that no two rows tie.
fn order(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem, name: []const u8, key: []const []const u8, given: ?Value) ![]const Key {
    var keys: std.ArrayListUnmanaged(Key) = .empty;
    const entries: []const Value = if (given) |value| if (value == .list) value.list else try arena.dupe(Value, &.{value}) else &.{};
    for (entries) |entry| {
        if (entry != .object) return Error.InvalidPage;
        for (entry.object) |part| {
            if (part.value == .null_) continue;
            if (part.value == .object) {
                try keys.append(arena, try measured(arena, model, name, part));
                continue;
            }
            // Related rows and aggregates give no stable position.
            const direction = switch (part.value) {
                .enum_, .string => |text| Direction.parse(text) orelse return Error.InvalidPage,
                else => return Error.InvalidPage,
            };
            if (!comparable(types, name, part.name)) return Error.InvalidPage;
            for (keys.items) |earlier| if (std.mem.eql(u8, earlier.column, part.name)) return Error.InvalidPage;
            try keys.append(arena, .{ .column = part.name, .direction = direction });
        }
    }
    for (key) |column| {
        for (keys.items) |earlier| {
            if (std.mem.eql(u8, earlier.column, column)) break;
        } else try keys.append(arena, .{ .column = column, .direction = .asc_nulls_last });
    }
    return keys.items;
}

fn measured(arena: std.mem.Allocator, model: *const schema.SchemaModel, name: []const u8, part: ObjectField) !Key {
    const row = model.object_types.getPtr((model.collections.get(name) orelse return Error.InvalidPage).object_type) orelse return Error.InvalidPage;
    if (row.fields.contains(part.name)) return Error.InvalidPage;
    const found = schema.extension.measureNamed(row, part.name) orelse return Error.InvalidPage;
    if (found.measure.approximate) return Error.InvalidPage;
    var out: Key = .{ .column = part.name, .direction = if (found.measure.highest_first) .desc_nulls_last else .asc_nulls_last };
    var given: std.ArrayListUnmanaged(ObjectField) = .empty;
    for (part.value.object) |one| {
        if (!std.mem.eql(u8, one.name, "direction")) {
            try given.append(arena, one);
            continue;
        }
        switch (one.value) {
            .null_ => {},
            .enum_, .string => |text| out.direction = Direction.parse(text) orelse return Error.InvalidPage,
            else => return Error.InvalidPage,
        }
    }
    out.given = given.items;
    return out;
}

/// Whether the column's filter offers `_gt`, which a position needs.
fn comparable(types: *const graphql_schema.TypeSystem, name: []const u8, column: []const u8) bool {
    var buffer: [256]u8 = undefined;
    const filter = types.get(std.fmt.bufPrint(&buffer, "{s}_bool_exp", .{name}) catch return false) orelse return false;
    for (filter.input_object.fields) |field| {
        if (!std.mem.eql(u8, field.name, column)) continue;
        if (field.type != .named) return false;
        const operators = types.get(field.type.named) orelse return false;
        if (operators != .input_object) return false;
        for (operators.input_object.fields) |operator| if (std.mem.eql(u8, operator.name, "_gt")) return true;
    }
    return false;
}

fn object(arena: std.mem.Allocator, name: []const u8, value: Value) !Value {
    return .{ .object = try arena.dupe(ObjectField, &.{.{ .name = name, .value = value }}) };
}

pub fn literal(value: std.json.Value) !Value {
    return switch (value) {
        .integer => |number| .{ .int = number },
        .float => |number| .{ .float = number },
        .number_string => |number| .{ .decimal = number },
        .string => |text| .{ .string = text },
        .bool => |flag| .{ .boolean = flag },
        else => Error.InvalidCursor,
    };
}

/// The rows that come after `position` in `keys` order: past it in the first
/// column, or level there and past it in the next, and so on.
fn after(arena: std.mem.Allocator, keys: []const Key, position: []const std.json.Value) !Value {
    var alternatives: std.ArrayListUnmanaged(Value) = .empty;
    var level: std.ArrayListUnmanaged(Value) = .empty;
    for (keys, position) |key, value| {
        const is_null = value == .null;
        const ascending = key.direction == .asc_nulls_last or key.direction == .asc_nulls_first;
        const nulls_last = key.direction == .asc_nulls_last or key.direction == .desc_nulls_last;
        var past: ?Value = null;
        if (is_null) {
            // Nothing follows a trailing null; every value follows a leading one.
            if (!nulls_last) past = try key.compare(arena, "_is_null", .{ .boolean = false });
        } else {
            const beyond = try key.compare(arena, if (ascending) "_gt" else "_lt", try literal(value));
            past = if (nulls_last) try object(arena, "_or", .{ .list = try arena.dupe(Value, &.{
                beyond, try key.compare(arena, "_is_null", .{ .boolean = true }),
            }) }) else beyond;
        }
        if (past) |step| {
            const all = try std.mem.concat(arena, Value, &.{ level.items, &.{step} });
            try alternatives.append(arena, try object(arena, "_and", .{ .list = all }));
        }
        try level.append(arena, if (is_null)
            try key.compare(arena, "_is_null", .{ .boolean = true })
        else
            try key.compare(arena, "_eq", try literal(value)));
    }
    return object(arena, "_or", .{ .list = alternatives.items });
}

/// Writes `value` with object keys sorted, so equal filters read alike.
fn canonical(arena: std.mem.Allocator, value: Value, out: *std.ArrayListUnmanaged(u8)) !void {
    switch (value) {
        .object => |fields| {
            const sorted = try arena.dupe(ObjectField, fields);
            std.mem.sort(ObjectField, sorted, {}, struct {
                fn less(_: void, a: ObjectField, b: ObjectField) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            try out.append(arena, '{');
            for (sorted) |field| {
                try out.print(arena, "{d}:{s}=", .{ field.name.len, field.name });
                try canonical(arena, field.value, out);
            }
            try out.append(arena, '}');
        },
        .list => |items| {
            try out.append(arena, '[');
            for (items) |item| try canonical(arena, item, out);
            try out.append(arena, ']');
        },
        .int => |number| try out.print(arena, "i{d};", .{number}),
        .float => |number| try out.print(arena, "f{d};", .{number}),
        .decimal => |text| try out.print(arena, "n{d}:{s}", .{ text.len, text }),
        .string, .enum_ => |text| try out.print(arena, "s{d}:{s}", .{ text.len, text }),
        .boolean => |flag| try out.append(arena, if (flag) 'T' else 'F'),
        .null_ => try out.append(arena, 'N'),
        .variable => return Error.InvalidPage,
    }
}

/// Who is asking, what they filtered by and how they ordered it.
fn scopeOf(arena: std.mem.Allocator, name: []const u8, session: ?commands.Session, where: ?Value, keys: []const Key) ![64]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const who = if (session) |bound| try std.json.Stringify.valueAlloc(arena, .{
        if (bound.tenant) |pinned| pinned.id else null,
        try bound.claims.document(arena, bound.role.name),
    }, .{}) else "operator";
    try out.print(arena, "{d}:{s}{d}:{s}", .{ name.len, name, who.len, who });
    if (where) |value| try canonical(arena, value, &out);
    for (keys) |key| {
        try out.print(arena, "|{d}:{s} {t}", .{ key.column.len, key.column, key.direction });
        if (key.given.len != 0) try canonical(arena, .{ .object = key.given }, &out);
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out.items, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const Payload = struct { s: []const u8, e: i64, k: []const std.json.Value };

fn seal(arena: std.mem.Allocator, codec: Codec, scope: []const u8, position: []const std.json.Value) ![]const u8 {
    const json = try std.json.Stringify.valueAlloc(arena, Payload{ .s = scope, .e = codec.now + codec.lifetime_seconds, .k = position }, .{});
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, json, codec.keys[0]);
    // Never hand out a cursor that would be refused.
    if (base64.Encoder.calcSize(json.len) + 64 > max_cursor) return Error.CursorTooLarge;
    const body = try arena.alloc(u8, base64.Encoder.calcSize(json.len));
    var tail: [base64.Encoder.calcSize(Hmac.mac_length)]u8 = undefined;
    return std.fmt.allocPrint(arena, "v1.{s}.{s}", .{ base64.Encoder.encode(body, json), base64.Encoder.encode(&tail, &mac) });
}

fn open(arena: std.mem.Allocator, codec: Codec, scope: []const u8, columns: usize, cursor: []const u8) ![]const std.json.Value {
    if (cursor.len > max_cursor) return Error.InvalidCursor;
    var parts = std.mem.splitScalar(u8, cursor, '.');
    if (!std.mem.eql(u8, parts.first(), "v1")) return Error.InvalidCursor;
    const body = parts.next() orelse return Error.InvalidCursor;
    const tail = parts.next() orelse return Error.InvalidCursor;
    if (parts.next() != null) return Error.InvalidCursor;
    var given: [Hmac.mac_length]u8 = undefined;
    if ((base64.Decoder.calcSizeForSlice(tail) catch return Error.InvalidCursor) != given.len) return Error.InvalidCursor;
    base64.Decoder.decode(&given, tail) catch return Error.InvalidCursor;
    const json = try arena.alloc(u8, base64.Decoder.calcSizeForSlice(body) catch return Error.InvalidCursor);
    base64.Decoder.decode(json, body) catch return Error.InvalidCursor;
    for (codec.keys) |key| {
        var mac: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&mac, json, key);
        if (std.crypto.timing_safe.eql([Hmac.mac_length]u8, mac, given)) break;
    } else return Error.InvalidCursor;
    // Signed, so ours: now whether it is for this question, and still current.
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{ .parse_numbers = false }) catch return Error.InvalidCursor;
    ndc_ir.numbers.restore(&parsed);
    if (parsed != .object) return Error.InvalidCursor;
    const for_scope = parsed.object.get("s") orelse return Error.InvalidCursor;
    const expires = parsed.object.get("e") orelse return Error.InvalidCursor;
    const position = parsed.object.get("k") orelse return Error.InvalidCursor;
    if (for_scope != .string or expires != .integer or position != .array) return Error.InvalidCursor;
    if (!std.mem.eql(u8, for_scope.string, scope) or position.array.items.len != columns) return Error.InvalidCursor;
    if (expires.integer <= codec.now) return Error.ExpiredCursor;
    return position.array.items;
}

/// `field` is a validated `<table>_page` root. The result's query is planned
/// by `plan_read`, the same function that plans `<table>`.
pub fn plan(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    types: *const graphql_schema.TypeSystem,
    name: []const u8,
    field: Field,
    session: ?commands.Session,
    codec: Codec,
    plan_read: *const fn (std.mem.Allocator, *const schema.SchemaModel, Field, ?commands.Session) anyerror!ndc_ir.Query,
) !Planned {
    const first = passed(field, "first");
    const last = passed(field, "last");
    const after_cursor = passed(field, "after");
    const before_cursor = passed(field, "before");
    // One direction: `first` with `after`, or `last` with `before`.
    if ((first == null) == (last == null)) return Error.InvalidPage;
    const backward = last != null;
    if (backward and after_cursor != null) return Error.InvalidPage;
    if (!backward and before_cursor != null) return Error.InvalidPage;
    const wanted = (if (backward) last else first).?;
    if (wanted != .int or wanted.int < 1 or wanted.int > max_size) return Error.InvalidPage;

    const key = (model.collections.get(name) orelse return Error.InvalidPage).primary_key;
    const where = passed(field, "where");
    const keys = try order(arena, model, types, name, key, passed(field, "order_by"));
    const scope = try scopeOf(arena, name, session, where, keys);

    const scan = try arena.alloc(Key, keys.len);
    for (keys, scan) |from, *to| to.* = if (backward) from.turned() else from;

    var filters: std.ArrayListUnmanaged(Value) = .empty;
    if (where) |value| try filters.append(arena, value);
    const cursor = if (backward) before_cursor else after_cursor;
    if (cursor) |value| {
        if (value != .string) return Error.InvalidCursor;
        try filters.append(arena, try after(arena, scan, try open(arena, codec, &scope, keys.len, value.string)));
    }

    var selected: std.ArrayListUnmanaged(Field) = .empty;
    var shown: std.ArrayListUnmanaged(Field) = .empty;
    var listed: usize = 0;
    for (field.selection_set) |child| {
        if (!std.mem.eql(u8, child.name, "items")) continue;
        listed += 1;
        // The names positions are read back under.
        for (child.selection_set) |inner| {
            if (std.mem.startsWith(u8, inner.responseKey(), hidden)) return Error.InvalidPage;
        }
        try shown.appendSlice(arena, child.selection_set);
    }
    if (listed > 1) return Error.InvalidPage;
    try selected.appendSlice(arena, shown.items);
    for (keys, 0..) |part, index| {
        const arguments = try arena.alloc(Argument, part.given.len);
        for (part.given, arguments) |one, *out| out.* = .{ .name = one.name, .value = one.value };
        try selected.append(arena, .{ .alias = try std.fmt.allocPrint(arena, hidden ++ "{d}", .{index}), .name = part.column, .arguments = arguments });
    }

    const directions = try arena.alloc(Value, scan.len);
    for (scan, directions) |part, *out| {
        const direction: Value = .{ .enum_ = @tagName(part.direction) };
        // Only one that takes no value says nothing but its direction.
        const row = model.object_types.getPtr(model.collections.get(name).?.object_type).?;
        out.* = if (row.fields.contains(part.column)) try object(arena, part.column, direction) else try part.compare(arena, "direction", direction);
    }
    const size: usize = @intCast(wanted.int);
    var arguments: std.ArrayListUnmanaged(Argument) = .empty;
    try arguments.append(arena, .{ .name = "order_by", .value = .{ .list = directions } });
    // One more than asked, to know whether there is anything past this page.
    try arguments.append(arena, .{ .name = "limit", .value = .{ .int = @intCast(size + 1) } });
    if (filters.items.len != 0)
        try arguments.append(arena, .{ .name = "where", .value = try object(arena, "_and", .{ .list = filters.items }) });

    const query = try plan_read(arena, model, .{
        .name = name,
        .arguments = arguments.items,
        .selection_set = selected.items,
        .selected_children = true,
    }, session);
    // A role's row limit caps the scan; the page is at most that long.
    const cap: usize = if (query.limit) |limit| @intCast(limit) else size + 1;
    return .{
        .query = query,
        .items = .{ .name = name, .selection_set = shown.items, .selected_children = true },
        .size = @min(size, cap),
        .backward = backward,
        .resumed = cursor != null,
        .keys = keys,
        .table = name,
        .scope = scope,
    };
}

pub const Page = struct {
    /// `{"rows": [...]}` in display order.
    rows: std.json.Value,
    next: ?[]const u8,
    previous: ?[]const u8,
};

/// Trims the extra row, restores display order and signs the two ends.
pub fn finish(arena: std.mem.Allocator, planned: *const Planned, codec: Codec, row_set: std.json.Value) !Page {
    const fetched = if (row_set.object.get("rows")) |value| value.array.items else &.{};
    const capped = if (planned.query.limit) |limit| limit <= planned.size else false;
    const more = fetched.len > planned.size or (capped and fetched.len == planned.size and planned.size != 0);
    var rows = try std.json.Array.initCapacity(arena, planned.size);
    for (fetched[0..@min(fetched.len, planned.size)]) |row| rows.appendAssumeCapacity(row);
    if (planned.backward) std.mem.reverse(std.json.Value, rows.items);

    var next: ?[]const u8 = null;
    var previous: ?[]const u8 = null;
    if (rows.items.len != 0) {
        const ends = [_]std.json.Value{ rows.items[0], rows.items[rows.items.len - 1] };
        var cursors: [2][]const u8 = undefined;
        for (ends, &cursors) |row, *cursor| {
            const position = try arena.alloc(std.json.Value, planned.keys.len);
            var buffer: [32]u8 = undefined;
            for (position, 0..) |*value, index|
                value.* = row.object.get(std.fmt.bufPrint(&buffer, hidden ++ "{d}", .{index}) catch unreachable) orelse return Error.InvalidPage;
            cursor.* = try seal(arena, codec, &planned.scope, position);
        }
        // Behind a resumed page there is at least the row it resumed from.
        if (if (planned.backward) planned.resumed else more) next = cursors[1];
        if (if (planned.backward) more else planned.resumed) previous = cursors[0];
    }
    var out: std.json.ObjectMap = .empty;
    try out.put(arena, "rows", .{ .array = rows });
    return .{ .rows = .{ .object = out }, .next = next, .previous = previous };
}

test "pages: a cursor is refused when altered, moved to another question, expired or unsigned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "old-key-old-key-old-key-old-key-old!";
    const new = "new-key-new-key-new-key-new-key-new!";
    const codec: Codec = .{ .keys = &.{old}, .lifetime_seconds = 60, .now = 1000 };
    const cursor = try seal(a, codec, "scope", &.{ .{ .integer = 7 }, .null });
    try std.testing.expectEqual(@as(usize, 2), (try open(a, codec, "scope", 2, cursor)).len);
    // Rotated: the new key signs, the old still verifies until it is removed.
    _ = try open(a, .{ .keys = &.{ new, old }, .lifetime_seconds = 60, .now = 1000 }, "scope", 2, cursor);
    try std.testing.expectError(Error.InvalidCursor, open(a, .{ .keys = &.{new}, .lifetime_seconds = 60, .now = 1000 }, "scope", 2, cursor));
    try std.testing.expectError(Error.InvalidCursor, open(a, codec, "other", 2, cursor));
    try std.testing.expectError(Error.InvalidCursor, open(a, codec, "scope", 1, cursor));
    try std.testing.expectError(Error.ExpiredCursor, open(a, .{ .keys = &.{old}, .lifetime_seconds = 60, .now = 1060 }, "scope", 2, cursor));
    const altered = try a.dupe(u8, cursor);
    altered[5] = if (altered[5] == 'A') 'B' else 'A';
    try std.testing.expectError(Error.InvalidCursor, open(a, codec, "scope", 2, altered));
    for ([_][]const u8{ "", "v1", "v1..", "v2.a.b", "v1.!!!.???" }) |text|
        try std.testing.expectError(Error.InvalidCursor, open(a, codec, "scope", 2, text));
}
