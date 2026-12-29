//! A verified identity is pinned to one tenant and placement epoch before
//! anything is planned or a connection is taken. See
//! docs/production/tenancy.md.
//!
//! With a database or schema per tenant, one process serves one tenant. Where
//! tenants share tables it serves them all: each request is pinned to its own,
//! and the engine holds every read and write to that tenant's rows (`Rows`).
//!
//! With a schema per tenant the metadata names logical tables, and `place`
//! binds them to the served tenant's schema. Names a client sees never change.

const std = @import("std");
const schema = @import("schema");
const Place = @import("refusal").Place;
const Reasons = @import("refusal").Reasons;
pub const isolation = @import("isolation.zig");
const Model = isolation.Model;

/// The signed claim that selects a tenant, and the claim row policies read.
pub const claim_name = schema.tenant_claim;

/// Who the caller verifiably is.
pub const Identity = struct { issuer: []const u8, subject: []const u8 };

pub const Query = struct {
    project: []const u8,
    identity: Identity,
    /// The signed tenant claim. Null lets the directory use the only membership.
    tenant: ?[]const u8,
    role: []const u8,
};

pub const Placement = struct {
    tenant: []const u8,
    target: []const u8,
    epoch: u64,
    /// How long the answer may be relied on. A request ends within it.
    valid_ms: u32,
};

pub const ResolveError = error{ Denied, Ambiguous, Unavailable, OutOfMemory };

/// The source of membership and placement. An application may supply its own.
pub const Directory = struct {
    context: *anyopaque,
    resolveFn: *const fn (*anyopaque, std.mem.Allocator, Query) ResolveError!Placement,
};

pub const Tenancy = struct {
    project: []const u8,
    /// The tenant this target holds, and where and when it was placed there.
    /// Empty where tenants share its tables, until a request is pinned.
    tenant: []const u8,
    target: []const u8,
    epoch: u64,
    directory: Directory,
    /// The project's model. A server refuses to start without it.
    isolation: ?Model = null,
    /// Where the served tenant's tables are. Empty: as the metadata names them.
    schema: []const u8 = "",
    /// When set, the only client contract this deployment may serve.
    contract: ?[]const u8 = null,
    /// When set, the migration this tenant must have run before it is served.
    release: ?[]const u8 = null,
    /// Members the application's table registers. The server looks them up; a
    /// host that pins sessions itself supplies a `Directory` instead.
    registered: ?Registration = null,
    /// Set where tenants share tables.
    rows: ?Rows = null,
    /// Tenants anybody may look at, where the application's table lists them.
    public: ?Manifest.Public = null,
    /// Finds one of those for a caller who shows no identity: the query's is
    /// empty. The server sets it from `public`; a host may supply its own.
    public_directory: ?Directory = null,
};

/// Whose each row of a shared table is.
pub const Rows = struct {
    /// The column, by its name in the database, that names a row's tenant.
    column: []const u8,
    /// Tables that call it something else, such as the tenants' own `id`.
    columns: std.json.ArrayHashMap([]const u8) = .{},
    /// Tables every tenant may read and none may write.
    global: []const []const u8 = &.{},

    pub fn isGlobal(self: Rows, table: []const u8) bool {
        for (self.global) |name| if (std.mem.eql(u8, name, table)) return true;
        return false;
    }
};

/// The manifest's `registered` rule, with what decides it besides the table.
pub const Registration = struct {
    issuer: []const u8,
    table: []const u8,
    column: []const u8,
    /// Where tenants share tables: the columns naming the member's tenant and,
    /// if there is one, the role they have in it.
    tenant: ?[]const u8 = null,
    role: ?[]const u8 = null,
    roles: []const []const u8,
    /// Identities the manifest names, which the rule leaves to the list.
    listed: []const Manifest.Member,
    /// Whether the served tenant is open.
    ready: bool,

    /// Whether a row would make this caller a member of `tenant` in this role.
    pub fn admits(self: Registration, query: Query, tenant: []const u8) bool {
        if (!std.mem.eql(u8, query.identity.issuer, self.issuer)) return false;
        if (self.tenant == null) if (query.tenant) |claimed| if (!std.mem.eql(u8, claimed, tenant)) return false;
        for (self.listed) |member| {
            if (std.mem.eql(u8, member.issuer, self.issuer) and std.mem.eql(u8, member.subject, query.identity.subject)) return false;
        }
        for (self.roles) |role| {
            if (std.mem.eql(u8, role, query.role)) return true;
        }
        return false;
    }
};

/// A plain lowercase identifier that is not the server's own.
pub fn isTenantSchema(name: []const u8) bool {
    if (name.len == 0 or name.len > 63 or std.ascii.isDigit(name[0])) return false;
    if (std.mem.startsWith(u8, name, "pg_") or std.mem.eql(u8, name, "information_schema")) return false;
    if (std.mem.eql(u8, name, "pggql_control")) return false;
    for (name) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return false;
    return true;
}

pub const PlaceError = std.mem.Allocator.Error || error{
    UnsafeTenantSchema,
    /// Native queries are not placed in a tenant's schema.
    TenantNativeQuery,
    /// Placed metadata names tables without a schema.
    QualifiedTable,
};

/// The metadata with every table in `tenant_schema`, keeping its public name.
pub fn place(arena: std.mem.Allocator, metadata: schema.metadata.Metadata, tenant_schema: []const u8) PlaceError!schema.metadata.Metadata {
    if (!isTenantSchema(tenant_schema)) return error.UnsafeTenantSchema;
    const public = std.mem.eql(u8, tenant_schema, "public");
    const tables = try arena.alloc([]const u8, metadata.tables.len);
    var names: std.json.ArrayHashMap([]const u8) = .{};
    for (metadata.tables, tables) |table, *placed| {
        if (std.mem.indexOfScalar(u8, table, '.') != null) return error.QualifiedTable;
        placed.* = if (public) table else try std.fmt.allocPrint(arena, "{s}.{s}", .{ tenant_schema, table });
        const name = metadata.collection_names.map.get(table) orelse table;
        if (!std.mem.eql(u8, name, placed.*)) try names.map.put(arena, placed.*, name);
    }
    // Its SQL would name one tenant's tables, or none.
    if (metadata.native_queries.len != 0) return error.TenantNativeQuery;
    const enums = try arena.alloc([]const u8, metadata.enum_tables.len);
    for (metadata.enum_tables, enums) |table, *placed| {
        placed.* = if (public) table else try std.fmt.allocPrint(arena, "{s}.{s}", .{ tenant_schema, table });
    }
    var columns: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{};
    for (metadata.column_names.map.keys(), metadata.column_names.map.values()) |table, renamed| {
        const placed = if (public) table else try std.fmt.allocPrint(arena, "{s}.{s}", .{ tenant_schema, table });
        try columns.map.put(arena, placed, renamed);
    }
    var roots: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{};
    for (metadata.root_fields.map.keys(), metadata.root_fields.map.values()) |table, renamed| {
        const placed = if (public) table else try std.fmt.allocPrint(arena, "{s}.{s}", .{ tenant_schema, table });
        try roots.map.put(arena, placed, renamed);
    }
    var out = metadata;
    out.root_fields = roots;
    out.column_names = columns;
    out.enum_tables = enums;
    out.tables = tables;
    out.collection_names = names;
    return out;
}

pub const ShareError = error{
    /// Its SQL reads whichever rows it likes, and nothing can hold it to a tenant.
    TenantNativeQuery,
    /// A preset would write a row as another tenant's.
    TenantPreset,
    /// No tenant may change what every tenant reads.
    GlobalTableWritten,
} || std.mem.Allocator.Error;

/// The metadata without the tenant column among what a role may write: the
/// engine sets it. `sharing` then holds the compiled project to it.
pub fn share(arena: std.mem.Allocator, metadata: schema.metadata.Metadata, rows: Rows, reasons: Reasons) ShareError!schema.metadata.Metadata {
    const top: Place = .{};
    const all = top.field("roles");
    if (metadata.native_queries.len != 0)
        return reasons.refuse(error.TenantNativeQuery, &top.field("native_queries"), "nothing holds the SQL of '{s}' to one tenant: track a view that has the tenant's column", .{metadata.native_queries[0].name});
    const roles = try arena.dupe(schema.metadata.Role, metadata.roles);
    for (roles) |*role| {
        const grants = try arena.dupe(schema.metadata.SelectGrant, role.select);
        const role_at = all.field(role.name);
        for (grants) |*grant| {
            const at = role_at.field(grant.collection);
            // One that names no table is refused when the project is compiled.
            const table = try tableOf(arena, metadata, grant.collection) orelse continue;
            if (rows.isGlobal(table)) {
                if (grant.insert_columns != null or grant.update_columns != null or grant.allow_delete)
                    return reasons.refuse(error.GlobalTableWritten, &at, "every tenant reads '{s}', so no role writes it: change it by a migration", .{table});
                continue;
            }
            const stored = rows.columns.map.get(table) orelse rows.column;
            const column = if (metadata.column_names.map.get(table) orelse metadata.column_names.map.get(try std.fmt.allocPrint(arena, "public.{s}", .{table}))) |renamed| renamed.map.get(stored) orelse stored else stored;
            grant.insert_columns = try without(arena, grant.insert_columns, column);
            grant.update_columns = try without(arena, grant.update_columns, column);
            const preset = "'{s}' is the tenant, which the server sets";
            inline for (.{ "insert_session_presets", "update_session_presets" }) |key| if (@field(grant, key).map.get(column)) |claim| {
                if (!std.ascii.eqlIgnoreCase(claim, claim_name)) return reasons.refuse(error.TenantPreset, &at.field(key), preset, .{column});
                @field(grant, key).map = try @field(grant, key).map.clone(arena);
                _ = @field(grant, key).map.orderedRemove(column);
            };
            inline for (.{ "insert_presets", "update_presets" }) |key| if (@field(grant, key).map.contains(column))
                return reasons.refuse(error.TenantPreset, &at.field(key), preset, .{column});
            // With nothing left to set there is nothing to update.
            if (grant.update_columns) |left| if (left.len == 0) {
                grant.update_columns = null;
                grant.update_filter = null;
                grant.update_predicate = null;
                grant.update_presets = .{};
                grant.update_session_presets = .{};
                grant.update_validation = null;
            };
        }
        role.select = grants;
    }
    var out = metadata;
    out.roles = roles;
    return out;
}

/// The tracked table a grant means, without `public.`.
fn tableOf(arena: std.mem.Allocator, metadata: schema.metadata.Metadata, collection: []const u8) std.mem.Allocator.Error!?[]const u8 {
    for (metadata.tables) |table| {
        const dot = std.mem.indexOfScalar(u8, table, '.');
        const namespace = if (dot) |at| table[0..at] else "public";
        const plain = if (dot) |at| table[at + 1 ..] else table;
        const name = metadata.collection_names.map.get(table) orelse try schema.collectionName(arena, namespace, plain);
        if (!std.mem.eql(u8, name, collection)) continue;
        return if (std.mem.eql(u8, namespace, "public")) plain else table;
    }
    return null;
}

fn without(arena: std.mem.Allocator, names: ?[]const []const u8, column: []const u8) std.mem.Allocator.Error!?[]const []const u8 {
    const given = names orelse return null;
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (given) |name| if (!std.mem.eql(u8, name, column)) try out.append(arena, name);
    return out.items;
}

/// What a session is pinned to for one request or batch.
pub const Pinned = struct { id: []const u8, epoch: u64, valid_ms: u32 };

pub const PinError = ResolveError || error{ AmbiguousTenant, InvalidIdentity, WrongPlacement, StalePlacement };

/// A caller's claims with the tenant claim set to `pinned`.
pub const Bound = struct { claims: std.json.ObjectMap, pinned: Pinned };

/// Binds a caller to their tenant. `claims` must be verified claims, never
/// request headers.
pub fn pin(arena: std.mem.Allocator, tenancy: *const Tenancy, identity: Identity, role: []const u8, claims: std.json.ObjectMap) PinError!Bound {
    if (identity.issuer.len == 0 or identity.subject.len == 0) return error.InvalidIdentity;

    var claimed: ?[]const u8 = null;
    var bound: std.json.ObjectMap = .empty;
    var entries = claims.iterator();
    while (entries.next()) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, claim_name)) {
            try bound.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            continue;
        }
        if (claimed != null or entry.value_ptr.* != .string or entry.value_ptr.string.len == 0) return error.AmbiguousTenant;
        claimed = entry.value_ptr.string;
    }

    const placement = try tenancy.directory.resolveFn(tenancy.directory.context, arena, .{
        .project = tenancy.project,
        .identity = identity,
        .tenant = claimed,
        .role = role,
    });
    // Checked here too, so an application's own resolver cannot widen access.
    if (claimed) |value| if (!std.mem.eql(u8, value, placement.tenant)) return error.Denied;
    if (placement.tenant.len == 0) return error.Denied;
    if ((tenancy.rows == null and !std.mem.eql(u8, placement.tenant, tenancy.tenant)) or !std.mem.eql(u8, placement.target, tenancy.target))
        return error.WrongPlacement;
    if (placement.epoch != tenancy.epoch or placement.valid_ms == 0) return error.StalePlacement;

    const id = try arena.dupe(u8, placement.tenant);
    try bound.put(arena, claim_name, .{ .string = id });
    return .{ .claims = bound, .pinned = .{ .id = id, .epoch = placement.epoch, .valid_ms = placement.valid_ms } };
}

/// How long an unauthenticated caller's tenant may be relied on: as long as the local directory's answer.
pub const public_valid_ms: u32 = 30_000;

/// What a caller with no identity sees where the operator configured an
/// unauthenticated role: the one tenant this process holds, at the epoch it was
/// placed, as the signed claim that row policies read. Where tenants share
/// tables it is the one `named`, if the application lists it as public. Nothing
/// else the caller sent reaches it.
pub fn publicAccess(arena: std.mem.Allocator, tenancy: *const Tenancy, role: []const u8, named: ?[]const u8) PinError!Bound {
    const id = if (tenancy.rows == null) try arena.dupe(u8, tenancy.tenant) else blk: {
        const directory = tenancy.public_directory orelse return error.Denied;
        const wanted = named orelse return error.AmbiguousTenant;
        const placement = try directory.resolveFn(directory.context, arena, .{
            .project = tenancy.project,
            .identity = .{ .issuer = "", .subject = "" },
            .tenant = wanted,
            .role = role,
        });
        if (placement.tenant.len == 0) return error.Denied;
        if (!std.mem.eql(u8, placement.target, tenancy.target)) return error.WrongPlacement;
        if (placement.epoch != tenancy.epoch) return error.StalePlacement;
        break :blk try arena.dupe(u8, placement.tenant);
    };
    var claims: std.json.ObjectMap = .empty;
    try claims.put(arena, claim_name, .{ .string = id });
    return .{ .claims = claims, .pinned = .{ .id = id, .epoch = tenancy.epoch, .valid_ms = public_valid_ms } };
}

/// The project's declaration and pinned local directory:
/// `{"project", "isolation", "serves", "tenants": [{"id","target","epoch"}],
///   "members": [{"issuer","subject","tenant","roles"}],
///   "registered": {"issuer","table","column","roles"}}`. Where tenants share
/// tables they are not listed: `"shared": {"target","epoch","column"}` says
/// which database holds them all, `registered` or `signed` who is in one, and
/// `public` which of them callers with no identity may see.
pub const Manifest = struct {
    project: []const u8,
    /// Chosen once; `isolation.zig` writes it into each database.
    isolation: ?Model = null,
    /// The tenant held by the database this process connects to.
    serves: []const u8 = "",
    tenants: []const Tenant = &.{},
    shared: ?Shared = null,
    members: []const Member = &.{},
    /// Also a member: whoever this issuer signs whose subject is in `column` of
    /// `table`. For applications with open sign-up.
    registered: ?Registered = null,
    /// Also a member, where tenants share tables: whoever this issuer signs a
    /// tenant claim for, in these roles, for as long as the token lives.
    signed: ?Signed = null,
    /// Where tenants share tables: those the unauthenticated role may be used in.
    public: ?Public = null,
    /// The `contract` digest every tenant must serve.
    contract: ?[]const u8 = null,
    /// The newest migration of the release being served.
    release: ?[]const u8 = null,

    pub const Tenant = struct {
        id: []const u8,
        target: []const u8,
        epoch: u64,
        state: enum { ready, disabled } = .ready,
        /// For a schema per tenant.
        schema: []const u8 = "",
    };

    pub const Shared = struct {
        target: []const u8,
        epoch: u64,
        column: []const u8,
        columns: std.json.ArrayHashMap([]const u8) = .{},
        global: []const []const u8 = &.{},
    };

    pub const Signed = struct { issuer: []const u8, roles: []const []const u8 };

    pub const Member = struct {
        issuer: []const u8,
        subject: []const u8,
        tenant: []const u8,
        roles: []const []const u8,
        suspended: bool = false,
    };

    pub const Registered = struct {
        issuer: []const u8,
        /// `table` or `schema.table`.
        table: []const u8,
        column: []const u8,
        roles: []const []const u8,
        tenant: ?[]const u8 = null,
        role: ?[]const u8 = null,
    };

    /// The table, or view, whose `column` holds the id of each public tenant.
    pub const Public = struct { table: []const u8, column: []const u8 };

    pub const Error = std.mem.Allocator.Error || error{ InvalidTenancyManifest, MissingIsolation };

    /// The result and what it points to live in `arena`.
    pub fn parse(arena: std.mem.Allocator, json: []const u8) Error!Tenancy {
        const manifest = try arena.create(Manifest);
        manifest.* = try decode(arena, json);
        const served: Tenant = if (manifest.shared) |shared|
            .{ .id = "", .target = shared.target, .epoch = shared.epoch }
        else
            (manifest.find(manifest.serves) orelse return error.InvalidTenancyManifest).*;
        return .{
            .rows = manifest.rows(),
            .public = manifest.public,
            .project = manifest.project,
            .isolation = manifest.isolation,
            .tenant = served.id,
            .target = served.target,
            .epoch = served.epoch,
            .directory = .{ .context = manifest, .resolveFn = resolve },
            .schema = served.schema,
            .contract = manifest.contract,
            .release = manifest.release,
            .registered = if (manifest.registered) |rule| .{
                .issuer = rule.issuer,
                .table = rule.table,
                .column = rule.column,
                .tenant = rule.tenant,
                .role = rule.role,
                .roles = rule.roles,
                .listed = manifest.members,
                .ready = served.state == .ready,
            } else null,
        };
    }

    /// A checked declaration. `serves` and `members` matter only to a server.
    pub fn decode(arena: std.mem.Allocator, json: []const u8) Error!Manifest {
        const manifest = std.json.parseFromSliceLeaky(Manifest, arena, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidTenancyManifest,
        };
        // Required even with one tenant.
        const model = manifest.isolation orelse return error.MissingIsolation;
        if (manifest.project.len == 0 or (model == .shared) != (manifest.shared != null) or
            (model == .shared) != (manifest.tenants.len == 0)) return error.InvalidTenancyManifest;
        if (manifest.shared) |shared| {
            if (shared.target.len == 0 or shared.column.len == 0 or manifest.serves.len != 0) return error.InvalidTenancyManifest;
            for (shared.columns.map.values()) |column| if (column.len == 0) return error.InvalidTenancyManifest;
            for (shared.global) |table| if (shared.columns.map.contains(table)) return error.InvalidTenancyManifest;
        }
        if (manifest.signed) |rule| {
            if (model != .shared or rule.issuer.len == 0 or rule.roles.len == 0) return error.InvalidTenancyManifest;
        }
        if (manifest.registered) |rule| {
            // It says which tenant only where there are several to choose from.
            if (model == .schema or (model == .shared) != (rule.tenant != null) or (rule.role != null and rule.tenant == null)) return error.InvalidTenancyManifest;
            if (rule.issuer.len == 0 or rule.roles.len == 0) return error.InvalidTenancyManifest;
            const dots = std.mem.count(u8, rule.table, ".");
            if (rule.table.len == 0 or rule.column.len == 0 or dots > 1) return error.InvalidTenancyManifest;
            for ([_][]const u8{ rule.table, rule.column, rule.tenant orelse "-", rule.role orelse "-" }) |name| {
                if (name.len == 0 or std.mem.indexOfAny(u8, name, "\"\x00") != null) return error.InvalidTenancyManifest;
            }
        }
        if (manifest.public) |rule| {
            if (model != .shared or std.mem.count(u8, rule.table, ".") > 1) return error.InvalidTenancyManifest;
            for ([_][]const u8{ rule.table, rule.column }) |name| {
                if (name.len == 0 or std.mem.indexOfAny(u8, name, "\"\x00") != null) return error.InvalidTenancyManifest;
            }
        }
        for (manifest.tenants, 0..) |tenant, index| {
            if (tenant.id.len == 0 or tenant.target.len == 0) return error.InvalidTenancyManifest;
            if (model == .schema) {
                if (!isTenantSchema(tenant.schema)) return error.InvalidTenancyManifest;
            } else if (tenant.schema.len != 0) return error.InvalidTenancyManifest;
            for (manifest.tenants[0..index]) |previous| {
                if (std.mem.eql(u8, previous.id, tenant.id)) return error.InvalidTenancyManifest;
                // Two tenants in one place would read each other's rows.
                if (std.mem.eql(u8, previous.target, tenant.target) and
                    std.mem.eql(u8, previous.schema, tenant.schema)) return error.InvalidTenancyManifest;
            }
        }
        return manifest;
    }

    /// Whose each row is, where tenants share tables.
    pub fn rows(self: *const Manifest) ?Rows {
        const shared = self.shared orelse return null;
        return .{ .column = shared.column, .columns = shared.columns, .global = shared.global };
    }

    /// The places migrations go: each database, or each tenant's schema.
    pub fn targets(self: *const Manifest, arena: std.mem.Allocator) std.mem.Allocator.Error![]const Target {
        var out: std.ArrayListUnmanaged(Target) = .empty;
        if (self.shared) |shared| try out.append(arena, .{ .name = shared.target, .schema = "" });
        for (self.tenants) |tenant| {
            const seen = for (out.items) |target| {
                if (std.mem.eql(u8, target.name, tenant.target) and std.mem.eql(u8, target.schema, tenant.schema)) break true;
            } else false;
            if (!seen) try out.append(arena, .{ .name = tenant.target, .schema = tenant.schema });
        }
        return out.items;
    }

    pub const Target = struct { name: []const u8, schema: []const u8 };

    fn find(self: *const Manifest, id: []const u8) ?*const Tenant {
        for (self.tenants) |*tenant| if (std.mem.eql(u8, tenant.id, id)) return tenant;
        return null;
    }

    fn resolve(context: *anyopaque, _: std.mem.Allocator, query: Query) ResolveError!Placement {
        const self: *const Manifest = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, query.project, self.project)) return error.Denied;
        var found: ?*const Member = null;
        var listed = false;
        for (self.members) |*member| {
            if (!std.mem.eql(u8, member.issuer, query.identity.issuer) or
                !std.mem.eql(u8, member.subject, query.identity.subject)) continue;
            listed = true;
            if (query.tenant) |tenant| if (!std.mem.eql(u8, member.tenant, tenant)) continue;
            if (found != null) return error.Ambiguous;
            found = member;
        }
        const member = found orelse {
            // Whoever is listed is decided by the list alone.
            const rule = self.signed orelse return error.Denied;
            const claimed = query.tenant orelse return error.Denied;
            if (listed or !std.mem.eql(u8, rule.issuer, query.identity.issuer)) return error.Denied;
            for (rule.roles) |role| if (std.mem.eql(u8, role, query.role)) return self.sharedPlacement(claimed);
            return error.Denied;
        };
        if (member.suspended) return error.Denied;
        for (member.roles) |role| {
            if (std.mem.eql(u8, role, query.role)) break;
        } else return error.Denied;
        if (self.shared != null) return self.sharedPlacement(member.tenant);
        const tenant = self.find(member.tenant) orelse return error.Unavailable;
        if (tenant.state != .ready) return error.Unavailable;
        return .{ .tenant = tenant.id, .target = tenant.target, .epoch = tenant.epoch, .valid_ms = 30_000 };
    }

    fn sharedPlacement(self: *const Manifest, tenant: []const u8) Placement {
        return .{ .tenant = tenant, .target = self.shared.?.target, .epoch = self.shared.?.epoch, .valid_ms = 30_000 };
    }
};

const test_manifest =
    \\{"project":"shop","isolation":"database","serves":"north",
    \\ "tenants":[{"id":"north","target":"db-n","epoch":3},{"id":"south","target":"db-s","epoch":1},
    \\            {"id":"closed","target":"db-c","epoch":1,"state":"disabled"}],
    \\ "members":[
    \\  {"issuer":"idp","subject":"ann","tenant":"north","roles":["member"]},
    \\  {"issuer":"idp","subject":"sam","tenant":"south","roles":["member"]},
    \\  {"issuer":"idp","subject":"sus","tenant":"north","roles":["member"],"suspended":true},
    \\  {"issuer":"idp","subject":"two","tenant":"north","roles":["member"]},
    \\  {"issuer":"idp","subject":"two","tenant":"south","roles":["member"]},
    \\  {"issuer":"idp","subject":"cal","tenant":"closed","roles":["member"]}]}
;

test "only a current member of the served tenant is pinned" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tenancy = try Manifest.parse(arena, test_manifest);
    const Case = struct {
        subject: []const u8 = "ann",
        issuer: []const u8 = "idp",
        claims: []const u8 = "{}",
        role: []const u8 = "member",
        expected: ?PinError = null,
    };
    const cases = [_]Case{
        .{},
        .{ .claims = "{\"x-hasura-tenant-id\":\"north\"}" },
        .{ .subject = "two", .claims = "{\"X-Hasura-Tenant-Id\":\"north\"}" },
        .{ .subject = "nobody", .expected = error.Denied },
        .{ .issuer = "other-idp", .expected = error.Denied },
        .{ .subject = "sus", .expected = error.Denied },
        .{ .role = "auditor", .expected = error.Denied },
        .{ .claims = "{\"x-hasura-tenant-id\":\"south\"}", .expected = error.Denied },
        .{ .subject = "sam", .expected = error.WrongPlacement },
        .{ .subject = "two", .expected = error.Ambiguous },
        .{ .subject = "cal", .expected = error.Unavailable },
        .{ .claims = "{\"x-hasura-tenant-id\":[\"north\",\"south\"]}", .expected = error.AmbiguousTenant },
        .{ .claims = "{\"x-hasura-tenant-id\":\"\"}", .expected = error.AmbiguousTenant },
        .{ .claims = "{\"x-hasura-tenant-id\":\"north\",\"X-HASURA-TENANT-ID\":\"south\"}", .expected = error.AmbiguousTenant },
        .{ .subject = "", .expected = error.InvalidIdentity },
    };
    for (cases) |case| {
        const claims = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.claims, .{});
        const result = pin(arena, &tenancy, .{ .issuer = case.issuer, .subject = case.subject }, case.role, claims.object);
        if (case.expected) |expected| {
            try std.testing.expectError(expected, result);
            continue;
        }
        const bound = try result;
        try std.testing.expectEqualStrings("north", bound.pinned.id);
        try std.testing.expectEqual(@as(u64, 3), bound.pinned.epoch);
        try std.testing.expectEqual(@as(usize, 1), bound.claims.count());
        try std.testing.expectEqualStrings("north", bound.claims.get(claim_name).?.string);
    }

    // A placement newer than the one this process serves is not followed.
    tenancy.epoch = 2;
    try std.testing.expectError(error.StalePlacement, pin(arena, &tenancy, .{ .issuer = "idp", .subject = "ann" }, "member", .empty));
}

test "an application's resolver cannot choose another tenant" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Lying = struct {
        fn resolve(context: *anyopaque, _: std.mem.Allocator, _: Query) ResolveError!Placement {
            return @as(*const Placement, @ptrCast(@alignCast(context))).*;
        }
    };
    var claims: std.json.ObjectMap = .empty;
    try claims.put(arena, claim_name, .{ .string = "north" });
    for ([_]struct { placement: Placement, expected: PinError }{
        .{ .placement = .{ .tenant = "south", .target = "db-s", .epoch = 1, .valid_ms = 1 }, .expected = error.Denied },
        .{ .placement = .{ .tenant = "north", .target = "db-s", .epoch = 1, .valid_ms = 1 }, .expected = error.WrongPlacement },
        .{ .placement = .{ .tenant = "north", .target = "db-n", .epoch = 1, .valid_ms = 0 }, .expected = error.StalePlacement },
    }) |case| {
        var placement = case.placement;
        const tenancy: Tenancy = .{ .project = "shop", .tenant = "north", .target = "db-n", .epoch = 1, .directory = .{ .context = &placement, .resolveFn = Lying.resolve } };
        try std.testing.expectError(case.expected, pin(arena, &tenancy, .{ .issuer = "idp", .subject = "ann" }, "member", claims));
    }
}

test "placing tables keeps their public names and refuses unsafe schemas" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var metadata = try schema.metadata.parse(arena, "{\"version\":1,\"tables\":[\"orders\",\"line\"],\"collection_names\":{\"line\":\"order_line\"}}");
    const placed = try place(arena, metadata, "north");
    try std.testing.expectEqualStrings("north.orders", placed.tables[0]);
    try std.testing.expectEqualStrings("orders", placed.collection_names.map.get("north.orders").?);
    try std.testing.expectEqualStrings("order_line", placed.collection_names.map.get("north.line").?);
    for ([_][]const u8{ "", "pg_catalog", "information_schema", "North", "a.b", "a\"; DROP", "1a" }) |bad|
        try std.testing.expectError(error.UnsafeTenantSchema, place(arena, metadata, bad));
    metadata.tables = &.{"south.orders"};
    try std.testing.expectError(error.QualifiedTable, place(arena, metadata, "north"));
    try std.testing.expectError(error.InvalidTenancyManifest, Manifest.parse(arena,
        \\{"project":"p","isolation":"database","serves":"a","members":[],"tenants":[
        \\ {"id":"a","target":"db","epoch":1,"schema":"s"},{"id":"b","target":"db","epoch":1,"schema":"s"}]}
    ));
}

test "a registered rule names one table and admits only unlisted subjects of its issuer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\{{"project":"shop","isolation":"{s}","serves":"north",
        \\ "tenants":[{{"id":"north","target":"main","epoch":1{s}}}],
        \\ "registered":{{"issuer":"{s}","table":"{s}","column":"{s}","roles":{s}}},
        \\ "members":[{{"issuer":"idp","subject":"sus","tenant":"north","roles":["member"],"suspended":true}}]}}
    ;
    const Case = struct {
        model: []const u8 = "database",
        schema: []const u8 = "",
        issuer: []const u8 = "idp",
        table: []const u8 = "public.user",
        column: []const u8 = "id",
        roles: []const u8 = "[\"member\"]",
    };
    for ([_]Case{
        // One table cannot say which tenant, so only a database per tenant.
        .{ .model = "schema", .schema = ",\"schema\":\"north\"" },
        .{ .model = "shared" },
        .{ .issuer = "" },
        .{ .table = "" },
        .{ .table = "a.b.c" },
        .{ .table = "user\\\" OR true --" },
        .{ .column = "" },
        .{ .column = "id\\\"" },
        .{ .roles = "[]" },
    }) |bad| {
        const json = try std.fmt.allocPrint(a, manifest, .{ bad.model, bad.schema, bad.issuer, bad.table, bad.column, bad.roles });
        try std.testing.expectError(error.InvalidTenancyManifest, Manifest.parse(a, json));
    }

    const good: Case = .{};
    const parsed = try Manifest.parse(a, try std.fmt.allocPrint(a, manifest, .{ good.model, good.schema, good.issuer, good.table, good.column, good.roles }));
    const rule = parsed.registered.?;
    const caller: Query = .{ .project = "shop", .identity = .{ .issuer = "idp", .subject = "new" }, .tenant = null, .role = "member" };
    try std.testing.expect(rule.admits(caller, "north"));
    var other = caller;
    other.identity.issuer = "elsewhere";
    try std.testing.expect(!rule.admits(other, "north"));
    other = caller;
    other.identity.subject = "sus";
    try std.testing.expect(!rule.admits(other, "north"));
    other = caller;
    other.role = "admin";
    try std.testing.expect(!rule.admits(other, "north"));
    other = caller;
    other.tenant = "south";
    try std.testing.expect(!rule.admits(other, "north"));
    // The manifest alone still knows no such member.
    try std.testing.expectError(error.Denied, parsed.directory.resolveFn(parsed.directory.context, a, caller));
}

test {
    _ = isolation;
}
