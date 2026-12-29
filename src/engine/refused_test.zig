//! Metadata that cannot be served says which key is wrong, and what is wrong with
//! it. Every rule of the engine has a line here.

const std = @import("std");
const schema = @import("schema");
const engine = @import("root.zig");

const rows: schema.IntrospectionRows = .{
    .tables = &.{
        .{ .schema_name = "public", .table_name = "todo" },
        .{ .schema_name = "public", .table_name = "note" },
        .{ .schema_name = "public", .table_name = "log" },
        .{ .schema_name = "public", .table_name = "odd" },
        .{ .schema_name = "public", .table_name = "seen" },
        .{ .schema_name = "public", .table_name = "typed" },
        .{ .schema_name = "public", .table_name = "twice" },
        .{ .schema_name = "public", .table_name = "$pggql$" },
    },
    .columns = &.{
        .{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "todo", .column_name = "title", .pg_type = "text", .nullable = false },
        .{ .table_name = "todo", .column_name = "labels", .pg_type = "text[]", .nullable = false },
        .{ .table_name = "note", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "note", .column_name = "todo_id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "note", .column_name = "made", .pg_type = "text", .nullable = false, .is_generated = true },
        .{ .table_name = "log", .column_name = "line", .pg_type = "text", .nullable = false },
        .{ .table_name = "odd", .column_name = "key-id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "odd", .column_name = "title", .pg_type = "text", .nullable = false },
        .{ .table_name = "seen", .column_name = "total", .pg_type = "integer", .nullable = false, .is_generated = true },
        .{ .table_name = "twice", .column_name = "todo", .pg_type = "text", .nullable = false },
        .{ .table_name = "twice", .column_name = "todo_id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "twice", .column_name = "todo_by_todo_id", .pg_type = "text", .nullable = false },
        .{ .table_name = "$pggql$", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "typed", .column_name = "kind", .pg_type = "USER-DEFINED", .type_display = "a-b", .nullable = false },
    },
    .foreign_keys = &.{.{ .constraint_name = "twice_todo", .table_name = "twice", .column_name = "todo_id", .foreign_table_name = "todo", .foreign_column_name = "id" }},
    .native_columns = &.{.{ .query = "found", .column = "id", .pg_type = "integer" }},
    .functions = &.{
        .{ .function_name = "find", .return_table = "todo" },
        .{ .function_name = "wipe", .return_table = "todo", .is_volatile = true },
        .{ .function_name = "notes_of", .return_table = "note", .arguments = 1, .position = 1, .argument_name = "of", .argument_table_schema = "public", .argument_table = "todo" },
    },
    .primary_keys = &.{ .{ .table_name = "todo", .column_name = "id" }, .{ .table_name = "note", .column_name = "id" }, .{ .table_name = "odd", .column_name = "key-id" } },
};

/// What metadata says, the error, where it is, and what is wrong there. A quote
/// in the first is written `'`.
const Case = struct { []const u8, anyerror, []const u8, []const u8 };

fn check(comptime cases: []const Case) !void {
    return checkFor(null, cases);
}

fn checkFor(shared: ?engine.tenancy.Rows, comptime cases: []const Case) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var differ: usize = 0;
    for (cases) |case| {
        const tables = if (std.mem.indexOf(u8, case[0], "'tables':") == null) "'tables':['todo','note','log','odd','seen']," else "";
        const written = try std.mem.concat(a, u8, &.{ "{'version':1,", tables, case[0], "}" });
        var why: engine.Refusal = .{};
        const failed = if (schema.metadata.parseReasoned(a, try std.mem.replaceOwned(u8, a, written, "'", "\""), .{ .arena = a, .into = &why })) |metadata|
            if (engine.compileProject(a, .{ .rows = rows, .metadata = metadata, .shared = shared }, &why)) |_| error.Accepted else |err| err
        else |err|
            err;
        if (failed == case[1] and std.mem.eql(u8, case[2], why.path) and std.mem.eql(u8, case[3], why.message)) continue;
        differ += 1;
        std.debug.print("{s}\n  expected {t}: {s} at {s}\n  found    {t}: {f}\n", .{ case[0], case[1], case[3], case[2], failed, why });
    }
    try std.testing.expectEqual(0, differ);
}

const url = "'url':'https://h.example/'";
const queried = "'logical_models':[{'name':'hits','fields':[{'name':'id','type':'int4'}]}],'native_queries':[{'name':'found','sql':'SELECT 1 AS id','returns':'hits'}],";
const role = "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id']}]}]";

test "metadata of the wrong form" {
    try check(&.{
        .{ "'tables':[]", error.NoTrackedTables, "$.tables", "no table is listed" },
        .{ "'tabels':1", error.UnknownField, "$.tabels", "there is no such key" },
        .{ "'roles':[{'name':'a','select':[{'collection':'todo','columns':['id'],'row_filter':{}}]}]", error.UnknownField, "$.roles[0].select[0].row_filter", "it was removed: write {\"column\": {\"_eq\": value}} in 'predicate' instead, or nothing if it is empty" },
        .{ "'roles':[{'name':'a','select':[]},{'name':'b','select':[{'collection':'todo','columns':['id'],'filter':{}}]}]", error.UnknownField, "$.roles[1].select[0].filter", "there is no such key" },
        .{ "'tables':['todo'],'tables':[]", error.DuplicateField, "$.tables", "the key is given twice" },
        .{ "'tables':['todo',true]", error.UnexpectedToken, "$.tables[1]", "expected a string" },
        .{ "'roles':[{'select':[]}]", error.MissingField, "$.roles[0]", "'name' is missing" },
        .{ "'tables':{'todo':{}}", error.UnexpectedToken, "$.tables", "expected a list" },
        .{ "'tables':[['todo']]", error.InvalidCharacter, "$.tables[0]", "expected a string" },
        .{ "'limits':{'global':[]}", error.UnexpectedToken, "$.limits.global", "expected an object" },
        .{ "'limits':{'global':{'depth':-1}}", error.Overflow, "$.limits.global.depth", "expected a whole number from 0 to 4294967295" },
        .{ "'limits':{'outage':'allow'}", error.InvalidEnumTag, "$.limits.outage", "expected one of 'refuse', 'admit'" },
        .{ "'roles':[{'name':'a','select':[{'collection':'todo','columns':['id'],'allow_aggregates':1}]}]", error.UnexpectedToken, "$.roles[0].select[0].allow_aggregates", "expected true or false" },
        .{ "'roles':[{'name':'a','select':[{'collection':'todo','columns':['id'],'predicate':{'_or':[{'id':{'_eq':1},'id':{}}]}}]}]", error.DuplicateField, "$.roles[0].select[0].predicate._or[0].id", "the key is given twice" },
        .{ "'roles':[{'name':'a','select':[{'predicate':" ++ @as([201]u8, @splat('[')), error.MetadataTooDeep, "$", "it nests lists and objects over 200 deep" },
        .{ "'tables':[?]", error.SyntaxError, "$", "this is not JSON, by line 1, column 24" },
    });
}

test "tables, columns and what is made of them" {
    try check(&.{
        .{ "'tables':['']", error.EmptyTrackedTable, "$.tables[0]", "a table has no name" },
        .{ "'tables':['todo','typed']", error.UnknownPgType, "$.tables", "column 'kind' of 'public.typed' has the type a-b, which has no name in GraphQL" },
        .{ "'collection_names':{'nope':'x'}", error.UnknownCollectionNameTarget, "$.collection_names", "table 'nope' is not in `tables`" },
        .{ "'collection_names':{'todo':'to-do'}", error.InvalidCollectionName, "$.collection_names.todo", "'to-do' is no GraphQL name" },
        .{ "'column_names':{'nope':{}}", error.UnknownTrackedTable, "$.column_names", "table 'nope' is not in `tables`" },
        .{ "'root_fields':{'nope':{}}", error.UnknownTrackedTable, "$.root_fields", "table 'nope' is not in `tables`" },
        .{ "'enum_tables':['nope']", error.UnknownTrackedTable, "$.enum_tables[0]", "table 'nope' is not in `tables`" },
        .{ "'enum_tables':['todo','todo']", error.DuplicateTrackedTable, "$.enum_tables[1]", "table 'todo' is listed twice" },
        .{ "'tables':['todo','absent']", error.UnknownTrackedTable, "$.tables[1]", "the database has no table 'absent'" },
        .{ "'tables':['todo','todo']", error.DuplicateTrackedTable, "$.tables[1]", "table 'todo' is listed twice" },
        .{ "'collection_names':{'todo':'log'}", error.DuplicateCollectionName, "$.tables", "'log' is the name of two tables, public.log for one" },
        .{ "'column_names':{'todo':{'nope':'x'}}", error.UnknownRenamedColumn, "$.column_names.todo.nope", "table 'todo' has no column 'nope'" },
        .{ "'column_names':{'todo':{'id':'title'}}", error.DuplicateColumnName, "$.column_names.todo", "'title' is the name of two columns" },
        .{ "'enum_tables':['todo']", error.InvalidEnumTable, "$.enum_tables[0]", "'todo': an enum table is tracked, has one text column for its primary key, and has from 1 to 1,000 rows whose keys are GraphQL names" },
        .{ "'functions':[{'name':'nope'}]", error.UnknownTrackedFunction, "$.functions[0]", "'nope': the database has no such function" },
        .{ "'root_fields':{'todo':{'selct':'x'}}", error.UnknownRootOperation, "$.root_fields.todo", "'selct' is no root field's key, such as `select` or `insert_one`" },
        .{ "'relationships':[{'name':'notes','source':'todo','target':'note','kind':'array','columns':[{'source':'id','target':'nope'}]}]", error.UnknownRelationshipColumn, "$.relationships[0]", "relationship 'notes' of 'todo': it joins a column that its table does not have" },

        .{ "'tables':['todo','twice']", error.DuplicateRelationshipName, "$.relationships", "'twice' has a relationship 'todo_by_todo_id' by a foreign key, and that name is taken" },
        // Bulk update of `todo_by_pk` and update by key of `todo` have one name.
        .{ "'collection_names':{'note':'todo_by_pk'}", error.DuplicateGraphQLFieldName, "$.tables", "'mutation_root' would have two fields 'update_todo_by_pk': give a table another name in `collection_names`" },
        .{ "'collection_names':{'note':'todo_bool_exp'}", error.DuplicateGraphQLTypeName, "$.tables", "the schema would have two types 'todo_bool_exp': give a table another name in `collection_names`" },
        .{ "'root_fields':{'todo':{'select':'note'}}", error.DuplicateGraphQLFieldName, "$.root_fields", "'query_root' would have two fields 'note'" },

        .{ "'pages':['nope']", error.UnpageableTable, "$.pages[0]", "'nope' is no tracked table" },
        .{ "'pages':['todo','log']", error.UnpageableTable, "$.pages[1]", "'log' has no primary key to order its pages by" },
        .{ "'pages':['odd']", error.UnpageableTable, "$.pages[0]", "the schema does not show the whole primary key of 'odd'" },
        .{ "'pages':['todo','todo']", error.SchemaCollision, "$.pages[1]", "the schema has a 'todo_page' already" },

        .{ "'global_ids':[{'table':'nope','type':'Nope'}]", error.UnidentifiableTable, "$.global_ids[0].table", "'nope' is no tracked table" },
        .{ "'global_ids':[{'table':'todo','type':'Todo'},{'table':'log','type':'Log'}]", error.UnidentifiableTable, "$.global_ids[1].table", "'log' has no primary key to be found by" },
        .{ "'global_ids':[{'table':'todo','type':'Todo'},{'table':'todo','type':'Task'}]", error.DuplicateColumnName, "$.global_ids[1].table", "'todo' has a field 'globalId' already" },
        .{ "'global_ids':[{'table':'todo','type':'to do'}]", error.InvalidIdentity, "$.global_ids[0].type", "expected 1 to 64 letters, digits, '_', '-' and '.', and not 'to do'" },
        .{ "'global_ids':[{'table':'todo','type':'Todo','aliases':['Task','Todo']}]", error.InvalidIdentity, "$.global_ids[0].type", "'Todo' is declared twice" },
        .{ "'global_ids':[{'table':'todo','type':'Todo'}],'collection_names':{'note':'todo_by_global_id'}", error.SchemaCollision, "$.global_ids[0]", "the schema has a 'todo_by_global_id' already" },
        .{ "'global_ids':[{'table':'todo','type':'Todo'}],'roles':[{'name':'r','select':[{'collection':'todo','columns':['title','globalId']}]}]", error.InvalidGrant, "$.roles.r.todo.columns", "'globalId' is made of the primary key, of which the role does not read 'id'" },

        .{ "'entities':['nope']", error.UnfederatableTable, "$.entities[0]", "'nope' is no tracked table" },
        .{ "'entities':['log']", error.UnfederatableTable, "$.entities[0]", "'log' has no primary key to be found by" },
        .{ "'entities':['odd']", error.UnfederatableTable, "$.entities[0]", "the schema does not show the whole primary key of 'odd'" },
        .{ "'entities':['todo','note','todo']", error.UnfederatableTable, "$.entities[2]", "'todo' is listed twice" },
        .{ "'entities':['todo'],'collection_names':{'note':'_Service'}", error.SchemaCollision, "$.entities", "the schema has a '_Service' already" },
    });
}

test "extensions" {
    const at = "$.extensions[0]";
    try check(&.{
        .{ "'extensions':[{'name':'nope'}]", error.UnknownExtension, at ++ ".name", "expected 'postgis', 'vector', 'text_search' or 'pg_trgm', or 'types' of its own, and not 'nope'" },
        .{ "'extensions':[{'name':'vector'}]", error.ExtensionNotInstalled, at, "the database does not have the extension 'vector' installed" },
        .{ "'extensions':[{'name':'vector','requires':'vector'}]", error.InvalidExtension, at ++ ".requires", "only one with 'types' of its own says what it needs" },
        .{ "'extensions':[{'name':'a','types':[]},{'name':'a','types':[]}]", error.DuplicateExtension, "$.extensions[1].name", "'a' is listed twice" },
        .{ "'extensions':[{'name':'a','types':[],'only':['todo.id']}]", error.UnknownExtensionColumn, at ++ ".only[0]", "expected '<table>.<column>', of a type that it adds to, and not 'todo.id'" },
        .{ "'extensions':[{'name':'a','types':[{'type':'text','filters':[{'name':'like','operator':'~~'}]}]}]", error.UnknownExtensionFunction, at, "the database has no operator '~~' of a 'text'" },
    });
}

test "tables that tenants share" {
    // Every table but `log` says whose a row is in `title`.
    try checkFor(.{ .column = "title", .global = &.{"log"} }, &.{
        .{ "'logical_models':[],'native_queries':[{'name':'hits','sql':'SELECT 1','returns':'hit'}]", error.TenantNativeQuery, "$.native_queries", "nothing holds the SQL of 'hits' to one tenant: track a view that has the tenant's column" },
        .{ "'tables':['todo','log'],'roles':[{'name':'r','select':[{'collection':'log','columns':['line'],'allow_delete':true}]}]", error.GlobalTableWritten, "$.roles.r.log", "every tenant reads 'log', so no role writes it: change it by a migration" },
        .{ "'tables':['todo','log'],'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'insert_columns':['id'],'insert_presets':{'title':'a'}}]}]", error.TenantPreset, "$.roles.r.todo.insert_presets", "'title' is the tenant, which the server sets" },
        .{ "'tables':['todo','log'],'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'update_columns':['id'],'update_session_presets':{'title':'x-hasura-org'}}]}]", error.TenantPreset, "$.roles.r.todo.update_session_presets", "'title' is the tenant, which the server sets" },
        .{ "'tables':['todo','log','note']", error.TableWithoutTenant, "$", "table 'note' has no column 'title': name the one that says whose a row is in `shared.columns`, or list the table in `shared.global`" },
        .{ "'tables':['todo']", error.UnknownTenantTable, "$", "`shared` names 'log', which is no tracked table" },
        .{ "'tables':['todo','log'],'functions':[{'name':'wipe','exposed_as':'mutation'}]", error.FunctionWithoutSession, "$", "function 'wipe' writes, and needs a `session_argument` to be told the tenant" },
    });
    try checkFor(.{ .column = "labels" }, &.{
        .{ "'tables':['todo']", error.UnsupportedTenantColumn, "$", "'todo.labels' cannot say whose a row is" },
    });
}

test "roles, and what bounds them" {
    try check(&.{
        .{ "'roles':[{'name':'admin','select':[{'collection':'todo','columns':['id']}]}]", error.InvalidRole, "$.roles.admin", "a role has a name, other than 'admin'" },
        .{ "'roles':[{'name':'r','select':[]}]", error.EmptyRole, "$.roles", "'r' is granted no table, action or remote service" },
        .{ "'roles':[{'name':'r','select':[{'collection':'nope','columns':['id']}]}]", error.InvalidGrant, "$.roles.r.nope", "'nope' is no tracked table" },
        .{ "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'reads':[]}]}]", error.InvalidGrant, "$.roles.r.todo.reads", "there is no such key" },

        .{ "'inherited_roles':[{'name':'x','roles':[]}]", error.InvalidRole, "$.inherited_roles[0].roles", "expected at least one role" },
        .{ role ++ ",'inherited_roles':[{'name':'x','roles':['r','nope']}]", error.InvalidRole, "$.inherited_roles[0].roles", "'nope' is no role" },
        .{ role ++ ",'inherited_roles':[{'name':'r','roles':['r']}]", error.DuplicateRole, "$.inherited_roles[0].name", "'r' is declared in 'roles' too" },
        .{ role ++ ",'inherited_roles':[{'name':'x','roles':['r']},{'name':'x','roles':['r']}]", error.DuplicateRole, "$.inherited_roles[1].name", "'x' is declared twice" },
        .{ "'inherited_roles':[{'name':'x','roles':['y']},{'name':'y','roles':['x']}]", error.InvalidRole, "$.inherited_roles[1].roles", "they lead back to 'y', or through more than 16 others" },

        .{ "'introspection_disabled':['x']", error.InvalidApiControls, "$.introspection_disabled", "'x' is no role" },
        .{ "'limits':{'roles':{'x':{}}}", error.InvalidApiControls, "$.limits.roles", "'x' is no role" },
        .{ "'limits':{'global':{'depth':0}}", error.InvalidApiControls, "$.limits.global.depth", "expected at least 1, or no such key for no limit" },
        .{ role ++ ",'limits':{'roles':{'r':{'nodes':0}}}", error.InvalidApiControls, "$.limits.roles.r.nodes", "expected at least 1, or no such key for no limit" },
        .{ "'limits':{'global':{'rate_key':['ip']}}", error.InvalidApiControls, "$.limits.global.rate_key", "it is of no use without 'requests_per_minute'" },
        .{ "'limits':{'global':{'requests_per_minute':1,'rate_key':[]}}", error.InvalidApiControls, "$.limits.global.rate_key", "expected at least one name" },
        .{ "'limits':{'global':{'requests_per_minute':1,'rate_key':['user']}}", error.InvalidApiControls, "$.limits.global.rate_key", "'user' is neither 'ip' nor a session variable, whose name starts with 'x-hasura-'" },
        .{ "'allowlist':[{'query':'{ todo { id }'}]", error.InvalidApiControls, "$.allowlist[0].query", "not a valid graphql query: unexpected end at line 1, column 14" },
        .{ "'allowlist':[{'query':'{ todo { id } }','roles':['x']}]", error.InvalidApiControls, "$.allowlist[0].roles", "'x' is no role" },
        .{ "'persisted':['{ todo { id } }','nope']", error.InvalidPersistedDocument, "$.persisted[1]", "not a valid graphql query: unexpected 'nope' at line 1, column 1" },
        .{ "'persisted':['{ a }','{ a }']", error.DuplicatePersistedDocument, "$.persisted[1]", "the document is listed twice" },
        .{ "'persisted':['" ++ @as([65_537]u8, @splat(' ')) ++ "']", error.InvalidPersistedDocument, "$.persisted[0]", "expected at most 65536 bytes" },

        .{ "'routing':[{'role':'x','to':'primary'}]", error.UnknownRole, "$.routing[0].role", "'x' is no role" },
        .{ "'routing':[{'session':{'user':'1'},'to':'primary'}]", error.InvalidRoute, "$.routing[0].session", "'user' is no session variable: one starts with 'x-hasura-'" },
        .{ "'routing':[{'headers':{'':'1'},'to':'primary'}]", error.InvalidRoute, "$.routing[0].headers", "expected the name of a header" },
        .{ "'routing':[{'to':'primary'},{'operation':'','to':'primary'}]", error.InvalidRoute, "$.routing[1].operation", "expected the name of an operation" },
    });
}

fn grant(comptime table: []const u8, comptime columns: []const u8, comptime rest: []const u8) []const u8 {
    return "'relationships':[{'name':'notes','source':'todo','target':'note','kind':'array','columns':[{'source':'id','target':'todo_id'}]}]," ++
        "'functions':[{'name':'find'},{'name':'wipe','exposed_as':'mutation'}],'computed_fields':[{'source':'todo','name':'notes_of','function':'notes_of'}]," ++
        "'roles':[{'name':'r','select':[{'collection':'" ++ table ++ "','columns':" ++ columns ++ rest ++ "}]}]";
}

test "what a role is granted" {
    const wrong = error.InvalidGrant;
    const at = "$.roles.r.todo";
    try check(&.{
        .{ "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id']}]},{'name':'r','select':[{'collection':'todo','columns':['id']}]}]", error.DuplicateRole, "$.roles.r", "the role is declared twice" },
        .{ "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id']},{'collection':'todo','columns':['id']}]}]", error.DuplicateGrant, at, "the role has two grants on this table" },
        .{ grant("todo", "['id','nope']", ""), wrong, at ++ ".columns.nope", "'todo' has no column 'nope'" },
        .{ grant("todo", "['id','id']", ""), error.DuplicateGrantColumn, at ++ ".columns.id", "the column is named twice" },
        .{ grant("todo", "['id','notes_of']", ""), wrong, at ++ ".columns.notes_of", "it returns rows, which a grant on 'note' gives" },
        .{ grant("todo", "[]", ""), wrong, at ++ ".columns", "the grant gives nothing: name a column, or a write" },
        .{ grant("todo", "[]", ",'allow_aggregates':true"), wrong, at ++ ".columns", "without one there are no aggregates or relationships" },
        .{ grant("todo", "['id']", ",'query_root_fields':['select_stream']"), wrong, at ++ ".query_root_fields", "only a subscription streams" },
        .{ grant("todo", "['id']", ",'relationships':['nope']"), wrong, at ++ ".relationships.nope", "'todo' has no relationship 'nope'" },
        .{ grant("todo", "['id']", ",'relationships':['notes']"), wrong, at ++ ".relationships.notes", "the role reads nothing of 'note', where it leads" },
        .{ grant("todo", "['id'],'relationships':['notes','notes']},{'collection':'note','columns':['id']", ""), error.DuplicateGrantRelationship, at ++ ".relationships.notes", "the relationship is named twice" },

        .{ grant("seen", "['total']", ",'predicate':{},'allow_delete':true"), wrong, "$.roles.r.seen", "none of its columns can be written" },
        .{ grant("todo", "['id']", ",'allow_delete':true"), wrong, at, "nothing says which rows the role writes: add 'delete_filter', or a 'predicate' for all it does, which may be {}" },
        .{ grant("todo", "['id']", ",'predicate':{},'insert_columns':[]"), wrong, at ++ ".insert_columns", "expected at least one column" },
        .{ grant("todo", "['id']", ",'predicate':{},'insert_columns':['id','id']"), error.DuplicateGrantColumn, at ++ ".insert_columns", "'id' is named twice" },
        .{ grant("note", "['id']", ",'predicate':{},'insert_columns':['made']"), wrong, "$.roles.r.note.insert_columns", "the database generates 'made'" },
        .{ grant("todo", "['id']", ",'owner':{'column':'title','claim':'x-hasura-user-id'},'insert_columns':['title']"), wrong, at ++ ".insert_columns", "'title' is the owner, which the server sets" },
        .{ grant("todo", "['id']", ",'owner':{'column':'title','claim':'x-hasura-user-id'},'allow_delete':true,'delete_filter':{}"), wrong, at ++ ".owner", "it says which rows each write reaches, so a write has no rule of its own for that" },
        .{ grant("note", "['id']", ",'owner':{'column':'made','claim':'x-hasura-user-id'},'insert_columns':['id']"), wrong, "$.roles.r.note.owner", "the database generates 'made', so an insert cannot set it" },
        .{ grant("todo", "['id']", ",'predicate':{},'insert_columns':['id'],'insert_presets':{'title':'a'},'insert_session_presets':{'title':'x-hasura-a'}"), wrong, at ++ ".insert_session_presets", "'title' has a preset already" },
        .{ grant("todo", "['id']", ",'predicate':{},'insert_columns':['id'],'insert_presets':{'title':null}"), wrong, at ++ ".insert_presets.title", "the column takes no null" },
        .{ grant("todo", "['id']", ",'predicate':{},'insert_columns':['id'],'insert_presets':{'id':1}"), wrong, at ++ ".insert_presets.id", "the role may set it itself, by 'insert_columns'" },

        .{ "'functions':[{'name':'find'}],'roles':[{'name':'r','select':[{'collection':'todo','columns':['id']}],'functions':['nope']}]", wrong, "$.roles.r.functions.nope", "'nope' is no tracked function" },
        .{ "'functions':[{'name':'find'}],'roles':[{'name':'r','select':[{'collection':'todo','columns':['id']}],'functions':['find']}]", wrong, "$.roles.r.functions.find", "it is a query, which every role that reads 'todo' has" },
        .{ "'functions':[{'name':'wipe','exposed_as':'mutation'}],'roles':[{'name':'r','select':[{'collection':'note','columns':['id']}],'functions':['wipe']}]", wrong, "$.roles.r.functions.wipe", "the role reads nothing of 'todo', which it returns" },
    });
}

fn hook(comptime given: []const u8) []const u8 {
    return "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'predicate':{},'allow_delete':true,'delete_validation':{" ++ given ++ "}}]}]";
}

test "calls to other services" {
    const bad = "expected an address that starts with https://, or on this machine with http://localhost:";
    const at = "$.roles.r.todo.delete_validation";
    try check(&.{
        .{ "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'insert_validation':{" ++ url ++ "}}]}]", error.InvalidGrant, "$.roles.r.todo.insert_validation", "it is of no use without 'insert_columns'" },
        .{ "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'update_validation':{" ++ url ++ "}}]}]", error.InvalidGrant, "$.roles.r.todo.update_validation", "it is of no use without 'update_columns'" },
        .{ "'roles':[{'name':'r','select':[{'collection':'todo','columns':['id'],'delete_validation':{" ++ url ++ "}}]}]", error.InvalidGrant, "$.roles.r.todo.delete_validation", "it is of no use without 'allow_delete'" },
        .{ hook("'url':'http://h.example/'"), error.InvalidGrant, at ++ ".url", bad },
        .{ hook(url ++ ",'timeout_seconds':61"), error.InvalidGrant, at ++ ".timeout_seconds", "expected 1 to 60 seconds" },
        .{ hook(url ++ ",'headers':[{'name':'a','value':'b'},{'name':'a b','value':'v'}]"), error.InvalidGrant, at ++ ".headers[1]", "expected a name of letters, digits, '-' and '_'" },
        .{ hook(url ++ ",'headers':[{'name':'a'}]"), error.InvalidGrant, at ++ ".headers[0]", "expected either a 'value' or a 'value_from_env'" },
        .{ hook(url ++ ",'headers':[{'name':'a','value_from_env':'PG_GQL_ADMIN_SECRET'}]"), error.InvalidGrant, at ++ ".headers[0]", "expected a variable whose name does not start with PG, as this server's own do" },
        .{ hook(url ++ ",'headers':[{'name':'a','value':'b\\r\\nc: d'}]"), error.InvalidGrant, at ++ ".headers[0]", "expected a value of one line" },
    });
}

fn typed(comptime name: []const u8, comptime rest: []const u8) []const u8 {
    return "'action_types':[{'name':'Out','kind':'object','fields':[{'name':'id','type':'Int'}]},{'name':'" ++ name ++ "'," ++ rest ++ "}]";
}

fn joined(comptime rest: []const u8) []const u8 {
    return typed("Made", "'kind':'object','fields':[{'name':'todo_id','type':'Int'},{'name':'all','type':'[Int!]'}],'relationships':[{" ++ rest ++ "}]");
}

fn action(comptime name: []const u8, comptime output: []const u8, comptime rest: []const u8) []const u8 {
    return typed("In", "'kind':'input','fields':[{'name':'a','type':'Int'}]") ++ ",'actions':[{'name':'" ++ name ++ "','output':'" ++ output ++ "'," ++ rest ++ "}]";
}

test "actions and their types" {
    const wrong = error.InvalidActionType;
    const at = "$.action_types[1]";
    const sent = url ++ ",'operation':'mutation'";
    try check(&.{
        .{ typed("a-b", "'kind':'scalar'"), wrong, at ++ ".name", "'a-b' is no GraphQL name" },
        .{ typed("todo", "'kind':'scalar'"), error.SchemaCollision, at ++ ".name", "the schema has a type 'todo' already" },
        .{ typed("Out", "'kind':'scalar'"), error.SchemaCollision, at ++ ".name", "'Out' is declared twice" },
        .{ typed("T", "'kind':'input'"), wrong, at ++ ".fields", "expected at least one field" },
        .{ typed("T", "'kind':'scalar','fields':[{'name':'a','type':'Int'}]"), wrong, at ++ ".fields", "only an input or an object has fields" },
        .{ typed("T", "'kind':'enum'"), wrong, at ++ ".values", "expected at least one value" },
        .{ typed("T", "'kind':'scalar','values':['A']"), wrong, at ++ ".values", "only an enum has values" },
        .{ typed("T", "'kind':'enum','values':['A','b-c']"), wrong, at ++ ".values[1]", "'b-c' is no GraphQL name" },
        .{ typed("T", "'kind':'input','fields':[{'name':'a b','type':'Int'}]"), wrong, at ++ ".fields[0].name", "'a b' is no GraphQL name" },
        .{ typed("T", "'kind':'input','fields':[{'name':'a','type':'Int'},{'name':'a','type':'Int'}]"), wrong, at ++ ".fields[1].name", "'a' is declared twice" },
        .{ typed("T", "'kind':'input','fields':[{'name':'a','type':'[Int'}]"), wrong, at ++ ".fields[0].type", "'[Int' is no type as GraphQL writes one, such as [String!]!" },

        .{ typed("T", "'kind':'scalar','relationships':[{'name':'todos','kind':'array','target':'todo','columns':[]}]"), wrong, at ++ ".relationships", "only an object has relationships" },
        .{ joined("'name':'a b','kind':'array','target':'todo','columns':[]"), wrong, at ++ ".relationships[0].name", "'a b' is no GraphQL name" },
        .{ joined("'name':'todo_id','kind':'array','target':'todo','columns':[]"), wrong, at ++ ".relationships[0].name", "'Made' has a field 'todo_id' already" },
        .{ joined("'name':'x','kind':'array','target':'nope','columns':[]"), wrong, at ++ ".relationships[0].target", "'nope' is no tracked table" },
        .{ queried ++ joined("'name':'x','kind':'array','target':'hits','columns':[]"), wrong, at ++ ".relationships[0].target", "'hits' is what a query answers, and no table" },
        .{ joined("'name':'x','kind':'array','target':'todo','columns':[]"), wrong, at ++ ".relationships[0].columns", "expected at least one column" },
        .{ joined("'name':'x','kind':'array','target':'todo','columns':[{'source':'todo_id','target':'id'},{'source':'todo_id','target':'id'}]"), wrong, at ++ ".relationships[0].columns[1].target", "'id' is joined twice" },
        .{ joined("'name':'x','kind':'array','target':'todo','columns':[{'source':'todo_id','target':'nope'}]"), wrong, at ++ ".relationships[0].columns[0].target", "'todo' has no column 'nope'" },
        .{ joined("'name':'x','kind':'array','target':'todo','columns':[{'source':'todo_id','target':'labels'}]"), wrong, at ++ ".relationships[0].columns[0].target", "'labels' is a list, or computed, and is not joined" },
        .{ joined("'name':'x','kind':'array','target':'todo','columns':[{'source':'nope','target':'id'}]"), wrong, at ++ ".relationships[0].columns[0].source", "'Made' has no field 'nope'" },
        .{ joined("'name':'x','kind':'array','target':'todo','columns':[{'source':'all','target':'id'}]"), wrong, at ++ ".relationships[0].columns[0].source", "'all' is a list, or an object, and is not joined" },
        .{ "'action_types':[{'name':'A','kind':'object','fields':[{'name':'b','type':'B'}]},{'name':'B','kind':'object','fields':[{'name':'id','type':'Int'}],'relationships':[{'name':'x','kind':'array','target':'todo','columns':[{'source':'id','target':'id'}]}]}]", wrong, "$.action_types[0].fields[0]", "'B' has relationships, and only what an action answers itself may" },

        .{ action("a b", "Out", sent), error.InvalidAction, "$.actions[0].name", "'a b' is no GraphQL name" },
        .{ action("act", "Out", "'operation':'query','url':'h.example'"), error.InvalidAction, "$.actions[0].url", "expected an address that starts with https://, or on this machine with http://localhost:" },
        .{ action("act", "Out", sent ++ ",'timeout_seconds':301"), error.InvalidAction, "$.actions[0].timeout_seconds", "expected 1 to 300 seconds" },
        .{ action("act", "Out", sent ++ ",'headers':[{'name':'','value':'a'}]"), error.InvalidAction, "$.actions[0].headers[0]", "expected a name of letters, digits, '-' and '_'" },
        .{ action("act", "Out", url ++ ",'operation':'query','kind':'asynchronous'"), error.InvalidAction, "$.actions[0].kind", "only a mutation is asynchronous" },
        .{ action("act", "Out", sent ++ ",'idempotent':true"), error.InvalidAction, "$.actions[0].idempotent", "only an asynchronous action is sent again" },
        .{ action("act", "Out", sent ++ ",'request_transform':{'method':'TRACE'}"), error.InvalidAction, "$.actions[0].request_transform.method", "expected GET, POST, PUT, PATCH or DELETE" },
        .{ action("act", "Out", sent ++ ",'request_transform':{'url':'/x'}"), error.InvalidAction, "$.actions[0].request_transform.url", "expected {{$base_url}} at its start" },
        .{ action("act", "Out", sent ++ ",'response_transform':'{{if $body}}1{{end}}'"), error.InvalidAction, "$.actions[0].response_transform", "not read past character 2: {{ }} holds a path from $body, $session_variables or $base_url, and no condition, loop or function" },
        .{ action("act", "Out", sent ++ ",'arguments':[{'name':'a','type':'In'},{'name':'a','type':'In'}]"), error.InvalidAction, "$.actions[0].arguments[1].name", "'a' is declared twice" },
        .{ action("act", "Out", sent ++ ",'arguments':[{'name':'a','type':'Out'}]"), wrong, "$.actions[0].arguments[0].type", "'Out' is an object, and is not sent" },
        .{ action("act", "Out", sent ++ ",'arguments':[{'name':'a','type':'nope'}]"), wrong, "$.actions[0].arguments[0].type", "'nope' is no declared type, and no column is of it" },
        .{ action("insert_x", "Out", sent), error.SchemaCollision, "$.actions[0].name", "a name that starts with 'insert_' is that of a table's write" },
        .{ action("todo", "Out", sent), error.SchemaCollision, "$.actions[0].name", "the schema has a field 'todo' already" },
        .{ action("In", "Out", sent ++ ",'kind':'asynchronous'"), error.SchemaCollision, "$.actions[0].name", "the schema has a type 'In' already" },
        .{ action("act", "Out!!", sent), wrong, "$.actions[0].output", "'Out!!' is no type as GraphQL writes one, such as [String!]!" },
        .{ action("act", "In", sent), wrong, "$.actions[0].output", "'In' is an input, and is not answered" },
        .{ action("act", "todo", sent), wrong, "$.actions[0].output", "'todo' is a type of the tables, and an action has its own" },
        .{ action("act", "Out", sent ++ ",'roles':['x']"), error.UnknownRole, "$.actions[0].roles", "'x' is no role" },
    });
}

fn endpoint(comptime method: []const u8, comptime path: []const u8, comptime query: []const u8) []const u8 {
    return "'endpoints':[{'name':'e','method':'" ++ method ++ "','path':'" ++ path ++ "','query':'" ++ query ++ "'}]";
}

test "REST endpoints" {
    const read = "{ todo { id } }";
    const by_id = "query($id: Int!) { todo_by_pk(id: $id) { id } }";
    const letters = "expected letters, digits, '-', '_' and '.' between two slashes, or one {parameter}, and not ";
    try check(&.{
        .{ "'endpoints':[{'name':'','method':'GET','path':'/api/v1/a','query':'{ todo { id } }'}]", error.InvalidEndpointName, "$.endpoints[0].name", "expected 1 to 64 characters" },
        .{ endpoint("HEAD", "/api/v1/a", read), error.InvalidEndpointMethod, "$.endpoints[0].method", "expected GET, POST, PUT, PATCH or DELETE" },
        .{ endpoint("GET", "/api/v1/:id", by_id), error.InvalidEndpointPath, "$.endpoints[0].path", "a parameter is written {name}, and nothing else has a ':'" },
        .{ endpoint("GET", "/api/rest/a", read), error.InvalidEndpointPath, "$.endpoints[0].path", "expected a path under /api/v1/" },
        .{ endpoint("GET", "/api/v1/pages/a", read), error.InvalidEndpointPath, "$.endpoints[0].path", "this server answers under /api/v1/pages/ itself" },
        .{ endpoint("GET", "/api/v1/a//b", read), error.InvalidEndpointPath, "$.endpoints[0].path", letters ++ "''" },
        .{ endpoint("GET", "/api/v1/../a", read), error.InvalidEndpointPath, "$.endpoints[0].path", letters ++ "'..'" },
        .{ endpoint("GET", "/api/v1/a b", read), error.InvalidEndpointPath, "$.endpoints[0].path", letters ++ "'a b'" },
        .{ endpoint("GET", "/api/v1/{1}", read), error.InvalidEndpointPath, "$.endpoints[0].path", "'1' is no GraphQL name, as a parameter's is" },
        .{ endpoint("GET", "/api/v1/{id}/{id}", by_id), error.InvalidEndpointPath, "$.endpoints[0].path", "{id} stands twice" },
        .{ endpoint("GET", "/api/v1/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a", read), error.InvalidEndpointPath, "$.endpoints[0].path", "expected at most 16 parts after /api/v1/" },
        .{ "'endpoints':[{'name':'e','method':'GET','path':'/api/v1/a','query':'{ todo { id } }','sunset':'soon'}]", error.InvalidEndpointSunset, "$.endpoints[0].sunset", "expected a date, such as 2027-01-31" },
        .{ endpoint("GET", "/api/v1/a", "{ todo "), error.InvalidEndpointDocument, "$.endpoints[0].query", "not a valid graphql query: unexpected end at line 1, column 8" },
        .{ endpoint("GET", "/api/v1/a", "query A { todo { id } } query B { todo { id } }"), error.InvalidEndpointDocument, "$.endpoints[0].query", "expected one query or one mutation" },
        .{ endpoint("POST", "/api/v1/a", read), error.UnsafeEndpoint, "$.endpoints[0].method", "expected GET, for a query" },
        .{ endpoint("GET", "/api/v1/a", "mutation { delete_todo(where: {}) { affected_rows } }"), error.UnsafeEndpoint, "$.endpoints[0].method", "expected POST, PUT, PATCH or DELETE, for a mutation" },
        .{ endpoint("GET", "/api/v1/{id}", read), error.EndpointParameter, "$.endpoints[0].path", "the operation has no variable '$id'" },
        .{ endpoint("GET", "/api/v1/{ids}", "query($ids: [Int!]) { todo(where: {id: {_in: $ids}}) { id } }"), error.EndpointParameter, "$.endpoints[0].path", "'$ids' is '[Int!]', and a path holds single values" },
        .{ endpoint("GET", "/api/v1/a", "{ todo { nope } }"), error.InvalidEndpoint, "$.endpoints[0].query", "the schema does not accept it: field 'nope' not found in type: 'todo' at $.selectionSet.todo.selectionSet.nope" },
        .{ endpoint("GET", "/api/v1/a", "{ a: todo { id } b: todo { id } }"), error.InvalidEndpointDocument, "$.endpoints[0].query", "expected one root field, whose value is the answer" },
        .{ endpoint("GET", "/api/v1/a", "{ todo(distinct_on: [title], order_by: [{id: asc}]) { id } }"), error.InvalidEndpoint, "$.endpoints[0].query", "\"distinct_on\" columns must match initial \"order_by\" columns" },
        .{ endpoint("GET", "/api/v1/a", "{ __schema { types { name } } }"), error.InvalidEndpointDocument, "$.endpoints[0].query", "'__schema' is about the schema, and is asked at /graphql" },
        .{ "'endpoints':[{'name':'e','method':'GET','path':'/api/v1/a','query':'{ todo { id } }'},{'name':'e','method':'GET','path':'/api/v1/b','query':'{ todo { id } }'}]", error.DuplicateEndpoint, "$.endpoints[1].name", "'e' is declared twice" },
        .{ "'endpoints':[{'name':'one','method':'GET','path':'/api/v1/{id}','query':'" ++ by_id ++ "'},{'name':'all','method':'GET','path':'/api/v1/all','query':'{ todo { id } }'}]", error.AmbiguousEndpoint, "$.endpoints[1].path", "'one' answers the same requests at /api/v1/{id}" },
        .{ "'endpoints':[{'name':'one','method':'GET','path':'/api/v1/{id}','query':'" ++ by_id ++ "'},{'name':'del','method':'DELETE','path':'/api/v1/{key}','query':'mutation($key: Int!) { delete_todo_by_pk(id: $key) { id } }'}]", error.AmbiguousEndpoint, "$.endpoints[1].path", "'one' has the same path and names a parameter otherwise: /api/v1/{id}" },
    });
}

fn remote(comptime sdl: []const u8, comptime rest: []const u8) []const u8 {
    return "'remote_schemas':[{'name':'pets'," ++ url ++ ",'sdl':'" ++ sdl ++ "'" ++ rest ++ "}]";
}

const pets = "type Query { pet(id: ID!, size: Size, limit: Int = 5, near: Near): Pet  pets: [Pet!]! } type Mutation { feed(id: ID!): Pet } " ++
    "interface Named { name(as: String): String } type Pet implements Named { id: ID! name(as: String): String } enum Size { BIG SMALL } input Near { x: Int! y: Int = 1 } scalar When";

fn permitted(comptime sdl: []const u8) []const u8 {
    return role ++ "," ++ remote(pets, ",'roles':[{'role':'r','sdl':'" ++ sdl ++ "'}]");
}

test "remote schemas" {
    const wrong = error.InvalidRemoteSchema;
    const collides = error.RemoteCollision;
    const at = "$.remote_schemas[0]";
    try check(&.{
        .{ "'remote_schemas':[{'name':''," ++ url ++ ",'sdl':''}]", wrong, at ++ ".name", "expected a name" },
        .{ "'remote_schemas':[{'name':'a'," ++ url ++ ",'sdl':'type Query { a: Int }'},{'name':'a'," ++ url ++ ",'sdl':'type Query { b: Int }'}]", wrong, "$.remote_schemas[1].name", "'a' is declared twice" },
        .{ remote(pets, ",'namespace':'a b'"), wrong, at ++ ".namespace", "'a b' is no GraphQL name" },
        .{ remote(pets, ",'timeout_seconds':0"), wrong, at ++ ".timeout_seconds", "expected 1 to 600 seconds" },
        .{ remote("type Query { pet: Pet }", ""), wrong, at ++ ".sdl", "'Query.pet' is of the type 'Pet', which is not declared" },
        .{ remote("type Query { a: Int self: Query }", ""), wrong, at ++ ".sdl", "'Query.self' answers 'Query', where operations start, which is not published" },
        .{ remote("type Query { a: Any } union Any = Query", ""), wrong, at ++ ".sdl", "'Any' lists 'Query', where operations start, which is not published" },
        .{ remote(pets, ",'type_names':{'mapping':{'Cat':'Dog'}}"), wrong, at ++ ".type_names.mapping", "the service has no type 'Cat'" },
        .{ remote(pets, ",'type_names':{'mapping':{'Query':'Dog'}}"), wrong, at ++ ".type_names.mapping", "'Query' is not published, or is a type of GraphQL itself, and gets no other name" },
        .{ remote(pets, ",'type_names':{'prefix':'a-'}"), wrong, at ++ ".type_names", "it makes 'a-Named' of 'Named', which is no GraphQL name" },
        .{ remote(pets, ",'type_names':{'mapping':{'Pet':'A','Named':'A'}}"), collides, at ++ ".type_names", "it makes 'A' of two types" },
        .{ remote(pets, ",'field_names':{'Cat':{}}"), wrong, at ++ ".field_names.Cat", "the service has no type 'Cat'" },
        .{ remote(pets, ",'field_names':{'Query':{}}"), wrong, at ++ ".field_names.Query", "'root_fields' and 'mutation_fields' name the fields of 'Query'" },
        .{ remote(pets, ",'field_names':{'Size':{}}"), wrong, at ++ ".field_names.Size", "'Size' has no fields that are answered" },
        .{ remote(pets, ",'field_names':{'Pet':{'mapping':{'nope':'x'}}}"), wrong, at ++ ".field_names.Pet.mapping", "'Pet' has no field 'nope'" },
        .{ remote(pets, ",'field_names':{'Pet':{'suffix':'-x'}}"), wrong, at ++ ".field_names.Pet", "it makes 'id-x' of 'id', which is no GraphQL name" },
        .{ remote(pets, ",'field_names':{'Pet':{'mapping':{'id':'name'}}}"), wrong, at ++ ".field_names.Pet", "it makes 'name' of two fields" },
        .{ remote(pets, ",'field_names':{'Pet':{'mapping':{'name':'called'}}}"), wrong, at ++ ".field_names", "'name' would be 'name' in 'Named', and 'called' in 'Pet', which implements it" },
        .{ remote(pets, ",'root_fields':{'mapping':{'nope':'x'}}"), wrong, at ++ ".root_fields.mapping", "the service has no root field 'nope'" },
        .{ remote(pets, ",'mutation_fields':{'mapping':{'nope':'x'}}"), wrong, at ++ ".mutation_fields.mapping", "the service has no mutation 'nope'" },
        .{ remote(pets, ",'root_fields':{'prefix':'a-'}"), wrong, at ++ ".root_fields", "it makes 'a-pet' of 'pet', which is no GraphQL name" },
        .{ remote(pets, ",'root_fields':{'mapping':{'pet':'pets'}}"), collides, at ++ ".root_fields", "it makes 'pets' of two root fields" },
        .{ remote("type Query { a: Int } type Mutation { insert_todo: Int }", ",'mutation_fields':{}"), collides, at ++ ".mutation_fields", "the schema has a root field 'insert_todo' already: another name here, or a 'namespace', keeps them apart" },
        .{ remote("type Query { todo: Int }", ""), collides, at ++ ".root_fields", "the schema has a root field 'todo' already: another name here, or a 'namespace', keeps them apart" },
        .{ remote("type Query { a: todo } type todo { id: Int }", ""), collides, at, "the schema has another type 'todo' already: 'type_names' gives the service's a name of its own" },
        .{ remote("type Query { a: Int }", ",'namespace':'todo'"), collides, at ++ ".namespace", "the schema has a root field 'todo' already" },
        .{ remote("schema { query: _by_pk } type _by_pk { a: Int }", ",'namespace':'nsQuery'") ++ ",'collection_names':{'note':'nsQuery_by_pk'}", collides, at ++ ".namespace", "the schema has a type 'nsQuery_by_pk' already" },

        .{ remote(pets, ",'roles':[{'role':'x','sdl':''}]"), error.UnknownRole, at ++ ".roles[0].role", "'x' is no role" },
        .{ role ++ "," ++ remote(pets, ",'roles':[{'role':'r','sdl':'type Query { pets: [Pet!]! } type Pet { id: ID! }'},{'role':'r','sdl':''}]"), wrong, at ++ ".roles[1].role", "'r' is declared twice" },
        .{ permitted("type Query {"), wrong, at ++ ".roles[0].sdl", "unexpected end at line 1, column 13" },
        .{ permitted("schema { query: Q } type Q { pets: Int }"), wrong, at ++ ".roles[0].sdl", "queries start at 'Q' here, and at 'Query' in the service's schema" },
        .{ permitted("schema { query: Query mutation: M } type Query { pets: Int } type M { a: Int }"), wrong, at ++ ".roles[0].sdl", "mutations start at 'M' here, and at 'Mutation' in the service's schema" },
        .{ role ++ "," ++ remote("type Query { a: Int }", ",'roles':[{'role':'r','sdl':'type Query { a: Int } type Mutation { a: Int }'}]"), wrong, at ++ ".roles[0].sdl", "the service has no mutations" },
        .{ permitted("type Query { pets: [Cat!]! } type Cat { id: ID! }"), wrong, at ++ ".roles[0].sdl", "'Query.pets' is '[Cat!]!' here, and '[Pet!]!' in the service's schema" },
        .{ permitted("type Query { pets: [Pet!]! } type Pet { id: ID! } type Cat { id: ID! }"), wrong, at ++ ".roles[0].sdl", "the service has no type 'Cat'" },
        .{ permitted("type Query { pets: [Pet!]! } type Pet { id: ID! } scalar Size"), wrong, at ++ ".roles[0].sdl", "'Size' is of another kind in the service's schema" },
        .{ permitted("type Query { pets: [Pet!]! } type Pet { id: ID! } enum Size { HUGE }"), wrong, at ++ ".roles[0].sdl", "'Size' has no 'HUGE' in the service's schema" },
        .{ permitted("type Query { pets: [Pet!]! } type Pet { age: Int }"), wrong, at ++ ".roles[0].sdl", "'Pet' has no 'age' in the service's schema" },
        .{ permitted("type Query { pet(id: ID!, age: Int): Pet } type Pet { id: ID! }"), wrong, at ++ ".roles[0].sdl", "'pet' has no 'age' in the service's schema" },
        .{ permitted("type Query { pet(id: ID): Pet } type Pet { id: ID! }"), wrong, at ++ ".roles[0].sdl", "'id' of 'pet' is 'ID' here, and 'ID!' in the service's schema" },
        .{ permitted("type Query { pet(id: ID!, limit: Int = 9): Pet } type Pet { id: ID! }"), wrong, at ++ ".roles[0].sdl", "'limit' of 'pet' has another default in the service's schema" },
        .{ permitted("type Query { pet(limit: Int): Pet } type Pet { id: ID! }"), wrong, at ++ ".roles[0].sdl", "'Query.pet' cannot be asked without 'id', which is left out" },
        .{ permitted("type Query { pet(id: ID!, near: Near): Pet } type Pet { id: ID! } input Near { y: Int }"), wrong, at ++ ".roles[0].sdl", "'Near' cannot be sent without 'x', which is left out" },
        .{ permitted("type Query { pets: [Pet!]! } interface Named { name: String } type Pet implements Named { name(as: String @preset(value: 1)): String }"), wrong, at ++ ".roles[0].sdl", "'name' is preset one way in 'Named' and another in 'Pet', which implements it, so one could be asked past the other" },
        .{ permitted("type Query { pet(id: ID!, limit: Int @preset(value: $v)): Pet } type Pet { id: ID! }"), wrong, at ++ ".roles[0].sdl", "unexpected '$' at line 1, column 53" },
        .{ permitted("type Query { pet(id: ID!, limit: Int @preset(value: a)): Pet } type Pet { id: ID! }"), wrong, at ++ ".roles[0].sdl", "the preset of 'limit' is no 'Int'" },
        .{ permitted("type Query { pet(id: ID!, near: Near @preset(value: \\'x-hasura-near\\')): Pet } type Pet { id: ID! } input Near { x: Int! }"), wrong, at ++ ".roles[0].sdl", "'near' is 'Near', which one session variable cannot fill" },
        .{ role ++ "," ++ remote("type Query { a(all: [In!]): Int } input In { x: Int }", ",'roles':[{'role':'r','sdl':'type Query { a(all: [In!]): Int } input In { x: Int @preset(value: 1) }'}]"), wrong, at ++ ".roles[0].sdl", "every field of 'In' is preset, and a list of it cannot be" },
    });
}

fn join(comptime name: []const u8, comptime field: []const u8) []const u8 {
    return remote(pets, "") ++ ",'remote_relationships':[{'source':'todo','name':'" ++ name ++ "','remote_schema':'pets','field':" ++ field ++ "}]";
}

test "remote relationships" {
    const wrong = error.InvalidRemoteRelationship;
    const at = "$.remote_relationships[0]";
    const one = "{'pet':{'arguments':{'id':'$id'}}}";
    const shape = "expected one field of the service in each place, with an object that holds its 'arguments' and the next 'field'";
    try check(&.{
        .{ "'remote_relationships':[{'source':'nope','name':'pet','remote_schema':'pets','field':{}}]", wrong, at ++ ".source", "'nope' is no tracked table" },
        .{ "'remote_relationships':[{'source':'todo','name':'pet','remote_schema':'pets','field':{}}]", wrong, at ++ ".remote_schema", "'pets' is no remote schema" },
        .{ "'remote_relationships':[{'source':'todo','name':'pet','remote_schema':'pets','field':{},'max_keys':0}]", wrong, at ++ ".max_keys", "expected at least 1" },
        .{ join("a b", one), wrong, at ++ ".name", "'a b' is no GraphQL name" },
        .{ join("title", one), error.DuplicateGraphQLFieldName, at ++ ".name", "'todo' has a field 'title' already" },
        .{ join("pet", "{}"), wrong, at ++ ".field", shape },
        .{ join("pet", "{'pet':1}"), wrong, at ++ ".field", shape },
        .{ join("pet", "{'pet':{'argument':{}}}"), wrong, at ++ ".field", "'pet' holds 'argument', which is neither 'arguments' nor 'field'" },
        .{ join("pet", "{'pet':{'arguments':[]}}"), wrong, at ++ ".field", "expected an object as the 'arguments' of 'pet'" },
        .{ join("pet", "{'a':{'field':{'a':{'field':{'a':{'field':{'a':{'field':{'a':{'field':{'a':{'field':{'a':{'field':{'a':{'field':{'a':{}}}}}}}}}}}}}}}}}}"), wrong, at ++ ".field", "expected at most 8 fields, one in the other" },
        .{ join("pet", "{'pet':{'arguments':{'id':'$nope'}}}"), wrong, at ++ ".field", "'todo' has no column 'nope'" },
        .{ join("pet", "{'pet':{'arguments':{'id':1}}}"), wrong, at ++ ".field", "expected a column of 'todo' in an argument, as in \"$id\"" },
        .{ join("pet", "{'nope':{'arguments':{'id':'$id'}}}"), wrong, at ++ ".field", "'query_root' has no field 'nope'" },
        .{ join("pet", "{'pet':{'arguments':{'nope':'$id'}}}"), wrong, at ++ ".field", "'pet' takes no argument 'nope'" },
        .{ join("pet", "{'pet':{'arguments':{'limit':'$id'},'field':{'id':{}}}}"), wrong, at ++ ".field", "'pet' needs the argument 'id', and only the last field takes one from a caller" },
        .{ join("pet", "{'pets':{'field':{'name':{'arguments':{'as':'$title'}}}}}"), wrong, at ++ ".field", "'pets' is a list, and leads to no further field" },
        .{ join("pet", "{'pet':{'arguments':{'id':'$id','near':{'z':1}}}}"), wrong, at ++ ".field", "'Near' has no field 'z'" },
    });
}

fn trigger(comptime table: []const u8, comptime rest: []const u8) []const u8 {
    return "'event_triggers':[{'name':'t','table':'" ++ table ++ "'," ++ rest ++ "}]";
}

test "event triggers" {
    const wrong = error.InvalidEventTrigger;
    const at = "$.event_triggers[0]";
    try check(&.{
        .{ "'event_triggers':[{'name':'-a','table':'todo','insert':{}}]", wrong, at ++ ".name", "expected 1 to 42 letters, digits, '_' and '-', and no '-' at its start" },
        .{ "'event_triggers':[{'name':'a','table':'todo','insert':{}},{'name':'a','table':'todo','insert':{}}]", wrong, "$.event_triggers[1].name", "'a' is declared twice" },
        .{ trigger("nope", "'insert':{}"), wrong, at ++ ".table", "'nope' is no tracked table" },
        .{ queried ++ trigger("hits", "'insert':{}"), wrong, at ++ ".table", "'hits' is what a query answers, and no table" },
        .{ "'tables':['$pggql$'],'collection_names':{'$pggql$':'odd'}," ++ trigger("odd", "'insert':{}"), wrong, at ++ ".table", "no trigger can name '$pggql$'" },
        .{ trigger("todo", "'manual':false"), wrong, at, "it records nothing: say 'insert', 'update' or 'delete', or that it is 'manual'" },
        .{ trigger("todo", "'insert':{'columns':['id']}"), wrong, at ++ ".insert.columns", "only an update is narrowed by the columns that change" },
        .{ trigger("todo", "'update':{'columns':[]}"), wrong, at ++ ".update.columns", "expected at least one column, or no such key for any of them" },
        .{ trigger("todo", "'update':{'columns':['nope']}"), wrong, at ++ ".update.columns[0]", "'todo' has no column 'nope'" },
        .{ trigger("todo", "'delete':{'payload':['nope']}"), wrong, at ++ ".delete.payload[0]", "'todo' has no column 'nope'" },
        .{ trigger("todo", "'insert':{}," ++ url ++ ",'retention_hours':0"), wrong, at ++ ".retention_hours", "expected at least 1" },
        .{ trigger("todo", "'insert':{}," ++ url ++ ",'retries':101"), wrong, at ++ ".retries", "expected 0 to 100" },
        .{ trigger("todo", "'insert':{}," ++ url ++ ",'retry_interval_seconds':86401"), wrong, at ++ ".retry_interval_seconds", "expected 0 to 86400" },
        .{ trigger("todo", "'insert':{},'timeout_seconds':0"), wrong, at ++ ".timeout_seconds", "expected 1 to 3600" },
        .{ trigger("todo", "'insert':{},'headers':[{'name':'a','value':'b'}]"), wrong, at ++ ".headers", "it is of no use without 'url'" },
        .{ trigger("todo", "'insert':{},'request_transform':{}"), wrong, at ++ ".request_transform", "it is of no use without 'url'" },
        .{ trigger("todo", "'insert':{},'url':'http://h.example/'"), wrong, at ++ ".url", "expected an address that starts with https://, or on this machine with http://localhost:" },
        .{ trigger("todo", "'insert':{}," ++ url ++ ",'request_transform':{'method':'GET'}"), wrong, at ++ ".request_transform.remove_body", "expected true, for a GET request has no body" },
    });
}
