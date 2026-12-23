//! A separate package using pg-gql the way an application would.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pg_gql = b.dependency("pg_gql", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "consumer", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "pg_gql", .module = pg_gql.module("pg_gql") }},
    }) });
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run against the fixture database").dependOn(&run.step);

    // The general modules, each on its own: no database and no libpq.
    const alone = b.addExecutable(.{ .name = "modules", .root_module = b.createModule(.{
        .root_source_file = b.path("modules.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    for ([_][]const u8{ "graphql", "graphql_types", "http_client", "http_transport", "json_numbers", "jwt", "ttl_cache" }) |name|
        alone.root_module.addImport(name, pg_gql.module(name));
    b.step("modules", "Run a small server made of the general modules").dependOn(&b.addRunArtifact(alone).step);
    b.installArtifact(alone);
}
