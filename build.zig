const std = @import("std");

/// The feature source an application owns. Each is also listed in
/// src/cli/scaffold.zig and published by build.zig.zon.
const starter_files = [_][]const u8{
    "build.zig",
    "build.zig.zon",
    "dev/seed.sql",
    "gitignore",
    "migrations/0001_reservations.sql",
    "project/metadata.json",
    "src/main.zig",
    "src/features/reservations/module.zig",
    "src/features/reservations/rules.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const libpq = detectLibpq(b);

    // --- General modules: nothing of this project, for any Zig program ---

    const json_numbers = b.addModule("json_numbers", .{
        .root_source_file = b.path("src/json_numbers/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const ttl_cache = b.addModule("ttl_cache", .{
        .root_source_file = b.path("src/ttl_cache/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const graphql = b.addModule("graphql", .{
        .root_source_file = b.path("src/graphql/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "json_numbers", .module = json_numbers },
        },
    });

    const graphql_types = b.addModule("graphql_types", .{
        .root_source_file = b.path("src/graphql_types/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "graphql", .module = graphql },
        },
    });

    const trace = b.addModule("trace", .{
        .root_source_file = b.path("src/trace/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const http_client = b.addModule("http_client", .{
        .root_source_file = b.path("src/http_client/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const jwt = b.addModule("jwt", .{
        .root_source_file = b.path("src/jwt/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "http_client", .module = http_client },
        },
    });

    const http_transport = b.addModule("http_transport", .{
        .root_source_file = b.path("src/http_transport/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // --- Leaf / core modules, wired per docs/architecture.md's dependency graph ---

    const ndc_ir = b.addModule("ndc_ir", .{
        .root_source_file = b.path("src/ndc_ir/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "json_numbers", .module = json_numbers },
        },
    });

    const schema = b.addModule("schema", .{
        .root_source_file = b.path("src/schema/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
        },
    });

    const sql_gen = b.addModule("sql_gen", .{
        .root_source_file = b.path("src/sql_gen/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
        },
    });

    const pg_wire = b.addModule("pg_wire", .{
        .root_source_file = b.path("src/pg_wire/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "trace", .module = trace },
        },
    });
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/pg_wire/libpq.h"),
        .target = target,
        .optimize = optimize,
    });
    if (libpq) |paths| {
        bindings.addIncludePath(.{ .cwd_relative = paths.include });
        pg_wire.addLibraryPath(.{ .cwd_relative = paths.lib });
    }
    pg_wire.addImport("libpq", bindings.createModule());
    pg_wire.linkSystemLibrary("pq", .{});

    const graphql_parser = b.addModule("graphql_parser", .{
        .root_source_file = b.path("src/graphql_parser/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "graphql", .module = graphql },
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
        },
    });

    const query_builder = b.addModule("query_builder", .{
        .root_source_file = b.path("src/query_builder/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
        },
    });

    const graphql_schema = b.addModule("graphql_schema", .{
        .root_source_file = b.path("src/graphql_schema/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "graphql", .module = graphql },
            .{ .name = "graphql_types", .module = graphql_types },
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
            .{ .name = "graphql_parser", .module = graphql_parser },
        },
    });

    const executor = b.addModule("executor", .{
        .root_source_file = b.path("src/executor/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
            .{ .name = "sql_gen", .module = sql_gen },
            .{ .name = "pg_wire", .module = pg_wire },
        },
    });

    const request_template = b.addModule("request_template", .{
        .root_source_file = b.path("src/request_template/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "schema", .module = schema },
        },
    });

    const events = b.addModule("events", .{
        .root_source_file = b.path("src/events/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "schema", .module = schema },
            .{ .name = "pg_wire", .module = pg_wire },
            .{ .name = "request_template", .module = request_template },
        },
    });

    const action_store = b.addModule("action_store", .{
        .root_source_file = b.path("src/action_store/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pg_wire", .module = pg_wire },
        },
    });

    const rate_store = b.addModule("rate_store", .{
        .root_source_file = b.path("src/rate_store/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pg_wire", .module = pg_wire },
        },
    });

    const tenancy = b.addModule("tenancy", .{
        .root_source_file = b.path("src/tenancy/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "schema", .module = schema },
            .{ .name = "pg_wire", .module = pg_wire },
        },
    });

    const engine = b.addModule("engine", .{
        .root_source_file = b.path("src/engine/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "request_template", .module = request_template },
            .{ .name = "events", .module = events },
            .{ .name = "action_store", .module = action_store },
            .{ .name = "rate_store", .module = rate_store },
            .{ .name = "tenancy", .module = tenancy },
            .{ .name = "ttl_cache", .module = ttl_cache },
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
            .{ .name = "sql_gen", .module = sql_gen },
            .{ .name = "executor", .module = executor },
            .{ .name = "pg_wire", .module = pg_wire },
            .{ .name = "graphql_parser", .module = graphql_parser },
            .{ .name = "graphql_schema", .module = graphql_schema },
        },
    });

    const importer = b.addModule("importer", .{
        .root_source_file = b.path("src/importer/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
            .{ .name = "engine", .module = engine },
            .{ .name = "graphql_parser", .module = graphql_parser },
            .{ .name = "graphql_schema", .module = graphql_schema },
        },
    });

    // --- Public library: the package other Zig code depends on directly ---

    const pg_gql = b.addModule("pg_gql", .{
        .root_source_file = b.path("src/pg_gql.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
            .{ .name = "sql_gen", .module = sql_gen },
            .{ .name = "pg_wire", .module = pg_wire },
            .{ .name = "graphql_parser", .module = graphql_parser },
            .{ .name = "query_builder", .module = query_builder },
            .{ .name = "executor", .module = executor },
            .{ .name = "graphql_schema", .module = graphql_schema },
            .{ .name = "engine", .module = engine },
            .{ .name = "importer", .module = importer },
        },
    });

    // What `version` reports, from the one place it is written.
    const release_info = b.addOptions();
    release_info.addOption([]const u8, "version", @import("build.zig.zon").version);
    pg_gql.addOptions("release_info", release_info);

    // --- Project CLI ---

    const cli = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pg_gql", .module = pg_gql }},
    });
    // `pg-gql new` copies the example application.
    for (starter_files) |file| {
        cli.addAnonymousImport(b.fmt("starter/{s}", .{file}), .{
            .root_source_file = b.path(b.fmt("examples/reservations/{s}", .{file})),
        });
    }
    b.installArtifact(b.addExecutable(.{ .name = "pg-gql", .root_module = cli }));

    // --- C ABI shared library ---

    const c_abi_mod = b.addModule("c_abi", .{
        .root_source_file = b.path("src/c_abi/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
            .{ .name = "pg_wire", .module = pg_wire },
            .{ .name = "graphql_parser", .module = graphql_parser },
            .{ .name = "query_builder", .module = query_builder },
            .{ .name = "executor", .module = executor },
            .{ .name = "graphql_schema", .module = graphql_schema },
            .{ .name = "engine", .module = engine },
        },
    });

    const c_abi_lib = b.addLibrary(.{
        .name = "pg_gql",
        .linkage = .dynamic,
        .root_module = c_abi_mod,
    });
    b.installArtifact(c_abi_lib);
    b.installFile("src/c_abi/pg_gql.h", "include/pg_gql.h");

    // --- HTTP server binary ---

    const http_server_mod = b.addModule("pg_gql_server", .{
        .root_source_file = b.path("src/http_server/server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "http_client", .module = http_client },
            .{ .name = "http_transport", .module = http_transport },
            .{ .name = "jwt", .module = jwt },
            .{ .name = "pg_gql", .module = pg_gql },
            .{ .name = "ndc_ir", .module = ndc_ir },
            .{ .name = "schema", .module = schema },
        },
    });

    const server_exe = b.addExecutable(.{
        .name = "pg-gql-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/http_server/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pg_gql_server", .module = http_server_mod }},
        }),
    });
    b.installArtifact(server_exe);

    // --- Unit tests: pure logic only, no Docker/network. This is `zig build test`. ---

    const test_step = b.step("test", "Run pure unit tests (no DB required)");
    // Pin the LLVM backend for coverage instrumentation across CI targets.
    const fuzz_llvm = b.option(bool, "fuzz", "Use LLVM for coverage-guided fuzzing") orelse false;

    // Every module of the package, so a new one cannot be left out.
    for (b.modules.values()) |mod| {
        const t = b.addTest(.{
            .root_module = mod,
            .use_llvm = if (fuzz_llvm) true else null,
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // --- Simulator: the real pool and transaction code against a fake database
    //     and clock, from recorded seeds. Part of `zig build test`. ---

    const sim_options = b.addOptions();
    sim_options.addOption(?u64, "seed", b.option(u64, "sim-seed", "Replay one simulator seed and print its trace"));
    const sim_mod = b.createModule(.{
        .root_source_file = b.path("test/sim/pool_transaction.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pg_gql", .module = pg_gql }},
    });
    sim_mod.addOptions("sim_options", sim_options);
    const sim_test = b.addRunArtifact(b.addTest(.{ .root_module = sim_mod }));
    test_step.dependOn(&sim_test.step);
    b.step("sim", "Run the deterministic simulator (-Dsim-seed=N replays one)").dependOn(&sim_test.step);

    // --- Integration tests: require `docker compose up -d --wait` first. Separate step
    //     so the default `test` step never touches Docker or the network. ---

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("test/integration/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pg_gql", .module = pg_gql },
            .{ .name = "c_abi", .module = c_abi_mod },
            .{ .name = "pg_gql_server", .module = http_server_mod },
        },
    });
    // The HTTP replay fixtures, so embedded callers are held to the same results.
    inline for (.{ "metadata.json", "expected.json" }) |name|
        integration_mod.addAnonymousImport("replay_" ++ name, .{ .root_source_file = b.path("test/replay/" ++ name) });

    const integration_test_step = b.step(
        "test-integration",
        "Run Postgres-backed integration tests (requires `docker compose up -d --wait` first)",
    );
    const integration_test = b.addTest(.{ .root_module = integration_mod });
    integration_test_step.dependOn(&b.addRunArtifact(integration_test).step);
}

const LibpqPaths = struct {
    include: []const u8,
    lib: []const u8,
};

/// Locates libpq's headers and library (docs/decisions/0016-adopt-libpq.md),
/// in order: an explicit -Dlibpq-prefix, the well-known keg-only Homebrew
/// prefixes (never on the default search path), then `pg_config` (the
/// Debian/Ubuntu libpq-dev layout puts libpq-fe.h at /usr/include/postgresql,
/// also not on the compiler's default include path). Null means "trust the
/// system default search paths".
fn detectLibpq(b: *std.Build) ?LibpqPaths {
    if (b.option([]const u8, "libpq-prefix", "libpq install prefix containing include/ and lib/")) |prefix| {
        return .{
            .include = b.pathJoin(&.{ prefix, "include" }),
            .lib = b.pathJoin(&.{ prefix, "lib" }),
        };
    }

    for ([_][]const u8{ "/opt/homebrew/opt/libpq", "/usr/local/opt/libpq" }) |prefix| {
        std.Io.Dir.accessAbsolute(b.graph.io, prefix, .{}) catch continue;
        return .{
            .include = b.pathJoin(&.{ prefix, "include" }),
            .lib = b.pathJoin(&.{ prefix, "lib" }),
        };
    }

    var code: u8 = undefined;
    const include_dir = b.runAllowFail(&.{ "pg_config", "--includedir" }, &code, .ignore) catch return null;
    const lib_dir = b.runAllowFail(&.{ "pg_config", "--libdir" }, &code, .ignore) catch return null;
    return .{
        .include = std.mem.trimEnd(u8, include_dir, "\n"),
        .lib = std.mem.trimEnd(u8, lib_dir, "\n"),
    };
}
