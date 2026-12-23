# Changing the work board project

The API is served from `metadata.json`. Edit it to change what each role can read or write.
`catalog.json` is a snapshot of the database (tables, columns, keys). If the database must change,
write the SQL in `migration.sql` (plain PostgreSQL, run once); otherwise do not create that file.
Table names go in `tables`; a new table or view must be listed there before a role can be granted it.

## Shape

    {"version":1, "tables":[...], "roles":[{"name":"member","select":[ GRANT, ... ]}, ...],
     "root_fields":{...}, "column_names":{...}, "endpoints":[...]}

A GRANT is one object per table a role may use:

| Field | Meaning |
|---|---|
| `collection`, `columns` | The table and the columns the role can read |
| `relationships` | Relationships the role may follow. Many-to-one is the foreign key column without `_id` (`task.project_id` gives `project`); one-to-many is `<child table>_by_<column>` (`task_by_project_id`). The role needs a grant on the target table |
| `predicate` | Rows the role can read, e.g. `{"archived":{"_eq":false}}`; `{"owner_id":{"_eq":{"session":"x-hasura-user-id"}}}` compares with the caller. Also `_gt`, `_lt`, `_lte`, `_gte`, `_neq`, `_in`, `_and`, `_or` |
| `owner` | `{"column":"author_id","claim":"x-hasura-user-id"}`: rows the caller owns, for reads and writes |
| `limit`, `allow_aggregates` | Most rows returned; whether `<table>_aggregate` is offered |
| `query_root_fields` | Subset of `select`, `select_by_pk`, `select_aggregate`; `subscription_root_fields` takes `select_stream` too |
| `insert_columns` | Columns a caller may supply when inserting (absent: no insert) |
| `insert_session_presets` | `{"author_id":"x-hasura-user-id"}` sets a column from the caller; it must not also be in `insert_columns` |
| `insert_scope` | Rows a new row must match, same form as `predicate`. A write grant needs a scope: `owner`, `predicate`, `insert_scope` or `update_filter`/`delete_filter` |
| `insert_predicate`, `update_predicate` | Extra conditions every written row must meet |
| `update_columns`, `update_filter` | Columns that may change; rows an update may touch (same form as `predicate`) |
| `allow_delete`, `delete_filter` | Whether rows may be deleted; rows a delete may touch |

Top level: `"root_fields": {"task": {"select": "tasks"}}` renames a root field;
`"column_names": {"task": {"due": "due_date"}}` renames a column in the API (grants then use the new name);
`"endpoints": [{"name","method","path":"/api/v1/...{id}","query":"query($id: Int!) { task_by_pk(id: $id) { id } }"}]`
binds a REST route to one GraphQL operation.

A role the file does not grant a table to cannot see it. Never widen access beyond what the task asks.
