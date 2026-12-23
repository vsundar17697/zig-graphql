# Next stages

What comes after PR 5, in order. One line says why, one what ends it. Work moves
to the [journal](journal.md) when done. Set 23 December 2026.

| # | Stage | Why | Done when | State |
|---|---|---|---|---|
| 1a | **Give memory back** | A server of 17 MB stays at 212 after large answers ([measured](performance.md)) | `malloc` returns large blocks (17 to 83 MB, no more CPU: 4.3 to 4.7 ms against 4.7 to 4.9); a connection that carried a large answer is closed; back within 20 MB of idle | Agreed, after PR 5 |
| 1b | **Page limits** | 32 MB and 100,000 rows are far above what a page needs, and set the worst case | By default a read answers at most 5 MB and 5,000 rows, below | Agreed, after 1a |
| 1c | **A memory pool for requests** | At today's limits six of the largest answers at once pass the 512 MB of `deploy/kubernetes.yaml`, and the server is killed with every request in it | Load of the largest answers never passes the pool; small requests are served throughout; none waits for another that waits | Agreed, after 1b. Design below |
| 2 | **Prepared statements** | PostgreSQL spends 1.2 to 2.2 times v2's CPU on small reads, likely on planning each one | Database CPU on the point read within 10% of v2, with roles, tenants and schema changes still correct | Open |
| 3 | **Copies of a large answer** | A request holds three times its answer, two of them in libpq, one of which its connection keeps. Read libpq's result in place | Peak at most twice the answer; CPU on the 815 KB answer at or under v2's | Open |
| 4 | **First release** | Publishing has never run | `v0.1.0` tagged; archives, checksums and image on a draft release, each started once | Later, by the owner |
| 5 | **Figures to publish** | Hosted runners are shared | `benchmark.yml` and a 24-hour `soak.yml` on an idle machine of our own | Waits for the machine |
| 6 | **Auth0 and the Todo client** (G4.06, G4.08) | The provider table is from documentation; Todo's own client has not run | `provider.yml` passes on a tenant; Todo signs in and edits in a browser | Waits for the tenant |
| 7 | **Mac checks that run** | GitHub often has no machine for them, so a pull request ends without its answer | They run nightly and before a release, or have a runner | Open |
| 8 | **Agent efficiency** (G6.08) | Tokens were 2.4 times the control; the target is half | The target is met, or the claim is dropped | Owner decides |
| 9 | **Connectors** (G7) | Only PostgreSQL is certified | [Phases](phases.md) | After 8 |
| 10 | **Smaller parts** | The [modules](../modules.md) can be taken alone. Still whole: `engine` (8,300 lines: roles, endpoints, actions and remote schemas read one another) and the routes of `pg_gql_server` | Remote schemas and roles each work without the other | Events, tenants and GraphQL types done. The rest only if [a split earns its place](../modules.md#when-to-split) |

Subscriptions, analytics and scheduling stay out of scope ([standard](../standard.md)).

## Page limits

Both settings exist; the defaults change.

| Setting | Now | Then |
|---|---|---|
| `PG_GQL_MAX_RESULT_BYTES` | 32 MB | 5 MB |
| `PG_GQL_MAX_ROWS` | 100,000 read or written | 5,000 read. Writes keep 100,000, in a setting of their own, or bulk loads would break |

- Over a limit the query fails and the error says to ask for a smaller page. It is
  never cut short in silence: a client could not tell a cut list from a whole one.
- Rows in nested lists count, as they do now: 100 orders with 60 lines each is 6,100.
- Whoever needs more sets it higher. It breaks clients that read more today, so it
  goes in before the first release, and the changelog says so.
- The worst case falls from about 1.5 GB to 240 MB: 16 workers, 5 MB, three copies.
- The large benchmark asks for more rows than this and sets its own limit.

## The memory pool

**One pool for the process, taken at start.** A request draws from it as it needs
and gives everything back when it ends. Each has a maximum; nothing large is set
aside for it beforehand.

| Setting (names and sizes to be measured) | Means | First guess |
|---|---|---|
| `PG_GQL_MEMORY_MB` | The pool. Reserved and touched at start; if the machine cannot give it, the server does not start | 128 |
| `PG_GQL_REQUEST_MEMORY_MB` | The most one request may hold | 16 |

**When the pool is full, a request waits**, until its own time limit, then gets 503
with `Retry-After`. Two requests that each hold memory and wait for the other's
would wait for ever, so:

- 1 MB a worker is always there. A small request never waits.
- One that needs more waits once, for its whole maximum, and gives back what it
  does not use. After that it never waits again.
- A write waits before its transaction starts, never inside it, where it would
  hold locks. It is refused before it commits, never after.
- First come, first served.

What it costs:

- **The memory is held when idle.** 128 MB where a quiet server uses 30 today.
- **Waiting requests hold a worker,** and a read may hold its database connection.
  Enough large ones waiting make small ones queue for a worker. The number that
  may wait needs a limit too.
- **Gaps.** A large answer needs one unbroken piece. Pieces in powers of two
  rejoin when freed, which keeps gaps from building up, but round up: a request
  can take nearly twice what it uses. To be measured, before choosing.
- **Outside the pool:** TLS, metadata, keys, and what libpq holds. libpq calls
  `malloc` itself and has no setting for another allocator. It holds two copies
  of a result while it hands it over, and keeps a buffer as large as the largest
  answer on each connection until that connection closes.

What has to be built: the pool; a clear answer when memory runs out, where today
the connection is closed; waits, refusals and pool use in the metrics; the sizes in
`deploy/kubernetes.yaml`.

Set aside: a block per worker (most of it idle), a limit that only counts (nothing
reserved, so the machine can still run out), and refusing at once when full.
