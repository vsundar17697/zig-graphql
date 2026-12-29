//! Converts a Hasura v2 metadata export to native metadata for one catalog.
//! Every input path is classified. Anything the native format cannot express
//! exactly is blocked, and one blocked path means no output at all: a partial
//! project could grant more than the source did.

const std = @import("std");
const graphql_parser = @import("graphql_parser");
const schema = @import("schema");
const ndc_ir = @import("ndc_ir");
const engine = @import("engine");
const load = @import("load.zig");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const Grant = schema.metadata.SelectGrant;

pub const Class = enum { converted, ignored, blocked };

pub const Entry = struct { path: []const u8, class: Class, note: []const u8 = "" };

pub const Report = struct {
    /// Every path of the input is one of these or lies beneath one.
    entries: []const Entry,
    /// Environment variables the source reads. The deployment supplies them.
    environment: []const []const u8,
    /// What each REST client changes. Nothing is served at the old paths.
    routes: []const Route = &.{},
    /// Native metadata JSON. Null when anything is blocked.
    metadata: ?[]const u8,
    /// With tenants, the digest they all serve.
    contract: ?[]const u8 = null,
    /// The project refuses what its allow list does not hold.
    has_allowlist: bool = false,

    pub fn blocked(self: Report) usize {
        var count: usize = 0;
        for (self.entries) |entry| count += @intFromBool(entry.class == .blocked);
        return count;
    }
};

/// One saved REST call and where it is now.
pub const Route = struct {
    from: []const u8,
    to: []const u8,
    /// The answer is the value v2 put under this key, no longer wrapped.
    unwrap: []const u8,
};

/// An object being read. Keys nobody takes are blocked by `finish`.
const Fields = struct {
    converter: *Converter,
    path: []const u8,
    map: ObjectMap,
    taken: std.StringHashMapUnmanaged(void) = .empty,

    fn at(self: *Fields, key: []const u8) Allocator.Error![]const u8 {
        if (self.path.len == 0) return key;
        return std.fmt.allocPrint(self.converter.arena, "{s}.{s}", .{ self.path, key });
    }

    fn take(self: *Fields, key: []const u8) Allocator.Error!?Value {
        try self.taken.put(self.converter.arena, key, {});
        return self.map.get(key);
    }

    fn mark(self: *Fields, key: []const u8, class: Class, note: []const u8) Allocator.Error!void {
        if (self.map.contains(key)) try self.converter.mark(try self.at(key), class, note);
    }

    /// A feature that is fine to leave unused and blocks otherwise.
    fn unused(self: *Fields, key: []const u8, note: []const u8) Allocator.Error!void {
        const value = try self.take(key) orelse return;
        try self.mark(key, if (isEmpty(value)) .ignored else .blocked, if (isEmpty(value)) "empty" else note);
    }

    fn ignore(self: *Fields, key: []const u8, note: []const u8) Allocator.Error!void {
        _ = try self.take(key);
        try self.mark(key, .ignored, note);
    }

    fn finish(self: *Fields) Allocator.Error!void {
        for (self.map.keys()) |key| {
            if (!self.taken.contains(key)) try self.converter.mark(try self.at(key), .blocked, "unknown key");
        }
    }
};

const Column = struct { name: []const u8, value: Value };

/// What a permission on a table grants to one role.
const Permission = struct { path: []const u8, body: Value };
const Permissions = struct { select: ?Permission = null, insert: ?Permission = null, update: ?Permission = null, delete: ?Permission = null };

const Relationship = struct {
    /// The target table's index.
    target: usize,
    kind: ndc_ir.RelationshipType,
    columns: []const schema.metadata.Metadata.ColumnPair,
};

const Table = struct {
    path: []const u8,
    fields: Fields,
    schema_name: []const u8,
    name: []const u8,
    /// How native metadata names the table: `t`, or `s.t` outside `public`.
    tracked: []const u8,
    /// The API name, which is v2's: `custom_name`, else the default.
    collection: []const u8,
    renamed: bool = false,
    is_enum: bool = false,
    /// An Apollo Federation entity.
    is_entity: bool = false,
    /// Database column to API name, and root operation to name, where v2 sets one.
    columns: std.json.ArrayHashMap([]const u8) = .{},
    roots: std.json.ArrayHashMap([]const u8) = .{},
    relationships: std.StringArrayHashMapUnmanaged(Relationship) = .empty,
    roles: std.StringArrayHashMapUnmanaged(Permissions) = .empty,
    computed: std.ArrayListUnmanaged(schema.TrackedComputedField) = .empty,
    /// The catalog's rows for its columns.
    rows: []const schema.ColumnRow = &.{},

    fn has(self: Table, column: []const u8) bool {
        return for (self.rows) |row| {
            if (std.mem.eql(u8, row.column_name, column)) break true;
        } else false;
    }
};

/// What has the columns that a rule names.
const Subject = union(enum) {
    /// The table's index.
    table: usize,
    model: schema.LogicalModel,
};

/// A permission's rule as converted, or what it presets a `column` to.
const Rule = struct { path: []const u8, of: Subject, column: ?[]const u8 = null, value: Value };

const ActionKind = @FieldType(schema.metadata.ActionType, "kind");

/// What v2 keeps back from a handler unless an action says otherwise. v2 writes
/// it into every export, and forwarding here keeps back the same.
const ignored_by_default = [_][]const u8{
    "Content-Length",  "Content-MD5",     "User-Agent",      "Host",          "Origin",     "Referer", "Accept",
    "Accept-Encoding", "Accept-Language", "Accept-Datetime", "Cache-Control", "Connection", "DNT",     "Content-Type",
};

fn sameNames(value: Value, names: []const []const u8) bool {
    if (value != .array or value.array.items.len != names.len) return false;
    for (names) |name| {
        for (value.array.items) |item| {
            if (item == .string and std.ascii.eqlIgnoreCase(item.string, name)) break;
        } else return false;
    }
    return true;
}

const Converter = struct {
    action_types: std.ArrayListUnmanaged(schema.metadata.ActionType) = .empty,
    links: std.ArrayListUnmanaged(Link) = .empty,
    event_triggers: std.ArrayListUnmanaged(schema.metadata.EventTrigger) = .empty,
    actions: std.ArrayListUnmanaged(schema.metadata.Action) = .empty,
    remotes: std.ArrayListUnmanaged(struct { path: []const u8, declared: schema.metadata.RemoteSchema }) = .empty,
    remote_sdls: load.Files = .empty,
    joins: std.ArrayListUnmanaged(schema.metadata.RemoteRelationship) = .empty,
    arena: Allocator,
    catalog: schema.IntrospectionRows,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    environment: std.StringArrayHashMapUnmanaged(void) = .empty,
    tables: std.ArrayListUnmanaged(Table) = .empty,
    inherited: std.ArrayListUnmanaged(schema.metadata.InheritedRole) = .empty,
    /// Roles some inherited role is composed of.
    parents: std.StringHashMapUnmanaged(void) = .empty,
    routes: std.ArrayListUnmanaged(Route) = .empty,
    /// Converted REST endpoints, each with its source path.
    endpoints: std.ArrayListUnmanaged(struct { []const u8, schema.metadata.Endpoint }) = .empty,
    has_allowlist: bool = false,
    /// What the export calls its database.
    source_name: []const u8 = "",
    limits: schema.metadata.Limits = .{},
    role_limits: std.StringArrayHashMapUnmanaged(schema.metadata.Limits) = .empty,
    allowed: std.ArrayListUnmanaged(schema.metadata.Allowed) = .empty,
    unintrospectable: std.ArrayListUnmanaged([]const u8) = .empty,
    blocked: usize = 0,
    /// The source's lists, converted once every table is known.
    logic_lists: struct { functions: ?Value = null, native_queries: ?Value = null, logical_models: ?Value = null, path: []const u8 = "" } = .{},
    functions: std.ArrayListUnmanaged(schema.TrackedFunction) = .empty,
    function_grants: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty,
    native_queries: std.ArrayListUnmanaged(schema.NativeQuery) = .empty,
    logical_models: std.ArrayListUnmanaged(schema.LogicalModel) = .empty,
    /// Grants on logical models, which native queries return.
    model_grants: std.ArrayListUnmanaged(struct { role: []const u8, grant: Grant }) = .empty,
    /// The engine judges each alone, so that a refusal says which it is.
    rules: std.ArrayListUnmanaged(Rule) = .empty,

    fn mark(self: *Converter, path: []const u8, class: Class, note: []const u8) Allocator.Error!void {
        self.blocked += @intFromBool(class == .blocked);
        try self.entries.append(self.arena, .{ .path = path, .class = class, .note = note });
    }

    fn print(self: *Converter, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }

    fn fields(self: *Converter, value: Value, path: []const u8) Allocator.Error!?Fields {
        if (value != .object) {
            try self.mark(path, .blocked, "expected an object");
            return null;
        }
        return .{ .converter = self, .path = path, .map = value.object };
    }

    fn items(self: *Converter, value: ?Value, path: []const u8) Allocator.Error![]const Value {
        const present = value orelse return &.{};
        if (present == .null) {
            try self.mark(path, .ignored, "empty");
            return &.{};
        }
        if (present != .array) {
            try self.mark(path, .blocked, "expected a list");
            return &.{};
        }
        if (present.array.items.len == 0) try self.mark(path, .ignored, "empty");
        return present.array.items;
    }

    fn document(self: *Converter, root_value: Value) Allocator.Error!void {
        var root = try self.fields(root_value, "") orelse return;
        const version = try root.take("version") orelse .null;
        if (version != .integer or version.integer != 3) {
            try self.mark("version", .blocked, "only metadata version 3 is read");
        } else try self.mark("version", .converted, "");

        for ([_]struct { []const u8, []const u8 }{
            .{ "cron_triggers", "scheduled jobs are not supported" },
            .{ "action_types_sdl", "action types are not imported" },
            .{ "allow_list", "the older allow list form is not imported; export again" },
            .{ "network", "network settings are not imported" },
            .{ "metrics_config", "metrics settings are not imported" },
            .{ "backend_configs", "backend settings are not imported" },
            .{ "opentelemetry", "telemetry settings are not imported" },
        }) |feature| try root.unused(feature[0], feature[1]);
        try self.rest(try root.take("query_collections"), try root.take("rest_endpoints"), try root.take("allowlist"));
        try self.introspection(try root.take("graphql_schema_introspection"));
        try self.apiLimits(try root.take("api_limits"));
        try self.customTypes(try root.take("custom_types"));
        for (try self.items(try root.take("actions"), "actions"), 0..) |item, index|
            try self.action(item, try self.print("actions[{d}]", .{index}));
        for (try self.items(try root.take("remote_schemas"), "remote_schemas"), 0..) |item, index|
            try self.remoteSchema(item, try self.print("remote_schemas[{d}]", .{index}));
        for (try self.items(try root.take("inherited_roles"), "inherited_roles"), 0..) |item, index|
            try self.inheritedRole(item, try self.print("inherited_roles[{d}]", .{index}));

        const sources = try self.items(try root.take("sources"), "sources");
        if (sources.len == 0) try self.mark("sources", .blocked, "no database source");
        for (sources, 0..) |item, index| {
            const path = try self.print("sources[{d}]", .{index});
            if (index == 0) try self.source(item, path) else try self.mark(path, .blocked, "one database per server");
        }
        try root.finish();
    }

    fn inheritedRole(self: *Converter, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const name = try self.required(&object, "role_name");
        var parents: std.ArrayListUnmanaged([]const u8) = .empty;
        for (try self.items(try object.take("role_set"), try object.at("role_set"))) |parent| {
            if (parent == .string) try parents.append(self.arena, parent.string) else try self.mark(path, .blocked, "expected role names");
        }
        try object.mark("role_name", .converted, "");
        try object.mark("role_set", .converted, "");
        try object.finish();
        for (parents.items) |parent| try self.parents.put(self.arena, parent, {});
        try self.inherited.append(self.arena, .{ .name = name orelse return, .roles = parents.items });
    }

    /// v2's `custom_types`, which only actions use.
    fn customTypes(self: *Converter, value: ?Value) Allocator.Error!void {
        const present = value orelse return;
        if (isEmpty(present)) return self.mark("custom_types", .ignored, "empty");
        var object = try self.fields(present, "custom_types") orelse return;
        for ([_]struct { []const u8, ActionKind }{
            .{ "input_objects", .input }, .{ "objects", .object }, .{ "scalars", .scalar }, .{ "enums", .@"enum" },
        }) |section| {
            const path = try object.at(section[0]);
            for (try self.items(try object.take(section[0]), path), 0..) |item, index|
                try self.customType(item, try self.print("{s}[{d}]", .{ path, index }), section[1]);
        }
        try object.finish();
    }

    fn customType(self: *Converter, value: Value, path: []const u8, kind: ActionKind) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const name = try self.required(&object, "name") orelse return;
        try object.mark("name", .converted, "");
        try object.ignore("description", "descriptions are not published");
        var declared: schema.metadata.ActionType = .{ .name = name, .kind = kind };
        switch (kind) {
            .scalar => {},
            .input, .object => {
                if (kind == .object) try self.pendingLinks(&object);
                declared.fields = try self.typedNames(&object, "fields");
            },
            .@"enum" => {
                var values: std.ArrayListUnmanaged([]const u8) = .empty;
                const list = try object.at("values");
                for (try self.items(try object.take("values"), list), 0..) |item, index| {
                    var entry = try self.fields(item, try self.print("{s}[{d}]", .{ list, index })) orelse continue;
                    if (try self.required(&entry, "value")) |text| try values.append(self.arena, text);
                    try entry.mark("value", .converted, "");
                    try entry.ignore("description", "descriptions are not published");
                    try entry.ignore("is_deprecated", "deprecation is not published");
                    try entry.finish();
                }
                declared.values = values.items;
            },
        }
        try object.finish();
        try self.action_types.append(self.arena, declared);
    }

    /// An output type's relationship, held until the tables are known.
    const Link = struct {
        path: []const u8,
        /// In `action_types`.
        type_index: usize,
        name: []const u8,
        kind: ndc_ir.RelationshipType,
        schema_name: []const u8,
        table: []const u8,
        mapping: std.json.ObjectMap,
    };

    fn pendingLinks(self: *Converter, object: *Fields) Allocator.Error!void {
        const list = try object.at("relationships");
        for (try self.items(try object.take("relationships"), list), 0..) |item, index| {
            const path = try self.print("{s}[{d}]", .{ list, index });
            var entry = try self.fields(item, path) orelse continue;
            const name = try entry.take("name") orelse .null;
            const kind = try entry.take("type") orelse .null;
            const remote = try entry.take("remote_table") orelse .null;
            const mapping = try entry.take("field_mapping") orelse .null;
            // There is one source, and another is refused where it is declared.
            try entry.ignore("source", "one database per server");
            try entry.ignore("comment", "descriptions are not published");
            try entry.finish();
            const named = if (remote == .string)
                @as(@TypeOf(tableName(remote)), .{ .schema = "public", .name = remote.string })
            else
                tableName(remote);
            const read = if (kind == .string) std.meta.stringToEnum(ndc_ir.RelationshipType, kind.string) else null;
            if (name != .string or read == null or named == null or mapping != .object or mapping.object.count() == 0) {
                try self.mark(path, .blocked, "expected a name, a type, a table and a field mapping");
                continue;
            }
            try self.links.append(self.arena, .{
                .path = path,
                .type_index = self.action_types.items.len,
                .name = name.string,
                .kind = read.?,
                .schema_name = named.?.schema,
                .table = named.?.name,
                .mapping = mapping.object,
            });
        }
    }

    fn resolveLinks(self: *Converter) Allocator.Error!void {
        for (self.links.items) |link| {
            const declared = &self.action_types.items[link.type_index];
            const index = self.find(link.schema_name, link.table) orelse {
                try self.mark(link.path, .blocked, "the table is not tracked");
                continue;
            };
            // v2 joins only what an action answers itself.
            const held = for (self.action_types.items) |other| {
                for (other.fields) |field| {
                    if (std.mem.eql(u8, std.mem.trim(u8, field.type, "[]!"), declared.name)) break;
                } else continue;
                break true;
            } else false;
            if (held) {
                try self.mark(link.path, .blocked, "a type another type holds cannot have relationships");
                continue;
            }
            var pairs: std.ArrayListUnmanaged(schema.metadata.Metadata.ColumnPair) = .empty;
            const sound = for (link.mapping.keys(), link.mapping.values()) |from, to| {
                if (to != .string or !self.tables.items[index].has(to.string)) break false;
                for (declared.fields) |field| {
                    if (std.mem.eql(u8, field.name, from)) break;
                } else break false;
                try pairs.append(self.arena, .{ .source = from, .target = self.apiColumn(index, to.string) });
            } else true;
            if (!sound) {
                try self.mark(link.path, .blocked, "the mapping names a field or a column that is not there");
                continue;
            }
            const joined = try self.arena.alloc(schema.metadata.ActionType.Relationship, declared.relationships.len + 1);
            @memcpy(joined[0..declared.relationships.len], declared.relationships);
            joined[declared.relationships.len] = .{ .name = link.name, .kind = link.kind, .target = self.tables.items[index].collection, .columns = pairs.items };
            declared.relationships = joined;
            try self.mark(link.path, .converted, "");
        }
    }

    /// A list of `{name, type}`, as fields and arguments are written.
    fn typedNames(self: *Converter, object: *Fields, key: []const u8) Allocator.Error![]const schema.metadata.ActionType.Field {
        var out: std.ArrayListUnmanaged(schema.metadata.ActionType.Field) = .empty;
        const list = try object.at(key);
        for (try self.items(try object.take(key), list), 0..) |item, index| {
            var entry = try self.fields(item, try self.print("{s}[{d}]", .{ list, index })) orelse continue;
            const name = try self.required(&entry, "name");
            const written = try self.required(&entry, "type");
            try entry.mark("name", .converted, "");
            try entry.mark("type", .converted, "");
            try entry.ignore("description", "descriptions are not published");
            try entry.finish();
            if (name != null and written != null) try out.append(self.arena, .{ .name = name.?, .type = written.? });
        }
        return out.items;
    }

    fn action(self: *Converter, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const name = try self.required(&object, "name") orelse return;
        try object.mark("name", .converted, "");
        try object.ignore("comment", "comments are not published");
        var roles: std.ArrayListUnmanaged([]const u8) = .empty;
        const listed = try object.at("permissions");
        for (try self.items(try object.take("permissions"), listed), 0..) |item, index| {
            var entry = try self.fields(item, try self.print("{s}[{d}]", .{ listed, index })) orelse continue;
            if (try self.required(&entry, "role")) |role| try roles.append(self.arena, role);
            try entry.mark("role", .converted, "");
            try entry.ignore("comment", "comments are not published");
            try entry.finish();
        }

        var definition = try self.fields(try object.take("definition") orelse .null, try object.at("definition")) orelse return;
        try object.finish();
        const kind = try definition.take("kind") orelse Value{ .string = "synchronous" };
        const deferred = kind == .string and std.mem.eql(u8, kind.string, "asynchronous");
        const known_kind = deferred or (kind == .string and std.mem.eql(u8, kind.string, "synchronous"));
        try definition.mark("kind", if (known_kind) .converted else .blocked, if (known_kind) "" else "expected synchronous or asynchronous");
        const operation = try definition.take("type") orelse Value{ .string = "mutation" };
        const query = operation == .string and std.mem.eql(u8, operation.string, "query");
        const known = query or (operation == .string and std.mem.eql(u8, operation.string, "mutation"));
        try definition.mark("type", if (known) .converted else .blocked, if (known) "" else "expected query or mutation");
        const url = try self.required(&definition, "handler") orelse return;
        const refused: ?[]const u8 = if (std.mem.indexOf(u8, url, "{{") != null)
            "the URL is an environment template; state it"
        else if (!engine.validation.secureUrl(url)) "the handler must be https or loopback" else null;
        try definition.mark("handler", if (refused == null) .converted else .blocked, refused orelse "");
        const output = try self.required(&definition, "output_type") orelse return;
        try definition.mark("output_type", .converted, "");
        const arguments = try self.typedNames(&definition, "arguments");

        const headers = try self.declaredHeaders(&definition);
        const forwards = try definition.take("forward_client_headers") orelse Value{ .bool = false };
        try definition.mark("forward_client_headers", if (forwards == .bool) .converted else .blocked, if (forwards == .bool) "" else "expected true or false");
        const timeout = try definition.take("timeout") orelse Value{ .integer = 30 };
        const bounded = timeout == .integer and timeout.integer > 0 and timeout.integer <= engine.actions.max_timeout_seconds;
        try definition.mark("timeout", if (bounded) .converted else .blocked, if (bounded) "" else "expected 1 to 300 seconds");
        const request = try self.requestTransform(&definition, url);
        const response = try self.responseTransform(&definition);
        if (try definition.take("ignored_client_headers")) |given| {
            const same = isEmpty(given) or sameNames(given, &ignored_by_default);
            try definition.mark("ignored_client_headers", if (same) .ignored else .blocked, if (same) "the default" else "a custom list of ignored headers is not imported");
        }
        try definition.finish();
        if (!bounded or forwards != .bool) return;

        try self.actions.append(self.arena, .{
            .name = name,
            .operation = if (query) .query else .mutation,
            .kind = if (deferred) .asynchronous else .synchronous,
            .arguments = arguments,
            .output = output,
            .url = url,
            .headers = headers,
            .forward_client_headers = forwards.bool,
            .timeout_seconds = @intCast(timeout.integer),
            .request_transform = request,
            .response_transform = response,
            .roles = roles.items,
        });
    }

    fn declaredHeaders(self: *Converter, definition: *Fields) Allocator.Error![]const schema.metadata.Validation.Header {
        const given = try definition.take("headers") orelse return &.{};
        const headers = std.json.parseFromValueLeaky([]const schema.metadata.Validation.Header, self.arena, given, .{}) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :blk @as([]const schema.metadata.Validation.Header, &.{.{ .name = "" }});
        };
        const sound = engine.validation.soundHeaders(headers);
        try definition.mark("headers", if (sound) .converted else .blocked, if (sound) "" else "expected named headers, none reading a PG variable");
        if (!sound) return &.{};
        for (headers) |header| if (header.value_from_env) |variable| try self.environment.put(self.arena, variable, {});
        return headers;
    }

    /// One of a table's v2 `event_triggers`.
    fn eventTrigger(self: *Converter, table: usize, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const name = try self.required(&object, "name") orelse return;
        const named = engine.events.isName(name);
        try object.mark("name", if (named) .converted else .blocked, if (named) "" else "a trigger name is up to 42 letters, digits, `_` and `-`, not starting with `-`");
        var out: schema.metadata.EventTrigger = .{ .name = name, .table = self.tables.items[table].collection };

        const definition_path = try object.at("definition");
        const definition = try object.take("definition") orelse return self.mark(definition_path, .blocked, "required");
        var operations = try self.fields(definition, definition_path) orelse return;
        const manual = try operations.take("enable_manual") orelse Value{ .bool = false };
        try operations.mark("enable_manual", if (manual == .bool) .converted else .blocked, if (manual == .bool) "" else "expected true or false");
        out.manual = isTrue(manual);
        inline for (.{ "insert", "update", "delete" }) |op| {
            if (try operations.take(op)) |given| if (given != .null) {
                @field(out, op) = try self.eventOperation(table, given, try operations.at(op), std.mem.eql(u8, op, "update"));
            };
        }
        try operations.finish();
        if (out.insert == null and out.update == null and out.delete == null and !out.manual)
            try self.mark(definition_path, .blocked, "no operation is recorded and it is not manual");

        const given_url = try object.take("webhook");
        const url: ?[]const u8 = if (given_url != null and given_url.? == .string) given_url.?.string else null;
        try object.unused("webhook_from_env", "the URL is read from the environment; state it as webhook");
        const refused: ?[]const u8 = if (url == null)
            "no webhook is stated"
        else if (std.mem.indexOf(u8, url.?, "{{") != null)
            "the URL is an environment template; state it"
        else if (!engine.validation.secureUrl(url.?)) "the webhook must be https or loopback" else null;
        if (refused) |why| try self.mark(try object.at("webhook"), .blocked, why) else try object.mark("webhook", .converted, "");
        out.url = url;
        out.headers = try self.declaredHeaders(&object);
        out.request_transform = try self.requestTransform(&object, url orelse "");
        try object.unused("response_transform", "the answer is kept as it arrives");

        const retry_path = try object.at("retry_conf");
        if (try object.take("retry_conf")) |given| {
            var retry = try self.fields(given, retry_path) orelse return;
            inline for (.{
                .{ "num_retries", "retries", 0, 100 },
                .{ "interval_sec", "retry_interval_seconds", 0, 86_400 },
                .{ "timeout_sec", "timeout_seconds", 1, 3_600 },
            }) |setting| {
                if (try retry.take(setting[0])) |stated| if (stated != .null) {
                    const sound = stated == .integer and stated.integer >= setting[2] and stated.integer <= setting[3];
                    try retry.mark(setting[0], if (sound) .converted else .blocked, if (sound) "" else "out of range");
                    if (sound) @field(out, setting[1]) = @intCast(stated.integer);
                };
            }
            try retry.finish();
        }
        if (try object.take("cleanup_config")) |given| if (given == .null or (given == .object and given.object.count() == 0)) {
            try object.mark("cleanup_config", .ignored, "empty");
        } else {
            const at = try object.at("cleanup_config");
            var cleanup = try self.fields(given, at) orelse return;
            if (isTrue(try cleanup.take("paused"))) {
                try self.mark(at, .ignored, "paused");
            } else {
                const hours = try cleanup.take("clear_older_than") orelse Value{ .integer = 168 };
                // How v2 schedules its run has no counterpart: events go as they age.
                for ([_][]const u8{ "schedule", "batch_size", "timeout", "clean_invocation_logs" }) |setting| _ = try cleanup.take(setting);
                try cleanup.finish();
                if (hours == .integer and hours.integer >= 1 and hours.integer <= 87_600) {
                    out.retention_hours = @intCast(hours.integer);
                    try self.mark(at, .converted, "removed as they age rather than on a schedule; their attempts go too");
                } else try self.mark(at, .blocked, "clear_older_than is 1 to 87600 hours");
            }
        };
        try object.ignore("comment", "comments are not published");
        try object.finish();
        try self.event_triggers.append(self.arena, out);
    }

    fn eventOperation(self: *Converter, table: usize, value: Value, path: []const u8, update: bool) Allocator.Error!?schema.metadata.EventTrigger.Operation {
        var object = try self.fields(value, path) orelse return null;
        var out: schema.metadata.EventTrigger.Operation = .{};
        // "*" is every column, which is what leaving one out says here.
        inline for (.{ "columns", "payload" }) |key| {
            if (try object.take(key)) |given| {
                if (given == .null or (given == .string and std.mem.eql(u8, given.string, "*"))) {
                    try object.mark(key, .converted, "");
                } else if (!update and std.mem.eql(u8, key, "columns")) {
                    try object.mark(key, .ignored, "v2 narrows only an update by column");
                } else if (std.json.parseFromValueLeaky([]const []const u8, self.arena, given, .{})) |listed| {
                    try object.mark(key, .converted, "");
                    @field(out, key) = try self.apiColumns(table, listed);
                } else |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try object.mark(key, .blocked, "expected \"*\" or column names");
                }
            }
        }
        try object.finish();
        return out;
    }

    fn remoteSchema(self: *Converter, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const name = try self.required(&object, "name") orelse return;
        try object.mark("name", .converted, "");
        try object.ignore("comment", "comments are not published");
        try object.unused("remote_relationships", "remote relationships are not imported");

        var roles: std.ArrayListUnmanaged(schema.metadata.RemoteSchema.Permission) = .empty;
        const listed = try object.at("permissions");
        for (try self.items(try object.take("permissions"), listed), 0..) |item, index| {
            var entry = try self.fields(item, try self.print("{s}[{d}]", .{ listed, index })) orelse continue;
            const role = try self.required(&entry, "role") orelse continue;
            try entry.mark("role", .converted, "");
            try entry.ignore("comment", "comments are not published");
            var granted = try self.fields(try entry.take("definition") orelse .null, try entry.at("definition")) orelse continue;
            try entry.finish();
            const sdl = try self.required(&granted, "schema") orelse continue;
            try granted.mark("schema", .converted, "");
            try granted.finish();
            try roles.append(self.arena, .{ .role = role, .sdl = sdl });
        }

        var definition = try self.fields(try object.take("definition") orelse .null, try object.at("definition")) orelse return;
        try object.finish();
        if (definition.map.contains("url_from_env")) {
            try definition.ignore("url_from_env", "");
            try self.mark(try definition.at("url_from_env"), .blocked, "the URL is read from the environment; state it as url");
            return;
        }
        const url = try self.required(&definition, "url") orelse return;
        const refused: ?[]const u8 = if (std.mem.indexOf(u8, url, "{{") != null)
            "the URL is an environment template; state it"
        else if (!engine.validation.secureUrl(url)) "the service must be https or loopback" else null;
        try definition.mark("url", if (refused == null) .converted else .blocked, refused orelse "");

        const headers = try self.declaredHeaders(&definition);
        const forwards = try definition.take("forward_client_headers") orelse Value{ .bool = false };
        try definition.mark("forward_client_headers", if (forwards == .bool) .converted else .blocked, if (forwards == .bool) "" else "expected true or false");
        const timeout = try definition.take("timeout_seconds") orelse Value{ .integer = 60 };
        const bounded = timeout == .integer and timeout.integer > 0 and timeout.integer <= engine.remotes.max_timeout_seconds;
        try definition.mark("timeout_seconds", if (bounded) .converted else .blocked, if (bounded) "" else "expected 1 to 600 seconds");

        const sdl = self.remote_sdls.get(name) orelse {
            try self.mark(path, .blocked, try self.print("give the service's schema as {s}.graphql under --remote-sdls", .{name}));
            return;
        };
        var declared: schema.metadata.RemoteSchema = .{ .name = name, .url = url, .sdl = sdl, .headers = headers, .roles = roles.items };
        try self.customization(&definition, &declared);
        try definition.finish();
        if (!bounded or forwards != .bool) return;
        declared.forward_client_headers = forwards.bool;
        declared.timeout_seconds = @intCast(timeout.integer);
        try self.remotes.append(self.arena, .{ .path = path, .declared = declared });
    }

    /// v2's names for a service's fields and types.
    fn customization(self: *Converter, definition: *Fields, declared: *schema.metadata.RemoteSchema) Allocator.Error!void {
        const value = try definition.take("customization") orelse return;
        const path = try definition.at("customization");
        if (isEmpty(value)) return self.mark(path, .ignored, "empty");
        const Renamed = struct {
            prefix: ?[]const u8 = null,
            suffix: ?[]const u8 = null,
            mapping: ?std.json.ArrayHashMap([]const u8) = null,
        };
        const Declared = struct {
            root_fields_namespace: ?[]const u8 = null,
            type_names: ?Renamed = null,
            field_names: ?[]const struct {
                parent_type: []const u8,
                prefix: ?[]const u8 = null,
                suffix: ?[]const u8 = null,
                mapping: ?std.json.ArrayHashMap([]const u8) = null,
            } = null,
        };
        const given = std.json.parseFromValueLeaky(Declared, self.arena, value, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.mark(path, .blocked, "not a known customization");
        };
        declared.namespace = given.root_fields_namespace orelse "";
        if (given.type_names) |typed| declared.type_names = .{ .prefix = typed.prefix orelse "", .suffix = typed.suffix orelse "", .mapping = typed.mapping orelse .{} };
        if (given.field_names) |entries| {
            var why: engine.Refusal = .{};
            const roots = engine.remotes.rootNames(self.arena, declared.sdl, .{ .arena = self.arena, .into = &why }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.mark(path, .blocked, try self.print("the service's schema cannot be read: {s}", .{why.message}));
            };
            var query: ?schema.metadata.RemoteSchema.Renaming = null;
            var mutation: ?schema.metadata.RemoteSchema.Renaming = null;
            for (entries) |entry| {
                // A service's subscriptions are not published.
                if (roots.subscription != null and std.mem.eql(u8, entry.parent_type, roots.subscription.?)) continue;
                const given_names: schema.metadata.RemoteSchema.Renaming = .{ .prefix = entry.prefix orelse "", .suffix = entry.suffix orelse "", .mapping = entry.mapping orelse .{} };
                const slot = if (std.mem.eql(u8, entry.parent_type, roots.query))
                    &query
                else if (roots.mutation != null and std.mem.eql(u8, entry.parent_type, roots.mutation.?))
                    &mutation
                else {
                    if ((try declared.field_names.map.getOrPut(self.arena, entry.parent_type)).found_existing)
                        return self.mark(path, .blocked, "a type is named twice");
                    declared.field_names.map.getPtr(entry.parent_type).?.* = given_names;
                    continue;
                };
                if (slot.* != null) return self.mark(path, .blocked, "a type is named twice");
                slot.* = given_names;
            }
            declared.root_fields = query orelse .{};
            declared.mutation_fields = mutation orelse .{};
        }
        try self.mark(path, .converted, "");
    }

    /// What `role` may use of a service: its own permission, or as v2 gives an
    /// inherited role, the one its parents agree on.
    fn remotePermission(self: *Converter, declared: []const schema.metadata.RemoteSchema.Permission, role: []const u8, depth: usize) union(enum) { none, one: []const u8, differ } {
        for (declared) |permission| if (std.mem.eql(u8, permission.role, role)) return .{ .one = permission.sdl };
        const composed = for (self.inherited.items) |item| {
            if (std.mem.eql(u8, item.name, role)) break item;
        } else return .none;
        if (depth > self.inherited.items.len) return .none;
        var agreed: ?[]const u8 = null;
        for (composed.roles) |parent| switch (self.remotePermission(declared, parent, depth + 1)) {
            .none => {},
            .differ => return .differ,
            .one => |sdl| {
                if (agreed) |first| if (!std.mem.eql(u8, first, sdl)) return .differ;
                agreed = sdl;
            },
        };
        return if (agreed) |sdl| .{ .one = sdl } else .none;
    }

    /// v2's `to_remote_schema`, whose `$column` names a database column.
    fn remoteJoin(self: *Converter, table: usize, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const name = try self.required(&object, "name") orelse return;
        try object.mark("name", .converted, "");
        try object.ignore("comment", "comments are not published");
        var definition = try self.fields(try object.take("definition") orelse .null, try object.at("definition")) orelse return;
        try object.finish();
        if (try definition.take("to_source")) |into| {
            try definition.finish();
            return self.sourceJoin(table, name, into, try definition.at("to_source"));
        }
        const given = try definition.take("to_remote_schema") orelse {
            try self.mark(definition.path, .blocked, "a relationship to a remote schema or to a table, as to_remote_schema or to_source");
            return;
        };
        try definition.finish();
        var target = try self.fields(given, try definition.at("to_remote_schema")) orelse return;
        const remote = try self.required(&target, "remote_schema") orelse return;
        try target.mark("remote_schema", .converted, "");
        const columns = try target.take("lhs_fields") orelse .null;
        try target.mark("lhs_fields", .converted, "");
        const field = try target.take("remote_field") orelse .null;
        try target.finish();
        for (self.remotes.items) |found| {
            if (std.mem.eql(u8, found.declared.name, remote)) break;
        } else return self.mark(try target.at("remote_schema"), .blocked, "names a remote schema that was not converted");
        var listed: std.ArrayListUnmanaged([]const u8) = .empty;
        for (try self.items(columns, try target.at("lhs_fields"))) |column| {
            if (column != .string) return self.mark(try target.at("lhs_fields"), .blocked, "expected column names");
            try listed.append(self.arena, column.string);
        }
        const bound = try self.joinTemplate(table, listed.items, field, 0) orelse
            return self.mark(try target.at("remote_field"), .blocked, "a $ value that is not one of lhs_fields, or a value nested too deeply");
        try self.joins.append(self.arena, .{ .source = self.tables.items[table].collection, .name = name, .remote_schema = remote, .field = bound });
        try target.mark("remote_field", .converted, "a role whose permission presets a bound argument does not have the field");
    }

    /// The template with each `$column` in the column's API name.
    fn joinTemplate(self: *Converter, table: usize, columns: []const []const u8, value: Value, depth: usize) Allocator.Error!?Value {
        if (depth > 32) return null;
        switch (value) {
            .string => |text| {
                if (!std.mem.startsWith(u8, text, "$")) return value;
                if (!contains(columns, text[1..])) return null;
                return .{ .string = try self.print("${s}", .{self.apiColumn(table, text[1..])}) };
            },
            .array => |list| {
                var out: std.json.Array = .init(self.arena);
                for (list.items) |item| try out.append(try self.joinTemplate(table, columns, item, depth + 1) orelse return null);
                return .{ .array = out };
            },
            .object => |object| {
                var out: ObjectMap = .empty;
                for (object.keys(), object.values()) |key, item|
                    try out.put(self.arena, key, try self.joinTemplate(table, columns, item, depth + 1) orelse return null);
                return .{ .object = out };
            },
            else => return value,
        }
    }

    fn inheritRemotes(self: *Converter) Allocator.Error!void {
        for (self.remotes.items) |*remote| {
            const declared = remote.declared.roles;
            var all: std.ArrayListUnmanaged(schema.metadata.RemoteSchema.Permission) = .empty;
            try all.appendSlice(self.arena, declared);
            for (self.inherited.items) |composed| {
                for (declared) |permission| {
                    if (std.mem.eql(u8, permission.role, composed.name)) break;
                } else switch (self.remotePermission(declared, composed.name, 0)) {
                    .none => {},
                    .one => |sdl| try all.append(self.arena, .{ .role = composed.name, .sdl = sdl }),
                    .differ => try self.mark(remote.path, .ignored, try self.print("role {s} has none of it: its parents' permissions differ", .{composed.name})),
                }
            }
            remote.declared.roles = all.items;
        }
    }

    /// v2's `request_transform`, version 2, or null once absent or blocked.
    fn requestTransform(self: *Converter, definition: *Fields, handler: []const u8) Allocator.Error!?schema.metadata.RequestTransform {
        const value = try definition.take("request_transform") orelse return null;
        const path = try definition.at("request_transform");
        if (isEmpty(value)) {
            try self.mark(path, .ignored, "empty");
            return null;
        }
        const Declared = struct {
            version: u32,
            template_engine: []const u8 = "Kriti",
            method: ?[]const u8 = null,
            url: ?[]const u8 = null,
            query_params: ?std.json.ArrayHashMap([]const u8) = null,
            body: ?struct {
                action: enum { transform, remove, x_www_form_urlencoded },
                template: ?[]const u8 = null,
                form_template: ?std.json.ArrayHashMap([]const u8) = null,
            } = null,
            request_headers: ?struct {
                add_headers: ?std.json.ArrayHashMap([]const u8) = null,
                remove_headers: ?[]const []const u8 = null,
            } = null,
        };
        const declared = std.json.parseFromValueLeaky(Declared, self.arena, value, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.mark(path, .blocked, "only a version 2 transform with text query parameters is read");
            return null;
        };
        var out: schema.metadata.RequestTransform = .{ .method = declared.method, .url = declared.url, .query_params = declared.query_params };
        var complete = declared.version == 2 and std.mem.eql(u8, declared.template_engine, "Kriti");
        // v2 sends no query written into the URL template.
        if (declared.url) |template| out.url = withoutQuery(template);
        if (declared.request_headers) |headers| {
            if (headers.add_headers) |added| out.add_headers = added;
            out.remove_headers = headers.remove_headers orelse &.{};
        }
        if (declared.body) |body| switch (body.action) {
            .remove => out.remove_body = true,
            .transform => {
                out.body = body.template;
                complete = complete and body.template != null;
            },
            .x_www_form_urlencoded => {
                out.form = body.form_template;
                complete = complete and body.form_template != null;
            },
        };
        var why: engine.Refusal = .{ .message = "only version 2, in Kriti, with a template for each body that is changed, is read" };
        const sound = if (engine.transform.check(self.arena, out, handler, &.{}, .{ .arena = self.arena, .into = &why })) |_| complete else |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :blk false;
        };
        try self.mark(path, if (sound) .converted else .blocked, if (sound) "" else try self.print("{f}", .{why}));
        return if (sound) out else null;
    }

    /// `template` up to a `?` outside its substitutions.
    fn withoutQuery(template: []const u8) []const u8 {
        var depth: usize = 0;
        var at: usize = 0;
        while (at < template.len) : (at += 1) {
            if (std.mem.startsWith(u8, template[at..], "{{")) depth += 1;
            if (std.mem.startsWith(u8, template[at..], "}}")) depth -|= 1;
            if (depth == 0 and template[at] == '?') return template[0..at];
        }
        return template;
    }

    fn responseTransform(self: *Converter, definition: *Fields) Allocator.Error!?[]const u8 {
        const value = try definition.take("response_transform") orelse return null;
        const path = try definition.at("response_transform");
        if (isEmpty(value)) {
            try self.mark(path, .ignored, "empty");
            return null;
        }
        const Declared = struct {
            version: u32,
            template_engine: []const u8 = "Kriti",
            body: struct { action: enum { transform }, template: []const u8 },
        };
        const template: ?[]const u8 = blk: {
            const declared = std.json.parseFromValueLeaky(Declared, self.arena, value, .{}) catch |err|
                if (err == error.OutOfMemory) return error.OutOfMemory else break :blk null;
            if (declared.version != 2 or !std.mem.eql(u8, declared.template_engine, "Kriti")) break :blk null;
            _ = engine.transform.parseJson(self.arena, declared.body.template) catch |err|
                if (err == error.OutOfMemory) return error.OutOfMemory else break :blk null;
            break :blk declared.body.template;
        };
        try self.mark(path, if (template != null) .converted else .blocked, if (template != null) "" else "only a version 2 body template that substitutes is read");
        return template;
    }

    fn required(self: *Converter, object: *Fields, key: []const u8) Allocator.Error!?[]const u8 {
        const value = try object.take(key) orelse .null;
        if (value == .string) return value.string;
        try self.mark(try object.at(key), .blocked, "expected text");
        return null;
    }

    /// v2 serves one operation under `/api/rest/` by any listed method. Under
    /// `/api/v1/` a read is a GET and a write is never one.
    fn restEndpoint(self: *Converter, path: []const u8, methods_path: []const u8, name: []const u8, url: []const u8, methods: []const Value, query: []const u8) Allocator.Error!void {
        const parsed = graphql_parser.parse(self.arena, query) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.mark(path, .blocked, "its query does not parse");
        };
        if (parsed.operations.len != 1) return self.mark(path, .blocked, "its query must be one operation");
        const operation = parsed.operations[0];
        if (operation.operation_type == .subscription) return self.mark(path, .blocked, "a route cannot answer a subscription");
        const writes = operation.operation_type == .mutation;
        const unwrap = if (operation.selection_set.len == 1 and operation.selection_set[0] == .field)
            operation.selection_set[0].field.alias orelse operation.selection_set[0].field.name
        else
            return self.mark(path, .blocked, "a route under /api/v1/ answers one root field; split the operation");

        var old: std.ArrayListUnmanaged([]const u8) = .empty;
        for (methods) |method| {
            if (method != .string) return self.mark(methods_path, .blocked, "expected text");
            try old.append(self.arena, method.string);
        }
        // A read sent in a body moves to the query string, where a list or an
        // object cannot go.
        const reads_get = for (old.items) |method| {
            if (std.mem.eql(u8, method, "GET")) break true;
        } else false;
        if (!writes and !reads_get) for (operation.variable_definitions) |variable| {
            const bare = std.mem.trimEnd(u8, variable.type_name, "!");
            if (std.mem.startsWith(u8, bare, "[") or std.mem.endsWith(u8, bare, "_exp") or oneOf(bare, &.{ "json", "jsonb" }))
                return self.mark(methods_path, .blocked, "a read takes its variables from the URL, which cannot carry this one");
        };

        const trimmed = std.mem.trimStart(u8, url, "/");
        var route: std.ArrayListUnmanaged(u8) = .empty;
        try route.appendSlice(self.arena, engine.endpoints.prefix);
        var segments = std.mem.splitScalar(u8, trimmed, '/');
        var first = true;
        while (segments.next()) |segment| {
            if (!first) try route.append(self.arena, '/');
            first = false;
            if (std.mem.startsWith(u8, segment, ":")) {
                try route.print(self.arena, "{{{s}}}", .{segment[1..]});
            } else try route.appendSlice(self.arena, segment);
        }

        for (old.items, 0..) |method, index| {
            const served = if (writes) method else "GET";
            try self.routes.append(self.arena, .{
                .from = try self.print("{s} /api/rest/{s}", .{ method, trimmed }),
                .to = try self.print("{s} {s}", .{ served, route.items }),
                .unwrap = unwrap,
            });
            // One GET replaces every method a read had.
            if (!writes and index != 0) continue;
            try self.endpoints.append(self.arena, .{ path, .{
                .name = if (old.items.len == 1 or !writes) name else try self.print("{s}_{s}", .{ name, served }),
                .method = served,
                .path = route.items,
                .query = query,
            } });
        }
    }

    /// A query is stored for the endpoints that name it. Without an allow list
    /// a collection restricts nothing, so an unused one is dropped.
    fn introspection(self: *Converter, value: ?Value) Allocator.Error!void {
        var object = try self.fields(value orelse return, "graphql_schema_introspection") orelse return;
        const listed = try object.take("disabled_for_roles");
        for (try self.items(listed, "graphql_schema_introspection.disabled_for_roles")) |role| {
            if (role == .string) try self.unintrospectable.append(self.arena, role.string) else try self.mark("graphql_schema_introspection", .blocked, "expected role names");
        }
        try object.mark("disabled_for_roles", .converted, "");
        try object.finish();
    }

    /// v2's `api_limits`, each restated in `limits` or blocking.
    fn apiLimits(self: *Converter, value: ?Value) Allocator.Error!void {
        const given = value orelse return;
        if (isEmpty(given)) return self.mark("api_limits", .ignored, "empty");
        var object = try self.fields(given, "api_limits") orelse return;
        const disabled = try object.take("disabled") orelse .null;
        if (disabled == .bool and disabled.bool) return self.mark("api_limits", .ignored, "switched off");
        try object.mark("disabled", .converted, "");
        // v2 counts object levels, and `depth` the fields under them too.
        try self.apiLimit(&object, "depth_limit", "depth", 1, "one more than v2's: the fields count as a level");
        try self.apiLimit(&object, "time_limit", "timeout_seconds", 0, "within the server's own request time limit");
        try self.apiLimit(&object, "batch_limit", "batch", 0, "a batch never holds more than 10");
        try self.apiLimit(&object, "node_limit", "objects", 0, "counted as v2 does: the fields with a selection");
        if (try object.take("rate_limit")) |rate_value| if (!isEmpty(rate_value)) {
            const path = try object.at("rate_limit");
            var rate = try self.fields(rate_value, path) orelse return;
            if (try rate.take("global")) |entry| if (entry != .null) {
                try self.rateLimit(&self.limits, entry, path);
            };
            if (try rate.take("per_role")) |per_role| if (per_role != .null) {
                if (per_role != .object) return self.mark(path, .blocked, "expected an object");
                for (per_role.object.keys(), per_role.object.values()) |role, entry|
                    try self.rateLimit(try self.roleLimits(role), entry, path);
            };
            try rate.finish();
            try self.mark(path, .converted, "counted in fixed minutes, not a sliding one");
        };
        try object.finish();
    }

    fn apiLimit(self: *Converter, object: *Fields, key: []const u8, comptime field: []const u8, add: u32, note: []const u8) Allocator.Error!void {
        const value = try object.take(key) orelse return;
        const path = try object.at(key);
        if (isEmpty(value)) return self.mark(path, .ignored, "empty");
        var limit = try self.fields(value, path) orelse return;
        if (try limit.take("global")) |number| if (number != .null) {
            @field(self.limits, field) = try self.atLeastOne(number, add, path);
        };
        if (try limit.take("per_role")) |per_role| if (per_role != .null) {
            if (per_role != .object) return self.mark(path, .blocked, "expected an object");
            for (per_role.object.keys(), per_role.object.values()) |role, number|
                @field(try self.roleLimits(role), field) = try self.atLeastOne(number, add, path);
        };
        try limit.finish();
        try self.mark(path, .converted, note);
    }

    fn roleLimits(self: *Converter, role: []const u8) Allocator.Error!*schema.metadata.Limits {
        const found = try self.role_limits.getOrPut(self.arena, role);
        if (!found.found_existing) found.value_ptr.* = .{};
        return found.value_ptr;
    }

    fn atLeastOne(self: *Converter, value: Value, add: u32, path: []const u8) Allocator.Error!?u32 {
        if (value == .integer and value.integer > 0 and value.integer <= std.math.maxInt(u32) - add)
            return @as(u32, @intCast(value.integer)) + add;
        try self.mark(path, .blocked, "expected a positive number");
        return null;
    }

    /// `unique_params` is `IP` or a list of session variables.
    fn rateLimit(self: *Converter, limits: *schema.metadata.Limits, value: Value, path: []const u8) Allocator.Error!void {
        var entry = try self.fields(value, path) orelse return;
        const unique = try entry.take("unique_params") orelse .null;
        const count = try entry.take("max_reqs_per_min") orelse .null;
        try entry.finish();
        limits.requests_per_minute = try self.atLeastOne(count, 0, path);
        if (isEmpty(unique)) return;
        const refused = "unique_params is IP or a list of x-hasura- session variables";
        if (unique == .string) {
            if (!std.ascii.eqlIgnoreCase(unique.string, "ip")) return self.mark(path, .blocked, refused);
            limits.rate_key = try self.arena.dupe([]const u8, &.{"ip"});
            return;
        }
        if (unique != .array) return self.mark(path, .blocked, refused);
        const variables = try self.arena.alloc([]const u8, unique.array.items.len);
        for (unique.array.items, variables) |item, *variable| {
            if (item != .string or !std.ascii.startsWithIgnoreCase(item.string, "x-hasura-")) return self.mark(path, .blocked, refused);
            variable.* = try std.ascii.allocLowerString(self.arena, item.string);
        }
        limits.rate_key = variables;
    }

    /// One allow list entry: every query of a collection, for some roles.
    fn allowEntry(self: *Converter, value: Value, path: []const u8) Allocator.Error!?struct { []const u8, ?[]const []const u8 } {
        var object = try self.fields(value, path) orelse return null;
        const collection = try self.required(&object, "collection") orelse return null;
        var roles: ?[]const []const u8 = null;
        if (try object.take("scope")) |scope_value| {
            var scope = try self.fields(scope_value, try object.at("scope")) orelse return null;
            const global = try scope.take("global") orelse .null;
            var named: std.ArrayListUnmanaged([]const u8) = .empty;
            for (try self.items(try scope.take("roles"), try scope.at("roles"))) |role| {
                if (role == .string) try named.append(self.arena, role.string) else try self.mark(path, .blocked, "expected role names");
            }
            if (global == .bool and !global.bool) roles = named.items;
            try scope.mark("global", .converted, "");
            try scope.mark("roles", .converted, "");
            try scope.finish();
        }
        try object.mark("collection", .converted, "enforced here; v2 enforces it only with HASURA_GRAPHQL_ENABLE_ALLOWLIST");
        try object.mark("scope", .converted, "");
        try object.finish();
        return .{ collection, roles };
    }

    fn rest(self: *Converter, collections: ?Value, endpoints: ?Value, allowlist: ?Value) Allocator.Error!void {
        const Query = struct { path: []const u8, text: []const u8, used: bool = false };
        var queries: std.StringArrayHashMapUnmanaged(Query) = .empty;
        for (try self.items(collections, "query_collections"), 0..) |item, index| {
            const path = try self.print("query_collections[{d}]", .{index});
            var object = try self.fields(item, path) orelse continue;
            const collection = try self.required(&object, "name") orelse continue;
            try object.ignore("comment", "a comment");
            var definition = try self.fields(try object.take("definition") orelse .null, try object.at("definition")) orelse continue;
            for (try self.items(try definition.take("queries"), try definition.at("queries")), 0..) |entry, position| {
                const at = try self.print("{s}.definition.queries[{d}]", .{ path, position });
                var query = try self.fields(entry, at) orelse continue;
                const name = try self.required(&query, "name") orelse continue;
                const source_text = try self.required(&query, "query") orelse continue;
                try query.ignore("comment", "a comment");
                try query.finish();
                // Neither name can contain the separator.
                const key = try std.mem.concat(self.arena, u8, &.{ collection, "\x00", name });
                const slot = try queries.getOrPut(self.arena, key);
                if (slot.found_existing) try self.mark(at, .blocked, "two queries share a name");
                slot.value_ptr.* = .{ .path = at, .text = source_text };
            }
            try definition.finish();
            try object.finish();
        }

        for (try self.items(endpoints, "rest_endpoints"), 0..) |item, index| {
            const path = try self.print("rest_endpoints[{d}]", .{index});
            var object = try self.fields(item, path) orelse continue;
            const name = try self.required(&object, "name") orelse continue;
            const url = try self.required(&object, "url") orelse continue;
            try object.ignore("comment", "a comment");
            var definition = try self.fields(try object.take("definition") orelse .null, try object.at("definition")) orelse continue;
            var reference = try self.fields(try definition.take("query") orelse .null, try definition.at("query")) orelse continue;
            const collection = try self.required(&reference, "collection_name") orelse continue;
            const query_name = try self.required(&reference, "query_name") orelse continue;
            try reference.finish();
            try definition.finish();
            const methods = try self.items(try object.take("methods"), try object.at("methods"));
            try object.finish();
            const query = queries.getPtr(try std.mem.concat(self.arena, u8, &.{ collection, "\x00", query_name })) orelse {
                try self.mark(try object.at("definition"), .blocked, "names a query that is not in any collection");
                continue;
            };
            query.used = true;
            if (methods.len == 0) try self.mark(try object.at("methods"), .blocked, "an endpoint needs a method");
            try self.restEndpoint(path, try object.at("methods"), name, url, methods, query.text);
        }
        for (try self.items(allowlist, "allowlist"), 0..) |item, index| {
            const entry = try self.allowEntry(item, try self.print("allowlist[{d}]", .{index})) orelse continue;
            const collection, const roles = entry;
            const prefix = try std.mem.concat(self.arena, u8, &.{ collection, "\x00" });
            self.has_allowlist = true;
            for (queries.keys(), queries.values()) |key, *query| {
                if (!std.mem.startsWith(u8, key, prefix)) continue;
                query.used = true;
                try self.allowed.append(self.arena, .{ .query = query.text, .roles = roles });
            }
        }
        for (queries.values()) |query| {
            try self.mark(query.path, if (query.used) .converted else .ignored, if (query.used) "" else "nothing uses it");
        }
    }

    fn source(self: *Converter, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        if (try object.take("name")) |named| if (named == .string) {
            self.source_name = named.string;
        };
        try object.mark("name", .ignored, "the server has one database");
        const kind = try object.take("kind") orelse .null;
        const postgres = kind == .string and (std.mem.eql(u8, kind.string, "postgres") or std.mem.eql(u8, kind.string, "pg"));
        try self.mark(try object.at("kind"), if (postgres) .converted else .blocked, if (postgres) "" else "only PostgreSQL sources are imported");
        if (try object.take("configuration")) |configuration| try self.connection(configuration, try object.at("configuration"));
        for ([_]struct { []const u8, []const u8 }{
            .{ "customization", "root namespaces and name prefixes are not supported" },
            .{ "stored_procedures", "stored procedures are not imported" },
        }) |feature| try object.unused(feature[0], feature[1]);
        self.logic_lists = .{
            .functions = try object.take("functions"),
            .native_queries = try object.take("native_queries"),
            .logical_models = try object.take("logical_models"),
            .path = path,
        };
        const tables = try self.items(try object.take("tables"), try object.at("tables"));
        for (tables, 0..) |table, index| try self.declare(table, try self.print("{s}.tables[{d}]", .{ path, index }));
        try object.finish();
    }

    fn connection(self: *Converter, value: Value, path: []const u8) Allocator.Error!void {
        var configuration = try self.fields(value, path) orelse return;
        if (try configuration.take("connection_info")) |info_value| {
            if (try self.fields(info_value, try configuration.at("connection_info"))) |found| {
                var info = found;
                if (try info.take("database_url")) |url| {
                    const name = if (url == .object and url.object.count() == 1) url.object.get("from_env") else null;
                    if (name != null and name.? == .string) {
                        try self.environment.put(self.arena, name.?.string, {});
                        try info.mark("database_url", .ignored, "set PG_GQL_DB_* from this environment variable");
                    } else try info.mark("database_url", .blocked, "connection details are stored in metadata; use from_env");
                }
                const isolation = try info.take("isolation_level");
                if (isolation) |level| {
                    const committed = level == .string and std.mem.eql(u8, level.string, "read-committed");
                    try info.mark("isolation_level", if (committed) .ignored else .blocked, if (committed) "the default" else "only read-committed is supported");
                }
                for ([_][]const u8{ "use_prepared_statements", "pool_settings", "ssl_configuration" }) |key|
                    try info.ignore(key, "a deployment setting");
                try info.finish();
            }
        }
        for ([_][]const u8{ "read_replicas", "connection_template", "connection_set" }) |key|
            try configuration.unused(key, "connection routing is not supported");
        try configuration.finish();
    }

    /// First pass over one table: its names, without which nothing else resolves.
    fn declare(self: *Converter, value: Value, path: []const u8) Allocator.Error!void {
        var object = try self.fields(value, path) orelse return;
        const identity = try object.take("table") orelse .null;
        const named = tableName(identity) orelse return self.mark(path, .blocked, "expected table: {schema, name}");
        const known = for (self.catalog.tables) |row| {
            if (std.mem.eql(u8, row.schema_name, named.schema) and std.mem.eql(u8, row.table_name, named.name)) break true;
        } else false;
        if (!known) return self.mark(path, .blocked, "the table is not in the catalog");
        if (self.find(named.schema, named.name) != null) return self.mark(path, .blocked, "the table is tracked twice");
        try self.mark(try object.at("table"), .converted, "");
        var rows: std.ArrayListUnmanaged(schema.ColumnRow) = .empty;
        for (self.catalog.columns) |row|
            if (std.mem.eql(u8, row.schema_name, named.schema) and std.mem.eql(u8, row.table_name, named.name)) try rows.append(self.arena, row);

        var table: Table = .{
            .rows = rows.items,
            .path = path,
            .fields = object,
            .schema_name = named.schema,
            .name = named.name,
            .tracked = if (std.mem.eql(u8, named.schema, "public")) named.name else try self.print("{s}.{s}", .{ named.schema, named.name }),
            .collection = try schema.collectionName(self.arena, named.schema, named.name),
        };
        if (try table.fields.take("configuration")) |configuration| {
            if (try self.fields(configuration, try table.fields.at("configuration"))) |found| {
                var settings = found;
                if (try settings.take("custom_name")) |custom| {
                    if (custom == .string and custom.string.len != 0) {
                        table.collection = custom.string;
                        table.renamed = true;
                        try settings.mark("custom_name", .converted, "");
                    } else try settings.mark("custom_name", if (isEmpty(custom)) .ignored else .blocked, "expected a name");
                }
                try self.columnNames(&table, &settings);
                try self.rootNames(&table, &settings);
                try settings.ignore("comment", "descriptions are not published");
                try settings.finish();
            }
        }
        if (!schema.isName(table.collection))
            try self.mark(path, .blocked, try self.print("'{s}' is no GraphQL name: give the table a custom_name, or untrack it", .{table.collection}));
        if (try table.fields.take("is_enum")) |flag| {
            table.is_enum = flag == .bool and flag.bool;
            const listed = for (self.catalog.enum_values) |row| {
                if (std.mem.eql(u8, row.schema_name, named.schema) and std.mem.eql(u8, row.table_name, named.name)) break true;
            } else false;
            if (table.is_enum and !listed) {
                try table.fields.mark("is_enum", .blocked, try self.print("export the catalog with PG_GQL_EXPORT_ENUM_TABLES={s}", .{table.tracked}));
            } else try table.fields.mark("is_enum", if (table.is_enum) .converted else .ignored, "");
        }
        try self.tables.append(self.arena, table);
    }

    /// The name native metadata gives a function v2 names as `{schema, name}`
    /// or a bare string, once the catalog is known to hold it.
    fn functionName(self: *Converter, value: Value, path: []const u8) Allocator.Error!?[]const u8 {
        const tracked = if (value == .string) value.string else blk: {
            const named = tableName(value) orelse {
                try self.mark(path, .blocked, "expected a function name");
                return null;
            };
            break :blk if (std.mem.eql(u8, named.schema, "public")) named.name else try self.print("{s}.{s}", .{ named.schema, named.name });
        };
        for (self.catalog.functions) |row| if (schema.matchesFunction(tracked, row)) return tracked;
        try self.mark(path, .blocked, try self.print("export the catalog with PG_GQL_EXPORT_FUNCTIONS={s}", .{tracked}));
        return null;
    }

    fn computedFields(self: *Converter, index: usize) Allocator.Error!void {
        const table = &self.tables.items[index];
        const list_path = try table.fields.at("computed_fields");
        for (try self.items(try table.fields.take("computed_fields"), list_path), 0..) |value, position| {
            const path = try self.print("{s}[{d}]", .{ list_path, position });
            var object = try self.fields(value, path) orelse continue;
            const name = try object.take("name") orelse .null;
            const definition = try object.take("definition") orelse .null;
            try object.ignore("comment", "descriptions are not published");
            try object.finish();
            var declared = try self.fields(definition, try object.at("definition")) orelse continue;
            const function = try declared.take("function") orelse .null;
            try declared.unused("table_argument", "the row must be the function's first argument");
            try declared.unused("session_argument", "computed fields take no session argument");
            try declared.finish();
            const found = try self.functionName(function, try declared.at("function")) orelse continue;
            if (name != .string or name.string.len == 0) {
                try self.mark(try object.at("name"), .blocked, "expected a name");
                continue;
            }
            try table.computed.append(self.arena, .{ .source = table.tracked, .name = name.string, .function = found });
            try self.mark(try object.at("name"), .converted, "");
            try self.mark(try declared.at("function"), .converted, "");
        }
    }

    /// Tracked functions, logical models and native queries.
    fn databaseLogic(self: *Converter) Allocator.Error!void {
        const source_path = self.logic_lists.path;
        const functions_path = try self.print("{s}.functions", .{source_path});
        for (try self.items(self.logic_lists.functions, functions_path), 0..) |value, position| {
            const path = try self.print("{s}[{d}]", .{ functions_path, position });
            var object = try self.fields(value, path) orelse continue;
            const identity = try object.take("function") orelse .null;
            const found = try self.functionName(identity, try object.at("function")) orelse continue;
            try self.mark(try object.at("function"), .converted, "");
            var tracked: schema.TrackedFunction = .{ .name = found };
            // As v2: one that may write is a mutation unless it says otherwise.
            for (self.catalog.functions) |row| {
                if (row.is_volatile and schema.matchesFunction(found, row)) tracked.exposed_as = .mutation;
            }
            if (try object.take("configuration")) |configuration| {
                if (try self.fields(configuration, try object.at("configuration"))) |read| {
                    var settings = read;
                    if (try settings.take("exposed_as")) |as| {
                        const writes = tracked.exposed_as == .mutation;
                        const given = if (as == .string) std.meta.stringToEnum(@TypeOf(tracked.exposed_as), as.string) else null;
                        if (given) |value_given| tracked.exposed_as = value_given;
                        if (writes and tracked.exposed_as == .query) {
                            try settings.mark("exposed_as", .blocked, "a volatile function is a mutation here; declare it STABLE if it only reads");
                        } else try settings.mark("exposed_as", if (given != null) .converted else .blocked, "");
                    }
                    if (try settings.take("session_argument")) |argument| {
                        if (argument == .string) tracked.session_argument = argument.string;
                        try settings.mark("session_argument", if (argument == .string) .converted else if (argument == .null) .ignored else .blocked, "");
                    }
                    try settings.unused("custom_name", "a function keeps its default root name");
                    try self.functionRoots(&tracked, &settings);
                    try settings.ignore("response", "the returned rows are answered");
                    try settings.finish();
                }
            }
            const permissions_path = try object.at("permissions");
            for (try self.items(try object.take("permissions"), permissions_path)) |permission| {
                const role = if (permission == .object and permission.object.count() == 1) permission.object.get("role") else null;
                if (role == null or role.? != .string) {
                    try self.mark(permissions_path, .blocked, "expected {role}");
                } else if (tracked.exposed_as == .mutation) {
                    const entry = try self.function_grants.getOrPut(self.arena, role.?.string);
                    if (!entry.found_existing) entry.value_ptr.* = .empty;
                    // The root field's name, which is how a role lists it.
                    const root = if (std.mem.indexOfScalar(u8, found, '.')) |dot|
                        try schema.collectionName(self.arena, found[0..dot], found[dot + 1 ..])
                    else
                        found;
                    try entry.value_ptr.append(self.arena, root);
                    try self.mark(permissions_path, .converted, "");
                } else try self.mark(permissions_path, .ignored, "a query function follows the table's select permission");
            }
            try object.ignore("comment", "descriptions are not published");
            try object.finish();
            try self.functions.append(self.arena, tracked);
        }
        try self.logicalModels();
        try self.nativeQueries();
    }

    fn functionRoots(self: *Converter, tracked: *schema.TrackedFunction, settings: *Fields) Allocator.Error!void {
        const value = try settings.take("custom_root_fields") orelse return;
        const path = try settings.at("custom_root_fields");
        if (isEmpty(value)) return self.mark(path, .ignored, "empty");
        if (value != .object) return self.mark(path, .blocked, "expected root field names");
        for (value.object.keys(), value.object.values()) |key, name| {
            const at = try self.print("{s}.{s}", .{ path, key });
            if (name == .null) {
                try self.mark(at, .ignored, "no name given");
                continue;
            }
            const given = nonEmpty(name);
            var renamed = tracked.root_fields orelse schema.TrackedFunction.RootNames{};
            const known = if (std.mem.eql(u8, key, "function")) &renamed.function else if (std.mem.eql(u8, key, "function_aggregate")) &renamed.function_aggregate else null;
            if (known != null and given != null) {
                known.?.* = given;
                tracked.root_fields = renamed;
            }
            try self.mark(at, if (known != null and given != null) .converted else .blocked, if (known == null) "the operation is not served" else if (given == null) "expected a name" else "");
        }
    }

    fn nonEmpty(value: ?Value) ?[]const u8 {
        const found = value orelse return null;
        return if (found == .string and found.string.len != 0) found.string else null;
    }

    fn logicalModels(self: *Converter) Allocator.Error!void {
        const list_path = try self.print("{s}.logical_models", .{self.logic_lists.path});
        for (try self.items(self.logic_lists.logical_models, list_path), 0..) |value, position| {
            const path = try self.print("{s}[{d}]", .{ list_path, position });
            var object = try self.fields(value, path) orelse continue;
            const name = nonEmpty(try object.take("name"));
            const fields_path = try object.at("fields");
            var columns: std.ArrayListUnmanaged(schema.LogicalModel.Field) = .empty;
            var usable = name != null;
            for (try self.items(try object.take("fields"), fields_path)) |field| {
                const declared = if (field == .object and field.object.count() == 2) field.object.get("type") else null;
                const scalar = if (declared != null and declared.? == .object) nonEmpty(declared.?.object.get("scalar")) else null;
                const nullable = if (declared != null and declared.? == .object) declared.?.object.get("nullable") else null;
                const column = if (field == .object) nonEmpty(field.object.get("name")) else null;
                if (column == null or scalar == null) {
                    usable = false;
                    continue;
                }
                try columns.append(self.arena, .{ .name = column.?, .type = scalar.?, .nullable = nullable == null or nullable.? != .bool or nullable.?.bool });
            }
            try self.mark(fields_path, if (usable) .converted else .blocked, if (usable) "" else "only named scalar fields are supported");
            const granted = try object.take("select_permissions");
            try object.ignore("description", "descriptions are not published");
            try object.finish();
            if (!usable) continue;
            try self.mark(try object.at("name"), .converted, "");
            const model: schema.LogicalModel = .{ .name = name.?, .fields = columns.items };
            try self.logical_models.append(self.arena, model);
            try self.modelPermissions(model, granted, try object.at("select_permissions"));
        }
    }

    fn modelPermissions(self: *Converter, model: schema.LogicalModel, value: ?Value, list_path: []const u8) Allocator.Error!void {
        for (try self.items(value, list_path), 0..) |entry, position| {
            const path = try self.print("{s}[{d}]", .{ list_path, position });
            var object = try self.fields(entry, path) orelse continue;
            const role = try object.take("role") orelse .null;
            const body = try object.take("permission") orelse .null;
            try object.ignore("comment", "descriptions are not published");
            try object.finish();
            if (role != .string or role.string.len == 0 or std.mem.eql(u8, role.string, "admin")) {
                try self.mark(path, .blocked, "expected a role other than admin");
                continue;
            }
            const twice = for (self.model_grants.items) |known| {
                if (std.mem.eql(u8, known.role, role.string) and std.mem.eql(u8, known.grant.collection, model.name)) break true;
            } else false;
            if (twice) {
                try self.mark(path, .blocked, "the role has this permission twice");
                continue;
            }
            try self.mark(try object.at("role"), .converted, "");
            var permission = try self.fields(body, try object.at("permission")) orelse continue;
            const columns_path = try permission.at("columns");
            const list = try self.names(try permission.take("columns") orelse .null);
            const known = list != null and for (list.?) |name| {
                if (self.columnOf(.{ .model = model }, name) == null) break false;
            } else true;
            try self.mark(columns_path, if (known) .converted else .blocked, if (known) "" else "list the fields of the logical model");
            const predicate = try self.rowsOf(&permission, .{ .model = model });
            try permission.finish();
            if (!known or predicate == null) continue;
            try self.model_grants.append(self.arena, .{ .role = role.string, .grant = .{ .collection = model.name, .columns = list.?, .predicate = predicate } });
        }
    }

    fn nativeQueries(self: *Converter) Allocator.Error!void {
        const list_path = try self.print("{s}.native_queries", .{self.logic_lists.path});
        for (try self.items(self.logic_lists.native_queries, list_path), 0..) |value, position| {
            const path = try self.print("{s}[{d}]", .{ list_path, position });
            var object = try self.fields(value, path) orelse continue;
            const name = nonEmpty(try object.take("root_field_name"));
            const code = nonEmpty(try object.take("code"));
            const returns = nonEmpty(try object.take("returns"));
            var arguments: std.ArrayListUnmanaged(schema.NativeQuery.Argument) = .empty;
            var usable = name != null and code != null and returns != null;
            const declared = try object.take("arguments") orelse .null;
            if (declared != .object and declared != .null) usable = false;
            if (declared == .object) for (declared.object.keys(), declared.object.values()) |argument, shape| {
                const kind = if (shape == .object) nonEmpty(shape.object.get("type")) else null;
                const nullable = if (shape == .object) shape.object.get("nullable") else null;
                if (kind == null) {
                    usable = false;
                    continue;
                }
                try arguments.append(self.arena, .{ .name = argument, .type = kind.?, .nullable = nullable != null and nullable.? == .bool and nullable.?.bool });
            };
            try object.unused("object_relationships", "native query relationships are not supported");
            try object.unused("array_relationships", "native query relationships are not supported");
            try object.ignore("description", "descriptions are not published");
            try object.finish();
            for ([_][]const u8{ "root_field_name", "code", "returns", "arguments" }) |key|
                try object.mark(key, if (usable) .converted else .blocked, if (usable) "" else "expected a name, SQL, a logical model and typed arguments");
            if (usable) try self.native_queries.append(self.arena, .{ .name = name.?, .sql = code.?, .returns = returns.?, .arguments = arguments.items });
        }
    }

    /// `column_config.<column>.custom_name`, and the older `custom_column_names`.
    fn columnNames(self: *Converter, table: *Table, settings: *Fields) Allocator.Error!void {
        for ([_]bool{ false, true }) |nested| {
            const key: []const u8 = if (nested) "column_config" else "custom_column_names";
            const value = try settings.take(key) orelse continue;
            const path = try settings.at(key);
            if (isEmpty(value)) {
                try self.mark(path, .ignored, "empty");
                continue;
            }
            const ok = value == .object and for (value.object.keys(), value.object.values()) |column, entry| {
                var name = entry;
                if (nested) {
                    if (entry != .object) break false;
                    const unknown = for (entry.object.keys()) |field| {
                        if (!oneOf(field, &.{ "custom_name", "comment" })) break true;
                    } else false;
                    if (unknown) break false;
                    name = entry.object.get("custom_name") orelse continue;
                }
                if (name != .string or name.string.len == 0 or !table.has(column)) break false;
                const found = try table.columns.map.getOrPut(self.arena, column);
                if (found.found_existing and !std.mem.eql(u8, found.value_ptr.*, name.string)) break false;
                found.value_ptr.* = name.string;
            } else true;
            try self.mark(path, if (ok) .converted else .blocked, if (ok) "" else "expected a name for an existing column");
        }
    }

    fn rootNames(self: *Converter, table: *Table, settings: *Fields) Allocator.Error!void {
        const value = try settings.take("custom_root_fields") orelse return;
        const path = try settings.at("custom_root_fields");
        if (isEmpty(value)) return self.mark(path, .ignored, "empty");
        if (value != .object) return self.mark(path, .blocked, "expected root field names");
        for (value.object.keys(), value.object.values()) |key, entry| {
            const at = try self.print("{s}.{s}", .{ path, key });
            const name = if (entry == .object) entry.object.get("name") orelse .null else entry;
            const served = for (schema.metadata.root_operations) |operation| {
                if (std.mem.eql(u8, key, operation.key)) break true;
            } else false;
            if (name == .null) {
                try self.mark(at, .ignored, "no name given");
            } else if (!served) {
                try self.mark(at, .blocked, "the operation is not served");
            } else if (name != .string or name.string.len == 0) {
                try self.mark(at, .blocked, "expected a name");
            } else {
                try table.roots.map.put(self.arena, key, name.string);
                try self.mark(at, .converted, "");
            }
        }
    }

    fn apiColumn(self: *Converter, index: usize, column: []const u8) []const u8 {
        return self.tables.items[index].columns.map.get(column) orelse column;
    }

    fn apiColumns(self: *Converter, index: usize, columns: []const []const u8) Allocator.Error![]const []const u8 {
        const out = try self.arena.alloc([]const u8, columns.len);
        for (columns, out) |column, *api| api.* = self.apiColumn(index, column);
        return out;
    }

    fn find(self: *Converter, schema_name: []const u8, name: []const u8) ?usize {
        for (self.tables.items, 0..) |table, index| {
            if (std.mem.eql(u8, table.schema_name, schema_name) and std.mem.eql(u8, table.name, name)) return index;
        }
        return null;
    }

    /// The foreign key of `from` on exactly these columns.
    fn foreignKey(self: *Converter, from: *const Table, columns: []const []const u8) Allocator.Error!?struct {
        schema_name: []const u8,
        name: []const u8,
        pairs: []const schema.metadata.Metadata.ColumnPair,
    } {
        for (self.catalog.foreign_keys) |candidate| {
            if (!std.mem.eql(u8, candidate.schema_name, from.schema_name) or !std.mem.eql(u8, candidate.table_name, from.name)) continue;
            var pairs: std.ArrayListUnmanaged(schema.metadata.Metadata.ColumnPair) = .empty;
            var covered: usize = 0;
            for (self.catalog.foreign_keys) |row| {
                if (!std.mem.eql(u8, row.schema_name, from.schema_name) or !std.mem.eql(u8, row.table_name, from.name) or
                    !std.mem.eql(u8, row.constraint_name, candidate.constraint_name)) continue;
                try pairs.append(self.arena, .{ .source = row.column_name, .target = row.foreign_column_name });
                covered += @intFromBool(contains(columns, row.column_name));
            }
            if (covered == columns.len and pairs.items.len == columns.len)
                return .{ .schema_name = candidate.foreign_schema_name, .name = candidate.foreign_table_name, .pairs = pairs.items };
        }
        return null;
    }

    fn relationships(self: *Converter, index: usize) Allocator.Error!void {
        const table = &self.tables.items[index];
        for ([_]struct { []const u8, ndc_ir.RelationshipType }{
            .{ "object_relationships", .object }, .{ "array_relationships", .array },
        }) |group| {
            const list = try self.items(try table.fields.take(group[0]), try table.fields.at(group[0]));
            for (list, 0..) |value, position| {
                const path = try self.print("{s}.{s}[{d}]", .{ table.path, group[0], position });
                var object = try self.fields(value, path) orelse continue;
                const name = try object.take("name") orelse .null;
                const using = try object.take("using") orelse .null;
                try object.ignore("comment", "descriptions are not published");
                try object.finish();
                if (name != .string or table.relationships.contains(name.string)) {
                    try self.mark(path, .blocked, "expected a unique name");
                    continue;
                }
                const resolved = try self.join(index, group[1], using) orelse {
                    try self.mark(path, .blocked, "the relationship does not resolve to a foreign key or mapping between tracked tables");
                    continue;
                };
                try table.relationships.put(self.arena, name.string, resolved);
                try self.mark(try object.at("name"), .converted, "");
                try self.mark(try object.at("using"), .converted, "");
            }
        }
        if (try table.fields.take("remote_relationships")) |given| {
            const listed = try table.fields.at("remote_relationships");
            if (isEmpty(given)) try table.fields.mark("remote_relationships", .ignored, "empty");
            for (try self.items(given, listed), 0..) |item, at|
                try self.remoteJoin(index, item, try self.print("{s}[{d}]", .{ listed, at }));
        }
    }

    /// v2's join between sources whose other side is this database: the same
    /// as a relationship by column mapping.
    fn sourceJoin(self: *Converter, index: usize, name: []const u8, value: Value, path: []const u8) Allocator.Error!void {
        var target = try self.fields(value, path) orelse return;
        const database = try self.required(&target, "source") orelse return;
        if (!std.mem.eql(u8, database, self.source_name)) return self.mark(path, .blocked, "another database, and there is one per server");
        const named = try target.take("table") orelse .null;
        const kind = try self.required(&target, "relationship_type") orelse return;
        const mapping = try target.take("field_mapping") orelse .null;
        try target.finish();
        var using: ObjectMap = .empty;
        var manual: ObjectMap = .empty;
        try manual.put(self.arena, "remote_table", named);
        try manual.put(self.arena, "column_mapping", mapping);
        try using.put(self.arena, "manual_configuration", .{ .object = manual });
        const array = std.mem.eql(u8, kind, "array");
        if (!array and !std.mem.eql(u8, kind, "object")) return self.mark(path, .blocked, "expected object or array");
        const resolved = try self.join(index, if (array) .array else .object, .{ .object = using }) orelse
            return self.mark(path, .blocked, "the mapping does not resolve between tracked tables");
        const table = &self.tables.items[index];
        // v2 answers a join over a null column with null, a list with [].
        if (array) for (resolved.columns) |pair| {
            for (self.catalog.columns) |row| {
                if (std.mem.eql(u8, row.schema_name, table.schema_name) and std.mem.eql(u8, row.table_name, table.name) and
                    std.mem.eql(u8, row.column_name, pair.source) and row.nullable)
                    return self.mark(path, .blocked, "to many over a nullable column: v2 answers null where it is null, a relationship []");
            }
        };
        if (table.relationships.contains(name)) return self.mark(path, .blocked, "expected a unique name");
        try table.relationships.put(self.arena, name, resolved);
        try self.mark(path, .converted, "as a relationship by column mapping");
    }

    fn join(self: *Converter, index: usize, kind: ndc_ir.RelationshipType, using: Value) Allocator.Error!?Relationship {
        const table = &self.tables.items[index];
        if (using != .object or using.object.count() != 1) return null;
        if (using.object.get("manual_configuration")) |manual| {
            if (manual != .object) return null;
            for (manual.object.keys()) |key| {
                if (!std.mem.eql(u8, key, "remote_table") and !std.mem.eql(u8, key, "column_mapping") and
                    !(std.mem.eql(u8, key, "insertion_order") and manual.object.get(key).? == .null)) return null;
            }
            const named = tableName(manual.object.get("remote_table") orelse return null) orelse return null;
            const target = self.find(named.schema, named.name) orelse return null;
            const mapping = manual.object.get("column_mapping") orelse return null;
            if (mapping != .object or mapping.object.count() == 0) return null;
            var pairs: std.ArrayListUnmanaged(schema.metadata.Metadata.ColumnPair) = .empty;
            for (mapping.object.keys(), mapping.object.values()) |from, to| {
                if (to != .string or !table.has(from) or !self.tables.items[target].has(to.string)) return null;
                try pairs.append(self.arena, .{ .source = from, .target = to.string });
            }
            return .{ .target = target, .kind = kind, .columns = pairs.items };
        }
        const on = using.object.get("foreign_key_constraint_on") orelse return null;
        // A column, or columns, of this table; or of another table pointing here.
        if (on == .string or on == .array) {
            if (kind != .object) return null;
            const columns = try self.names(on) orelse return null;
            const key = try self.foreignKey(table, columns) orelse return null;
            const target = self.find(key.schema_name, key.name) orelse return null;
            return .{ .target = target, .kind = kind, .columns = key.pairs };
        }
        if (on != .object or on.object.count() != 2) return null;
        const named = tableName(on.object.get("table") orelse return null) orelse return null;
        const target = self.find(named.schema, named.name) orelse return null;
        const columns = try self.names(on.object.get("column") orelse on.object.get("columns") orelse return null) orelse return null;
        const key = try self.foreignKey(&self.tables.items[target], columns) orelse return null;
        if (!std.mem.eql(u8, key.schema_name, table.schema_name) or !std.mem.eql(u8, key.name, table.name)) return null;
        const reversed = try self.arena.alloc(schema.metadata.Metadata.ColumnPair, key.pairs.len);
        for (key.pairs, reversed) |pair, *out| out.* = .{ .source = pair.target, .target = pair.source };
        return .{ .target = target, .kind = kind, .columns = reversed };
    }

    /// A string or a non-empty list of strings.
    fn names(self: *Converter, value: Value) Allocator.Error!?[]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        switch (value) {
            .string => |text| try out.append(self.arena, text),
            .array => |list| for (list.items) |item| {
                if (item != .string or contains(out.items, item.string)) return null;
                try out.append(self.arena, item.string);
            },
            else => return null,
        }
        return if (out.items.len == 0) null else out.items;
    }

    fn permissions(self: *Converter, index: usize) Allocator.Error!void {
        const table = &self.tables.items[index];
        inline for (.{ "select", "insert", "update", "delete" }) |operation| {
            const key = operation ++ "_permissions";
            const list = try self.items(try table.fields.take(key), try table.fields.at(key));
            for (list, 0..) |value, position| {
                const path = try self.print("{s}.{s}[{d}]", .{ table.path, key, position });
                var object = try self.fields(value, path) orelse continue;
                const role = try object.take("role") orelse .null;
                const body = try object.take("permission") orelse .null;
                try object.ignore("comment", "descriptions are not published");
                try object.finish();
                if (role != .string or role.string.len == 0 or std.mem.eql(u8, role.string, "admin")) {
                    try self.mark(path, .blocked, "expected a role other than admin");
                    continue;
                }
                const entry = try table.roles.getOrPut(self.arena, role.string);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                if (@field(entry.value_ptr, operation) != null) {
                    try self.mark(path, .blocked, "the role has this permission twice");
                    continue;
                }
                try self.mark(try object.at("role"), .converted, "");
                @field(entry.value_ptr, operation) = .{ .path = try object.at("permission"), .body = body };
            }
        }
    }

    /// Where in a filter something stands.
    const Within = struct {
        of: Subject,
        /// The filter's own table, where `of` is another that it looks into.
        own: ?Subject = null,
        depth: usize = 0,
        /// Whether v2 finds rows by comparing with null here. It does so by a condition that
        /// is true for them and null for all others, which a `_not` or a check takes otherwise.
        nulls: bool = true,

        fn inside(self: Within, table: usize) Within {
            return .{ .of = .{ .table = table }, .own = self.own orelse self.of, .depth = self.depth + 1 };
        }
    };

    /// A permission's filter or check, whole, or null once blocked.
    fn rule(self: *Converter, value: Value, within: Within, path: []const u8) Allocator.Error!?Value {
        const converted = try self.filter(value, path, within) orelse return null;
        try self.rules.append(self.arena, .{ .path = path, .of = within.of, .value = converted });
        return converted;
    }

    /// The filter that a permission must have.
    fn rowsOf(self: *Converter, permission: *Fields, of: Subject) Allocator.Error!?Value {
        const path = try permission.at("filter");
        const given = try permission.take("filter") orelse {
            try self.mark(path, .blocked, "the permission needs a filter");
            return null;
        };
        try self.mark(path, .converted, "");
        return self.rule(given, .{ .of = of }, path);
    }

    /// A v2 boolean expression as a native predicate, or null once blocked.
    fn filter(self: *Converter, value: Value, path: []const u8, within: Within) Allocator.Error!?Value {
        if (value != .object) {
            try self.mark(path, .blocked, "expected a filter object");
            return null;
        }
        if (within.depth == 30) {
            try self.mark(path, .blocked, "the filter is more than 30 levels deep");
            return null;
        }
        var out: ObjectMap = .empty;
        var ok = true;
        for (value.object.keys(), value.object.values()) |key, operand| {
            const at = try self.print("{s}.{s}", .{ path, key });
            const name = try self.spelled(key);
            const column = self.columnOf(within.of, name);
            const term = (if (column) |found|
                try self.comparisons(operand, at, within, within.nulls and found.nullable)
            else
                try self.conditionOf(name, operand, at, within)) orelse {
                ok = false;
                continue;
            };
            // No operators on a column are no condition to v2.
            if (column != null and term.object.count() == 0) continue;
            if (!try self.once(&out, if (column) |found| found.name else name, term, at)) ok = false;
        }
        return if (ok) .{ .object = out } else null;
    }

    fn conditionOf(self: *Converter, name: []const u8, operand: Value, path: []const u8, within: Within) Allocator.Error!?Value {
        var beneath = within;
        beneath.depth += 1;
        if (oneOf(name, &.{ "_and", "_or" })) {
            if (operand != .array) {
                try self.mark(path, .blocked, "expected a list");
                return null;
            }
            var terms = std.json.Array.init(self.arena);
            for (operand.array.items, 0..) |term, position|
                try terms.append(try self.filter(term, try self.print("{s}[{d}]", .{ path, position }), beneath) orelse continue);
            return if (terms.items.len == operand.array.items.len) .{ .array = terms } else null;
        }
        if (std.mem.eql(u8, name, "_not")) {
            beneath.nulls = false;
            return self.filter(operand, path, beneath);
        }
        if (std.mem.eql(u8, name, "_exists")) return self.existsFilter(operand, path, within);
        if (within.of == .table) {
            const table = &self.tables.items[within.of.table];
            if (table.relationships.get(name)) |relationship| return self.filter(operand, path, within.inside(relationship.target));
            for (table.computed.items) |field| if (std.mem.eql(u8, field.name, name)) return self.comparisons(operand, path, within, false);
        }
        try self.mark(path, .blocked, "not a column, relationship or supported operator");
        return null;
    }

    /// A column's name here, and whether it may be null.
    fn columnOf(self: *Converter, of: Subject, name: []const u8) ?struct { name: []const u8, nullable: bool } {
        switch (of) {
            .table => |index| for (self.tables.items[index].rows) |row|
                if (std.mem.eql(u8, row.column_name, name)) return .{ .name = self.apiColumn(index, name), .nullable = row.nullable },
            .model => |model| for (model.fields) |field| if (std.mem.eql(u8, field.name, name)) return .{ .name = name, .nullable = field.nullable },
        }
        return null;
    }

    /// `_exists` names a tracked table, which the role need not read.
    fn existsFilter(self: *Converter, value: Value, path: []const u8, within: Within) Allocator.Error!?Value {
        const target = found: {
            if (value != .object or value.object.count() != 2 or value.object.get("_where") == null) break :found null;
            const named = tableName(value.object.get("_table") orelse break :found null) orelse break :found null;
            break :found self.find(named.schema, named.name);
        } orelse {
            try self.mark(path, .blocked, "expected a tracked _table and a _where filter");
            return null;
        };
        var out: ObjectMap = .empty;
        try out.put(self.arena, "_table", .{ .string = self.tables.items[target].collection });
        const where = try self.filter(value.object.get("_where").?, try self.print("{s}._where", .{path}), within.inside(target)) orelse return null;
        try out.put(self.arena, "_where", where);
        return .{ .object = out };
    }

    /// v2's operators on one column. Whether the column has them, and what they
    /// take, is the engine's to say: see `judge`. For `nulls` see `Within`.
    fn comparisons(self: *Converter, given: Value, path: []const u8, within: Within, nulls: bool) Allocator.Error!?Value {
        var out: ObjectMap = .empty;
        // v2 takes a value by itself as the one to be equal to.
        if (given != .object) {
            const name, const value = try self.comparison("_eq", given, path, within, nulls) orelse return null;
            try out.put(self.arena, name, value);
            return .{ .object = out };
        }
        var ok = true;
        for (given.object.keys(), given.object.values()) |key, operand| {
            const at = try self.print("{s}.{s}", .{ path, key });
            const name, const value = try self.comparison(try self.spelled(key), operand, at, within, nulls) orelse {
                ok = false;
                continue;
            };
            if (!try self.once(&out, name, value, at)) ok = false;
        }
        return if (ok) .{ .object = out } else null;
    }

    /// One operator, by its name here, and what it compares with.
    fn comparison(self: *Converter, name: []const u8, operand: Value, path: []const u8, within: Within, nulls: bool) Allocator.Error!?struct { []const u8, Value } {
        if (operand == .null and oneOf(name, &.{ "_eq", "_neq" })) {
            if (nulls) return .{ "_is_null", .{ .bool = std.mem.eql(u8, name, "_eq") } };
            try self.mark(path, .blocked, "in v2, comparing with null decides nothing here; use _is_null");
            return null;
        }
        if (std.mem.eql(u8, name, "_cast") and operand == .object) {
            var types: ObjectMap = .empty;
            for (operand.object.keys(), operand.object.values()) |scalar, compared| {
                // PostgreSQL's name in v2, and the schema's here.
                const read = if (std.mem.eql(u8, scalar, "text")) "String" else scalar;
                try types.put(self.arena, read, try self.comparisons(compared, try self.print("{s}.{s}", .{ path, scalar }), within, nulls) orelse return null);
            }
            return .{ name, .{ .object = types } };
        }
        if (oneOf(name, &.{ "_st_d_within", "_st_3d_d_within" }) and operand == .object) {
            var parts: ObjectMap = .empty;
            for (operand.object.keys(), operand.object.values()) |part, value|
                try parts.put(self.arena, part, try self.operandOf(value, try self.print("{s}.{s}", .{ path, part })) orelse return null);
            return .{ name, .{ .object = parts } };
        }
        if (engine.rules.columnOperator(name) != null) return .{ name, try self.otherColumn(operand, path, within) orelse return null };
        return .{ name, try self.operandOf(operand, path) orelse return null };
    }

    /// The column that one is compared with, by its name here: of the same table, or
    /// after a `$` of the filter's own.
    fn otherColumn(self: *Converter, value: Value, path: []const u8, within: Within) Allocator.Error!?Value {
        const single = [_]Value{value};
        const parts = try self.arena.dupe(Value, if (value == .array) value.array.items else &single);
        // What is no name the engine refuses, and says why.
        if (parts.len == 0 or parts[parts.len - 1] != .string) return value;
        const last = &parts[parts.len - 1].string;
        const of = if (parts.len == 1) within.of else within.own orelse within.of;
        last.* = (self.columnOf(of, last.*) orelse {
            try self.mark(path, .blocked, "it compares with a column that is not in the catalog");
            return null;
        }).name;
        return if (value == .array) .{ .array = .fromOwnedSlice(self.arena, parts) } else parts[0];
    }

    /// `{"session": name}` for a session variable, which in v2 is the whole of a
    /// value and never part of one, or the value as it is.
    fn operandOf(self: *Converter, value: Value, path: []const u8) Allocator.Error!?Value {
        if (value == .string) {
            // The second is how v1 wrote it, and v2 still reads it so.
            const claim = if (isSession(value.string))
                try std.ascii.allocLowerString(self.arena, value.string)
            else if (std.ascii.eqlIgnoreCase(value.string, "REQ_USER_ID"))
                "x-hasura-user-id"
            else
                return value;
            if (!schema.metadata.validSessionClaimName(claim)) {
                try self.mark(path, .blocked, "a rule cannot read this session variable");
                return null;
            }
            return try engine.rules.variable(self.arena, claim);
        }
        if (looksBound(value)) {
            try self.mark(path, .blocked, "the engine would read some of this value as a session variable");
            return null;
        }
        return value;
    }

    /// v2 takes `$eq` for `_eq` too, and `_ne` for `_neq`.
    fn spelled(self: *Converter, key: []const u8) Allocator.Error![]const u8 {
        const name = if (key.len != 0 and key[0] == '$') try self.print("_{s}", .{key[1..]}) else key;
        if (std.mem.eql(u8, name, "_cne")) return "_cneq";
        return if (std.mem.eql(u8, name, "_ne")) "_neq" else name;
    }

    /// Puts what two spellings may both have named, which no object can hold.
    fn once(self: *Converter, out: *ObjectMap, name: []const u8, value: Value, path: []const u8) Allocator.Error!bool {
        const entry = try out.getOrPut(self.arena, name);
        if (entry.found_existing) try self.mark(path, .blocked, "the same condition is written twice, under two names") else entry.value_ptr.* = value;
        return !entry.found_existing;
    }

    /// Marks each rule and preset that the engine would refuse, where it stood in
    /// the source.
    fn judge(self: *Converter, model: *const schema.SchemaModel) Allocator.Error!void {
        var claims: std.StringHashMapUnmanaged(void) = .empty;
        for (self.rules.items) |given| {
            var why: engine.Refusal = .{};
            const compiler: engine.rules.Compiler = .{ .arena = self.arena, .model = model, .reasons = .{ .arena = self.arena, .into = &why }, .claims = &claims };
            self.compile(compiler, given) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidGrant => try self.mark(try self.print("{s}{s}", .{ given.path, why.path[1..] }), .blocked, why.message),
            };
        }
    }

    fn compile(self: *Converter, compiler: engine.rules.Compiler, given: Rule) engine.rules.Error!void {
        const collection, const value = switch (given.of) {
            .model => |logical| .{ logical.name, given.value },
            .table => |index| of: {
                const name = self.tables.items[index].collection;
                const column = given.column orelse break :of .{ name, given.value };
                const object = compiler.model.object_types.get(compiler.model.collections.get(name).?.object_type).?;
                // One of a type unknown here is refused with the grant that writes it.
                const field = object.fields.get(column) orelse return;
                _ = try compiler.compared(.{ .value = field }, given.value, &.{});
                return;
            },
        };
        _ = try compiler.rule(collection, value, &.{});
    }

    /// Explicit, existing columns, by their names here. v2's `*` would grant columns
    /// added later.
    fn columnList(self: *Converter, object: *Fields, index: usize) Allocator.Error!?[]const []const u8 {
        const value = try object.take("columns") orelse .null;
        const path = try object.at("columns");
        if (value == .string and std.mem.eql(u8, value.string, "*")) {
            try self.mark(path, .blocked, "wildcard columns; list them");
            return null;
        }
        const list = try self.names(value) orelse {
            try self.mark(path, .blocked, "expected a non-empty column list");
            return null;
        };
        for (list) |column| if (!self.tables.items[index].has(column)) {
            try self.mark(path, .blocked, "a column is not in the catalog");
            return null;
        };
        try self.mark(path, .converted, "");
        return try self.apiColumns(index, list);
    }

    /// What a write sets columns to, by their names here.
    const Presets = struct {
        fixed: std.json.ArrayHashMap(Value) = .{},
        session: std.json.ArrayHashMap([]const u8) = .{},

        /// The columns that are left to the caller.
        fn without(self: Presets, arena: Allocator, columns: []const []const u8) Allocator.Error![]const []const u8 {
            var out: std.ArrayListUnmanaged([]const u8) = .empty;
            for (columns) |column| if (!self.fixed.map.contains(column) and !self.session.map.contains(column)) try out.append(arena, column);
            return out.items;
        }
    };

    fn presets(self: *Converter, object: *Fields, index: usize) Allocator.Error!?Presets {
        var out: Presets = .{};
        const value = try object.take("set") orelse return out;
        const path = try object.at("set");
        if (value == .null or (value == .object and value.object.count() == 0)) {
            try self.mark(path, .ignored, "empty");
            return out;
        }
        if (value != .object) {
            try self.mark(path, .blocked, "expected column presets");
            return null;
        }
        for (value.object.keys(), value.object.values()) |key, preset| {
            const at = try self.print("{s}.{s}", .{ path, key });
            const operand = try self.operandOf(preset, at) orelse return null;
            if (!self.tables.items[index].has(key)) {
                try self.mark(path, .blocked, "a preset column is not in the catalog");
                return null;
            }
            const column = self.apiColumn(index, key);
            if (preset != .null) try self.rules.append(self.arena, .{ .path = at, .of = .{ .table = index }, .column = column, .value = operand });
            if (engine.rules.named(operand)) |claim|
                try out.session.map.put(self.arena, column, claim)
            else
                try out.fixed.map.put(self.arena, column, operand);
        }
        try self.mark(path, .converted, "");
        return out;
    }

    /// Whether the permission is for a trusted backend alone.
    fn backend(self: *Converter, object: *Fields) Allocator.Error!bool {
        const value = try object.take("backend_only") orelse return false;
        if (value != .bool) {
            try self.mark(try object.at("backend_only"), .blocked, "expected true or false");
            return false;
        }
        try self.mark(try object.at("backend_only"), if (value.bool) .converted else .ignored, if (value.bool) "" else "the default");
        return value.bool;
    }

    /// `validate_input`, or null once absent or blocked. A hook is never
    /// dropped: what cannot be asked the same way stops the import.
    fn inputValidation(self: *Converter, permission: *Fields) Allocator.Error!?schema.metadata.Validation {
        const value = try permission.take("validate_input") orelse return null;
        const path = try permission.at("validate_input");
        if (value == .null) {
            try self.mark(path, .ignored, "empty");
            return null;
        }
        const found = self.validationFrom(value) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.mark(path, .blocked, switch (err) {
                error.TemplatedUrl => "the URL is an environment template; state it",
                error.InsecureUrl => "the webhook must be https or loopback",
                error.ReservedName => "a header reads a PG variable",
                else => "expected an http webhook with a URL, headers, a timeout of 1 to 60 seconds and forward_client_headers",
            });
            return null;
        };
        for (found.headers) |header| {
            if (header.value_from_env) |name| try self.environment.put(self.arena, name, {});
        }
        try self.mark(path, .converted, "");
        return found;
    }

    fn validationFrom(self: *Converter, value: Value) !schema.metadata.Validation {
        const Declared = struct {
            type: []const u8,
            definition: struct {
                url: []const u8,
                headers: []const schema.metadata.Validation.Header = &.{},
                timeout: u32 = 10,
                forward_client_headers: bool = false,
            },
        };
        const declared = (std.json.parseFromValueLeaky(Declared, self.arena, value, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unsupported,
        });
        if (!std.mem.eql(u8, declared.type, "http")) return error.Unsupported;
        const url = declared.definition.url;
        if (std.mem.indexOf(u8, url, "{{") != null) return error.TemplatedUrl;
        if (!engine.validation.secureUrl(url)) return error.InsecureUrl;
        const hook: schema.metadata.Validation = .{
            .url = url,
            .headers = declared.definition.headers,
            .timeout_seconds = declared.definition.timeout,
            .forward_client_headers = declared.definition.forward_client_headers,
        };
        for (hook.headers) |header| if (header.value_from_env) |name| {
            if (std.mem.startsWith(u8, name, "PG")) return error.ReservedName;
        };
        engine.validation.check(hook, &.{}, .none) catch return error.Unsupported;
        return hook;
    }

    fn rootFields(self: *Converter, object: *Fields, name: []const u8) Allocator.Error!?[]const schema.metadata.QueryRoot {
        const live = std.mem.eql(u8, name, "subscription_root_fields");
        const value = try object.take(name) orelse return null;
        if (value == .null) return null;
        var out: std.ArrayListUnmanaged(schema.metadata.QueryRoot) = .empty;
        if (value == .array) {
            for (value.array.items) |item| {
                const root = if (item == .string) std.meta.stringToEnum(schema.metadata.QueryRoot, item.string) else null;
                if (root == .select_stream and !live) break;
                try out.append(self.arena, root orelse break);
            } else {
                try object.mark(name, .converted, "");
                return out.items;
            }
        }
        try object.mark(name, .blocked, "expected root field names");
        return null;
    }

    fn selectGrant(self: *Converter, index: usize, role: []const u8, permission: Permission) Allocator.Error!?struct { grant: Grant, filter: Value } {
        const table = &self.tables.items[index];
        var object = try self.fields(permission.body, permission.path) orelse return null;
        const columns = try self.columnList(&object, index);
        const condition = try self.rowsOf(&object, .{ .table = index });
        var grant: Grant = .{ .collection = table.collection, .columns = columns orelse &.{} };
        if (try object.take("limit")) |limit| {
            if (limit == .integer and limit.integer >= 0 and limit.integer <= std.math.maxInt(u32)) {
                grant.limit = @intCast(limit.integer);
                try object.mark("limit", .converted, "");
            } else try object.mark("limit", if (limit == .null) .ignored else .blocked, "expected a row count");
        }
        if (try object.take("allow_aggregations")) |allow| {
            grant.allow_aggregates = allow == .bool and allow.bool;
            try object.mark("allow_aggregations", if (allow == .bool) .converted else .blocked, "");
        }
        // v2 limits returned rows only; the engine also limits what aggregates count.
        if (grant.limit != null and (grant.allow_aggregates or grant.limit.? == 0))
            try self.mark(try object.at("limit"), .blocked, "a row limit with aggregates, or of zero, behaves differently");
        var granted: std.ArrayListUnmanaged([]const u8) = .empty;
        try granted.appendSlice(self.arena, grant.columns);
        if (try object.take("computed_fields")) |value| {
            const path = try object.at("computed_fields");
            for (try self.items(value, path)) |name| {
                const known = name == .string and for (table.computed.items) |field| {
                    if (std.mem.eql(u8, field.name, name.string)) break true;
                } else false;
                if (known) try granted.append(self.arena, name.string);
                try self.mark(path, if (known) .converted else .blocked, if (known) "" else "not a computed field of this table");
            }
        }
        grant.columns = granted.items;
        grant.query_root_fields = try self.rootFields(&object, "query_root_fields");
        grant.subscription_root_fields = try self.rootFields(&object, "subscription_root_fields");
        try object.finish();

        var allowed: std.ArrayListUnmanaged([]const u8) = .empty;
        for (table.relationships.keys(), table.relationships.values()) |name, relationship| {
            const target = self.tables.items[relationship.target].roles.get(role) orelse continue;
            if (target.select != null) try allowed.append(self.arena, name);
        }
        grant.relationships = allowed.items;
        return .{ .grant = grant, .filter = condition orelse return null };
    }

    /// One role's grant on one table. A write states its own rows where they are not
    /// those that the role reads. In a role that others are composed of it always does:
    /// their writes are compared as they are written.
    fn grantFor(self: *Converter, index: usize, role: []const u8, granted: Permissions) Allocator.Error!?Grant {
        const subject: Subject = .{ .table = index };
        const checked: Within = .{ .of = subject, .nulls = false };
        var grant: Grant = .{ .collection = self.tables.items[index].collection, .columns = &.{} };
        // What a write need not say again.
        var read: ?Value = null;
        if (granted.select) |select| {
            const selected = try self.selectGrant(index, role, select) orelse return null;
            grant = selected.grant;
            const writes = granted.insert != null or granted.update != null or granted.delete != null;
            // Writes need a stated scope, even the one that admits every row.
            if (writes or selected.filter.object.count() != 0) grant.predicate = selected.filter;
            if (!self.parents.contains(role)) read = selected.filter;
        }

        var inserted: ?Value = null;
        if (granted.insert) |permission| {
            var object = try self.fields(permission.body, permission.path) orelse return null;
            const columns = try self.columnList(&object, index);
            const set = try self.presets(&object, index);
            const given = try object.take("check") orelse .null;
            const check: ?Value = if (given == .null) .{ .object = .empty } else try self.rule(given, checked, try object.at("check"));
            grant.insert_backend_only = try self.backend(&object);
            grant.insert_validation = try self.inputValidation(&object);
            try object.mark("check", .converted, try self.leniency(index, check));
            try object.finish();
            if (columns != null and set != null and check != null) {
                grant.insert_columns = try set.?.without(self.arena, columns.?);
                grant.insert_presets = set.?.fixed;
                grant.insert_session_presets = set.?.session;
                if (read == null or !equal(read.?, check.?)) grant.insert_scope = check;
                inserted = check;
                if (grant.insert_columns.?.len == 0) try self.mark(permission.path, .blocked, "every insert column is preset");
            }
        }

        if (granted.update) |permission| {
            var object = try self.fields(permission.body, permission.path) orelse return null;
            const columns = try self.columnList(&object, index);
            const set = try self.presets(&object, index);
            const rows = try self.rowsOf(&object, subject);
            const given = try object.take("check") orelse .null;
            const check = if (given == .null) null else try self.rule(given, checked, try object.at("check"));
            grant.update_backend_only = try self.backend(&object);
            grant.update_validation = try self.inputValidation(&object);
            try object.mark("check", .converted, try self.leniency(index, check));
            try object.finish();
            if (columns != null and set != null and rows != null) {
                grant.update_columns = try set.?.without(self.arena, columns.?);
                grant.update_presets = set.?.fixed;
                grant.update_session_presets = set.?.session;
                // With no filter of its own, an update also keeps a row among those that are read.
                const shared = read != null and equal(read.?, rows.?) and (read.?.object.count() == 0 or (check != null and equal(read.?, check.?)));
                if (!shared) grant.update_filter = rows.?;
                // An upsert holds a row it updates to the insert's check, unless the update has one, be
                // it one that admits every row.
                if (check) |stated| {
                    if (!shared or !equal(read.?, stated) or (inserted != null and !equal(inserted.?, stated))) grant.update_predicate = stated;
                }
                if (grant.update_columns.?.len == 0) try self.mark(permission.path, .blocked, "every update column is preset");
            }
        }

        if (granted.delete) |permission| {
            var object = try self.fields(permission.body, permission.path) orelse return null;
            const rows = try self.rowsOf(&object, subject);
            grant.allow_delete = true;
            grant.delete_backend_only = try self.backend(&object);
            grant.delete_validation = try self.inputValidation(&object);
            try object.finish();
            if (rows != null and (read == null or !equal(read.?, rows.?))) grant.delete_filter = rows;
        }
        return grant;
    }

    /// What to say of a check that a null column makes neither true nor false. v2 lets
    /// such a row be written, as a CHECK constraint does. This engine does not, as
    /// PostgreSQL's row security does not.
    fn leniency(self: *Converter, index: usize, given: ?Value) Allocator.Error![]const u8 {
        const check = given orelse return "";
        var named: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.tables.items[index].rows) |row| {
            const column = self.apiColumn(index, row.column_name);
            if (row.nullable and Outcomes.of(check, column).neither) try named.append(self.arena, column);
        }
        if (named.items.len == 0) return "";
        return self.print("v2 also writes a row where one of these is null, and here the check refuses it: {s}", .{try std.mem.join(self.arena, ", ", named.items)});
    }

    fn among(self: *Converter, defined: std.StringHashMapUnmanaged(void), wanted: []const []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        for (wanted) |name| if (defined.contains(name)) try out.append(self.arena, name);
        return out.items;
    }

    fn run(self: *Converter, bundle: load.Bundle) Allocator.Error!?[]const u8 {
        for (bundle.unread) |file| try self.mark(file, .blocked, "the file is not part of the metadata");
        try self.document(bundle.metadata);
        for (0..self.tables.items.len) |index| try self.relationships(index);
        try self.resolveLinks();
        for (0..self.tables.items.len) |index| try self.computedFields(index);
        try self.databaseLogic();
        for (0..self.tables.items.len) |index| try self.permissions(index);

        var roles: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(Grant)) = .empty;
        for (0..self.tables.items.len) |index| {
            const table = &self.tables.items[index];
            for (table.roles.keys(), table.roles.values()) |role, granted| {
                const grant = try self.grantFor(index, role, granted) orelse continue;
                const entry = try roles.getOrPut(self.arena, role);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.arena, grant);
            }
            if (try table.fields.take("event_triggers")) |given| {
                const listed = try table.fields.at("event_triggers");
                if (isEmpty(given)) try table.fields.mark("event_triggers", .ignored, "empty");
                for (try self.items(given, listed), 0..) |item, at|
                    try self.eventTrigger(index, item, try self.print("{s}[{d}]", .{ listed, at }));
            }
            if (try table.fields.take("apollo_federation_config")) |given| {
                const enabled = if (given == .object and given.object.count() == 1) given.object.get("enable") else null;
                table.is_entity = enabled != null and enabled.? == .string and std.mem.eql(u8, enabled.?.string, "v1");
                if (table.is_entity)
                    try table.fields.mark("apollo_federation_config", .converted, "a role that cannot read the whole key does not have the entity")
                else
                    try table.fields.mark("apollo_federation_config", if (isEmpty(given)) .ignored else .blocked, if (isEmpty(given)) "empty" else "only enable: v1 is read");
            }
            try table.fields.finish();
        }
        for (self.model_grants.items) |granted| {
            const entry = try roles.getOrPut(self.arena, granted.role);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(self.arena, granted.grant);
        }
        // v2 lets a role call an action while it has no table permission.
        for (self.actions.items) |declared| for (declared.roles) |role| {
            for (self.inherited.items) |composed| {
                if (std.mem.eql(u8, composed.name, role)) break;
            } else {
                const entry = try roles.getOrPut(self.arena, role);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
            }
        };
        for (self.remotes.items) |remote| for (remote.declared.roles) |permission| {
            for (self.inherited.items) |composed| {
                if (std.mem.eql(u8, composed.name, permission.role)) break;
            } else {
                const entry = try roles.getOrPut(self.arena, permission.role);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
            }
        };
        try self.inheritRemotes();
        try self.numericStrings(roles);
        return self.assemble(roles);
    }

    /// Names the readable `numeric` columns of each table: v2 answers them as
    /// JSON numbers and this engine as strings, which a client can mistake
    /// without an error, such as by sorting them as text.
    fn numericStrings(self: *Converter, roles: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(Grant))) Allocator.Error!void {
        for (self.tables.items, 0..) |*table, index| {
            var named: std.ArrayListUnmanaged([]const u8) = .empty;
            for (table.rows) |row| {
                if (!std.mem.startsWith(u8, row.pg_type, "numeric")) continue;
                const column = self.apiColumn(index, row.column_name);
                const read = found: for (roles.values()) |grants| {
                    for (grants.items) |grant| if (std.mem.eql(u8, grant.collection, table.collection) and contains(grant.columns, column)) break :found true;
                } else false;
                if (read) try named.append(self.arena, column);
            }
            if (named.items.len == 0) continue;
            // Not a path of the input, so it classifies nothing else.
            try self.mark(try self.print("{s}#numeric", .{table.path}), .converted, try self.print(
                "numeric columns answer as strings, where v2 answers numbers; a client that compares or sorts them must convert them: {s}",
                .{try std.mem.join(self.arena, ", ", named.items)},
            ));
        }
    }

    /// The native metadata, or null where something is blocked. The engine judges the
    /// rules even then, so that one report has all there is to say of them.
    fn assemble(self: *Converter, roles: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(Grant))) Allocator.Error!?[]const u8 {
        var metadata: schema.metadata.Metadata = .{ .version = 1, .tables = &.{} };
        const tracked = try self.arena.alloc([]const u8, self.tables.items.len);
        for (self.tables.items, tracked) |table, *out| {
            out.* = table.tracked;
            if (table.renamed) try metadata.collection_names.map.put(self.arena, table.tracked, table.collection);
            if (table.columns.map.count() != 0) try metadata.column_names.map.put(self.arena, table.tracked, table.columns);
            if (table.roots.map.count() != 0) try metadata.root_fields.map.put(self.arena, table.tracked, table.roots);
        }
        metadata.tables = tracked;
        var enums: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.tables.items) |table| if (table.is_enum) try enums.append(self.arena, table.tracked);
        metadata.enum_tables = enums.items;
        var entities: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.tables.items) |table| if (table.is_entity) try entities.append(self.arena, table.collection);
        metadata.entities = entities.items;
        metadata.event_triggers = self.event_triggers.items;
        if (tracked.len == 0) {
            if (self.blocked == 0) try self.mark("sources", .blocked, "no tracked tables");
            return null;
        }

        // Relationships the engine derives from foreign keys are not declared again.
        const derived = schema.buildTrackedSchemaModel(self.arena, self.catalog, .{
            .tables = tracked,
            .collection_names = metadata.collection_names,
            .enum_tables = metadata.enum_tables,
            .column_names = metadata.column_names,
        }) catch |err| {
            if (self.blocked == 0) try self.mark("sources[0].tables", .blocked, try self.print("the catalog cannot be compiled: {t}", .{err}));
            return null;
        };
        var declared: std.ArrayListUnmanaged(schema.metadata.Metadata.Relationship) = .empty;
        for (self.tables.items, 0..) |table, index| {
            for (table.relationships.keys(), table.relationships.values()) |name, joined| {
                var relationship = joined;
                const pairs = try self.arena.dupe(schema.metadata.Metadata.ColumnPair, joined.columns);
                for (pairs) |*pair| pair.* = .{ .source = self.apiColumn(index, pair.source), .target = self.apiColumn(joined.target, pair.target) };
                relationship.columns = pairs;
                const target = self.tables.items[relationship.target].collection;
                const existing = if (derived.relationships.get(table.collection)) |map| map.get(name) else null;
                if (existing) |found| {
                    var same = found.relationship_type == relationship.kind and std.mem.eql(u8, found.target_collection, target) and
                        found.column_mapping.count() == relationship.columns.len;
                    for (relationship.columns) |pair| {
                        const mapped = found.column_mapping.get(pair.source) orelse "";
                        same = same and std.mem.eql(u8, mapped, pair.target);
                    }
                    if (same) continue;
                    // The declaration is the API's; the key's own relationship keeps its qualified name.
                    try self.mark(table.path, .converted, try self.print("relationship {s} takes the name a foreign key would derive", .{name}));
                }
                try declared.append(self.arena, .{ .source = table.collection, .name = name, .target = target, .kind = relationship.kind, .columns = relationship.columns });
            }
        }
        metadata.relationships = declared.items;
        var computed: std.ArrayListUnmanaged(schema.TrackedComputedField) = .empty;
        for (self.tables.items) |table| try computed.appendSlice(self.arena, table.computed.items);
        metadata.computed_fields = computed.items;
        metadata.functions = self.functions.items;
        metadata.native_queries = self.native_queries.items;
        metadata.logical_models = self.logical_models.items;
        const list = try self.arena.alloc(schema.metadata.Role, roles.count());
        for (roles.keys(), roles.values(), list) |name, grants, *out| {
            const functions = if (self.function_grants.get(name)) |list_of| list_of.items else &.{};
            out.* = .{ .name = name, .select = grants.items, .functions = functions };
        }
        metadata.roles = list;
        metadata.inherited_roles = self.inherited.items;
        metadata.action_types = self.action_types.items;
        metadata.actions = self.actions.items;
        const remotes = try self.arena.alloc(schema.metadata.RemoteSchema, self.remotes.items.len);
        for (self.remotes.items, remotes) |remote, *out| out.* = remote.declared;
        metadata.remote_schemas = remotes;
        metadata.remote_relationships = self.joins.items;
        // Only roles that have permissions here can be named.
        var defined: std.StringHashMapUnmanaged(void) = .empty;
        for (list) |role| try defined.put(self.arena, role.name, {});
        for (self.inherited.items) |role| try defined.put(self.arena, role.name, {});
        if (self.has_allowlist) {
            var allowed: std.ArrayListUnmanaged(schema.metadata.Allowed) = .empty;
            for (self.allowed.items) |entry| {
                var scoped = entry;
                if (entry.roles) |named| scoped.roles = try self.among(defined, named);
                try allowed.append(self.arena, scoped);
            }
            metadata.allowlist = allowed.items;
        }
        metadata.introspection_disabled = try self.among(defined, self.unintrospectable.items);
        metadata.limits.global = self.limits;
        var limited = self.role_limits.iterator();
        while (limited.next()) |own| {
            if (defined.contains(own.key_ptr.*)) {
                try metadata.limits.roles.map.put(self.arena, own.key_ptr.*, own.value_ptr.*);
            } else try self.mark("api_limits", .ignored, try self.print("role {s} has no permission here", .{own.key_ptr.*}));
        }
        var columns: std.ArrayListUnmanaged(schema.NativeColumnRow) = .empty;
        for (metadata.native_queries) |query| for (metadata.logical_models) |logical| {
            if (!std.mem.eql(u8, logical.name, query.returns)) continue;
            for (logical.fields) |field| try columns.append(self.arena, .{ .query = query.name, .column = field.name, .pg_type = field.type });
        };
        var catalog = self.catalog;
        if (columns.items.len != 0) catalog.native_columns = columns.items;
        var why: engine.Refusal = .{};
        const model = engine.compileModel(self.arena, .{ .rows = catalog, .metadata = metadata }, &why) catch |err|
            return if (self.blocked == 0) self.rejected(err, why) else null;
        try self.judge(&model);
        if (self.blocked != 0) return null;
        // Each endpoint is judged alone first, so a refusal names it.
        const project = engine.compileProject(self.arena, .{ .rows = catalog, .metadata = metadata }, &why) catch |err| return self.rejected(err, why);
        const declarations = try self.arena.alloc(schema.metadata.Endpoint, self.endpoints.items.len);
        for (self.endpoints.items, declarations) |endpoint, *out| {
            const path, out.* = endpoint;
            if (engine.endpoints.check(self.arena, &project.model, &project.types, &project.roles, out.*, &.{}, .{ .arena = self.arena, .into = &why })) |_| {
                try self.mark(path, .converted, "errors are answered as problem documents");
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try self.mark(path, .blocked, try self.print("the engine rejects the endpoint: {f}", .{why}));
            }
        }
        metadata.endpoints = declarations;
        if (self.blocked != 0) return null;

        const json = try std.json.Stringify.valueAlloc(self.arena, metadata, .{ .whitespace = .indent_1, .emit_null_optional_fields = false });
        // The engine has the last word, so nothing is written that would not start.
        const parsed = schema.metadata.parseReasoned(self.arena, json, .{ .arena = self.arena, .into = &why }) catch |err| return self.rejected(err, why);
        _ = engine.compileProject(self.arena, .{ .rows = catalog, .metadata = parsed }, &why) catch |err| return self.rejected(err, why);
        return json;
    }

    fn rejected(self: *Converter, err: anyerror, why: engine.Refusal) Allocator.Error!?[]const u8 {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try self.mark("sources[0]", .blocked, try self.print("the engine rejects the converted project: {f}", .{engine.Rejected{ .err = err, .why = why }}));
        return null;
    }
};

fn tableName(value: Value) ?struct { schema: []const u8, name: []const u8 } {
    if (value != .object or value.object.count() != 2) return null;
    const namespace = value.object.get("schema") orelse return null;
    const name = value.object.get("name") orelse return null;
    if (namespace != .string or name != .string) return null;
    return .{ .schema = namespace.string, .name = name.string };
}

fn isTrue(value: ?Value) bool {
    return value != null and value.? == .bool and value.?.bool;
}

/// Unset in every way v2 writes it.
fn isEmpty(value: Value) bool {
    return switch (value) {
        .null => true,
        .bool => |set| !set,
        .string => |text| text.len == 0,
        .array => |list| list.items.len == 0,
        .object => |object| for (object.values()) |item| {
            if (!isEmpty(item)) break false;
        } else true,
        else => false,
    };
}

fn isSession(text: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(text, "x-hasura-");
}

/// Whether `value`, or something in it, is written as rules here write a session
/// variable. In v2 that is JSON like any other.
fn looksBound(value: Value) bool {
    if (engine.rules.named(value) != null) return true;
    return switch (value) {
        .array => |list| for (list.items) |item| {
            if (looksBound(item)) break true;
        } else false,
        .object => |object| for (object.values()) |item| {
            if (looksBound(item)) break true;
        } else false,
        else => false,
    };
}

fn oneOf(value: []const u8, allowed: []const []const u8) bool {
    return contains(allowed, value);
}

fn contains(list: []const []const u8, value: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}

fn equal(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .integer => |value| value == b.integer,
        .float => |value| value == b.float,
        .number_string => |value| std.mem.eql(u8, value, b.number_string),
        .string => |value| std.mem.eql(u8, value, b.string),
        .array => |list| list.items.len == b.array.items.len and for (list.items, b.array.items) |x, y| {
            if (!equal(x, y)) break false;
        } else true,
        .object => |object| object.count() == b.object.count() and for (object.keys(), object.values()) |key, x| {
            if (!equal(x, b.object.get(key) orelse break false)) break false;
        } else true,
    };
}

/// What a rule can come to for a row.
const Outcomes = struct {
    yes: bool = false,
    no: bool = false,
    neither: bool = false,

    fn both(a: Outcomes, b: Outcomes) Outcomes {
        return .{
            .yes = a.yes and b.yes,
            .no = a.no or b.no,
            .neither = (a.neither and (b.yes or b.neither)) or (b.neither and a.yes),
        };
    }

    fn not(self: Outcomes) Outcomes {
        return .{ .yes = self.no, .no = self.yes, .neither = self.neither };
    }

    /// Of a converted rule, where `column` is null and nothing else is known.
    fn of(rule: Value, column: []const u8) Outcomes {
        var out: Outcomes = .{ .yes = true };
        for (rule.object.keys(), rule.object.values()) |name, operand| out = out.both(condition(name, operand, column));
        return out;
    }

    fn condition(name: []const u8, operand: Value, column: []const u8) Outcomes {
        if (std.mem.eql(u8, name, "_not")) return of(operand, column).not();
        const any = std.mem.eql(u8, name, "_or");
        if (any or std.mem.eql(u8, name, "_and")) {
            // One of them holds where not all of them fail.
            var out: Outcomes = .{ .yes = true };
            for (operand.array.items) |term| out = out.both(if (any) of(term, column).not() else of(term, column));
            return if (any) out.not() else out;
        }
        const itself = std.mem.eql(u8, name, column);
        // Of a relationship or `_exists` too, which are true or false.
        const unknown: Outcomes = .{ .yes = true, .no = true };
        var out: Outcomes = if (itself) .{ .yes = true } else unknown;
        for (operand.object.keys(), operand.object.values()) |operator, value| {
            const alone: Outcomes = if (itself and std.mem.eql(u8, operator, "_is_null"))
                if (isTrue(value)) .{ .yes = true } else .{ .no = true }
            else if (itself or comparesWith(operator, value, column)) .{ .neither = true } else unknown;
            out = out.both(alone);
        }
        return out;
    }

    /// Whether it is `column` that another is compared with. A check speaks of its own
    /// table until it looks into another.
    fn comparesWith(operator: []const u8, value: Value, column: []const u8) bool {
        if (engine.rules.columnOperator(operator) == null) return false;
        const last = if (value == .array) value.array.getLastOrNull() orelse return false else value;
        return last == .string and std.mem.eql(u8, last.string, column);
    }
};

/// `bundle` and `catalog` must outlive the report, which lives in `arena`.
pub fn convert(arena: Allocator, bundle: load.Bundle, catalog: schema.IntrospectionRows) Allocator.Error!Report {
    var converter: Converter = .{ .arena = arena, .catalog = catalog, .remote_sdls = bundle.remote_sdls };
    const metadata = try converter.run(bundle);
    return .{
        .entries = converter.entries.items,
        .environment = converter.environment.keys(),
        .routes = if (converter.blocked == 0) converter.routes.items else &.{},
        .has_allowlist = converter.has_allowlist,
        .metadata = if (converter.blocked == 0) metadata else null,
    };
}
