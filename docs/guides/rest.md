# REST endpoints and OpenAPI

## REST endpoints over stored operations

Metadata may bind a method and path under `/api/v1/` to one GraphQL operation
with one root field:

```json
"endpoints": [
  {"name": "todo", "method": "GET", "path": "/api/v1/todo/{id}",
   "query": "query($id: Int!) { todo_by_pk(id: $id) { id title } }"},
  {"name": "finish", "method": "PUT", "path": "/api/v1/todo/{id}/done",
   "query": "mutation($id: Int!) { update_todo_by_pk(pk_columns: {id: $id}, _set: {done: true}) { id done } }"}]
```

Path segments and query-string values fill the variables of the same name; a
JSON body supplies the rest. A value may arrive once, and only for a declared
variable. The caller is authorized exactly as on `/v1/graphql`: a binding grants
nothing.

The answer is the root field's value, not wrapped in `data`. A null value is a
404, except that an insert whose conflict clause wrote nothing answers 204. A
failure is a `problem+json` document, whose `detail` is what GraphQL would say: a
broken constraint is 409, a refused row or role 403, a token that is not accepted 401.

A query is always a `GET`, and a mutation never is. A `POST` write must send
`content-type: application/json`, with or without a body, so a page on another
site cannot send it unasked. A stored write keeps no receipt and refuses an
`Idempotency-Key`: a write that must be safe to retry is an application command.

Activation refuses a binding outside `/api/v1/`, a query that is not a `GET`, a
`GET` that writes, more than one root field, templates that overlap or name one
path's parameter two ways, a variable the schema cannot accept, and an operation
no one may run. `pg-gql plan` lists changed routes with the roles that may call
each. An endpoint may name any field that `/v1/graphql` answers: a table's, a
page, an [action](actions.md) or a [remote schema's](remote-schemas.md).
Application commands have their own REST binding.

## OpenAPI and tooling

Stored operations are described with their variables and the shape their one root
field answers. An insert documents its 204.

The document for typed commands, these routes, cursor pages and global IDs is
on the management listener, never the public one. With `PG_GQL_ADMIN_SECRET`
set:

```bash
pg-gql route http://127.0.0.1:9000 route.json --expect <revision>
```

```bash
pg-gql openapi http://127.0.0.1:9000 --role user
```

```bash
pg-gql request http://127.0.0.1:8080 /api/v1/items/1 --role user --session '{"x-hasura-user-id":"1"}'
```

`route` adds or replaces one endpoint in the expected revision. The console's
REST page does the same. `GET /openapi[?role=r]` gives the same bytes to both,
`status` names the SHA-256 of the administrator's document, which is part of
the revision ID, and a role's document holds only what that role may see and
call.

### Changes within a version

Activation is refused with 422 `BreakingChange`, naming the operations, when a
client of the served document would no longer work: an operation or field
removed, a type changed, or a new required input. It is judged on the
administrator's view, so removing access from a role is never held back; review
that with `openapi --role r --against old.json`, which exits 2 and lists them.

To retire a stored operation, set `"sunset": "YYYY-MM-DD"`. It is marked deprecated
and may be removed after that date. A replacement takes a new path.
`--allow-breaking` on `apply` or `route` overrides the check, and `revert`
always does. Only `/api/v1/` exists; there is no `/api/v2/`. GraphQL is not
covered by this check. Typed commands have no sunset date.
