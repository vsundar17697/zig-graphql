//! What a role may do with a table. `engine.roles` works it out from a project's
//! metadata, once, and refuses the project where the two do not fit: what is
//! here can no longer be wrong, only say no.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");

const Rule = ndc_ir.Expression;
const Validation = schema.metadata.Validation;

/// A role's grants by table.
pub const Map = std.StringHashMapUnmanaged(Grant);

pub const Grant = struct {
    read: View,
    /// What a write's own filter and its answer may name. It is `read` but for a
    /// composed role, which sees some columns on only some rows: of those it has
    /// here what every parent it writes by shows, so that no filter can tell the
    /// rest.
    written: View,
    insert: ?Insert = null,
    update: ?Update = null,
    delete: ?Delete = null,
};

/// The rows and columns of a table that can be seen.
pub const View = struct {
    collection: []const u8,
    columns: []const []const u8 = &.{},
    relationships: []const []const u8 = &.{},
    allow_aggregates: bool = false,
    limit: ?u32 = null,
    /// Null is every row.
    rows: ?Rule = null,
    /// Of a composed role: it sees a row that any of these shows, and a column
    /// only on the rows of one that has it.
    parents: []const View = &.{},
};

pub const Insert = struct {
    columns: []const []const u8,
    presets: []const Preset = &.{},
    /// A preset that the caller may state too, if it says the same.
    owner: ?[]const u8 = null,
    /// What a new row has to satisfy.
    check: ?Rule = null,
    /// What a row has to satisfy that an upsert updated, if not `check`.
    conflict_check: ?Rule = null,
    validation: ?Validation = null,
};

pub const Update = struct {
    columns: []const []const u8,
    presets: []const Preset = &.{},
    rows: ?Rule = null,
    /// What a changed row has to satisfy.
    check: ?Rule = null,
    validation: ?Validation = null,
};

pub const Delete = struct {
    rows: ?Rule = null,
    validation: ?Validation = null,
};

/// A column that the server fills in, whatever the caller sends.
pub const Preset = struct {
    column: []const u8,
    value: ndc_ir.ComparisonValue,
};
