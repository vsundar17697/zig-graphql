//! `describe`, `plan` and `test`: a project compiled offline from metadata and
//! a catalog snapshot.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Compiled = struct {
    project: engine.Project,
    manifest: engine.bundle.Manifest,
    metadata: Value,
};

pub fn compile(arena: Allocator, metadata: []const u8, rows: pg_gql.schema.IntrospectionRows) !*Compiled {
    const out = try arena.create(Compiled);
    const config = try pg_gql.schema.metadata.parse(arena, metadata);
    out.project = try engine.compileProject(arena, rows, null, config);
    out.manifest = try engine.bundle.manifest(arena, &out.project, rows);
    out.metadata = try std.json.parseFromSliceLeaky(Value, arena, metadata, .{ .allocate = .alloc_always });
    return out;
}

/// One root field a caller can use.
pub const Root = struct {
    operation: []const u8,
    name: []const u8,
    arguments: []const []const u8,
    /// A query that can be subscribed to as well. One that can only be
    /// subscribed to is listed as a subscription.
    subscription: bool = false,
};

pub const Page = struct {
    revision: []const u8,
    role: ?[]const u8,
    roots: []const Root,
    /// Pass as `--after`. Null on the last page.
    next: ?[]const u8,
};

/// Only what `role` can see; null is the operator. A page token is bound to the
/// revision, so a listing never mixes two.
pub fn describe(arena: Allocator, compiled: *Compiled, role: ?[]const u8, after: ?[]const u8, limit: usize) !Page {
    const revision = try arena.dupe(u8, &compiled.manifest.bundle);
    const types = if (role) |name|
        &(compiled.project.roles.getPtr(name) orelse return error.UnknownRole).type_system
    else
        &compiled.project.types;

    var roots: std.ArrayListUnmanaged(Root) = .empty;
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "query", types.query_type_name }, .{ "mutation", types.mutation_type_name } }) |root| {
        const definition = types.get(root[1] orelse continue) orelse continue;
        for (definition.object.fields) |field| {
            const arguments = try arena.alloc([]const u8, field.arguments.len);
            for (field.arguments, arguments) |argument, *out| out.* = argument.name;
            try roots.append(arena, .{ .operation = root[0], .name = field.name, .arguments = arguments });
        }
    }
    if (types.get(types.subscription_type_name orelse "")) |live| {
        subscriptions: for (live.object.fields) |field| {
            for (roots.items) |*root| if (std.mem.eql(u8, root.operation, "query") and std.mem.eql(u8, root.name, field.name)) {
                root.subscription = true;
                continue :subscriptions;
            };
            const arguments = try arena.alloc([]const u8, field.arguments.len);
            for (field.arguments, arguments) |argument, *out| out.* = argument.name;
            try roots.append(arena, .{ .operation = "subscription", .name = field.name, .arguments = arguments, .subscription = true });
        }
    }
    std.mem.sort(Root, roots.items, {}, struct {
        fn less(_: void, a: Root, b: Root) bool {
            return switch (std.mem.order(u8, a.operation, b.operation)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.name, b.name),
            };
        }
    }.less);

    var start: usize = 0;
    if (after) |token| {
        if (token.len < 65 or token[64] != ':') return error.InvalidPageToken;
        if (!std.mem.eql(u8, token[0..64], revision)) return error.StalePageToken;
        start = std.fmt.parseInt(usize, token[65..], 10) catch return error.InvalidPageToken;
        if (start > roots.items.len) return error.InvalidPageToken;
    }
    if (limit == 0) return error.InvalidPageSize;
    const end = start + @min(limit, roots.items.len - start);
    return .{
        .revision = revision,
        .role = role,
        .roots = roots.items[start..end],
        .next = if (end < roots.items.len) try std.fmt.allocPrint(arena, "{s}:{d}", .{ revision, end }) else null,
    };
}

pub const Change = struct { path: []const u8, change: enum { added, removed, changed } };

pub const Plan = struct {
    from: []const u8,
    to: []const u8,
    /// Metadata paths that differ. Roles, grants and relationships are named,
    /// not numbered.
    paths: []const Change,
    /// Roles whose schema or rules differ, whatever caused it.
    roles: []const Change,
    /// REST endpoints whose binding or callers differ.
    routes: []const Route,

    pub const Route = struct { name: []const u8, before: ?Binding, after: ?Binding };
    pub const Binding = struct { method: []const u8, path: []const u8, roles: []const []const u8 };
};

fn binding(compiled: *const Compiled, name: []const u8) ?Plan.Binding {
    for (compiled.project.endpoints) |endpoint| {
        if (std.mem.eql(u8, endpoint.name, name))
            return .{ .method = @tagName(endpoint.method), .path = endpoint.declared, .roles = endpoint.roles };
    }
    return null;
}

fn endpointDigest(manifest: engine.bundle.Manifest, name: []const u8) ?engine.bundle.Digest {
    for (manifest.endpoints) |endpoint| if (std.mem.eql(u8, endpoint.name, name)) return endpoint.contract;
    return null;
}

/// Lists that are sets get their members' names as keys, so that moving an
/// entry is not a change.
fn keyed(arena: Allocator, value: Value) Allocator.Error!Value {
    switch (value) {
        .object => |object| {
            var out: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |key, item| try out.put(arena, key, try keyed(arena, item));
            return .{ .object = out };
        },
        .array => |list| {
            var out: std.json.ObjectMap = .empty;
            for (list.items) |item| {
                const name = switch (item) {
                    .string => |text| text,
                    .object => |object| blk: {
                        for ([_][]const u8{ "name", "collection" }) |field| {
                            const found = object.get(field) orelse continue;
                            if (found != .string) continue;
                            // A relationship is named within its source.
                            const source = object.get("source");
                            break :blk if (source != null and source.? == .string)
                                try std.fmt.allocPrint(arena, "{s}.{s}", .{ source.?.string, found.string })
                            else
                                found.string;
                        }
                        return value;
                    },
                    else => return value,
                };
                try out.put(arena, name, try keyed(arena, item));
            }
            return .{ .object = out };
        },
        else => return value,
    }
}

fn same(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .integer => |value| value == b.integer,
        .float => |value| value == b.float,
        .number_string => |value| std.mem.eql(u8, value, b.number_string),
        .string => |value| std.mem.eql(u8, value, b.string),
        .array => |list| list.items.len == b.array.items.len and for (list.items, b.array.items) |x, y| {
            if (!same(x, y)) break false;
        } else true,
        .object => |object| object.count() == b.object.count() and for (object.keys(), object.values()) |key, x| {
            if (!same(x, b.object.get(key) orelse break false)) break false;
        } else true,
    };
}

fn differences(arena: Allocator, out: *std.ArrayListUnmanaged(Change), path: []const u8, a: Value, b: Value) Allocator.Error!void {
    if (a == .object and b == .object) {
        for (a.object.keys(), a.object.values()) |key, item| {
            const child = if (path.len == 0) key else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, key });
            if (b.object.get(key)) |other| try differences(arena, out, child, item, other) else try out.append(arena, .{ .path = child, .change = .removed });
        }
        for (b.object.keys()) |key| {
            if (a.object.contains(key)) continue;
            const child = if (path.len == 0) key else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, key });
            try out.append(arena, .{ .path = child, .change = .added });
        }
    } else if (!same(a, b)) try out.append(arena, .{ .path = path, .change = .changed });
}

fn roleDigest(manifest: engine.bundle.Manifest, name: []const u8) ?engine.bundle.RoleDigest {
    for (manifest.roles) |role| if (std.mem.eql(u8, role.name, name)) return role;
    return null;
}

pub fn plan(arena: Allocator, from: *Compiled, to: *Compiled) !Plan {
    var paths: std.ArrayListUnmanaged(Change) = .empty;
    try differences(arena, &paths, "", try keyed(arena, from.metadata), try keyed(arena, to.metadata));
    var roles: std.ArrayListUnmanaged(Change) = .empty;
    for (from.manifest.roles) |role| {
        if (roleDigest(to.manifest, role.name)) |other| {
            if (!std.mem.eql(u8, &role.sdl, &other.sdl) or !std.mem.eql(u8, &role.policy, &other.policy))
                try roles.append(arena, .{ .path = role.name, .change = .changed });
        } else try roles.append(arena, .{ .path = role.name, .change = .removed });
    }
    for (to.manifest.roles) |role| {
        if (roleDigest(from.manifest, role.name) == null) try roles.append(arena, .{ .path = role.name, .change = .added });
    }
    var routes: std.ArrayListUnmanaged(Plan.Route) = .empty;
    for (from.manifest.endpoints) |endpoint| {
        if (endpointDigest(to.manifest, endpoint.name)) |other| if (std.mem.eql(u8, &endpoint.contract, &other)) continue;
        try routes.append(arena, .{ .name = endpoint.name, .before = binding(from, endpoint.name), .after = binding(to, endpoint.name) });
    }
    for (to.manifest.endpoints) |endpoint| {
        if (endpointDigest(from.manifest, endpoint.name) == null)
            try routes.append(arena, .{ .name = endpoint.name, .before = null, .after = binding(to, endpoint.name) });
    }
    return .{
        .routes = routes.items,
        .from = try arena.dupe(u8, &from.manifest.bundle),
        .to = try arena.dupe(u8, &to.manifest.bundle),
        .paths = paths.items,
        .roles = roles.items,
    };
}

/// An operation a role should be able to plan, or should be refused.
pub const Case = struct {
    name: []const u8,
    role: []const u8,
    session: std.json.ArrayHashMap(Value) = .{},
    query: []const u8,
    expect: enum { allowed, denied },
};

pub const Outcome = struct { name: []const u8, passed: bool, detail: []const u8 };

/// Plans each case without a database: authorization and SQL generation run,
/// nothing executes.
pub fn check(arena: Allocator, compiled: *Compiled, cases: []const Case) ![]const Outcome {
    const out = try arena.alloc(Outcome, cases.len);
    for (cases, out) |*case, *outcome| {
        const role = compiled.project.roles.getPtr(case.role);
        var detail: []const u8 = "UnknownRole";
        var allowed = false;
        if (role) |found| {
            const session: engine.Session = .{ .role = found, .claims = .{ .values = &case.session.map } };
            const mutation = std.mem.startsWith(u8, std.mem.trimStart(u8, case.query, " \r\n\t"), "mutation");
            const result: anyerror!void = if (mutation) blk: {
                _ = engine.planMutationDocument(arena, &compiled.project.model, &compiled.project.types, case.query, session) catch |err| break :blk err;
            } else blk: {
                _ = engine.planDocument(arena, &compiled.project.model, &compiled.project.types, case.query, session) catch |err| break :blk err;
            };
            if (result) |_| {
                allowed = true;
                detail = "";
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                detail = @errorName(err);
            }
        }
        // A missing role is a broken case, not a refusal.
        outcome.* = .{ .name = case.name, .passed = role != null and allowed == (case.expect == .allowed), .detail = detail };
    }
    return out;
}

pub const TenantReport = struct {
    compatible: bool,
    /// The digest to pin as the manifest's `contract`.
    contract: ?[]const u8,
    tenants: []const Placed,

    pub const Placed = struct { id: []const u8, schema: []const u8, contract: ?[]const u8 = null, problem: ?[]const u8 = null };
};

/// Every tenant's schema against the one logical project.
pub fn tenants(arena: Allocator, metadata: []const u8, rows: pg_gql.schema.IntrospectionRows, manifest: engine.tenancy.Manifest) !TenantReport {
    const logical = try pg_gql.schema.metadata.parse(arena, metadata);
    const out = try arena.alloc(TenantReport.Placed, manifest.tenants.len);
    var expected: ?[]const u8 = manifest.contract;
    var compatible = manifest.tenants.len != 0;
    for (manifest.tenants, out) |tenant, *result| {
        result.* = .{ .id = tenant.id, .schema = tenant.schema };
        const found = contractOf(arena, logical, rows, tenant.schema) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            result.problem = @errorName(err);
            compatible = false;
            continue;
        };
        result.contract = found;
        if (expected) |value| {
            if (!std.mem.eql(u8, value, found)) {
                result.problem = "IncompatibleTenant";
                compatible = false;
            }
        } else expected = found;
    }
    return .{ .compatible = compatible, .contract = if (compatible) expected else null, .tenants = out };
}

fn contractOf(arena: Allocator, logical: pg_gql.schema.metadata.Metadata, rows: pg_gql.schema.IntrospectionRows, tenant_schema: []const u8) ![]const u8 {
    const placed = try engine.tenancy.place(arena, logical, tenant_schema);
    const project = try engine.compileProject(arena, rows, null, placed);
    const manifest = try engine.bundle.manifest(arena, &project, rows);
    return arena.dupe(u8, &manifest.contract);
}
