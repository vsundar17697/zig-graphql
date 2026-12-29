//! What a project's metadata or database has wrong, in words, by the error it is.

const std = @import("std");

/// Said of one entry of the metadata, which its refusal names.
pub fn because(err: anyerror) []const u8 {
    return switch (err) {
        error.DuplicateCollectionName => "its name is taken by another table, function or query",
        error.InvalidCollectionName => "its name is no GraphQL name",
        error.InvalidFunctionName => "its name is no GraphQL name, so it cannot be a field: rename it in the database",
        error.DuplicateColumnName => "the table has a field of that name, or it is no GraphQL name",
        error.DuplicateRelationshipName => "the table has a field of that name",
        error.UnknownRenamedColumn => "the table is not tracked, or has no such column",
        error.InvalidColumnName => "a column's new name is no GraphQL name",
        error.InvalidEnumTable => "an enum table is tracked, has one text column for its primary key, and has from 1 to 1,000 rows whose keys are GraphQL names",
        error.UnknownTrackedFunction => "the database has no such function",
        error.OverloadedFunction => "the database has several functions of that name",
        error.VolatileFunction => "a VOLATILE function may write, which a query must not: declare it STABLE, or expose it as a mutation",
        error.InvalidSessionArgument => "its session argument must be one of its arguments, of type json or jsonb",
        error.UnsupportedFunction => "it must return rows of a tracked table (a computed field also one value, and take the table's row first), and name each argument",
        error.UnknownComputedSource => "its table is not tracked",
        error.InvalidLogicalModel => "it needs a GraphQL name, and fields of different names whose types are known",
        error.InvalidNativeQuery => "it needs a GraphQL name, a logical model to return, and an argument of a known type for each {{placeholder}}",
        error.NativeQueryColumnMismatch => "what its SQL returns is not what its logical model declares",
        error.UnidentifiableTable => "the table is not tracked, or has no primary key",
        error.InvalidIdentity => "a type is up to 64 letters, digits, '_', '-' and '.', and names one table only",
        error.UnknownRelationshipSource => "its source is not tracked",
        error.UnknownRelationshipTarget => "its target is not tracked",
        error.InvalidRelationshipName => "its name is no GraphQL name",
        error.EmptyRelationshipMapping => "it joins no columns",
        error.UnknownRelationshipColumn => "it joins a column that its table does not have",
        error.DuplicateRelationshipColumn => "it joins a column twice",
        error.IncompatibleRelationshipColumns => "it joins columns whose types do not compare",
        else => @errorName(err),
    };
}

test "every error of the schema's compiler has its words" {
    inline for (@typeInfo(@import("introspect.zig").Error).error_set.error_names.?) |name| {
        // Said where they are found, or by whoever ran out of memory.
        for ([_][]const u8{ "OutOfMemory", "UnknownTrackedTable", "DuplicateTrackedTable", "UnknownPgType" }) |other| {
            if (std.mem.eql(u8, name, other)) break;
        } else try std.testing.expect(!std.mem.eql(u8, name, because(@field(anyerror, name))));
    }
}
