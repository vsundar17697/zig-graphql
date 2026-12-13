const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pg_gql = b.dependency("pg_gql", .{ .target = target, .optimize = optimize });

    const app = b.addExecutable(.{ .name = "reservations", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pg_gql", .module = pg_gql.module("pg_gql") },
            .{ .name = "pg_gql_server", .module = pg_gql.module("pg_gql_server") },
        },
    }) });
    b.installArtifact(app);

    // Domain rules test with no database or server.
    const rules = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/features/reservations/rules.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.step("test", "Test the domain rules").dependOn(&b.addRunArtifact(rules).step);
}
