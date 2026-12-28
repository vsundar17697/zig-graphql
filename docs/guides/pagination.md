# Cursor pages and global IDs

## Cursor pages

`"pages": ["item"]` in the metadata gives a tracked table with a primary key a
second root, `item_page`, for every role that can read the table and its key:

```graphql
item_page(first: 20, after: $cursor, where: {grp: {_eq: "a"}}, order_by: [{score: desc}]) {
  items { id score }
  nextCursor
  previousCursor
}
```

`GET /api/v1/pages/item?first=20&after=...&where={...}&order_by=[...]&fields=id,score`
is the same page: `where` and `order_by` are the JSON of the GraphQL arguments,
values are coerced the same way, and each transport takes the other's cursors.
Without `fields` it returns the role's columns.

- Ask forwards with `first` and `after`, or backwards with `last` and `before`,
  1 to 1000 rows. Items are in the same order either way.
- `order_by` takes this table's columns, and [a distance or a rank](extensions.md). The primary key is appended, so no two
  rows tie. `asc` puts nulls last and `desc` puts them first, as PostgreSQL does.
- A cursor is a position, not a snapshot. Deleting the row it came from leaves
  it valid; a row whose sort values change can be seen twice or not at all.
- It is signed and bound to the role, the session claims, the tenant, `where`
  and `order_by`. Anything else is `invalid_cursor`; an old one is
  `expired_cursor`. A request that is not a page is `invalid_page`.
- Signed is not encrypted: it carries the sort values of one row the caller was
  shown. An order whose values do not fit in 8 KiB is `invalid_page`.
- A role's row limit shortens a page. When the rows end exactly on it, the last
  cursor leads to an empty page.
- A role with an allow list has to list the document the REST page runs.

| Setting | Meaning |
|---|---|
| `PG_GQL_CURSOR_KEYS` | Required with `pages`. Comma separated, at least 32 bytes each. The first signs and all verify: to rotate, put the new key first and drop the old one after the lifetime. |
| `PG_GQL_CURSOR_TTL_SECONDS` | Cursor lifetime, default 86400. |

## Global IDs

```json
"global_ids": [{"table": "item", "type": "item"}]
```

The table's rows get a `globalId` field, its root `item_by_global_id(globalId:)`,
and `GET /api/v1/objects/<globalId>` reads any listed type (`?fields=` as for
pages). Both APIs, mutation results and pages give the same ID.

- The ID is `g1.` and base64url of `[type, tenant, key values]`. It is not
  encrypted or signed: it grants nothing, and every lookup is planned as
  `item_by_pk` for whoever asks. No row and a hidden row answer alike.
- `type` is what survives renames. Rename the table or a key column and keep
  it. To change it, list the old one under `aliases`; old IDs still resolve.
  Changing which columns form the key, or their order, changes every ID.
- An ID of another type, another tenant or another codec version is
  `invalid_global_id`.
- A role reads `globalId` when it reads the whole key. A composed role shows it
  on the rows where it shows the key. A table needs a primary key.
- It reads as a column, so it can be filtered and ordered by, without an index.

### Moving from Relay

There is no Relay mode: `/v1beta1/relay` and `/v1/relay` are not served. Add
`pages` and `global_ids` for the tables a client pages or refetches, then change
the client:

| Relay | Here |
|---|---|
| `node(id: $id) { ... on album { title } }`, `$id: ID!` | `album_by_global_id(globalId: $id) { title }`, `$id: String!` |
| `id` | `globalId` |
| `album_connection(first:, after:)` | `album_page(first:, after:)` |
| `edges { node { ... } }` | `items { ... }` |
| `pageInfo.endCursor` with `hasNextPage` | `nextCursor`, null on the last page |
| `pageInfo.startCursor` with `hasPreviousPage` | `previousCursor`, null on the first page |

There are no per-row cursors. Cached IDs and cursors do not resolve
(`invalid_global_id`, `invalid_cursor`): drop the client cache and start again.
`pg-gql convert` writes nothing while a client document asks for `node` or a
`_connection`, and names each one.

v2's Relay paging can leave out rows whose sort value is null. Pages here return
them, so a client sorted on a nullable column sees more rows than before.
