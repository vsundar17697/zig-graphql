# Managing metadata

## Managing what is served

The metadata is one document, replaced whole or [a part at a
time](#changing-a-part). Either way all of a request applies or none of it
([0028](../decisions/0028-one-replacement-and-native-controls.md)).

| For | Use |
|---|---|
| export the metadata | `pg-gql export <url> [revision]` |
| read or change parts of it | `pg-gql show <url> <path>`, `pg-gql change <url> <changes.json> --expect <revision>` |
| replace it | `pg-gql apply <url> <file> --expect <revision>` |
| reload after the database changed | `pg-gql reload <url> --expect <revision>` |
| what the database no longer has | `pg-gql inconsistencies <url>` |
| the SQL and plan of a query for a caller | `pg-gql explain <url> <request.json>` |
| saved operations | `pg-gql ops <app>`, `pg-gql call`, `GET /operations` |
| schema changes and data scripts | `pg-gql migrate`, `seed`, `baseline`, `rollback` |

An explain request is `{"query": ..., "variables": {...}, "session":
{"x-hasura-role": "user", "x-hasura-user-id": "u1"}}`; without `session` it is
the administrator's view. Nothing runs, and it needs the admin secret. A call to
`/v1/metadata`, `/v1/query`, `/v2/query` or another v2 management path is
answered 404 with what does the same here.

## Activating metadata

With `PG_GQL_METADATA_FILE`, a management listener and an admin secret, new
metadata replaces the old without a restart. Read the active revision:

```bash
curl -H "x-hasura-admin-secret: $PG_GQL_ADMIN_SECRET" http://127.0.0.1:$PG_GQL_MANAGEMENT_PORT/revision
```

Browsers are refused here, but for the [console](../../console/README.md). With
`PG_GQL_CONSOLE_DIR` the listener serves it at `/console/` and answers its page,
under a name for your own machine only: reach a remote server's through a
tunnel. For one served elsewhere, name its origin in `PG_GQL_CONSOLE_ORIGIN`;
the listener must then be on loopback. Either way it sends the admin secret or
an operator's token.

`POST /revision` with `{"expected": "<revision>", "metadata": {...}}` compiles
the metadata against the database as it is now. It activates it only if
`expected` still names the active revision.

| Answer | Meaning |
|---|---|
| 200 | Active for new requests, and written to the metadata file |
| 409 `RevisionConflict` | Someone else published first; review again |
| 409 `RevisionDraining` | Requests still run under an earlier revision |
| 422 | The candidate is invalid: `message` says what is wrong and `path` where, such as `$.roles.user.task.predicate.titel`. Or `BreakingChange` ([what counts](../guides/rest.md#changes-within-a-version)). Nothing changed |

### Changing a part

`POST /revision` also takes `changes` in place of `metadata`, made in order, all
or none:

```json
{"expected": "<revision>", "changes": [
  {"set": ["tables", "task"]},
  {"set": ["roles", "viewer", "select", "task"], "value": {"collection": "task", "columns": ["id"]}},
  {"set": ["roles", "viewer", "select", "note", "limit"], "value": 50},
  {"remove": ["relationships", "task.owner"]}]}
```

A path goes down by key, and in a list by the member's name. A relationship or
computed field is named `source.name`, a grant by its `collection`. `set` replaces
the whole part it names, or adds it. A member of a list of names needs no `value`.
What would be left dangling is refused, so remove a table together with the grants
that read it.

`POST /revision/check` takes the same body, whole metadata or changes. It answers
with the revision that would follow, the `roles` that would differ and the
operations that would break (`breaking`), and activates nothing.

422 `UnknownPath`, `InvalidChange` and `AmbiguousPath` name the `change` at fault,
counted from 0 ([0035](../decisions/0035-metadata-changes-by-name.md)).

### While a revision takes over

A request finishes under the revision it started with. Wait for
`"draining": false` before treating a revoked permission as gone. `drift` is
`none`, `additive` or `breaking`, and is computed when you ask. It does not
affect readiness.

### Several replicas

Set `PG_GQL_SYNC_SECONDS` (1–60) on each, and one activation reaches all: it is
recorded in `pggql_control.published` and the others take it up within that many
seconds. One that cannot serve it keeps what it had and answers 503 on
`/readyz`; a new one does not start. This needs `pg-gql setup` and `SELECT,
INSERT, UPDATE` on that table
([0029](../decisions/0029-replicas-follow-the-published-revision.md)). Without it
each replica is activated separately.

### From the command line

`pg-gql` reviews a change offline, from metadata and a catalog snapshot:

```bash
pg-gql describe metadata.json catalog.json --role user --limit 20
```

```bash
pg-gql plan current.json candidate.json catalog.json
```

```bash
pg-gql test candidate.json catalog.json cases.json
```

A case is `{"name", "role", "session", "query", "expect": "allowed" | "denied"}`;
it is planned, not executed. Against the management listener, with
`PG_GQL_ADMIN_SECRET` set:

```bash
pg-gql apply http://127.0.0.1:9000 candidate.json --expect <revision>
```

One part at a time, with a list of changes in a file:

```bash
pg-gql show http://127.0.0.1:9000 roles viewer select task
```

```bash
pg-gql change http://127.0.0.1:9000 changes.json --expect <revision> --check
```

Without `--check` it is activated. `pg-gql edit metadata.json changes.json` makes the
same changes to a file and prints the result, for metadata kept in a repository.

`status`, `export <url> [revision]` and `revert <url> <revision> --expect
<current>` complete the set. Repeating an apply that already happened succeeds.
Activated revisions are kept in `<metadata file>.revisions/`; keep that with the
file. Revert compiles the old metadata against today's database, so it can be
refused. Plain HTTP is accepted only to the loopback host.

## Serving from a schema snapshot

After applying database migrations, set `PG_GQL_EXPORT_SCHEMA_FILE` to an
output path and run `pg-gql-server` with the database and tracking settings
for the deployment. It validates the metadata, atomically writes the schema
snapshot, and exits. The snapshot contains catalog rows for the tracked
tables. Keep the metadata file alongside it for relationship and role
configuration.

To serve from the snapshot, set `PG_GQL_SCHEMA_FILE` to its path and start
the server with the corresponding metadata. Database connections are opened
when requests need them. Set `PG_GQL_DB_CONNECT_TIMEOUT_SECONDS` to
control the libpq connection timeout (default 10 seconds, minimum 2).
Set `PG_GQL_DB_SSLMODE=verify-full` and `PG_GQL_DB_SSLROOTCERT` to the CA
certificate path to verify the database hostname and certificate.
`PG_GQL_DB_STATEMENT_TIMEOUT_MS` sets a PostgreSQL timeout per statement.
Re-export after schema changes and restart with
the new snapshot. Local development can omit both settings to discover the
catalog at startup.
