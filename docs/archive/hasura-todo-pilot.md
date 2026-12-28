# Local Hasura Todo compatibility pilot

> **Archived.** This describes the project as it was. See [what replaced it](README.md).

Ran Hasura GraphQL Engine v2.50.3 and Zig GraphQL at `31d39f6` against an isolated PostgreSQL 16 database. The application is Hasura's Next.js realtime Todo example, pinned at `da7eeb06af650ff47f525d8d68f1e1f17cf23298`. The replay used the actual GraphQL documents extracted from its Apollo components. [Pinned application source](https://github.com/hasura/learn-graphql/tree/da7eeb06af650ff47f525d8d68f1e1f17cf23298/tutorials/frontend/nextjs)

## Results

| Workflow | Observation |
| --- | --- |
| Install from empty PostgreSQL | Applied both upstream SQL migrations in order and loaded the upstream tracked tables, relationships and permissions into Hasura. Seeded two synthetic users and four Todo rows. Zig introspected the three public collections. |
| Original application read | Hasura returned the expected private list for Alice and Bob separately. Zig rejected the original Hasura-shaped order argument. |
| Original application writes | Hasura ran create, toggle, remove and clear-completed using the app's documents and local role session headers. Zig rejected create during mutation lowering and rejected the three predicate-based writes as unknown procedures. |
| Adapted Zig operations | A nested Todo-to-user read with explicit owner filtering passed. Single-object insert with an explicit owner, by-PK update and by-PK delete passed. The explicit owner filter is a caller-supplied query condition. |
| Role schema | Hasura hid the migrated `users.password` field from the `user` role. Zig exposed the field in introspection because its schema derives from PostgreSQL without the Hasura exposure policy. No passwords were seeded. |
| Follow-up migration | Added and backfilled required `todos.priority`. Both services returned the same three preserved rows and priorities after Hasura metadata reload and a Zig restart. Hasura's user schema required a grant for the new field. Zig exposed it following restart. |
| Browser | The Zig Data tab displayed the migrated priority field and seeded Todo data. |

The pilot confirms the PostgreSQL data path and identifies the first migration blockers for this application. A successful port needs tracked metadata and role-scoped schemas, server-side ownership filters and insert presets, Hasura-shaped ordering and mutations, and subscriptions for the app's public feed and presence. The replay covered the application data API and Zig console. The original Next.js UI, login flow, subscriptions, and Constellation were outside the executed checks.

The local replay used session headers under the Hasura admin secret to exercise the app's metadata roles. Production identity verification requires an actual auth integration.

## Follow-up verification for ordering

Zig now accepts the singleton `order_by` input object used by the original
`getMyTodos` document and supports all six Hasura column-ordering directions.
A live replay of the unchanged document returned identical rows in identical
order on both engines under unrestricted access to the same fixture. The
app's role-filtered read remains a separate compatibility gate.

## Follow-up verification for inserts

GraphQL now advertises `insert_todos(objects: [todos_insert_input!]!)` with
`affected_rows` and `returning`. A single object is accepted, and a list
executes as one PostgreSQL statement. An omitted column uses its database
default, including in a batch that supplies the same column on another row.
The legacy `object` argument still executes for existing HTTP callers.

The Todo client's create document passed when the Zig request included an
explicit `user_id`. Hasura supplied that value through the app's ownership
preset. The verification also exercised list variables, returning aliases,
an empty batch, failed-row rollback, and the console's generated insert.

## Follow-up verification for filtered writes

Replayed the original Toggle, Remove, and Clear Completed documents through
live HTTP on both Hasura and Zig. Each engine updated or removed the expected
fixture row and preserved an incomplete control row. The Zig replay ran
without role enforcement. Its filtered update and delete operations accept
scalar column comparisons and boolean combinations. Relationship filters,
update operators beyond `_set`, and role-specific write checks remain
compatibility work. A malformed filter does not degrade into a broad write.
An explicitly empty `where: {}` matches all rows in the current execution
context.

## Signed user sessions

Replayed the original private-list document through Zig using separate
HS256 tokens for Alice and Bob. Each response matched the equivalent
Hasura user-role request. A request header naming the other user did not
change the signed identity. Requests with expired, wrongly signed, or
wrong-audience tokens, an ungranted role, or a raw NDC target were rejected.

## Signed user inserts

The original Todo create document succeeded through a Zig bearer session
with the ownership preset, as it did under the Hasura user role. A database
read confirmed both created rows belonged to Alice. Zig rejected a direct
owner assignment and published only the granted input columns in the role
schema. A PostgreSQL integration test changed the owner in a BEFORE INSERT
trigger and confirmed the failed check rolled back that mutation request.

## Signed user updates and deletes

Zig replayed the unchanged Create, Toggle, Remove, and Clear Completed
documents using signed user sessions. Equivalent Hasura user-role requests
had the same affected-row counts. Clearing completed Todos for one user
preserved the other user's completed Todo. An integration test verified
that a filtered write cannot target another owner's row, an empty filter
remains owner-scoped, and a trigger that changes update ownership causes
rollback.
