const std = @import("std");
const json = @import("json");
const refusal = @import("refusal");
const because = @import("because.zig").because;
const Place = refusal.Place;
const Reasons = refusal.Reasons;
const ndc_ir = @import("ndc_ir");
const model = @import("model.zig");
const introspect = @import("introspect.zig");

/// The longest declaration that anything here reads or writes.
pub const max_bytes = @import("snapshot.zig").max_bytes;

/// `type` names the table's objects in every ID; keep it through renames and
/// list a replaced one under `aliases`.
pub const GlobalId = struct { table: []const u8, type: []const u8, aliases: []const []const u8 = &.{} };

/// A role made of others, as v2's inherited roles. See `engine.inherit`.
pub const InheritedRole = struct {
    name: []const u8,
    roles: []const []const u8,
};

/// A document a role may run. No roles means every role.
pub const Allowed = struct { query: []const u8, roles: ?[]const []const u8 = null };

/// What bounds a role's requests. `depth` counts nested fields, a root field
/// being 1; `nodes` counts every selected field, and `objects` those with a
/// selection, as v2's node limit does; `batch` the entries of one request;
/// `timeout_seconds` shortens the server's request time limit. `rate_key` gives
/// each value of some session variables, or each client address (`ip`), a
/// `requests_per_minute` budget of its own; it is read beside that number.
pub const Limits = struct {
    depth: ?u32 = null,
    nodes: ?u32 = null,
    objects: ?u32 = null,
    batch: ?u32 = null,
    requests_per_minute: ?u32 = null,
    rate_key: ?[]const []const u8 = null,
    timeout_seconds: ?u32 = null,
};

pub const QueryRoot = enum { select, select_by_pk, select_aggregate, select_stream };

/// A webhook asked about a write's input before anything is written, as v2's
/// `validate_input`. See `engine.validation`.
pub const Validation = struct {
    url: []const u8,
    timeout_seconds: u32 = 10,
    headers: []const Header = &.{},
    forward_client_headers: bool = false,

    /// One of `value` and `value_from_env`.
    pub const Header = struct { name: []const u8, value: ?[]const u8 = null, value_from_env: ?[]const u8 = null };
};

pub const SelectGrant = struct {
    /// Set only by composing roles: reads see what any of these grants show,
    /// and the other fields describe writes alone.
    reads: ?[]const SelectGrant = null,
    collection: []const u8,
    columns: []const []const u8,
    relationships: []const []const u8 = &.{},
    allow_aggregates: bool = false,
    /// Writable inputs for ownership-scoped inserts. null denies insertion.
    insert_columns: ?[]const []const u8 = null,
    allow_explicit_owner: bool = false,
    update_columns: ?[]const []const u8 = null,
    allow_delete: bool = false,
    limit: ?u32 = null,
    predicate: ?std.json.Value = null,
    /// Conditions every written row must also satisfy, in `predicate` form.
    insert_predicate: ?std.json.Value = null,
    update_predicate: ?std.json.Value = null,
    /// The rows a write reaches, in `predicate` form, where they are not the
    /// rows the role reads: a new row must match `insert_scope`, and an update
    /// or delete touches only rows matching its filter.
    insert_scope: ?std.json.Value = null,
    update_filter: ?std.json.Value = null,
    delete_filter: ?std.json.Value = null,
    /// The write is offered only to a trusted backend: an administrator
    /// acting as the role who asks for it, as v2's `backend_only`.
    insert_backend_only: bool = false,
    update_backend_only: bool = false,
    delete_backend_only: bool = false,
    insert_validation: ?Validation = null,
    update_validation: ?Validation = null,
    delete_validation: ?Validation = null,
    /// The query root fields the role may use; null is all of them. Rows stay
    /// reachable through relationships either way.
    query_root_fields: ?[]const QueryRoot = null,
    /// The same of subscriptions, whatever queries offer; `[]` is none.
    subscription_root_fields: ?[]const QueryRoot = null,
    insert_presets: std.json.ArrayHashMap(std.json.Value) = .{},
    insert_session_presets: std.json.ArrayHashMap([]const u8) = .{},
    update_presets: std.json.ArrayHashMap(std.json.Value) = .{},
    update_session_presets: std.json.ArrayHashMap([]const u8) = .{},
    owner: ?struct {
        column: []const u8,
        claim: []const u8,
    } = null,
};

pub fn validSessionClaimName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "x-hasura-") and name.len > "x-hasura-".len and
        !std.ascii.eqlIgnoreCase(name, "x-hasura-admin-secret") and
        !std.ascii.eqlIgnoreCase(name, "x-hasura-role");
}

pub const Role = struct {
    name: []const u8,
    select: []const SelectGrant,
    /// Mutation functions this role may call. A query function needs only
    /// select access to the rows it returns, as v2 infers.
    functions: []const []const u8 = &.{},
};

/// A type only actions use, as v2's custom types.
pub const ActionType = struct {
    name: []const u8,
    kind: enum { input, object, @"enum", scalar },
    /// Of an input or an object, each type written as GraphQL writes it.
    fields: []const Field = &.{},
    /// Of an enum.
    values: []const []const u8 = &.{},
    /// Of an object an action answers: tables its values lead to.
    relationships: []const ActionType.Relationship = &.{},

    pub const Field = struct { name: []const u8, type: []const u8 };

    pub const Relationship = struct {
        name: []const u8,
        kind: ndc_ir.RelationshipType,
        /// A collection.
        target: []const u8,
        /// From a field of this type to a column of `target`.
        columns: []const Metadata.ColumnPair,
    };
};

/// v2's request transform, as far as substitution goes. See `engine.transform`.
pub const RequestTransform = struct {
    method: ?[]const u8 = null,
    /// Starts with `{{$base_url}}`, the declared URL; holds no query.
    url: ?[]const u8 = null,
    /// Declared, even empty, they are the whole query; otherwise the declared
    /// URL's stays.
    query_params: ?std.json.ArrayHashMap([]const u8) = null,
    add_headers: std.json.ArrayHashMap([]const u8) = .{},
    remove_headers: []const []const u8 = &.{},
    /// At most one of these three: a JSON template, a form, or no body.
    body: ?[]const u8 = null,
    form: ?std.json.ArrayHashMap([]const u8) = null,
    remove_body: bool = false,
};

/// A field an HTTP handler answers. See `engine.actions`.
pub const Action = struct {
    name: []const u8,
    operation: enum { query, mutation },
    /// Asynchronous: the mutation answers an ID, and the query field of the
    /// same name answers what the handler then said.
    kind: enum { synchronous, asynchronous } = .synchronous,
    /// The handler acts once however often it is sent one `Idempotency-Key`, so
    /// a delivery of unknown outcome may be sent again.
    idempotent: bool = false,
    arguments: []const ActionType.Field = &.{},
    output: []const u8,
    url: []const u8,
    headers: []const Validation.Header = &.{},
    forward_client_headers: bool = false,
    timeout_seconds: u32 = 30,
    request_transform: ?RequestTransform = null,
    /// A JSON template over the handler's answer, as `$body`.
    response_transform: ?[]const u8 = null,
    /// Roles that may call it. The trusted operator always may.
    roles: []const []const u8 = &.{},
};

/// Another GraphQL service whose root fields are answered through this one.
/// See `engine.remotes`.
pub const RemoteSchema = struct {
    name: []const u8,
    url: []const u8,
    /// The service's schema as committed, which is what is published.
    sdl: []const u8,
    headers: []const Validation.Header = &.{},
    forward_client_headers: bool = false,
    timeout_seconds: u32 = 60,
    /// New names for its query and mutation fields, and for its types.
    root_fields: Renaming = .{},
    /// For mutation fields, where they are renamed unlike the query's.
    mutation_fields: ?Renaming = null,
    type_names: Renaming = .{},
    /// New names for the fields of the service's other object and interface
    /// types, by the type's own name.
    field_names: std.json.ArrayHashMap(Renaming) = .{},
    /// Where given, the service's root fields sit under a field of this name,
    /// as v2's namespace does.
    namespace: []const u8 = "",
    /// A role without one of these has none of this service.
    roles: []const Permission = &.{},

    pub const Permission = struct {
        role: []const u8,
        /// What the role may use of `sdl`, in the service's own names. An
        /// argument marked `@preset(value: ...)` is filled in here.
        sdl: []const u8,
    };

    pub const Renaming = struct {
        prefix: []const u8 = "",
        suffix: []const u8 = "",
        /// A name given here replaces the one the prefix and suffix would make.
        mapping: std.json.ArrayHashMap([]const u8) = .{},
    };
};

/// A remote schema's field on a table, as v2's remote relationship.
pub const RemoteRelationship = struct {
    /// The table, by collection name.
    source: []const u8,
    name: []const u8,
    remote_schema: []const u8,
    /// `{"field": {"arguments": {...}, "field": {...}}}`, names the service's
    /// own. A string `$column` is that column of the row.
    field: std.json.Value,
    /// Distinct keys one field of one operation may ask for.
    max_keys: u32 = 1000,
};

/// Changes to a table to be kept and delivered. See `engine.events`.
pub const EventTrigger = struct {
    name: []const u8,
    /// The collection.
    table: []const u8,
    insert: ?Operation = null,
    update: ?Operation = null,
    delete: ?Operation = null,
    /// Where each event is posted. Without one they are recorded and wait for
    /// whatever else reads them.
    url: ?[]const u8 = null,
    headers: []const Validation.Header = &.{},
    request_transform: ?RequestTransform = null,
    /// Attempts after the first, and the wait before each.
    retries: u32 = 0,
    retry_interval_seconds: u32 = 10,
    timeout_seconds: u32 = 60,
    /// The operator may send it a payload of its own.
    manual: bool = false,
    /// Delivered and failed events older than this are removed. Absent keeps
    /// them until they are pruned.
    retention_hours: ?u32 = null,

    pub const Operation = struct {
        /// Of an update: fire only when one of these changes. Absent is any.
        columns: ?[]const []const u8 = null,
        /// What the event keeps of the row. Absent is all of it.
        payload: ?[]const []const u8 = null,
    };
};

/// A REST binding of one stored operation. See `engine.endpoints`.
pub const Endpoint = struct {
    name: []const u8,
    method: []const u8,
    path: []const u8,
    query: []const u8,
    /// `YYYY-MM-DD` after which an `/api/v1/` route may be removed.
    sunset: []const u8 = "",
};

pub const Metadata = struct {
    version: u32,
    /// Which database a query reads, by its caller: the first that matches,
    /// otherwise the replica where there is one. See docs/decisions/0026.
    routing: []const Route = &.{},
    /// When present, a role runs only the documents listed for it.
    allowlist: ?[]const Allowed = null,
    /// Roles that may not read the schema.
    introspection_disabled: []const []const u8 = &.{},
    /// Tables, by collection name, that are Apollo Federation entities.
    entities: []const []const u8 = &.{},
    /// A role's own value replaces the global one.
    limits: struct {
        global: Limits = .{},
        roles: std.json.ArrayHashMap(Limits) = .{},
        /// What becomes of a limited role's request that cannot be counted.
        outage: enum { refuse, admit } = .refuse,
    } = .{},
    tables: []const []const u8,
    /// Tables that also answer `<table>_page` with keyset cursors.
    pages: []const []const u8 = &.{},
    /// Tables whose rows have a `globalId`.
    global_ids: []const GlobalId = &.{},
    collection_names: std.json.ArrayHashMap([]const u8) = .{},
    /// Table to database column to API name, as v2's `custom_name` of a column.
    /// Everything else in this file names columns by their API names.
    column_names: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{},
    /// Table to operation to root field name, as v2's `custom_root_fields`.
    root_fields: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{},
    /// Tracked tables whose rows are an enum's values, as v2's `is_enum`.
    enum_tables: []const []const u8 = &.{},
    functions: []const model.TrackedFunction = &.{},
    computed_fields: []const model.TrackedComputedField = &.{},
    /// What PostgreSQL extensions add to the columns of their types.
    extensions: []const @import("extension.zig").Extension = &.{},
    logical_models: []const model.LogicalModel = &.{},
    native_queries: []const model.NativeQuery = &.{},
    relationships: []const Relationship = &.{},
    roles: []const Role = &.{},
    inherited_roles: []const InheritedRole = &.{},
    endpoints: []const Endpoint = &.{},
    action_types: []const ActionType = &.{},
    actions: []const Action = &.{},
    remote_schemas: []const RemoteSchema = &.{},
    /// Fields of remote schemas on tables.
    remote_relationships: []const RemoteRelationship = &.{},
    event_triggers: []const EventTrigger = &.{},
    /// GraphQL documents clients may name by hash. See `engine.persisted`.
    persisted: []const []const u8 = &.{},

    pub const Route = struct {
        /// The caller's role; `admin` for the administrator. Any, if absent.
        role: ?[]const u8 = null,
        /// Session variables the caller must carry, with these values.
        session: std.json.ArrayHashMap([]const u8) = .{},
        /// Headers the request must carry, with these values; names in any case.
        headers: std.json.ArrayHashMap([]const u8) = .{},
        /// The name of the operation being run.
        operation: ?[]const u8 = null,
        /// `primary`, `replica`, or a connection the server is given.
        to: []const u8,
    };

    pub const Relationship = struct {
        source: []const u8,
        name: []const u8,
        target: []const u8,
        kind: ndc_ir.RelationshipType,
        columns: []const ColumnPair,
    };

    pub const ColumnPair = struct {
        source: []const u8,
        target: []const u8,
    };
};

/// Parse into the arena that will own the resulting schema. Copy strings so
/// callers can release the file buffer before compiling the schema.
pub fn parse(arena: std.mem.Allocator, text: []const u8) !Metadata {
    return parseReasoned(arena, text, .none);
}

/// What `text` says, whose form alone is looked at.
pub fn read(arena: std.mem.Allocator, text: []const u8, reasons: Reasons) !Metadata {
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    var place: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&place);
    return (Reader{ .arena = arena, .scanner = &scanner, .reasons = reasons }).whole(Metadata) catch |err| switch (err) {
        error.SyntaxError, error.UnexpectedEndOfInput => reasons.refuse(err, &.{}, "this is not JSON, by line {d}, column {d}", .{ place.getLine(), place.getColumn() }),
        else => err,
    };
}

/// `parse`, saying what is wrong with what it refuses.
pub fn parseReasoned(arena: std.mem.Allocator, text: []const u8, reasons: Reasons) !Metadata {
    const top: Place = .{};
    const metadata = try read(arena, text, reasons);
    if (metadata.version != 1) return reasons.refuse(error.UnsupportedMetadataVersion, &top.field("version"), "the version must be 1; `pg-gql import` turns metadata of Hasura into it", .{});
    const listed = top.field("tables");
    if (metadata.tables.len == 0) return reasons.refuse(error.NoTrackedTables, &listed, "no table is listed", .{});
    for (metadata.tables, 0..) |table, index| {
        if (table.len == 0) return reasons.refuse(error.EmptyTrackedTable, &listed.item(index), "a table has no name", .{});
    }
    const names = top.field("collection_names");
    for (metadata.collection_names.map.keys(), metadata.collection_names.map.values()) |table, name| {
        if (!model.isName(name)) return reasons.refuse(error.InvalidCollectionName, &names.field(table), "'{s}' is no GraphQL name", .{name});
        if (!tracks(metadata, table)) return reasons.refuse(error.UnknownCollectionNameTarget, &names, "table '{s}' is not in `tables`", .{table});
    }
    for (metadata.column_names.map.keys()) |table| {
        if (!tracks(metadata, table)) return reasons.refuse(error.UnknownTrackedTable, &top.field("column_names"), "table '{s}' is not in `tables`", .{table});
    }
    for (metadata.root_fields.map.keys()) |table| {
        if (!tracks(metadata, table)) return reasons.refuse(error.UnknownTrackedTable, &top.field("root_fields"), "table '{s}' is not in `tables`", .{table});
    }
    const enums = top.field("enum_tables");
    for (metadata.enum_tables, 0..) |table, index| {
        for (metadata.enum_tables[0..index]) |previous| {
            if (std.mem.eql(u8, table, previous)) return reasons.refuse(error.DuplicateTrackedTable, &enums.item(index), "table '{s}' is listed twice", .{table});
        }
        if (!tracks(metadata, table)) return reasons.refuse(error.UnknownTrackedTable, &enums.item(index), "table '{s}' is not in `tables`", .{table});
    }
    return metadata;
}

/// Reads each entry by its type, as `std.json` does, and says what does not fit.
/// An entry is named by its path: the text may be a copy that its author never saw.
const Reader = struct {
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    reasons: Reasons,

    const Error = std.json.ParseError(std.json.Scanner) || error{MetadataTooDeep};

    /// Keys that said what another says, and that other.
    const removed = [_]struct { []const u8, []const u8 }{
        .{ "row_filter", "predicate" },
        .{ "insert_check", "insert_predicate" },
        .{ "update_check", "update_predicate" },
    };

    fn whole(self: Reader, comptime T: type) Error!T {
        const out = try self.read(T, &.{});
        std.debug.assert(try self.scanner.next() == .end_of_document);
        return out;
    }

    fn read(self: Reader, comptime T: type, at: *const Place) Error!T {
        // It calls itself for each list and object inside another, as does what reads a rule.
        if (self.scanner.stackHeight() > json.max_depth) return self.reasons.refuse(error.MetadataTooDeep, &.{}, "it nests lists and objects over {d} deep", .{json.max_depth});
        const found = try self.scanner.peekNextTokenType();
        switch (@typeInfo(T)) {
            .optional => |of| {
                if (found != .null) return try self.read(of.child, at);
                _ = try self.scanner.next();
                return null;
            },
            .pointer => |of| if (of.child != u8) {
                if (found != .array_begin) return self.reasons.refuse(error.UnexpectedToken, at, "expected a list", .{});
                _ = try self.scanner.next();
                var items: std.ArrayListUnmanaged(of.child) = .empty;
                while (try self.scanner.peekNextTokenType() != .array_end)
                    try items.append(self.arena, try self.read(of.child, &at.item(items.items.len)));
                _ = try self.scanner.next();
                return items.toOwnedSlice(self.arena);
            },
            .@"struct" => {
                if (found != .object_begin) return self.reasons.refuse(error.UnexpectedToken, at, "expected an object", .{});
                _ = try self.scanner.next();
                return if (comptime std.meta.hasFn(T, "jsonParse")) self.map(T, at) else self.object(T, at);
            },
            // Any JSON, as a rule is.
            .@"union" => switch (found) {
                .object_begin => return .{ .object = (try self.read(std.json.ArrayHashMap(T), at)).map },
                .array_begin => return .{ .array = .fromOwnedSlice(self.arena, @constCast(try self.read([]const T, at))) },
                else => {},
            },
            else => {},
        }
        return std.json.innerParse(T, self.arena, self.scanner, .{ .allocate = .alloc_always, .max_value_len = self.scanner.input.len }) catch |err| switch (err) {
            error.SyntaxError, error.UnexpectedEndOfInput, error.OutOfMemory => err,
            else => self.reasons.refuse(err, at, "expected " ++ comptime switch (@typeInfo(T)) {
                .bool => "true or false",
                .int => std.fmt.comptimePrint("a whole number from {d} to {d}", .{ std.math.minInt(T), std.math.maxInt(T) }),
                .@"enum" => |of| "one of " ++ listed(of.field_names),
                else => "a string",
            }, .{}),
        };
    }

    /// The next key of the object being read, unless it has ended.
    fn key(self: Reader) Error!?[]const u8 {
        return switch (try self.scanner.nextAlloc(self.arena, .alloc_always)) {
            .object_end => null,
            .allocated_string => |name| name,
            else => unreachable,
        };
    }

    /// An object whose keys are names.
    fn map(self: Reader, comptime T: type, at: *const Place) Error!T {
        var out: T = .{};
        while (try self.key()) |name| {
            const here = at.field(name);
            const entry = try out.map.getOrPut(self.arena, name);
            if (entry.found_existing) return self.twice(&here);
            entry.value_ptr.* = try self.read(@TypeOf(entry.value_ptr.*), &here);
        }
        return out;
    }

    fn object(self: Reader, comptime T: type, at: *const Place) Error!T {
        const of = @typeInfo(T).@"struct";
        var out: T = undefined;
        var given: [of.field_names.len]bool = @splat(false);
        while (try self.key()) |name| {
            const here = at.field(name);
            inline for (of.field_names, of.field_types, &given) |field, Field, *seen| {
                if (std.mem.eql(u8, field, name)) {
                    if (seen.*) return self.twice(&here);
                    seen.* = true;
                    @field(out, field) = try self.read(Field, &here);
                    break;
                }
            } else {
                for (removed) |other| if (std.mem.eql(u8, name, other[0]))
                    return self.reasons.refuse(error.UnknownField, &here, "it was removed: write {{\"column\": {{\"_eq\": value}}}} in '{s}' instead, or nothing if it is empty", .{other[1]});
                return self.reasons.refuse(error.UnknownField, &here, "there is no such key", .{});
            }
        }
        inline for (of.field_names, of.field_types, of.field_attrs, given) |field, Field, attributes, seen| if (!seen) {
            @field(out, field) = attributes.defaultValue(Field) orelse return self.reasons.refuse(error.MissingField, at, "'{s}' is missing", .{field});
        };
        return out;
    }

    fn twice(self: Reader, at: *const Place) Error {
        return self.reasons.refuse(error.DuplicateField, at, "the key is given twice", .{});
    }

    fn listed(comptime names: []const []const u8) []const u8 {
        var out: []const u8 = "'" ++ names[0] ++ "'";
        for (names[1..]) |name| out = out ++ ", '" ++ name ++ "'";
        return out;
    }
};

fn tracks(metadata: Metadata, table: []const u8) bool {
    for (metadata.tables) |tracked| if (std.mem.eql(u8, table, tracked)) return true;
    return false;
}

/// The operations a table's root fields can be renamed by, and the name each
/// has otherwise.
pub const root_operations = [_]struct { key: []const u8, prefix: []const u8, suffix: []const u8 }{
    .{ .key = "select", .prefix = "", .suffix = "" },
    .{ .key = "select_by_pk", .prefix = "", .suffix = model.by_pk_suffix },
    .{ .key = "select_aggregate", .prefix = "", .suffix = "_aggregate" },
    .{ .key = "select_stream", .prefix = "", .suffix = model.stream_suffix },
    .{ .key = "insert", .prefix = "insert_", .suffix = "" },
    .{ .key = "insert_one", .prefix = "insert_", .suffix = "_one" },
    .{ .key = "update", .prefix = "update_", .suffix = "" },
    .{ .key = "update_by_pk", .prefix = "update_", .suffix = model.by_pk_suffix },
    .{ .key = "update_many", .prefix = "update_", .suffix = "_many" },
    .{ .key = "delete", .prefix = "delete_", .suffix = "" },
    .{ .key = "delete_by_pk", .prefix = "delete_", .suffix = model.by_pk_suffix },
};

/// Publishes renamed root fields. Relationships and tables keep their names.
pub fn compileRootNames(arena: std.mem.Allocator, schema: *model.SchemaModel, metadata: Metadata, reasons: Reasons) !void {
    const top: Place = .{};
    const listed = top.field("root_fields");
    for (metadata.root_fields.map.keys(), metadata.root_fields.map.values()) |table, names| {
        var found: ?[]const u8 = null;
        var collections = schema.collections.iterator();
        while (collections.next()) |entry| {
            const row: introspect.TableRow = .{ .schema_name = entry.value_ptr.db_schema, .table_name = entry.value_ptr.db_table };
            if (introspect.matchesTracking(table, row)) found = entry.key_ptr.*;
        }
        const at = listed.field(table);
        const collection = found orelse return reasons.refuse(error.UnknownTrackedTable, &at, "table '{s}' is not tracked", .{table});
        for (names.map.keys(), names.map.values()) |key, published| {
            const operation = for (root_operations) |operation| {
                if (std.mem.eql(u8, key, operation.key)) break operation;
            } else return reasons.refuse(error.UnknownRootOperation, &at, "'{s}' is no root field's key, such as `select` or `insert_one`", .{key});
            if (!model.isName(published)) return reasons.refuse(error.InvalidRootFieldName, &at.field(key), "'{s}' is no GraphQL name", .{published});
            const generated = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ operation.prefix, collection, operation.suffix });
            try schema.root_names.put(arena, generated, published);
        }
    }
}

/// Add validated relationship declarations to a candidate schema before it is
/// published. If compilation fails, discard the candidate's owning arena.
pub fn compileRelationships(arena: std.mem.Allocator, schema: *model.SchemaModel, metadata: Metadata, reasons: Reasons) !void {
    const top: Place = .{};
    const listed = top.field("relationships");
    for (metadata.relationships, 0..) |declaration, index| compileRelationship(arena, schema, declaration) catch |err|
        return reasons.refuse(err, &listed.item(index), "relationship '{s}' of '{s}': {s}", .{ declaration.name, declaration.source, because(err) });
}

fn compileRelationship(arena: std.mem.Allocator, schema: *model.SchemaModel, declaration: Metadata.Relationship) !void {
    const source_collection = schema.collections.get(declaration.source) orelse return error.UnknownRelationshipSource;
    const target_collection = schema.collections.get(declaration.target) orelse return error.UnknownRelationshipTarget;
    const source = schema.object_types.get(source_collection.object_type) orelse return error.UnknownRelationshipSource;
    const target = schema.object_types.get(target_collection.object_type) orelse return error.UnknownRelationshipTarget;

    if (!model.isName(declaration.name)) return error.InvalidRelationshipName;
    const relationships = try schema.relationships.getOrPut(arena, declaration.source);
    if (!relationships.found_existing) relationships.value_ptr.* = .{};
    if (source.fields.contains(declaration.name) or relationships.value_ptr.contains(declaration.name)) {
        return error.DuplicateRelationshipName;
    }
    if (declaration.columns.len == 0) return error.EmptyRelationshipMapping;

    var relationship: ndc_ir.Relationship = .{
        .target_collection = declaration.target,
        .relationship_type = declaration.kind,
    };
    for (declaration.columns) |pair| {
        const from = source.fields.get(pair.source) orelse return error.UnknownRelationshipColumn;
        const to = target.fields.get(pair.target) orelse return error.UnknownRelationshipColumn;
        if (from.array != to.array or !comparable(stored(schema, from.scalar_type), stored(schema, to.scalar_type)))
            return error.IncompatibleRelationshipColumns;
        const mapping = try relationship.column_mapping.getOrPut(arena, pair.source);
        if (mapping.found_existing) return error.DuplicateRelationshipColumn;
        mapping.value_ptr.* = pair.target;
    }
    relationship.declared = !backedByForeignKey(relationships.value_ptr, relationship);
    try relationships.value_ptr.put(arena, declaration.name, relationship);
}

/// Whether a relationship derived from a foreign key joins the same columns.
fn backedByForeignKey(existing: anytype, relationship: ndc_ir.Relationship) bool {
    var others = existing.valueIterator();
    while (others.next()) |other| {
        if (other.declared or other.relationship_type != relationship.relationship_type or
            !std.mem.eql(u8, other.target_collection, relationship.target_collection) or
            other.column_mapping.count() != relationship.column_mapping.count()) continue;
        var pairs = relationship.column_mapping.iterator();
        while (pairs.next()) |pair| {
            const target = other.column_mapping.get(pair.key_ptr.*) orelse break;
            if (!std.mem.eql(u8, target, pair.value_ptr.*)) break;
        } else return true;
    }
    return false;
}

/// An enum table's values are text to PostgreSQL.
fn stored(schema: *const model.SchemaModel, scalar: []const u8) []const u8 {
    return if (schema.enum_types.contains(scalar)) "String" else scalar;
}

/// Whether PostgreSQL can join the two without a cast.
fn comparable(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or (model.isNumberScalar(a) and model.isNumberScalar(b)) or
        (model.isTextScalar(a) and model.isTextScalar(b));
}

test "metadata requires a supported version and explicit tracking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnsupportedMetadataVersion, parse(a,
        \\{"version":2,"tables":["course"]}
    ));
    try std.testing.expectError(error.NoTrackedTables, parse(a,
        \\{"version":1,"tables":[]}
    ));
    try std.testing.expectError(error.UnknownField, parse(a,
        \\{"version":1,"tables":["course"],"permissions":[]}
    ));
}
