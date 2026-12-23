# Next stages

What comes next, in order. One line says why, one what ends it. Work moves
to the [journal](journal.md) when done. Set 23 December 2026.

| # | Stage | Why | Done when | State |
|---|---|---|---|---|
| 1a | **Give memory back** | A server of 18 MB stayed at 212 after large answers | Back within 20 MB of idle, with no more CPU | Done: [18.5 MB after 12 s](performance.md) |
| 1b | **Page limits** | 32 MB and 100,000 rows are far above what a page needs, and set the worst case | By default a read answers at most 5 MB and 5,000 rows, below | Done |
| 1c | **A memory pool for requests** | Set aside 23 December. With 1a and 1b the worst case is 238 MB, two thirds of it libpq's, which a pool cannot hold | Taken up again if memory must be guaranteed at start. Design below | Set aside, by the owner |
| 2 | **Prepared statements** | PostgreSQL spent twice v2's CPU on a point read, planning each one | Database CPU on the point read within 10% of v2, with roles, tenants and schema changes still correct | Done: [below v2](performance.md) |
| 3 | **Subscriptions** | Screens that follow the data without a refresh, and v2 clients that use them | Real clients follow changes under every query rule; 1,000 connections on one small server | Done: [how](../applications.md#subscriptions), [figures](performance.md) |
| 3a | **`<table>_stream` subscriptions** | A client that wants each new row once, from a cursor of its own | v2's cursor semantics, compared with v2 | Done: [how](../applications.md#streams) |
| 3b | **Managing metadata, object by object** | A tool that tracks one table must send the whole of it today. Our own shape, not v2's `/v1/metadata`: typed changes to the bundle, over the management listener, the CLI and the console alike | Every per-object change v2 has can be made, checked and undone | Done: [how](../applications.md#changing-a-part). The console's Routes tab sends its route alone; Access edits the document as text, so it sends it whole. Both say what would change first |
| 3c | **`zigpg`**, a PostgreSQL client in Zig in place of libpq | libpq holds two copies of a large answer and calls `malloc` itself, so neither memory nor copies can be bounded from outside. Saving copies within libpq is dropped for it | Every suite passes on it, TLS and SCRAM among them; an answer is held once | Later, by the owner |
| 4 | **First release** | Publishing has never run | `v0.1.0` tagged; archives, checksums and image on a draft release, each started once | Later, by the owner |
| 4a | **A security review from outside** | Only we have tested the permissions and sign-in | [OSS Scanner](https://github.com/anthropics/oss-scanner) has scanned `main` and what it found is fixed or answered | [Files ready](../../.oss-scanner/threat_model.md); the owner enrols |
| 5 | **Figures to publish** | Hosted runners are shared | `benchmark.yml` and a 24-hour `soak.yml` on an idle machine of our own | Waits for the machine |
| 6 | **A local provider and the Todo client** (G4.06, G4.08) | Todo's own client had not run, and waited for an Auth0 tenant | Todo signs in and edits in a browser, on v2 and here, with the same screens | Done with [authentik](../../examples/auth/README.md), in CI. No hosted provider is required; `provider.yml` stays for whoever has one |
| 6a | **A larger application of our own** | Todo has two tables and no private data | One client, unchanged on v2 and here, with queries, mutations and subscriptions | Done: [photos](../../examples/photos/README.md), in CI |
| 7 | **Mac checks that run** | GitHub often has no machine for them, so a pull request ends without its answer | They run nightly and before a release, or have a runner | Open |
| 8 | **Agent efficiency** (G6.08) | Tokens were 2.4 times the control; the target is half | The target is met, or the claim is dropped | Owner decides |
| 9 | **Connectors** (G7) | Only PostgreSQL is certified | [Phases](phases.md) | After 8 |
| 10 | **Smaller parts** | The [modules](../modules.md) can be taken alone. Still whole: `engine` (8,300 lines: roles, endpoints, actions and remote schemas read one another) and the routes of `pg_gql_server` | Remote schemas and roles each work without the other | Events, tenants and GraphQL types done. The rest only if [a split earns its place](../modules.md#when-to-split) |

Analytics and scheduling stay out of scope ([standard](../standard.md)).

## Page limits

| Setting | Before | Now |
|---|---|---|
| `PG_GQL_MAX_RESULT_BYTES` | 32 MB for each root field | 5 MB for a request |
| `PG_GQL_MAX_ROWS` | 100,000 read or written | 5,000 read |
| `PG_GQL_MAX_WRITTEN_ROWS` | | 100,000 written, or bulk loads would break |

- Over a limit the query fails and the error says to ask for a smaller page. It is
  never cut short in silence: a client could not tell a cut list from a whole one.
- Rows in nested lists count: 100 orders with 60 lines each is 6,100.
- Whoever needs more sets it higher. It breaks clients that read more today, so it
  goes in before the first release, and the changelog says so.
- Stored metadata, events and introspection are held to 32 MB still, not to a page.
- The C library has no settings and keeps 32 MB and 100,000 rows.
- The worst case falls from about 1.5 GB, by calculation, to 238 MB, measured: 16 workers
  answering 4.7 MB at once.
- The large benchmark asks for more rows than this and sets its own limit.

## The memory pool

Set aside, above. Kept for when it is wanted.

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
