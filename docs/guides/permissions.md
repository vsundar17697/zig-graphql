# Roles and permissions

## Declaring a role

A metadata file can define read roles with per-collection column grants, an
optional row limit, and an ownership comparison against a session header.

```json
{
  "version": 1,
  "tables": ["todos"],
  "roles": [{
    "name": "user",
    "select": [{
      "collection": "todos",
      "columns": ["id", "title", "is_completed"],
      "owner": {"column": "user_id", "claim": "x-hasura-user-id"},
      "limit": 100
    }]
  }]
}
```

Roles require `PG_GQL_ADMIN_SECRET`. Test a scoped request with the admin
secret, `x-hasura-role: user`, and the declared session header. Introspection
uses the role's published schema. Scoped requests support GraphQL reads and explicitly granted writes.
Aggregates require `allow_aggregates: true` on the grant. The admin credential
is for operators and trusted backends.

### Signed-in callers

For end-user reads, configure `PG_GQL_JWT_HS256_KEY` (at least 32 bytes),
`PG_GQL_JWT_ISSUER`, and `PG_GQL_JWT_AUDIENCE` together. Keep the admin
secret configured for operator access. Clients send `Authorization: Bearer
<token>` to `/v1/graphql`. The token must include an expiration,
matching issuer and audience, and Hasura's
`https://hasura.io/jwt/claims` object with a default role, allowed roles,
and any session claims required by the policy. Clients can request a configured non-admin role
from their signed allowed-role list. Ownership claims are read from the
token. Bearer credentials apply to scoped GraphQL operations.

### Callers without credentials

To allow public GraphQL access, set `PG_GQL_UNAUTHORIZED_ROLE` to a
configured role that needs no session claims. Requests without credentials
use that role's schema and permissions. An explicit invalid credential or
role header is rejected. The admin secret is still required for NDC routes
and administrative access.

### Writes

Add `"insert_columns": ["title", "is_public"]` to an ownership-scoped
grant to enable inserts. The engine supplies the owner from the verified
session and checks the resulting rows before committing. Add
`"update_columns": ["title", "is_completed"]` and `"allow_delete": true`
to enable filtered updates and deletes. An empty client filter still applies
the ownership condition. Updates also check the resulting rows before commit.
A grant with both insert and update columns also permits upserts. The
existing owner must match the verified session before a conflict update.
Set `allow_explicit_owner` to true for clients that supply the owner in
the insert input. The supplied owner must match the verified claim.
Primary-key updates and deletes are available when the role can select every
key column. The engine applies the ownership condition alongside the key
and returns null when no accessible row matches.

An upsert whose `update_columns` are `[]` ignores conflicts. A grant with
`"columns": []` is for writing alone.

### Presets

Use `insert_presets` to assign metadata-defined values to every row in an
insert. For example, `"insert_presets": {"source": "member"}` sets the
source on each insert by the role. Preset columns must be separate from
the role's `insert_columns` and ownership column. A preset may be of any type, and
null where the column takes it.

Use `"insert_session_presets": {"created_by": "x-hasura-user-id"}` to set
a column from a verified session claim. For bearer requests, the engine
reads the claim from the signed token. A missing or invalid claim rejects
the insert.

The corresponding `update_presets` and `update_session_presets` apply to
primary-key and filtered updates and to the conflict-update branch of an
upsert. Preset columns must be separate from `update_columns`.

### Related tables

To expose nested reads for a role, add a `relationships` list to the source
collection grant and a select grant for each target collection. The engine
uses the server's relationship mapping and applies the target's policy on
every nested read. A filtered object relationship can return `null`. The
generated GraphQL filter inputs include granted relationships. Reads, filtered
writes, and conflict updates apply the related table’s row policy when
evaluating relationship filters.

## Rules

A rule is a condition on a row, written like a query's `where`. A grant may have one
for each thing it decides:

| In the grant | What it decides |
|---|---|
| `predicate` | The rows the role reads, and those that a write with no rule of its own reaches |
| `insert_scope`, `update_filter`, `delete_filter` | The rows that one write reaches ([below](#rows-a-write-reaches)) |
| `insert_predicate`, `update_predicate` | What a row must also be once it is written. A write that leaves one otherwise changes nothing |

This role reads public tasks and its own:

```json
{"predicate": {"_or": [
  {"is_public": {"_eq": true}},
  {"assignee_id": {"_eq": {"session": "x-hasura-user-id"}}}
]}}
```

- **Operators.** Those of a query's filter, for [every type](schema.md#filters), with
  `_and`, `_or` and `_not`. A rule may use columns, computed fields and relationships
  that the role itself does not have.
- **The caller's session** stands for a value, as `{"session": "x-hasura-user-id"}`. Where
  the operator or the column takes a list, it is the whole one:
  `{"project_id": {"_in": {"session": "x-hasura-project-ids"}}}`, JSON in a token, and in a
  header `[1, 2]` or PostgreSQL's `{1,2}`. A request is refused that lacks a variable its
  rules read, or that holds in it what the column's type cannot be.
- **Another column** of the same type is compared by `_ceq`, `_cneq`, `_cgt`, `_cgte`,
  `_clt` and `_clte`: `{"starts_at": {"_clt": "ends_at"}}`. From within a related row,
  `["$", "org_id"]` is the column of the row that the rule is about:
  `{"owner": {"org_id": {"_ceq": ["$", "org_id"]}}}`.
- **Related rows.** `{"project": {"is_open": {"_eq": true}}}` holds where a related row is
  so, and `{"_exists": {"_table": "holiday", "_where": {…}}}` where any row of
  another table is.
- **Null.** Comparing with a column that is null is neither true nor false. Such a row is
  not read, and a check refuses it, as PostgreSQL's own row security does and v2's checks
  do not. Say what you want of one with `_is_null`: `{"_or": [{"score": {"_is_null":
  true}}, {"score": {"_gt": 0}}]}`.

Rules are read once, when the metadata is loaded. One that cannot be kept stops the load, and
the error names it:

```
'titel' is no column or relationship of 'todo' at $.roles.user.todo.predicate.titel
```

### Short forms

`owner` is the rule that a column equals a session variable, and sets that column in
each insert. `"row_filter": {"visible": true, "archived_at": null}` is a rule that each
column has that value. `insert_check` and `update_check` are the same for a row
once written. All that a grant says holds at once.

### Rows a write reaches

A write reaches the rows the role reads, and a row it writes must still be one of them.
A write with a rule of its own goes by that alone: `update_filter` and `delete_filter`
choose the rows an update or delete may touch, and `insert_scope` what a new row must
match. An update with its own filter may leave a row outside the read scope; only its
checks bind the result. They cannot be combined with `owner`. Something must say which
rows a write reaches: a `predicate` of `{}` is every row. What a mutation
returns is not filtered again, as in v2. An upsert checks each row it inserts
as an insert and each row it updates as an update; an update with no check of
its own answers to the insert's. Where the two differ, the table cannot be
partitioned.

A write marked `insert_backend_only`, `update_backend_only` or
`delete_backend_only` is offered only to a request that presents the admin
secret, names the role and sends `x-hasura-use-backend-only-permissions: true`.
`query_root_fields` limits the role's query roots to those listed among
`select`, `select_by_pk` and `select_aggregate`; relationships are unaffected.
`subscription_root_fields` does the same for [subscriptions](subscriptions.md), on
its own and with `select_stream` too: leave it out for all, or give `[]` for none.

## Role composition

`inherited_roles: [{"name": "n", "roles": ["a", "b"]}]` composes roles as v2
does: cells no parent shows read as null. The role gets an insert, update or
delete when every parent that has it states it alike. Where parents read
different rows, a write without a scope of its own may be left out, a write
returns only the columns its parents all show, and computed fields needing the
whole row are not offered. Writes publish the session as `hasura.user` for
triggers and row-level security; an administrator's carries only the role.

## Input validation

A grant's `insert_validation`, `update_validation` and `delete_validation` name
a webhook that is asked before the write, as v2's `validate_input`:

```json
{"url": "https://checks.internal/item", "timeout_seconds": 5,
 "headers": [{"name": "x-key", "value_from_env": "CHECK_KEY"}],
 "forward_client_headers": false}
```

It receives `{"version": 1, "role", "session_variables", "data": {"input": [...]}}`
with the caller's own input, without presets. Rows inserted through a
relationship are also sent to their table's hook. `200` allows the write; `400`
with `{"message": ...}` refuses it with those words; anything else fails the
request. Hooks are asked in order, before the transaction and without holding a
database connection, so a hook cannot rely on the rows being unchanged by the
time of the write: keep invariants in the database. An upsert asks the insert
hook only, as v2 does.

The URL must be `https` or loopback. A missing `value_from_env` stops the load,
and names starting `PG` are refused. The admin secret is never forwarded.
Administrators without a role are not checked. A native command cannot write
through a grant that has a hook.

## API controls

Metadata bounds what a role may ask. The administrator is exempt.

```json
{"allowlist": [{"query": "{ todo { id } }"}, {"query": "query Mine { todo { title } }", "roles": ["user"]}],
 "introspection_disabled": ["anonymous"],
 "limits": {"global": {"depth": 4, "nodes": 100, "batch": 5},
            "roles": {"anonymous": {"depth": 2, "requests_per_minute": 60}}}}
```

With `allowlist`, a role runs only the documents listed for it, over GraphQL and
REST endpoints alike. A document matches by structure: layout and `__typename`
are ignored, while names, aliases, field order and fragments count. An entry
without `roles` serves every role.

`depth` counts nested fields, a root field being 1. `nodes` is the cost of a
request: every selected field, with fragments spread and aliases counted.
`objects` counts only the fields with a selection, as v2's `node_limit` does.
None counts introspection, which `introspection_disabled` refuses outright. `batch`
caps the entries of one request, within the overall 10. `requests_per_minute`
counts operations per role, in fixed minutes of the database's clock, and also
covers typed commands. Replicas share the count, and each tenant has its own.
`timeout_seconds` ends a role's request sooner than the server's own time limit,
and never later: the database statement is cancelled and the answer has the code
`deadline-exceeded`. A role's value replaces the global one, key by key.

`rate_key`, beside `requests_per_minute`, gives each value of the session
variables it lists a budget of its own, as v2's `unique_params` does:
`["x-hasura-user-id"]`. Requests without a value share one. `["ip"]` keys on the
address the connection is from. Behind a proxy, name the header it appends the
caller's address to in `PG_GQL_CLIENT_IP_HEADER` (`x-forwarded-for`): the last
entry counts, so what a caller writes before it does not. Without a proxy leave
it unset, or callers choose their own budget. Only a digest of the values is
stored.

When the count cannot be checked a limited role's request is refused with 503,
or admitted with `"limits": {"outage": "admit"}`. The server's database role
needs `SELECT, INSERT, UPDATE` on `pggql_control.rate`, and `DELETE` with a
`rate_key`, whose dead counters are removed. `pg-gql setup`
creates it ([0024](../decisions/0024-one-budget-in-the-database.md)).
