# Subscriptions

```graphql
subscription { todo(where: {done: {_eq: false}}, order_by: {id: asc}) { id title } }
```

A subscription is a query that is read again every second and sent when its answer
changes. Every query root has one: lists, `_by_pk`, `_aggregate` and functions
that read. Permissions, tenants, page limits, the allow list and rate limits apply
as to the query. It selects one root field.

Clients connect to `/v1/graphql` by WebSocket with the `graphql-transport-ws`
protocol, as the `graphql-ws` package, Apollo's `GraphQLWsLink` and urql do.
Queries and mutations run over it too.

```js
import { createClient } from "graphql-ws";
const client = createClient({
  url: "wss://api.example.com/v1/graphql",
  connectionParams: async () => ({ headers: { Authorization: `Bearer ${await token()}` } }),
});
```

- **Who is connected.** The headers of the connection itself count, then those in
  `connectionParams`, which cannot replace them. A browser's page must be listed in
  `PG_GQL_CORS_ORIGINS`. Identity is proved again about every 22 seconds, so an auth
  hook is called that often for each connection. An expired token closes the
  connection with 4401 or 4403, and a changed role or claim with 1012.
- **After a disconnection** the client connects again and gets the whole answer,
  so nothing is lost. `graphql-ws` retries by itself, but not after 4401 or 4403
  unless `shouldRetry` says so: give it a function for `connectionParams`, as above,
  so that it sends a new token.
- **Changes** show the state, not each step: one undone within a second is not seen.
- **Cost.** Subscribers with the same document, variables, role, tenant and values
  of the claims their rules read share one read, unless the role can select a
  remote join. 1,000 clients on shared rows cost
  one query a second. 1,000 each on their own rows are 1,000 reads, on two database
  connections at most, and while nothing changes PostgreSQL is asked about up to 100
  of them in one statement. A log line `subscriptions are read one by one` says that
  such a statement failed; it is tried again after 30 seconds.

## Streams

```graphql
subscription { event_stream(batch_size: 100, cursor: {initial_value: {id: 0}}) { id body } }
```

`<table>_stream` sends each row past a cursor once, in the cursor's order: a batch
a second until there are no more, then new rows as they come. An empty batch is not
sent. `ordering: DESC` reads downwards, and `where` narrows it. The rules, columns
and row limit of the role apply.

- **The cursor is one column**, best a key that only grows. Rows that share the
  last value of a batch come with it, so a batch can be larger than `batch_size`.
- **A row changed behind the cursor is not sent again.** Follow a column that the
  change moves, such as `updated_at`, to see it.
- **A row committed late can be missed.** Two transactions may take keys 7 and 8
  and commit 8 first; a stream that has sent 8 does not return for 7. Use
  [event triggers](events.md) where every row must be handled.
- **After a disconnection** `graphql-ws` asks again with the variables it was given.
  To go on from the last row instead, subscribe anew with its value.
- A client that lags gets every batch, only later. Clients that have got as far
  share one read, whatever `$variable` each started from.

| Setting | Default | |
|---|---|---|
| `PG_GQL_SUBSCRIPTION_INTERVAL_MS` | 1000 | Time between two reads |
| `PG_GQL_HTTP_QUEUE_CAPACITY` | 512 | Connections held, these included. Raise it, and the open files the system allows (`ulimit -Hn`, two for each), for more clients |

A connection holds up to 100 subscriptions and answers its requests one at a time.
A message is at most 64 KiB. The server pings every 25 seconds, so a proxy that
closes idle connections must allow longer than that, and must pass `Upgrade`. On
shutdown connections close with 1001, and clients move to another replica.

`/metrics` has `pg_gql_websockets_active`, `pg_gql_subscriptions_active`,
`pg_gql_subscription_queries_active` (reads after sharing),
`pg_gql_subscription_reads_total` and `pg_gql_subscription_updates_total`. A
statement that asks about many counts as one read, so few reads for many queries
are no sign of trouble.
