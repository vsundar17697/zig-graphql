//! Glues ndc_ir.Query + SchemaModel + pg_wire.Connection through sql_gen and pg_wire.
//! The only module allowed to depend on both sql_gen and pg_wire -- see docs/architecture.md.

const run_mod = @import("run.zig");
const introspect_mod = @import("introspect.zig");
const mutation_mod = @import("mutation.zig");

const grant_mod = @import("grant.zig");
pub const Grant = grant_mod.Grant;
pub const View = grant_mod.View;
pub const Preset = grant_mod.Preset;
pub const Grants = grant_mod.Map;
pub const Claims = @import("session.zig").Claims;
pub const select_policy = @import("select_policy.zig");
pub const write_policy = @import("write_policy.zig");
pub const run = run_mod.run;
pub const ask = run_mod.ask;
pub const explain = run_mod.explain;
pub const probe = @import("probe.zig");
pub const runWithVariables = run_mod.runWithVariables;
pub const Error = run_mod.Error;
pub const introspectLive = introspect_mod.introspectLive;
pub const introspectRows = introspect_mod.introspectRows;
pub const introspectCatalog = introspect_mod.introspectCatalog;
pub const introspectRowsWithScope = @import("introspect.zig").introspectRowsWithScope;
pub const reportUnsupported = introspect_mod.reportUnsupported;
pub const introspectTrackedLive = introspect_mod.introspectTrackedLive;
pub const runMutation = mutation_mod.runMutation;
pub const runOverRows = mutation_mod.runOverRows;
pub const MutationError = mutation_mod.Error;
pub const runMutationWith = mutation_mod.runMutationWith;
pub const runReadOnlyWith = mutation_mod.runReadOnlyWith;
pub const placed = mutation_mod.placed;
pub const monotonicMs = @import("pg_wire").monotonicMs;
pub const writeInTransaction = mutation_mod.writeInTransaction;
pub const runInTransaction = run_mod.runInTransaction;
pub const Transaction = mutation_mod.Transaction;
pub const Procedure = mutation_mod.Procedure;
pub const QueryParam = @import("pg_wire").QueryParam;
pub const QueryResult = @import("pg_wire").QueryResult;
pub const traceId = @import("pg_wire").trace.id;

test {
    @import("std").testing.refAllDecls(@This());
}

/// The advisory lock that orders tenant writes against a change of placement.
pub const placement_lock = "7308900317717";
