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

/// Records where each of one target's tenants is, and since when.
pub fn placeTenants(arena: Allocator, connection: *Connection, manifest: anytype, target: []const u8) !void {
    var placements: std.ArrayListUnmanaged(isolation.Placement) = .empty;
    // Whose rows are in it is for the application to say; the place is one.
    if (manifest.shared) |shared| try placements.append(arena, .{ .scope = "", .tenant = "", .epoch = shared.epoch, .ready = true });
    for (manifest.tenants) |tenant| {
        if (!std.mem.eql(u8, tenant.target, target)) continue;
        try placements.append(arena, .{ .scope = tenant.schema, .tenant = tenant.id, .epoch = tenant.epoch, .ready = tenant.state == .ready });
    }
    try isolation.place(arena, connection, placements.items);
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
        try placeTenants(arena, connection, project.manifest, target);
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .targets = outcomes.items };
}

/// The `.sql` files of `directory`, in name order. `<name>.down.sql` undoes
/// `<name>.sql` and is not a migration of its own.
pub fn migrations(arena: Allocator, io: Io, parent: Io.Dir, directory: []const u8) ![]const isolation.Migration {
    var opened = try parent.openDir(io, directory, .{ .iterate = true });
    defer opened.close(io);
    var out: std.ArrayListUnmanaged(isolation.Migration) = .empty;
    var entries = opened.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sql")) continue;
        const name = try arena.dupe(u8, entry.name);
        const stem = name[0 .. name.len - ".sql".len];
        if (std.mem.endsWith(u8, stem, ".down")) {
            opened.access(io, try std.fmt.allocPrint(arena, "{s}.sql", .{stem[0 .. stem.len - ".down".len]}), .{}) catch return error.OrphanedDownMigration;
            continue;
        }
        const down = opened.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.down.sql", .{stem}), arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        try out.append(arena, .{ .name = name, .sql = try opened.readFileAlloc(io, name, arena, .limited(1024 * 1024)), .down = down });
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

pub const Authored = struct {
    name: []const u8,
    targets: []const Outcome,
    /// Null where every target took it.
    @"error": ?[]const u8 = null,
    message: []const u8 = "",
    /// The file stays: some target has run it.
    kept: bool = true,
};

/// Writes `sql` as the directory's next migration and applies it, as `migrate`
/// would. A script no target took leaves no file.
pub fn author(arena: Allocator, io: Io, manifest_json: []const u8, databases_json: []const u8, password: []const u8, directory: []const u8, label: []const u8, sql: []const u8, down: ?[]const u8) !Authored {
    if (label.len == 0 or label.len > 60) return error.InvalidMigrationName;
    for (label) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return error.InvalidMigrationName;
    if (std.mem.trim(u8, sql, " \t\r\n").len == 0) return error.EmptyMigration;

    const before = try migrations(arena, io, Io.Dir.cwd(), directory);
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    try bound(arena, &project);
    // Only the script asked for runs: nothing older comes along with it.
    for (project.targets) |target| {
        if ((try isolation.pending(arena, project.connections.get(target.name).?, target.schema, before)).len != 0) return error.MigrationsPending;
    }
    var number: u32 = 0;
    for (before) |migration| {
        const digits = for (migration.name, 0..) |byte, index| {
            if (!std.ascii.isDigit(byte)) break index;
        } else migration.name.len;
        number = @max(number, std.fmt.parseInt(u32, migration.name[0..digits], 10) catch 0);
    }
    const name = try std.fmt.allocPrint(arena, "{d:0>4}_{s}.sql", .{ number + 1, label });
    if (before.len != 0 and !std.mem.lessThan(u8, before[before.len - 1].name, name)) return error.UnsortableMigrationName;

    var folder = try Io.Dir.cwd().openDir(io, directory, .{});
    defer folder.close(io);
    const down_name = try std.fmt.allocPrint(arena, "{s}.down.sql", .{name[0 .. name.len - ".sql".len]});
    const undo: ?[]const u8 = if (down) |script| if (std.mem.trim(u8, script, " \t\r\n").len == 0) null else script else null;
    try folder.writeFile(io, .{ .sub_path = name, .data = sql, .flags = .{ .exclusive = true } });
    if (undo) |script| try folder.writeFile(io, .{ .sub_path = down_name, .data = script, .flags = .{ .exclusive = true } });

    const outcomes = try arena.alloc(Outcome, project.targets.len);
    for (project.targets, outcomes) |target, *outcome| outcome.* = .{ .target = target.name, .schema = target.schema };
    var authored: Authored = .{ .name = name, .targets = outcomes };
    var ran = false;
    const migration: isolation.Migration = .{ .name = name, .sql = sql, .down = undo };
    for (project.targets, outcomes) |target, *outcome| {
        const connection = project.connections.get(target.name).?;
        const applied = isolation.applyExplained(arena, connection, target.schema, migration, &authored.message) catch |err| {
            authored.@"error" = @errorName(err);
            // A script that committed for itself may have left changes.
            authored.kept = ran or err == error.NontransactionalMigration or err == error.ConnectionLost;
            if (!authored.kept) {
                try folder.deleteFile(io, name);
                if (undo != null) try folder.deleteFile(io, down_name);
            }
            return authored;
        };
        ran = true;
        if (applied) outcome.applied = try arena.dupe([]const u8, &.{name});
    }
    return authored;
}

/// Every target, checked to be bound to this project before anything changes.
fn bound(arena: Allocator, project: *const Project) !void {
    for (project.targets) |target| {
        const connection = project.connections.get(target.name).?;
        try isolation.compare(try isolation.read(arena, connection) orelse return error.ProjectNotSetUp, project.record(target.name));
    }
}

pub const State = struct {
    target: []const u8,
    schema: []const u8,
    applied: []const []const u8 = &.{},
    pending: []const []const u8 = &.{},
    /// Why this release cannot migrate the target.
    problem: ?[]const u8 = null,
};
pub const States = struct { project: []const u8, isolation: isolation.Model, current: bool, targets: []const State };

/// What each target has and lacks. Changes nothing.
pub fn state(arena: Allocator, io: Io, manifest_json: []const u8, databases_json: []const u8, password: []const u8, directory: []const u8) !States {
    const release = try migrations(arena, io, Io.Dir.cwd(), directory);
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    try bound(arena, &project);
    var current = true;
    const targets = try arena.alloc(State, project.targets.len);
    for (project.targets, targets) |target, *out| {
        const connection = project.connections.get(target.name).?;
        out.* = .{ .target = target.name, .schema = target.schema, .applied = try isolation.history(arena, connection, target.schema) };
        if (isolation.pending(arena, connection, target.schema, release)) |missing| {
            out.pending = try names(arena, missing);
        } else |err| switch (err) {
            error.ChecksumMismatch, error.OutOfOrderMigration, error.OlderRelease, error.PartlySquashed => out.problem = @errorName(err),
            else => return err,
        }
        current = current and out.problem == null and out.pending.len == 0;
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .current = current, .targets = targets };
}

fn names(arena: Allocator, list: []const isolation.Migration) ![]const []const u8 {
    const out = try arena.alloc([]const u8, list.len);
    for (list, out) |migration, *name| name.* = migration.name;
    return out;
}

fn standingFor(arena: Allocator, release: []const isolation.Migration, name: []const u8) !?usize {
    for (release, 0..) |migration, index| {
        for (try migration.replaces(arena)) |old| if (std.mem.eql(u8, old.name, name)) return index;
    }
    return null;
}

pub const Squashed = struct { name: []const u8, replaces: []const []const u8, reversible: bool };

/// Writes `source` into the new directory `into` with the migrations `first`
/// through `last` as one, under the last one's name. `source` is not changed.
pub fn squash(arena: Allocator, io: Io, source: []const u8, first: []const u8, last: []const u8, into: []const u8) !Squashed {
    const release = try migrations(arena, io, Io.Dir.cwd(), source);
    const from = position(release, first) orelse return error.UnknownMigration;
    const to = position(release, last) orelse return error.UnknownMigration;
    if (to <= from) return error.InvalidRange;
    var sql: std.ArrayListUnmanaged(u8) = .empty;
    var down: std.ArrayListUnmanaged(u8) = .empty;
    var reversible = true;
    const range = release[from .. to + 1];
    for (range) |migration| {
        if (migration.once()) return error.SharedStepNotSquashed;
        if ((try migration.replaces(arena)).len != 0) return error.AlreadySquashed;
        try sql.appendSlice(arena, try isolation.Migration.header(arena, migration));
        reversible = reversible and migration.down != null;
    }
    // A lone `;` ends a file's last statement if the file did not.
    for (range) |migration| try sql.print(arena, "\n-- {s}\n{s}\n;\n", .{ migration.name, migration.sql });
    var newest = std.mem.reverseIterator(range);
    while (newest.next()) |migration| {
        if (reversible) try down.print(arena, "-- {s}\n{s}\n;\n", .{ migration.name, migration.down.? });
    }

    try Io.Dir.cwd().createDirPath(io, into);
    var folder = try Io.Dir.cwd().openDir(io, into, .{ .iterate = true });
    defer folder.close(io);
    var held = folder.iterate();
    if (try held.next(io) != null) return error.DirectoryNotEmpty;
    for (release, 0..) |migration, index| {
        if (index >= from and index < to) continue;
        const combined = index == to;
        try folder.writeFile(io, .{ .sub_path = migration.name, .data = if (combined) sql.items else migration.sql, .flags = .{ .exclusive = true } });
        const undo: ?[]const u8 = if (!combined) migration.down else if (reversible) down.items else null;
        if (undo) |script| {
            const name = try std.fmt.allocPrint(arena, "{s}.down.sql", .{migration.name[0 .. migration.name.len - ".sql".len]});
            try folder.writeFile(io, .{ .sub_path = name, .data = script, .flags = .{ .exclusive = true } });
        }
    }
    return .{ .name = release[to].name, .replaces = try names(arena, range), .reversible = reversible };
}

fn position(release: []const isolation.Migration, name: []const u8) ?usize {
    for (release, 0..) |migration, index| if (std.mem.eql(u8, migration.name, name)) return index;
    return null;
}

/// Adopts a populated database: everything up to `through` counts as applied.
pub fn baseline(arena: Allocator, io: Io, manifest_json: []const u8, databases_json: []const u8, password: []const u8, directory: []const u8, through: []const u8) !Report {
    const release = try migrations(arena, io, Io.Dir.cwd(), directory);
    const adopted = release[0 .. (position(release, through) orelse return error.UnknownMigration) + 1];
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    try bound(arena, &project);
    for (project.targets) |target| {
        if ((try isolation.history(arena, project.connections.get(target.name).?, target.schema)).len != 0) return error.AlreadyMigrated;
    }
    const outcomes = try arena.alloc(Outcome, project.targets.len);
    for (project.targets, outcomes) |target, *outcome| {
        try isolation.baseline(arena, project.connections.get(target.name).?, target.schema, adopted);
        outcome.* = .{ .target = target.name, .schema = target.schema, .applied = try names(arena, adopted) };
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .targets = outcomes };
}

/// Undoes, newest first, every migration after `keep`; `none` undoes them all.
pub fn rollback(arena: Allocator, io: Io, manifest_json: []const u8, databases_json: []const u8, password: []const u8, directory: []const u8, keep: []const u8) !Report {
    const release = try migrations(arena, io, Io.Dir.cwd(), directory);
    const kept: usize = if (std.mem.eql(u8, keep, "none")) 0 else (position(release, keep) orelse return error.UnknownMigration) + 1;
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    try bound(arena, &project);
    // Nothing is undone unless everything asked for can be.
    const undone = try arena.alloc([]const isolation.Migration, project.targets.len);
    for (project.targets, undone) |target, *out| {
        const connection = project.connections.get(target.name).?;
        _ = try isolation.pending(arena, connection, target.schema, release);
        var list: std.ArrayListUnmanaged(isolation.Migration) = .empty;
        var applied = std.mem.reverseIterator(try isolation.history(arena, connection, target.schema));
        while (applied.next()) |name| {
            // A file squashed since is undone with what stands for it.
            const index = position(release, name) orelse (try standingFor(arena, release, name)).?;
            if (index < kept) break;
            // The files of one squash are undone by one step.
            if (list.items.len != 0 and std.mem.eql(u8, list.items[list.items.len - 1].name, release[index].name)) continue;
            if (release[index].down == null) return error.IrreversibleMigration;
            try list.append(arena, release[index]);
        }
        out.* = list.items;
    }
    const outcomes = try arena.alloc(Outcome, project.targets.len);
    for (project.targets, undone, outcomes) |target, wanted, *outcome| {
        for (wanted) |migration| try isolation.revert(arena, project.connections.get(target.name).?, target.schema, migration);
        outcome.* = .{ .target = target.name, .schema = target.schema, .applied = try names(arena, wanted) };
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .targets = outcomes };
}

/// Runs each seed file once in every target, each in its own transaction.
pub fn seed(arena: Allocator, io: Io, manifest_json: []const u8, databases_json: []const u8, password: []const u8, directory: []const u8) !Report {
    const files = try migrations(arena, io, Io.Dir.cwd(), directory);
    var project = try open(arena, manifest_json, databases_json, password);
    defer project.close();
    try bound(arena, &project);
    const outcomes = try arena.alloc(Outcome, project.targets.len);
    for (project.targets, outcomes) |target, *outcome| {
        const connection = project.connections.get(target.name).?;
        var applied: std.ArrayListUnmanaged([]const u8) = .empty;
        for (files) |file| {
            // Not ending in `.sql`, so migration history never counts it.
            const entry = try std.fmt.allocPrint(arena, "seed/{s}", .{file.name[0 .. file.name.len - ".sql".len]});
            if (try isolation.apply(arena, connection, target.schema, .{ .name = entry, .sql = file.sql })) try applied.append(arena, file.name);
        }
        outcome.* = .{ .target = target.name, .schema = target.schema, .applied = applied.items };
    }
    return .{ .project = project.manifest.project, .isolation = project.manifest.isolation.?, .targets = outcomes };
}
