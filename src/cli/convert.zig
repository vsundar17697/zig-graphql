//! `convert` turns a Hasura v2 export into a project that stands alone:
//! metadata, the declaration, patched client documents and an itemized report.
//! Nothing is written unless everything converted.

const std = @import("std");
const pg_gql = @import("pg_gql");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const importer = pg_gql.importer;
const engine = pg_gql.engine;

pub const Request = struct {
    source: []const u8,
    catalog: pg_gql.schema.IntrospectionRows,
    output: []const u8,
    project: []const u8,
    isolation: engine.isolation.Model,
    names: ?importer.tenants.Names,
    remote_sdls: importer.load.Files = .empty,
    /// Every client's documents. With tenants, one directory for each.
    clients: []const u8,
};

pub const Patched = struct {
    path: []const u8,
    changes: []const importer.clients.Change,
    problems: []const []const u8,
};

pub const Report = struct {
    ok: bool,
    /// Equal for any project that declares the same, converted or written.
    semantic_hash: ?[]const u8 = null,
    problems: []const []const u8,
    clients: []const Patched,
    environment: []const []const u8,
    /// What each REST client changes, beside its patched documents.
    routes: []const importer.Route = &.{},
    entries: []const importer.Entry,
};

const Document = struct { path: []const u8, text: []const u8 };

const Conversion = struct {
    arena: Allocator,
    io: Io,
    problems: std.ArrayListUnmanaged([]const u8) = .empty,
    patched: std.ArrayListUnmanaged(Patched) = .empty,
    documents: std.ArrayListUnmanaged(Document) = .empty,
    /// The source declares no REST calls, so a client without documents has
    /// nothing to have been checked.
    documents_needed: bool,

    fn problem(self: *Conversion, comptime format: []const u8, args: anytype) !void {
        try self.problems.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    /// Patches every document in `directory`, reported under `prefix`.
    fn patch(self: *Conversion, directory: []const u8, prefix: []const u8, renaming: *const importer.clients.Renaming, types: *const pg_gql.graphql_schema.TypeSystem) !void {
        var opened = Io.Dir.cwd().openDir(self.io, directory, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return self.problem("missing client: no directory {s}", .{directory}),
            else => return err,
        };
        defer opened.close(self.io);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var entries = opened.iterate();
        while (try entries.next(self.io)) |entry| {
            const document = std.mem.endsWith(u8, entry.name, ".graphql") or std.mem.endsWith(u8, entry.name, ".gql");
            if (entry.kind == .file and document) {
                try names.append(self.arena, try self.arena.dupe(u8, entry.name));
            } else try self.problem("unaccounted client file {s}{s}", .{ prefix, entry.name });
        }
        if (names.items.len == 0 and self.documents_needed)
            try self.problem("missing client: no documents in {s}", .{directory});
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names.items) |name| {
            const path = try std.mem.concat(self.arena, u8, &.{ prefix, name });
            const source = try opened.readFileAlloc(self.io, name, self.arena, .limited(1024 * 1024));
            const result = importer.clients.rewrite(self.arena, source, renaming, types) catch |err| switch (err) {
                error.InvalidDocument => {
                    try self.problem("{s} is not a GraphQL document", .{path});
                    continue;
                },
                else => return err,
            };
            for (result.problems) |found| try self.problem("{s}: {s}", .{ path, found });
            try self.patched.append(self.arena, .{ .path = path, .changes = result.changes, .problems = result.problems });
            try self.documents.append(self.arena, .{ .path = path, .text = result.text });
        }
    }
};

fn write(io: Io, directory: Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try directory.createDirPath(io, parent);
    try directory.writeFile(io, .{ .sub_path = path, .data = content });
}

pub fn convert(arena: Allocator, io: Io, request: Request) !Report {
    if ((request.isolation == .schema) != (request.names != null)) return error.IsolationNeedsMatchingNames;
    var failure: importer.load.Failure = .{};
    var input = try importer.load.load(arena, io, request.source, &failure);
    input.remote_sdls = request.remote_sdls;
    const imported = if (request.names) |names|
        try importer.tenants.convert(arena, input, request.catalog, names)
    else
        try importer.convert(arena, input, request.catalog);
    var report: Report = .{ .ok = false, .problems = &.{}, .clients = &.{}, .environment = imported.environment, .routes = imported.routes, .entries = imported.entries };
    const metadata_json = imported.metadata orelse return report;

    // Read back as any project is: the importer's output gets no favours.
    var metadata = try pg_gql.schema.metadata.parse(arena, metadata_json);
    if (request.names) |names| metadata = try engine.tenancy.place(arena, metadata, names.tenants[0].schema);
    const project = try engine.compileProject(arena, .{ .rows = request.catalog, .metadata = metadata }, null);
    const manifest = try engine.bundle.manifest(arena, &project, request.catalog);
    // Tables live elsewhere in each tenant; the client contract is what they share.
    const semantic = try arena.dupe(u8, if (request.names != null) &manifest.contract else &manifest.bundle);

    var conversion: Conversion = .{ .arena = arena, .io = io, .documents_needed = imported.routes.len == 0 };
    if (request.names) |names| {
        for (names.tenants) |tenant| {
            const renaming = try importer.tenants.renaming(arena, input, tenant);
            const directory = try std.fs.path.join(arena, &.{ request.clients, tenant.id });
            try conversion.patch(directory, try std.mem.concat(arena, u8, &.{ tenant.id, "/" }), &renaming, &project.types);
        }
    } else try conversion.patch(request.clients, "", &.{}, &project.types);
    report.problems = conversion.problems.items;
    report.clients = conversion.patched.items;
    if (report.problems.len != 0) return report;
    report.ok = true;
    report.semantic_hash = semantic;

    const Tenant = struct { id: []const u8, target: []const u8 = "main", epoch: u64 = 1, schema: []const u8 = "" };
    var tenants: std.ArrayListUnmanaged(Tenant) = .empty;
    if (request.names) |names| {
        for (names.tenants) |tenant| try tenants.append(arena, .{ .id = tenant.id, .schema = tenant.schema });
    } else try tenants.append(arena, .{ .id = "main" });
    // The column is a guess to edit; a server refuses tables that lack it.
    const declaration = if (request.isolation == .shared) try std.json.Stringify.valueAlloc(arena, .{
        .project = request.project,
        .isolation = request.isolation,
        .shared = .{ .target = "main", .epoch = 1, .column = "tenant_id" },
    }, .{ .whitespace = .indent_1 }) else try std.json.Stringify.valueAlloc(arena, .{
        .project = request.project,
        .isolation = request.isolation,
        .contract = @as(?[]const u8, if (request.names != null) semantic else null),
        .tenants = tenants.items,
    }, .{ .whitespace = .indent_1, .emit_null_optional_fields = false });
    // A server would refuse a declaration that does not read back.
    _ = try engine.tenancy.Manifest.decode(arena, declaration);

    try Io.Dir.cwd().createDirPath(io, request.output);
    var output = try Io.Dir.cwd().openDir(io, request.output, .{ .iterate = true });
    defer output.close(io);
    var existing = output.iterate();
    if (try existing.next(io) != null) return error.DirectoryNotEmpty;
    try write(io, output, "project/metadata.json", metadata_json);
    try write(io, output, "project/tenancy.json", declaration);
    for (conversion.documents.items) |document|
        try write(io, output, try std.mem.concat(arena, u8, &.{ "clients/", document.path }), document.text);
    try write(io, output, "report.json", try std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_1 }));
    return report;
}
