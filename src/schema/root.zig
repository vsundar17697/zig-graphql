//! Schema model (collections/object types/scalar types) and Postgres introspection.
//! See docs/architecture.md for why this is the one type both graphql_parser and
//! query_builder depend on to resolve names.

const model = @import("model.zig");
const introspect = @import("introspect.zig");
const procedures = @import("procedures.zig");
pub const snapshot = @import("snapshot.zig");
pub const metadata = @import("metadata.zig");
pub const because = @import("because.zig").because;
pub const edit = @import("edit.zig");
pub const extension = @import("extension.zig");
const operators_mod = @import("operators.zig");
pub const operators = operators_mod.operators;
pub const unordered_operators = operators_mod.unordered;
pub const Operand = operators_mod.Operand;
pub const operand = operators_mod.operand;
pub const castTo = operators_mod.castTo;
pub const takes = operators_mod.takes;

pub const SchemaModel = model.SchemaModel;
pub const ScalarType = model.ScalarType;
pub const ObjectField = model.ObjectField;
pub const isIntegerScalar = @import("model.zig").isIntegerScalar;
pub const isUuid = model.isUuid;
pub const isName = model.isName;
pub const Function = model.Function;
pub const TrackedFunction = model.TrackedFunction;
pub const ComputedField = model.ComputedField;
pub const Identity = model.Identity;
pub const NativeQuery = model.NativeQuery;
pub const LogicalModel = model.LogicalModel;
pub const TrackedComputedField = model.TrackedComputedField;
pub const FunctionRow = introspect.FunctionRow;
pub const NativeProbe = introspect.NativeProbe;
pub const NativeColumnRow = introspect.NativeColumnRow;
pub const isFloatScalar = model.isFloatScalar;
pub const isJsonScalar = model.isJsonScalar;
pub const isGeoScalar = model.isGeoScalar;
pub const isNumberScalar = model.isNumberScalar;
pub const isTextScalar = model.isTextScalar;
pub const ObjectType = model.ObjectType;
pub const Collection = model.Collection;
pub const tenant_claim = model.tenant_claim;
pub const Roots = model.Roots;
pub const by_pk_suffix = model.by_pk_suffix;
pub const stream_suffix = model.stream_suffix;
pub const primaryKeyCollection = model.primaryKeyCollection;
pub const aggregateCollection = model.aggregateCollection;

pub const TableRow = introspect.TableRow;
pub const UnindexedRow = introspect.UnindexedRow;
pub const Callables = extension.Callables;
pub const ColumnRow = introspect.ColumnRow;
pub const ForeignKeyRow = introspect.ForeignKeyRow;
pub const PrimaryKeyRow = introspect.PrimaryKeyRow;
pub const ConflictConstraintRow = introspect.ConflictConstraintRow;
pub const IntrospectionRows = introspect.IntrospectionRows;
pub const EnumValueRow = introspect.EnumValueRow;
pub const ColumnName = model.ColumnName;
pub const max_enum_values = introspect.max_enum_values;
pub const matchesTracking = introspect.matchesTracking;
pub const buildSchemaModel = introspect.build;
pub const collectionName = introspect.collectionName;
pub const findCollection = introspect.findCollection;
pub const buildTrackedSchemaModel = introspect.buildTracked;
pub const Tracking = introspect.Tracking;
pub const DeclaredRelationship = introspect.DeclaredRelationship;
pub const Error = introspect.Error;

pub const ProcedureKind = procedures.ProcedureKind;
pub const Procedure = procedures.Procedure;
pub const ProcedureError = procedures.Error;
pub const resolveProcedure = procedures.resolveProcedure;
pub const isEnumScalar = model.isEnumScalar;
pub const builtin_scalars = model.builtin_scalars;
pub const listProcedureNames = procedures.listProcedureNames;

test {
    @import("std").testing.refAllDecls(@This());
    _ = operators_mod;
}
pub const nativeProbes = introspect.nativeProbes;
pub const matchesFunction = introspect.matchesFunction;
