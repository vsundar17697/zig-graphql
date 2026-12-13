//! `setup` binds a project's databases to its isolation model; `migrate` sends
//! migrations where that model says. Both read the project's declaration and a
//! targets file, `{"<target>": {"host", "port", "user", "database"}}`. The
//! password is PGPASSWORD, or libpq's password file.

const std = @import("std");
const pg_gql = @import("pg_gql");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const isolation = pg_gql.engine.isolation;
const Manifest = pg_gql.engine.tenancy.Manifest;
const Connection = pg_gql.pg_wire.Connection;

pub const Database = struct {
    host: []const u8,
    port: u16 = 5432,
    user: []const u8,
    database: []const u8,
    sslmode: []const u8 = "prefer",
    sslrootcert: ?[]const u8 = null,
};

pub const Databases = std.json.ArrayHashMap(Database);

pub const Outcome = struct { target: []const u8, schema: []const u8, locked: bool = false, applied: []const []const u8 = &.{} };
pub const Report = struct { project: []const u8, isolation: isolation.Model, targets: []const Outcome };

const Project = struct {
    manifest: Manifest,
    targets: []const Manifest.Target,
    /// One connection for each distinct database.
    connections: std.StringArrayHashMapUnmanaged(*Connection) = .empty,

    fn close(self: *Project) void {
        for (self.connections.values()) |connection| connection.close();
    }

    fn record(self: *const Project, target: []const u8) isolation.Record {
        return .{ .project = self.manifest.project, .model = self.manifest.isolation.?, .target = target };
    }
};

/// Everything is checked and every database reached before anything changes.
fn open(arena: Allocator, manifest_json: []const u8, databases_json: []const u8, password: []const u8) !Project {
    const manifest = try Manifest.decode(arena, manifest_json);
    const databases = try std.json.parseFromSliceLeaky(Databases, arena, databases_json, .{ .allocate = .alloc_always });
    var project: Project = .{ .manifest = manifest, .targets = try manifest.targets(arena) };
    errdefer project.close();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (project.targets) |target| {
        if (project.connections.contains(target.name)) continue;
        const database = databases.map.get(target.name) orelse return error.UnknownTarget;
        // Two names for one database would give it two identities.
        const place = try std.fmt.allocPrint(arena, "{s}\x00{d}\x00{s}", .{ database.host, database.port, database.database });
        if ((try seen.getOrPut(arena, place)).found_existing) return error.DuplicateTarget;
        const connection = try Connection.connect(arena, .{
            .host = database.host,
            .port = database.port,
            .user = database.user,
            .password = password,
            .database = database.database,
            .ssl_mode = Connection.Options.SslMode.parse(database.sslmode) orelse return error.InvalidSslMode,
            .ssl_root_cert = database.sslrootcert,
        });
        try project.connections.put(arena, target.name, connection);
    }
    return project;
}

pub fn setup(arena: Allocator, manifest_json: []const u8, databases_json: []const u8, password: []const u8) !Report {
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    // A conflict anywhere leaves every database as it was.
    for (project.connections.keys(), project.connections.values()) |target, connection| {
        if (try isolation.read(arena, connection)) |found| try isolation.compare(found, project.record(target));
    }
    var outcomes: std.ArrayListUnmanaged(Outcome) = .empty;
    for (project.connections.keys(), project.connections.values()) |target, connection| {
        try outcomes.append(arena, .{ .target = target, .schema = "", .locked = try isolation.lock(arena, connection, project.record(target)) });
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .targets = outcomes.items };
}

/// The `.sql` files of `directory`, in name order.
pub fn migrations(arena: Allocator, io: Io, parent: Io.Dir, directory: []const u8) ![]const isolation.Migration {
    var opened = try parent.openDir(io, directory, .{ .iterate = true });
    defer opened.close(io);
    var out: std.ArrayListUnmanaged(isolation.Migration) = .empty;
    var entries = opened.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sql")) continue;
        const name = try arena.dupe(u8, entry.name);
        try out.append(arena, .{ .name = name, .sql = try opened.readFileAlloc(io, name, arena, .limited(1024 * 1024)) });
    }
    std.mem.sort(isolation.Migration, out.items, {}, struct {
        fn less(_: void, a: isolation.Migration, b: isolation.Migration) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    return out.items;
}

pub fn migrate(arena: Allocator, io: Io, manifest_json: []const u8, databases_json: []const u8, password: []const u8, directory: []const u8) !Report {
    const release = try migrations(arena, io, Io.Dir.cwd(), directory);
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    // No target is migrated unless all of them can be.
    const missing = try arena.alloc([]const isolation.Migration, project.targets.len);
    for (project.targets, missing) |target, *out| {
        const connection = project.connections.get(target.name).?;
        try isolation.compare(try isolation.read(arena, connection) orelse return error.ProjectNotSetUp, project.record(target.name));
        out.* = try isolation.pending(arena, connection, target.schema, release);
    }
    const outcomes = try arena.alloc(Outcome, project.targets.len);
    for (project.targets, missing, outcomes) |target, wanted, *outcome| {
        const connection = project.connections.get(target.name).?;
        var applied: std.ArrayListUnmanaged([]const u8) = .empty;
        for (wanted) |migration| {
            if (try isolation.apply(arena, connection, target.schema, migration)) try applied.append(arena, migration.name);
        }
        outcome.* = .{ .target = target.name, .schema = target.schema, .applied = applied.items };
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .targets = outcomes };
}
