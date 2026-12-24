# Roadmap

From here to the first release, in iterations. One is worked at a time, in order.
Set 23 December 2026. No essential feature is missing for one PostgreSQL
database; what is missing is proof.

| # | Iteration | Why | Done when | Needs the owner |
|---|---|---|---|---|
| 1 | **Security review of our own** | One missed rule shows a user another's rows | Every part named in the [threat model](../../.oss-scanner/threat_model.md) is read and attacked in the lab; each finding is fixed with a test that fails without the fix; 200,000 fuzz runs a target find nothing | |
| 2 | **A console fit for production** | Operators meet the project here first. It was five plain tabs with secrets in the header, shipped with no release | Modern and simple: one way to connect, one place for each job, light and dark, usable by keyboard and on a narrow screen. A server can serve it itself. Every page is driven in a browser by CI against a real server, and `axe` finds nothing serious | |
| 3 | **A long run** | The current build has had no long run, and no run held a subscription open | One hour of queries, writes and subscriptions, with the database restarted and the metadata changed on the way: no wrong answer, no lost subscription, memory level. A quiet subscription costs the database at most twice v2's (now 4.1% of a core against 1.4%) | |
| 4 | **A real application, whole** | The pilot applications ran in part | Every screen of UW Flow, its reviews among them, does the same on v2 and here | |
| 5 | **Release rehearsal** | Publishing and upgrading have never run | `v0.1.0-rc1` is published, then upgraded to `rc2` and taken back under load with no failed request; the archives and the image are each started once | Approves the tags |
| 6 | **Pilot** | Only real traffic finds what tests do not think of | One application of the owner's runs on it for two weeks; its database is restored from a backup once; every fault is fixed | Names the application and where it runs |
| 7 | **`v0.1.0`** | | An outside review ([OSS Scanner](https://github.com/anthropics/oss-scanner) or another) is answered; 24 hours of `soak.yml` and the published figures come from an idle machine | Enrols, supplies the machine, approves the tag |

**How one goes.** A branch and a draft pull request. "Done when" is measured, not
argued, and goes to the [journal](journal.md) with its figures. An iteration
that waits for the owner does not hold up the next. What it decides is recorded
with the tests that hold it ([decisions](../decisions/README.md)). What turns up on the way is
fixed if it breaks "done when", and otherwise goes to the list below.

**Where 1 stands.** Read in full: permissions, identity, tenancy, SQL generation,
the parser, transport, outbound calls, deliveries. No way past a permission was
found beyond the shared subscription already fixed. Fixed since: requests that
could exhaust memory or a worker, and text cut short at a zero byte
([journal](journal.md)). Left: a second reader, which the scanner in
`.oss-scanner` is set up for.

**Where 2 stands.** Every clause is met and runs in CI
(`console_e2e.py`): 7 pages do their work in a browser against a server that
serves them, light, dark, 360 pixels wide and by keyboard. Pictures of each
page are kept with the run.

**Where 3 stands.** A quiet subscription costs PostgreSQL 1.0% of a core for 200
subscribers against v2's 1.3% ([figures](performance.md)). The soak now holds 260
subscriptions and compares what each was sent with the database every minute,
restarts the database twice and changes the metadata nine times. The hour
passed: 353,633 requests with none wrong, 222,986 updates with none wrong or lost,
33 MB at the start and 36 at the end ([run](https://github.com/vsundar17697/zig-graphql/actions/runs/51393137158)).

**Where 4 stands.** Met. UW Flow's own client and Go service, built twice, do the
same on v2 and here: 98 screens and steps by a guest, two students and a newcomer,
and the same rows left in ten tables (`uwflow_app.py`, in CI). It found two faults
nothing else had ([journal](journal.md)). Not run: signing in through Google or
Facebook, and resetting a password by mail, which reach no engine.

**Where 5 stands.** Ready but for the tag. The rehearsal ran on a local k3s, with
`rc1`'s image and the build before it: up, back, up again and a restart, under
reads and writes, 25,198 requests with none failed and no write lost
(`test/operations/kubernetes_e2e.py`). Publishing waits for a hosted Mac, which
the release workflow tests on.

**Where 6 stands.** The owner named a private application that runs on v2.48, and
it was run on v2 and here side by side, with made-up rows. Its reads, permissions,
writes, actions, events, REST endpoint and live lists do the same; what it found
is fixed ([journal](journal.md)). Not yet: real traffic for two weeks, and the
restore.

**The owner's, any day before 5:** protect `main`, and turn on private
vulnerability reporting. Both are repository settings.

## After the first release

Ordered again after the pilot, by what it lacked.

| Work | Why | Done when |
|---|---|---|
| **PostGIS, natively** | The owner's: location should need no setting up. [Plan below](#postgis-natively) | A project with a location column sorts by distance with nothing listed, and each step below has its tests, its load in `places.py` and its record |
| **Shared cache** | Answers are cached per replica | Optional: with a Redis attached, replicas share answers; without it only speed changes |
| **`zigpg`**, a PostgreSQL client in Zig in place of libpq | libpq holds two copies of a large answer and calls `malloc` itself, so memory cannot be bounded from outside | Every suite passes on it, TLS and SCRAM among them; an answer is held once |
| **Agent efficiency** (G6.08) | Tokens were 2.4 times the control; the target is half | The target is met, or the claim is dropped |
| **A memory pool** | Set aside by the owner: with page limits the worst case is 238 MB, most of it libpq's | Taken up if memory must be guaranteed at start. Design below |
| **Smaller parts** | `engine` and the server's routes are still whole | Only where [a split earns its place](../modules.md#when-to-split) |

### PostGIS, natively

There today: GeoJSON both ways, v2's twelve filters, `_cast`, and distance, which a
project has to list. A plan, in this order, each step of use alone:

| # | Step | Why |
|---|---|---|
| 1 | **On by itself.** A `geometry` or `geography` column has `<column>_distance` with nothing listed; `{"name": "postgis", "only": […]}` narrows it. Changes one decision of [0038](../decisions/0038-extensions-are-declared.md) for this extension alone | It only adds, and v2's documents keep their meaning |
| 2 | **Lists by distance that page.** `<table>_page` ordered by a distance, its cursor holding the distance and the key | "Load more" on a list of what is near; `offset` repeats and skips rows |
| 3 | **How far, in a filter with an order.** `<column>_distance: {to, lte}` beside `_st_d_within` | One spelling for "nearest, but within 5 km" |
| 4 | **Smaller shapes.** `simplify` and `digits` on a shape read, and its `area`, `length` and `centre` | A district's outline can be megabytes, and a list needs its middle |
| 5 | **The box around rows.** `extent` in `<table>_aggregate` | A map opens on what was found |
| 6 | **A warning for a missing index.** `pg-gql plan` names a location column without a GiST index | Without one, nearest reads the whole table: 100 times the cost, measured |

Not planned: map tiles, `raster`, routing and geocoding. A SQL function can serve
the first, and the others are services of their own.

Analytics, scheduled jobs, an MCP server and other databases stay out of scope ([standard](../standard.md)).

## Done

| # | Stage | Why | Done when | State |
|---|---|---|---|---|
| 1a | **Give memory back** | A server of 18 MB stayed at 212 after large answers | Back within 20 MB of idle, with no more CPU | Done: [18.5 MB after 12 s](performance.md) |
| 1b | **Page limits** | 32 MB and 100,000 rows are far above what a page needs, and set the worst case | By default a read answers at most 5 MB and 5,000 rows, below | Done |
| 2 | **Prepared statements** | PostgreSQL spent twice v2's CPU on a point read, planning each one | Database CPU on the point read within 10% of v2, with roles, tenants and schema changes still correct | Done: [below v2](performance.md) |
| 3 | **Subscriptions** | Screens that follow the data without a refresh, and v2 clients that use them | Real clients follow changes under every query rule; 1,000 connections on one small server | Done: [how](../applications.md#subscriptions), [figures](performance.md) |
| 3a | **`<table>_stream` subscriptions** | A client that wants each new row once, from a cursor of its own | v2's cursor semantics, compared with v2 | Done: [how](../applications.md#streams) |
| 3b | **Managing metadata, object by object** | A tool that tracks one table must send the whole of it today. Our own shape, not v2's `/v1/metadata`: typed changes to the bundle, over the management listener, the CLI and the console alike | Every per-object change v2 has can be made, checked and undone | Done: [how](../applications.md#changing-a-part). The console's REST page sends its route alone; Permissions sends its draft whole. Both say what would change first |
| 6 | **A local provider and the Todo client** (G4.06, G4.08) | Todo's own client had not run, and waited for an Auth0 tenant | Todo signs in and edits in a browser, on v2 and here, with the same screens | Done with [authentik](../../examples/auth/README.md), in CI. No hosted provider is required; `provider.yml` stays for whoever has one |
| 6a | **A larger application of our own** | Todo has two tables and no private data | One client, unchanged on v2 and here, with queries, mutations and subscriptions | Done: [photos](../../examples/photos/README.md), in CI |
| 6b | **Tenants that share tables** | The most common shape of a SaaS database; it could be set up but not served | A tenant's rows are out of reach of another's under every query rule | Done: [how](../applications.md#tenants-that-share-tables) |
| 6c | **Extensions** | Needs differ: operators, types and functions the engine does not know | PostGIS, vector and text search are built on it, under row rules and using the index | Done: [how](../applications.md#extensions), [why](../decisions/0038-extensions-are-declared.md) |

Mac checks run nightly and before a release.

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
