//! pg-gql <command>
//!
//! Offline, from metadata and a catalog snapshot (written by the server with
//! PG_GQL_EXPORT_SCHEMA_FILE):
//!   import   <metadata dir or .json> <catalog> <output.json> [--names names.json]
//!   tenants  <metadata> <catalog> <tenancy.json>
//!   bundle   <metadata> <catalog>
//!   describe <metadata> <catalog> [--role r] [--after token] [--limit n]
//!   plan     <current metadata> <candidate metadata> <catalog>
//!   test     <metadata> <catalog> <cases.json>
//!   edit     <metadata> <changes.json>   the changed metadata, on stdout
//!   show     <metadata>|<url> <key or name>...   one part of it
//!   convert  <metadata> <catalog> <output dir> --project id --isolation m
//!            --clients <dir> [--names names.json]
//!   convert-migrations <v2 migrations/<database>> <output dir>
//!   squash <migrations dir> <first> <last> <output dir>
//! Against the project's databases, with PGPASSWORD:
//!   setup    <tenancy.json> <targets.json>
//!   migrate  <tenancy.json> <targets.json> <migrations dir>
//!   migrations | baseline <name> | rollback <name>|none, same arguments
//!   seed     <tenancy.json> <targets.json> <seeds dir>
//!   sql      <tenancy.json> <targets.json> <migrations dir> [--port n]
//!            [--origin url]   the console's SQL editor, on loopback
//! An application that owns its feature source:
//!   new      <dir> --engine <engine checkout> --isolation database|schema|shared
//!   upgrade  <dir> [--engine <engine checkout>]
//! Local development, with Docker:
//!   dev      <app> [--port n] [--management-port n] [--reset]
//!   ops      <app>
//!   call     <app> <operation> [--args json] [--role r] [--session json]
//! Against a management listener, with PG_GQL_ADMIN_SECRET:
//!   status   <url>
//!   export   <url> [revision]
//!   apply    <url> <metadata> --expect <revision> [--allow-breaking]
//!   change   <url> <changes.json> --expect <revision> [--check] [--allow-breaking]
//!   revert   <url> <revision> --expect <revision>
//!   route    <url> <route.json> --expect <revision>
//!   openapi  <url> [--role r] [--against <document>]
//! Against a public listener, with PG_GQL_ADMIN_SECRET:
//!   request  <url> <path> [--role r] [--session json]
//!
//! Every answer is JSON on stdout. Exit 0: done. 2: refused, blocked or a
//! failed case. 1: bad usage or unreadable input.

const std = @import("std");
const pg_gql = @import("pg_gql");
const importer = pg_gql.importer;
const edit = pg_gql.schema.edit;
const project = @import("project.zig");
const scaffold = @import("scaffold.zig");
const dev = @import("dev.zig");
const setup = @import("setup.zig");
const sql = @import("sql.zig");
const convert = @import("convert.zig");
const v2_migrations = @import("v2_migrations.zig");
const Remote = @import("remote.zig").Remote;

const usage =
    \\usage: pg-gql import <metadata dir or .json> <catalog> <output.json> [--names names.json] [--remote-sdls <dir>]
    \\       pg-gql convert <metadata> <catalog> <dir> --project id --isolation m --clients <dir> [--names names.json] [--remote-sdls <dir>]
    \\       pg-gql convert-migrations <v2 migrations dir> <output dir>
    \\       pg-gql squash <migrations dir> <first> <last> <output dir>
    \\       pg-gql remote-sdls <metadata dir or .json> <dir>
    \\       pg-gql tenants <metadata> <catalog> <tenancy.json>
    \\       pg-gql bundle <metadata> <catalog>
    \\       pg-gql describe <metadata> <catalog> [--role r] [--after token] [--limit n]
    \\       pg-gql plan <current> <candidate> <catalog>
    \\       pg-gql test <metadata> <catalog> <cases.json>
    \\       pg-gql setup <tenancy> <targets>
    \\       pg-gql migrate <tenancy> <targets> <migrations dir>
    \\       pg-gql migrations <tenancy> <targets> <migrations dir>
    \\       pg-gql baseline <tenancy> <targets> <migrations dir> <name>
    \\       pg-gql rollback <tenancy> <targets> <migrations dir> <name>|none
    \\       pg-gql seed <tenancy> <targets> <seeds dir>
    \\       pg-gql sql <tenancy> <targets> <migrations dir> [--port n] [--origin url]
    \\       pg-gql new <dir> --engine <path> --isolation database|schema|shared
    \\       pg-gql upgrade <dir> [--engine <path>]
    \\       pg-gql dev <app> [--port n] [--management-port n] [--reset]
    \\       pg-gql ops <app>
    \\       pg-gql call <app> <operation> [--args json] [--role r] [--session json]
    \\       pg-gql status|export <url> [revision]
    \\       pg-gql version
    \\       pg-gql inconsistencies <url>
    \\       pg-gql explain <url> <request.json>
    \\       pg-gql reload <url> --expect <revision> [--allow-breaking]
    \\       pg-gql apply <url> <metadata> --expect <revision> [--allow-breaking]
    \\       pg-gql change <url> <changes.json> --expect <revision> [--check] [--allow-breaking]
    \\       pg-gql edit <metadata> <changes.json>
    \\       pg-gql show <metadata>|<url> <key or name>...
    \\       pg-gql revert <url> <revision> --expect <revision>
    \\       pg-gql route <url> <route.json> --expect <revision>
    \\       pg-gql openapi <url> [--role r] [--against <document>]
    \\       pg-gql openapi-actions <document> <base-url> <out.json> [--operations a,b]
    \\       pg-gql remote-schema <metadata> <name> [--out schema.graphql]
    \\       pg-gql event-triggers <metadata> <catalog> <migrations dir> <version_name> [--previous <metadata>] [--tenancy <tenancy.json>]
    \\       pg-gql request <url> <path> [--role r] [--session json]
;

/// The usage lines of one command, and what its arguments hold.
fn helpFor(arena: std.mem.Allocator, command: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, usage, '\n');
    const prefix = try std.fmt.allocPrint(arena, "pg-gql {s} ", .{command});
    const alternative = try std.fmt.allocPrint(arena, "pg-gql {s}|", .{command});
    while (lines.next()) |line| {
        var trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "usage: ")) trimmed = trimmed["usage: ".len..];
        if (std.mem.startsWith(u8, trimmed, prefix) or std.mem.startsWith(u8, trimmed, alternative) or
            std.mem.indexOf(u8, trimmed, try std.fmt.allocPrint(arena, "|{s} ", .{command})) != null)
        {
            try out.appendSlice(arena, trimmed);
            try out.append(arena, '\n');
        }
    }
    if (out.items.len == 0) return usage;
    const detail: []const u8 = if (std.mem.eql(u8, command, "test"))
        "cases.json is a list: [{\"name\": \"...\", \"role\": \"viewer\", \"session\": {\"x-hasura-user-id\": \"3\"}, \"query\": \"{ member { id } }\", \"expect\": \"allowed\" | \"denied\"}]. Each case is planned, not run. Exit 0: every case as expected; 2: one was not, or the list is empty."
    else if (std.mem.eql(u8, command, "describe"))
        "Lists the root fields a role can use, with their arguments, and a revision for the metadata. --role names the role (without it, the whole project); --limit and --after page the answer."
    else if (std.mem.eql(u8, command, "plan"))
        "Compares two metadata files over one catalog: which roles gain or lose which fields, routes and policies, and whether the change breaks an existing client."
    else if (std.mem.eql(u8, command, "change") or std.mem.eql(u8, command, "edit"))
        "changes.json is a list, made in order, all or none: [{\"set\": [\"roles\", \"viewer\", \"select\", \"task\"], \"value\": {\"collection\": \"task\", \"columns\": [\"id\"]}}, {\"set\": [\"tables\", \"task\"]}, {\"remove\": [\"actions\", \"pay\"]}]. A path goes down by key, and in a list by the member's name; a relationship is \"source.name\". set replaces the whole part named. change --check says what would change and changes nothing."
    else
        "";
    try out.appendSlice(arena, detail);
    return out.items;
}

const Cli = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    environment: *const std.process.Environ.Map,
    /// What is wrong with metadata that cannot be compiled.
    why: *pg_gql.engine.Refusal,

    fn read(self: Cli, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(pg_gql.schema.snapshot.max_bytes));
    }

    fn print(self: Cli, value: anytype) !void {
        try std.json.Stringify.value(value, .{ .whitespace = .indent_1 }, self.out);
        try self.out.writeByte('\n');
    }

    fn catalog(self: Cli, path: []const u8) !pg_gql.schema.IntrospectionRows {
        return pg_gql.schema.snapshot.parse(self.arena, try self.read(path));
    }

    fn reasons(self: Cli) pg_gql.engine.Reasons {
        return .{ .arena = self.arena, .into = self.why };
    }

    fn compile(self: Cli, metadata: []const u8, rows: pg_gql.schema.IntrospectionRows) !*project.Compiled {
        return project.compile(self.arena, try self.read(metadata), rows, null, self.why);
    }

    fn remote(self: Cli, url: []const u8) !Remote {
        const secret = self.environment.get("PG_GQL_ADMIN_SECRET") orelse return error.MissingAdminSecret;
        return Remote.init(self.arena, self.io, url, secret);
    }

    /// Metadata as it is written, its numbers digit for digit.
    fn document(self: Cli, text: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, text, .{ .parse_numbers = false });
    }

    fn changeList(self: Cli, path: []const u8) ![]const edit.Change {
        return std.json.parseFromSliceLeaky([]const edit.Change, self.arena, try self.read(path), .{});
    }

    fn answer(self: Cli, response: Remote.Response) !u8 {
        try self.out.writeAll(response.body);
        try self.out.writeByte('\n');
        return if (response.status == .ok) 0 else 2;
    }

    /// Writes `action_types` and `actions` for the document's operations, to be
    /// put into metadata. Exits 2 where an operation asked for made none.
    fn openapiActions(self: Cli, source: []const u8, base_url: []const u8, target: []const u8, named: ?[]const u8) !u8 {
        var wanted: std.ArrayListUnmanaged([]const u8) = .empty;
        var names = std.mem.tokenizeScalar(u8, named orelse "", ',');
        while (names.next()) |name| try wanted.append(self.arena, name);
        const result = try importer.openapi.actions(self.arena, try self.read(source), base_url, wanted.items);
        const written = try std.json.Stringify.valueAlloc(self.arena, .{ .action_types = result.action_types, .actions = result.actions }, .{ .whitespace = .indent_1, .emit_null_optional_fields = false });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = target, .data = written });
        try self.print(.{ .actions = result.actions.len, .types = result.action_types.len, .notes = result.notes, .skipped = result.skipped, .missing = result.missing });
        const short = result.actions.len == 0 or result.missing.len != 0 or (wanted.items.len != 0 and result.skipped.len != 0);
        return if (short) 2 else 0;
    }

    /// Asks a declared service for its schema. `--out` writes it, to be put
    /// into `sdl`; exits 2 where it differs from what is committed there.
    fn remoteSchema(self: Cli, metadata: []const u8, name: []const u8, target: ?[]const u8) !u8 {
        const graphql_schema = pg_gql.graphql_schema;
        const why = self.reasons();
        const declarations = try pg_gql.schema.metadata.read(self.arena, try self.read(metadata), why);
        const top: pg_gql.graphql_parser.Place = .{};
        const listed = top.field("remote_schemas");
        const declared, const at = for (declarations.remote_schemas, 0..) |*item, index| {
            if (std.mem.eql(u8, item.name, name)) break .{ item, listed.item(index) };
        } else return error.UnknownRemoteSchema;
        const sdl = try self.introspect(declared.url, declared.headers, &at);
        if (target) |path| try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = sdl });
        if (declared.sdl.len == 0) {
            try self.print(.{ .committed = false });
            return 0;
        }
        const committed = try graphql_schema.readSdl(self.arena, declared.sdl, &at.field("sdl"), why);
        const live = try graphql_schema.readSdl(self.arena, sdl, &.{}, why);
        const differences = try graphql_schema.introspected.differences(self.arena, &committed, &live);
        try self.print(.{ .differences = differences });
        return if (differences.len == 0) 0 else 2;
    }

    /// A new file of the directory; a migration already written is never changed.
    fn create(self: Cli, directory: []const u8, name: []const u8, data: []const u8) !void {
        var folder = try std.Io.Dir.cwd().openDir(self.io, directory, .{});
        defer folder.close(self.io);
        try folder.writeFile(self.io, .{ .sub_path = name, .data = data, .flags = .{ .exclusive = true } });
    }

    fn run(self: Cli, command: []const u8, args: []const []const u8, options: std.StringHashMapUnmanaged([]const u8)) !u8 {
        const eql = std.mem.eql;
        if (eql(u8, command, "remote-schema") and args.len == 2) return self.remoteSchema(args[0], args[1], options.get("out"));
        if (eql(u8, command, "openapi-actions") and args.len == 3) return self.openapiActions(args[0], args[1], args[2], options.get("operations"));
        if (eql(u8, command, "import") and args.len == 3) return self.import(args[0], args[1], args[2], options.get("names"), options.get("remote-sdls"));
        if (eql(u8, command, "remote-sdls") and args.len == 2) return self.remoteSdls(args[0], args[1]);
        if (eql(u8, command, "convert") and args.len == 3) {
            const chosen = options.get("isolation") orelse return error.MissingIsolation;
            const report = try convert.convert(self.arena, self.io, .{
                .source = args[0],
                .catalog = try self.catalog(args[1]),
                .output = args[2],
                .project = options.get("project") orelse return error.MissingProject,
                .isolation = std.meta.stringToEnum(pg_gql.engine.isolation.Model, chosen) orelse return error.UnknownIsolation,
                .names = if (options.get("names")) |path|
                    try std.json.parseFromSliceLeaky(importer.tenants.Names, self.arena, try self.read(path), .{ .allocate = .alloc_always })
                else
                    null,
                .clients = options.get("clients") orelse return error.MissingClientInventory,
                .remote_sdls = try self.sdlFiles(options.get("remote-sdls")),
            });
            try self.print(report);
            return if (report.ok) 0 else 2;
        }
        if (eql(u8, command, "squash") and args.len == 4) {
            try self.print(try setup.squash(self.arena, self.io, args[0], args[1], args[2], args[3]));
            return 0;
        }
        if (eql(u8, command, "convert-migrations") and args.len == 2) {
            const planned = try v2_migrations.plan(self.arena, self.io, args[0], args[1]);
            if (planned.report.ok) {
                try std.Io.Dir.cwd().createDirPath(self.io, args[1]);
                for (planned.files) |file| try self.create(args[1], file.name, file.data);
            }
            try self.print(planned.report);
            return if (planned.report.ok) 0 else 2;
        }
        if (eql(u8, command, "tenants") and args.len == 3) {
            const manifest = try pg_gql.engine.tenancy.Manifest.decode(self.arena, try self.read(args[2]));
            const report = try project.tenants(self.arena, try self.read(args[0]), try self.catalog(args[1]), manifest, self.reasons());
            try self.print(report);
            return if (report.compatible) 0 else 2;
        }
        if (eql(u8, command, "event-triggers") and args.len == 4) {
            const rows = try self.catalog(args[1]);
            // Where tenants share tables, what is captured says whose it is.
            const shared = if (options.get("tenancy")) |path| (try pg_gql.engine.tenancy.Manifest.decode(self.arena, try self.read(path))).rows() else null;
            const compiled = try project.compile(self.arena, try self.read(args[0]), rows, shared, self.why);
            const wanted = compiled.project.events;
            const before = if (options.get("previous")) |path| before: {
                const replaced = try self.compile(path, rows);
                if (shared) |tenants| try pg_gql.engine.shared_rows.nameEvents(self.arena, &replaced.project, tenants);
                break :before replaced.project.events;
            } else &.{};
            if (wanted.len == 0 and before.len == 0) return error.NoEventTriggers;
            try self.create(args[2], try std.fmt.allocPrint(self.arena, "{s}.sql", .{args[3]}), try pg_gql.engine.events.script(self.arena, wanted, before));
            try self.create(args[2], try std.fmt.allocPrint(self.arena, "{s}.down.sql", .{args[3]}), try pg_gql.engine.events.script(self.arena, before, wanted));
            try self.print(.{ .triggers = wanted.len, .replaces = before.len });
            return 0;
        }
        if (eql(u8, command, "edit") and args.len == 2) {
            var failed: usize = 0;
            const changed = edit.apply(self.arena, try self.document(try self.read(args[0])), try self.changeList(args[1]), &failed) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.print(.{ .@"error" = @errorName(err), .change = failed });
                return 2;
            };
            try self.print(changed);
            return 0;
        }
        if (eql(u8, command, "show") and args.len >= 2) {
            const text = if (std.mem.indexOf(u8, args[0], "://") == null) try self.read(args[0]) else text: {
                const server = try self.remote(args[0]);
                const found = try server.send(try std.mem.concat(self.arena, u8, &.{ "/revision/", try server.current() }), null);
                if (found.status != .ok) return self.answer(found);
                break :text found.body;
            };
            try self.print(edit.find(self.arena, try self.document(text), args[1..]) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.print(.{ .@"error" = @errorName(err) });
                return 2;
            });
            return 0;
        }
        const password = self.environment.get("PGPASSWORD") orelse "";
        if (eql(u8, command, "setup") and args.len == 2) {
            try self.print(try setup.setup(self.arena, try self.read(args[0]), try self.read(args[1]), password));
            return 0;
        }
        if (eql(u8, command, "migrate") and args.len == 3) {
            try self.print(try setup.migrate(self.arena, self.io, try self.read(args[0]), try self.read(args[1]), password, args[2]));
            return 0;
        }
        if (eql(u8, command, "migrations") and args.len == 3) {
            const report = try setup.state(self.arena, self.io, try self.read(args[0]), try self.read(args[1]), password, args[2]);
            try self.print(report);
            return if (report.current) 0 else 2;
        }
        if (eql(u8, command, "baseline") and args.len == 4) {
            try self.print(try setup.baseline(self.arena, self.io, try self.read(args[0]), try self.read(args[1]), password, args[2], args[3]));
            return 0;
        }
        if (eql(u8, command, "rollback") and args.len == 4) {
            try self.print(try setup.rollback(self.arena, self.io, try self.read(args[0]), try self.read(args[1]), password, args[2], args[3]));
            return 0;
        }
        if (eql(u8, command, "seed") and args.len == 3) {
            try self.print(try setup.seed(self.arena, self.io, try self.read(args[0]), try self.read(args[1]), password, args[2]));
            return 0;
        }
        if (eql(u8, command, "sql") and args.len == 3) {
            var settings: sql.Options = .{ .manifest = args[0], .databases = args[1], .password = password, .directory = args[2] };
            if (options.get("port")) |text| settings.port = try std.fmt.parseInt(u16, text, 10);
            if (options.get("origin")) |url| settings.origin = url;
            return sql.run(self.io, self.out, settings);
        }
        if (eql(u8, command, "bundle") and args.len == 2) {
            try self.print((try self.compile(args[0], try self.catalog(args[1]))).manifest);
            return 0;
        }
        if (eql(u8, command, "describe") and args.len == 2) {
            const limit = if (options.get("limit")) |text| try std.fmt.parseInt(usize, text, 10) else 50;
            const compiled = try self.compile(args[0], try self.catalog(args[1]));
            try self.print(try project.describe(self.arena, compiled, options.get("role"), options.get("after"), limit));
            return 0;
        }
        if (eql(u8, command, "plan") and args.len == 3) {
            const rows = try self.catalog(args[2]);
            try self.print(try project.plan(self.arena, try self.compile(args[0], rows), try self.compile(args[1], rows)));
            return 0;
        }
        if (eql(u8, command, "help")) {
            try self.out.writeAll(if (args.len == 1) try helpFor(self.arena, args[0]) else usage);
            try self.out.writeByte('\n');
            return 0;
        }
        if (eql(u8, command, "test") and args.len == 3) {
            const compiled = try self.compile(args[0], try self.catalog(args[1]));
            const cases = std.json.parseFromSliceLeaky([]const project.Case, self.arena, try self.read(args[2]), .{ .allocate = .alloc_always }) catch |err| {
                // The file is a list of cases; say what one looks like instead of only that it is wrong.
                try self.print(.{
                    .@"error" = "InvalidCases",
                    .cause = @errorName(err),
                    .expected = "a JSON list of cases",
                    .case = .{ .name = "viewer cannot list members", .role = "viewer", .session = .{ .@"x-hasura-user-id" = "3" }, .query = "{ member { id } }", .expect = "allowed | denied" },
                });
                return 1;
            };
            const outcomes = try project.check(self.arena, compiled, cases);
            var failed: usize = 0;
            for (outcomes) |outcome| failed += @intFromBool(!outcome.passed);
            try self.print(.{ .revision = compiled.manifest.bundle, .failed = failed, .cases = outcomes });
            // No cases prove nothing.
            return if (failed == 0 and outcomes.len != 0) 0 else 2;
        }
        if (eql(u8, command, "new") and args.len == 1) if (options.get("engine")) |engine| {
            const chosen = options.get("isolation") orelse return error.MissingIsolation;
            const model = std.meta.stringToEnum(pg_gql.engine.isolation.Model, chosen) orelse return error.UnknownIsolation;
            try self.print(try scaffold.create(self.arena, self.io, args[0], engine, model));
            return 0;
        };
        if (eql(u8, command, "upgrade") and args.len == 1) {
            const report = try scaffold.upgrade(self.arena, self.io, args[0], options.get("engine"));
            try self.print(report);
            return if (report.conflicts == 0) 0 else 2;
        }
        if (eql(u8, command, "dev") and args.len == 1) {
            var settings: dev.Options = .{ .reset = options.contains("reset") };
            if (options.get("port")) |text| settings.port = try std.fmt.parseInt(u16, text, 10);
            if (options.get("management-port")) |text| settings.management_port = try std.fmt.parseInt(u16, text, 10);
            return dev.run(self.arena, self.io, self.environment, self.out, args[0], settings);
        }
        if (eql(u8, command, "ops") and args.len == 1) {
            const state = try dev.load(self.arena, self.io, args[0]);
            try self.out.writeAll(try dev.operations(self.arena, self.io, state));
            try self.out.writeByte('\n');
            return 0;
        }
        if (eql(u8, command, "call") and args.len == 2) {
            const state = try dev.load(self.arena, self.io, args[0]);
            const result = try dev.call(self.arena, self.io, state, args[1], .{
                .arguments = options.get("args") orelse "{}",
                .role = options.get("role"),
                .session = options.get("session") orelse "{}",
            });
            try self.out.writeAll(result.body);
            try self.out.writeByte('\n');
            return if (result.ok) 0 else 2;
        }
        if (eql(u8, command, "version") and args.len == 0) {
            try self.print(.{
                .version = pg_gql.version,
                .standard = pg_gql.standard,
                .compiler = pg_gql.engine.bundle.compiler,
                .libpq = pg_gql.pg_wire.libpqVersion(),
            });
            return 0;
        }
        if (eql(u8, command, "status") and args.len == 1)
            return self.answer(try (try self.remote(args[0])).send("/revision", null));
        if (eql(u8, command, "export") and (args.len == 1 or args.len == 2)) {
            const server = try self.remote(args[0]);
            const revision = if (args.len == 2) args[1] else try server.current();
            return self.answer(try server.send(try std.mem.concat(self.arena, u8, &.{ "/revision/", revision }), null));
        }
        if (eql(u8, command, "inconsistencies") and args.len == 1)
            return self.answer(try (try self.remote(args[0])).send("/inconsistencies", null));
        if (eql(u8, command, "explain") and args.len == 2)
            return self.answer(try (try self.remote(args[0])).send("/explain", try self.read(args[1])));
        const expected = options.get("expect");
        if (eql(u8, command, "reload") and args.len == 1 and expected != null) {
            const server = try self.remote(args[0]);
            const payload = try std.json.Stringify.valueAlloc(self.arena, .{ .expected = expected.?, .allow_breaking = options.contains("allow-breaking") }, .{});
            return self.answer(try server.send("/revision", payload));
        }
        if (eql(u8, command, "apply") and args.len == 2 and expected != null)
            return self.answer(try (try self.remote(args[0])).publish(expected.?, try self.read(args[1]), options.contains("allow-breaking")));
        if (eql(u8, command, "change") and args.len == 2 and expected != null)
            return self.change(try self.remote(args[0]), expected.?, try self.changeList(args[1]), options.contains("allow-breaking"), options.contains("check"));
        if (eql(u8, command, "revert") and args.len == 2 and expected != null) {
            const server = try self.remote(args[0]);
            const earlier = try server.send(try std.mem.concat(self.arena, u8, &.{ "/revision/", args[1] }), null);
            if (earlier.status != .ok) return self.answer(earlier);
            // Compiled again against the database as it is now. Returning to what
            // was served is the operator's call, whatever it takes away.
            return self.answer(try server.publish(expected.?, earlier.body, true));
        }
        if (eql(u8, command, "route") and args.len == 2 and expected != null)
            return self.route(try self.remote(args[0]), expected.?, try self.read(args[1]), options.contains("allow-breaking"));
        if (eql(u8, command, "openapi") and args.len == 1) return self.openapi(try self.remote(args[0]), options.get("role"), options.get("against"));
        if (eql(u8, command, "request") and args.len == 2) return self.request(try self.remote(args[0]), args[1], options.get("role"), options.get("session") orelse "{}");
        std.log.err("{s}", .{usage});
        return 1;
    }

    /// Adds one route to the expected revision, or replaces the one so named.
    fn route(self: Cli, server: Remote, expected: []const u8, declaration: []const u8, allow_breaking: bool) !u8 {
        const added = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, declaration, .{});
        const name = (if (added == .object) added.object.get("name") else null) orelse return error.InvalidRoute;
        if (name != .string) return error.InvalidRoute;
        return self.change(server, expected, &.{.{ .set = &.{ "endpoints", name.string }, .value = added }}, allow_breaking, false);
    }

    /// Changes made to the expected revision, or what they would do.
    fn change(self: Cli, server: Remote, expected: []const u8, changes: []const edit.Change, allow_breaking: bool, only_check: bool) !u8 {
        const payload = try std.json.Stringify.valueAlloc(self.arena, .{ .expected = expected, .changes = changes, .allow_breaking = allow_breaking }, .{ .emit_null_optional_fields = false });
        return self.answer(try server.send(if (only_check) "/revision/check" else "/revision", payload));
    }

    /// The server's document, byte for byte, or what it would break.
    fn openapi(self: Cli, server: Remote, role: ?[]const u8, against: ?[]const u8) !u8 {
        const path = if (role) |name| try std.mem.concat(self.arena, u8, &.{ "/openapi?role=", name }) else "/openapi";
        const current = try server.send(path, null);
        if (current.status != .ok) return self.answer(current);
        const baseline = against orelse {
            try self.out.writeAll(current.body);
            return 0;
        };
        const api = pg_gql.engine.openapi;
        const broken = try api.breaking(
            self.arena,
            try std.json.parseFromSliceLeaky(std.json.Value, self.arena, try self.read(baseline), .{}),
            try std.json.parseFromSliceLeaky(std.json.Value, self.arena, current.body, .{}),
            try api.date(self.arena, std.Io.Clock.real.now(self.io).toSeconds()),
        );
        try self.print(.{ .breaking = broken });
        return if (broken.len == 0) 0 else 2;
    }

    /// One `GET` of a route, as an operator or as `role` with `session`.
    fn request(self: Cli, server: Remote, path: []const u8, role: ?[]const u8, session: []const u8) !u8 {
        const claims = try std.json.parseFromSliceLeaky(std.json.ArrayHashMap([]const u8), self.arena, session, .{});
        var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
        if (role) |name| try headers.append(self.arena, .{ .name = "x-hasura-role", .value = name });
        for (claims.map.keys(), claims.map.values()) |name, value| {
            for ([_][]const u8{ name, value }) |text| if (std.mem.indexOfAny(u8, text, "\r\n") != null) return error.InvalidSession;
            try headers.append(self.arena, .{ .name = name, .value = value });
        }
        if (!std.mem.startsWith(u8, path, "/api/")) return error.InvalidPath;
        const response = try server.sendWith(path, null, headers.items);
        try self.out.writeAll(response.body);
        try self.out.writeByte('\n');
        return if (response.status == .ok) 0 else 2;
    }

    /// Each `<name>.graphql` in `path`, by name.
    fn sdlFiles(self: Cli, path: ?[]const u8) !importer.load.Files {
        var out: importer.load.Files = .empty;
        var directory = try std.Io.Dir.cwd().openDir(self.io, path orelse return out, .{ .iterate = true });
        defer directory.close(self.io);
        var entries = directory.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".graphql")) continue;
            const name = try self.arena.dupe(u8, entry.name[0 .. entry.name.len - ".graphql".len]);
            const text = try directory.readFileAlloc(self.io, entry.name, self.arena, .limited(pg_gql.schema.snapshot.max_bytes));
            try out.put(self.arena, name, text);
        }
        return out;
    }

    /// Reads each remote service's schema, which a v2 export does not carry,
    /// into `<dir>/<name>.graphql`, to be reviewed and committed.
    fn remoteSdls(self: Cli, source: []const u8, target: []const u8) !u8 {
        var failure: importer.load.Failure = .{};
        const input = try importer.load.load(self.arena, self.io, source, &failure);
        const listed = if (input.metadata == .object) input.metadata.object.get("remote_schemas") else null;
        if (listed == null or listed.? != .array) return error.NoRemoteSchemas;
        try std.Io.Dir.cwd().createDirPath(self.io, target);
        const Exported = struct {
            name: []const u8,
            definition: struct {
                url: ?[]const u8 = null,
                url_from_env: ?[]const u8 = null,
                headers: []const pg_gql.schema.metadata.Validation.Header = &.{},
            },
        };
        const top: pg_gql.graphql_parser.Place = .{};
        const listed_at = top.field("remote_schemas");
        for (listed.?.array.items, 0..) |item, index| {
            const at = listed_at.item(index);
            const declared = try std.json.parseFromValueLeaky(Exported, self.arena, item, .{ .ignore_unknown_fields = true });
            // The name becomes a file's.
            for (declared.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.UnsafeRemoteSchemaName;
            if (declared.name.len == 0) return error.UnsafeRemoteSchemaName;
            const url = declared.definition.url orelse
                self.environment.get(declared.definition.url_from_env orelse return error.InvalidRemoteSchema) orelse return error.MissingHookSecret;
            const sdl = try self.introspect(url, declared.definition.headers, &at.field("definition"));
            const path = try std.fmt.allocPrint(self.arena, "{s}/{s}.graphql", .{ target, declared.name });
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = sdl });
            try self.print(.{ .written = path });
        }
        return 0;
    }

    /// The schema that the service declared at `at` answers with now.
    fn introspect(self: Cli, url: []const u8, declared: []const pg_gql.schema.metadata.Validation.Header, at: *const pg_gql.graphql_parser.Place) ![]const u8 {
        const graphql_schema = pg_gql.graphql_schema;
        try pg_gql.engine.transform.checkCall(.{ .url = url, .headers = declared, .timeout_seconds = 1 }, 1, error.InvalidRemoteSchema, at, self.reasons());
        var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try headers.append(self.arena, .{ .name = "content-type", .value = "application/json" });
        for (declared) |header| {
            const value = header.value orelse self.environment.get(header.value_from_env.?) orelse return error.MissingHookSecret;
            try headers.append(self.arena, .{ .name = header.name, .value = value });
        }
        var client: std.http.Client = .{ .allocator = self.arena, .io = self.io };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(self.arena);
        const response = try client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = try std.json.Stringify.valueAlloc(self.arena, .{ .query = graphql_schema.introspected.query }, .{}),
            .response_writer = &body.writer,
            .keep_alive = false,
            // A redirect could carry a credential elsewhere.
            .redirect_behavior = .unhandled,
            .extra_headers = headers.items,
        });
        if (response.status != .ok) return error.IntrospectionRefused;
        const answered = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, body.written(), .{});
        if (answered != .object) return error.InvalidIntrospection;
        return graphql_schema.introspected.fromIntrospection(self.arena, answered.object.get("data") orelse .null);
    }

    fn import(self: Cli, source: []const u8, snapshot: []const u8, output: []const u8, names: ?[]const u8, remote_sdls: ?[]const u8) !u8 {
        var failure: importer.load.Failure = .{};
        var input = importer.load.load(self.arena, self.io, source, &failure) catch |err| {
            std.log.err("cannot read the metadata: {t} {s}:{d} {s}", .{ err, failure.file, failure.line, failure.reason });
            return 1;
        };
        input.remote_sdls = try self.sdlFiles(remote_sdls);
        const rows = try self.catalog(snapshot);
        const report = if (names) |path|
            try importer.tenants.convert(self.arena, input, rows, try std.json.parseFromSliceLeaky(importer.tenants.Names, self.arena, try self.read(path), .{ .allocate = .alloc_always }))
        else
            try importer.convert(self.arena, input, rows);
        try self.print(.{
            .ok = report.metadata != null,
            .blocked = report.blocked(),
            .environment = report.environment,
            .contract = report.contract,
            .routes = report.routes,
            .entries = report.entries,
        });

        const metadata = report.metadata orelse return 2;
        // Among a thousand entries this one is easily missed, and it can refuse every caller.
        if (report.has_allowlist) std.log.warn("the metadata holds an allow list, which is enforced: other operations are refused. v2 enforces it only with HASURA_GRAPHQL_ENABLE_ALLOWLIST; if that was off, remove allowlist from the metadata and import again", .{});
        var file = try std.Io.Dir.cwd().createFileAtomic(self.io, output, .{ .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, metadata);
        try file.replace(self.io);
        return 0;
    }
};

pub fn main(init: std.process.Init) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const arguments = try init.minimal.args.toSlice(a);

    var positional: std.ArrayListUnmanaged([]const u8) = .empty;
    var options: std.StringHashMapUnmanaged([]const u8) = .empty;
    var index: usize = 2;
    while (index < arguments.len) : (index += 1) {
        const argument: []const u8 = arguments[index];
        if (std.mem.eql(u8, argument, "--help")) {
            // `pg-gql <command> --help` is `pg-gql help <command>`.
            var shown: [4096]u8 = undefined;
            var writer = std.Io.File.stdout().writerStreaming(init.io, &shown);
            try writer.interface.writeAll(if (arguments.len > 1 and !std.mem.eql(u8, arguments[1], "--help")) try helpFor(a, arguments[1]) else usage);
            try writer.interface.writeByte('\n');
            try writer.interface.flush();
            return 0;
        }
        if (std.mem.startsWith(u8, argument, "--")) {
            if (std.mem.eql(u8, argument, "--reset") or std.mem.eql(u8, argument, "--allow-breaking") or std.mem.eql(u8, argument, "--check")) {
                try options.put(a, argument[2..], "");
                continue;
            }
            const known = for ([_][]const u8{ "--role", "--after", "--limit", "--expect", "--engine", "--port", "--management-port", "--args", "--session", "--names", "--isolation", "--project", "--clients", "--against", "--operations", "--out", "--remote-sdls", "--previous", "--tenancy", "--origin" }) |name| {
                if (std.mem.eql(u8, argument, name)) break true;
            } else false;
            if (!known or index + 1 == arguments.len) {
                std.log.err("{s}", .{usage});
                return 1;
            }
            index += 1;
            // Two values for one setting: neither is chosen for the caller.
            const slot = try options.getOrPut(a, argument[2..]);
            if (slot.found_existing) {
                std.log.err("{s} is given twice", .{argument});
                return 1;
            }
            slot.value_ptr.* = arguments[index];
        } else try positional.append(a, argument);
    }

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    defer stdout.interface.flush() catch {};
    var why: pg_gql.engine.Refusal = .{};
    const cli: Cli = .{ .arena = a, .io = init.io, .out = &stdout.interface, .environment = init.environ_map, .why = &why };
    return cli.run(if (arguments.len > 1) arguments[1] else "", positional.items, options) catch |err| {
        // A diagnostic a program can read, not a trace.
        try cli.print(pg_gql.engine.Rejected{ .err = err, .why = why });
        return switch (err) {
            error.StalePageToken,
            error.UnknownRole,
            error.DirectoryNotEmpty,
            error.UnknownScaffold,
            error.EnginePinNotFound,
            error.PortInUse,
            error.StaleFixture,
            error.UnknownOperation,
            error.MissingArgument,
            error.UnknownArgument,
            error.InvalidArguments,
            error.InvalidSession,
            error.MissingIsolation,
            error.MissingProject,
            error.MissingClientInventory,
            error.IsolationNeedsMatchingNames,
            error.UnknownIsolation,
            error.UnsupportedDevIsolation,
            error.ProjectNotSetUp,
            error.ProjectMismatch,
            error.IsolationMismatch,
            error.TargetMismatch,
            error.UnsupportedRecord,
            error.ChecksumMismatch,
            error.OutOfOrderMigration,
            error.OlderRelease,
            error.NontransactionalMigration,
            => 2,
            else => 1,
        };
    };
}
