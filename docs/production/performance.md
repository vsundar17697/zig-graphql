# Performance baseline

Recorded 13 December 2026 with `test/perf/baseline.py`
([raw report](../../test/perf/baseline-macos-arm64.json)). PostgreSQL 16,
100k orders and 1M lines, 100 tenants: one holds 30%, and 100 orders hold half
the lines. Each engine has 16 database connections. Latency is in ms, from the
scheduled send time, at a matched rate for 20 s.

**Read with care.** A shared MacBook (8 CPUs, load about 3, 17 containers), not
a dedicated host. pg-gql ran natively on macOS; Hasura v2.50.3 and PostgreSQL ran
in the Linux VM. CPU figures come from different kernels. Raw SQL is `pgbench`
with prepared statements and no HTTP. Treat these as a shape, not a benchmark.

| Workload, rate | Engine | p50 / p95 / p99 | Engine CPU ms | DB CPU ms | RSS MB |
|---|---|---|---|---|---|
| Point read, 200/s | SQL | 3.3 / 9.9 / 11.1 | – | 0.24 | – |
| | v2 | 8.0 / 13.1 / 14.7 | 1.48 | 0.26 | 159 |
| | pg-gql | 8.0 / 12.2 / 13.3 | 0.30 | 0.63 | 23 |
| Hot tenant, 100/s | SQL | 4.7 / 10.7 / 11.4 | – | 0.45 | – |
| | v2 | 9.4 / 14.7 / 16.6 | 2.10 | 0.62 | 151 |
| | pg-gql | 8.9 / 12.7 / 14.3 | 0.54 | 0.82 | 23 |
| Uneven join, 100/s | SQL | 5.1 / 11.1 / 12.3 | – | 1.04 | – |
| | v2 | 9.4 / 15.2 / 16.8 | 2.23 | 0.83 | 142 |
| | pg-gql | 9.8 / 14.0 / 15.3 | 0.77 | 1.65 | 23 |
| Large JSON (815 KB), 5/s | SQL | 44 / 74 / 86 | – | 39.8 | – |
| | v2 | 67 / 75 / 83 | 5.9 | 49.0 | 151 |
| | pg-gql | 94 / 103 / 104 | 27.1 | 50.9 | 25 |

Sequential p50 (one connection): point 0.14 SQL, 0.59 v2, 0.32 pg-gql; large
22.8 v2, 32.0 pg-gql. Each engine sends about one statement per request (1.25
for large JSON). First request after restarting PostgreSQL and the engine: point
4.3 v2, 1.8 pg-gql; large 95 v2, 91 pg-gql. The OS page cache stayed warm.

## Linux, 22 December 2026

The same workloads on a 4-CPU x86-64 Linux virtual machine, all three engines on
one kernel ([raw report](../../test/perf/baseline-linux-x86_64.json)). Still not
a dedicated host: the load generator shares it and the neighbours are unknown.

| Workload, rate | Engine | p50 / p95 / p99 | Engine CPU ms | DB CPU ms | RSS MB |
|---|---|---|---|---|---|
| Point read, 200/s | v2 | 1.4 / 2.1 / 3.5 | 0.80 | 0.17 | 166 |
| | pg-gql | 1.0 / 1.5 / 2.5 | 0.26 | 0.29 | 27 |
| Hot tenant, 100/s | v2 | 2.0 / 2.9 / 4.2 | 1.06 | 0.36 | 166 |
| | pg-gql | 1.3 / 1.8 / 2.6 | 0.33 | 0.41 | 27 |
| Uneven join, 100/s | v2 | 2.3 / 3.7 / 5.0 | 1.27 | 0.49 | 166 |
| | pg-gql | 1.7 / 2.6 / 4.2 | 0.39 | 0.72 | 27 |
| Large JSON (815 KB), 5/s | v2 | 33 / 47 / 57 | 4.8 | 32.0 | 176 |
| | pg-gql | 33 / 46 / 55 | 4.5 | 29.0 | 40 |

**All four workloads meet the 10% target at p95.** Three runs of the large one,
two of them before the last change below, gave pg-gql a p95 of 44, 46 and 46
against 50, 50 and 47. Its p50 went from 5% behind v2 to 21% ahead of it, so
read that one as level. Two things changed since the runs above:

- PostgreSQL's JSON is turned into the answer in one pass, with no tree between
  them (`src/graphql_schema/shape.zig`). One large answer costs 4.5 ms of CPU,
  from 31 at first and 15 after a faster parser. An answer with an aggregate or
  a remote join in it, a REST answer and a batch still go through the tree.
- A request whose head and body arrive in separate packets was only looked at
  again after up to 20 ms. That was about 1% of requests here, and put p99 on
  small reads at 6 ms.

**Repeated reads are prepared since 23 December 2026.** PostgreSQL's CPU for each
request, in ms, two runs of 15 s before and two after, on another machine than the
table above, with v2 beside each pair:

| | Before | After | v2, beside the runs after |
|---|---|---|---|
| Point read | 0.36, 0.40 | 0.18, 0.20 | 0.22, 0.23 |
| Hot tenant | 0.46, 0.49 | 0.30, 0.32 | 0.30, 0.36 |
| Uneven join | 0.72, 0.78 | 0.45, 0.51 | 0.41, 0.51 |
| Large JSON | 28, 34 | 30, 31 | 33, 35 |

The 64 a connection may keep add about 2 MB to its PostgreSQL process.

## A whole application, 23 December 2026

[`examples/photos`](../../examples/photos/README.md) with its own operations and
permissions, asked as 2,000 people over 50,000 posts, 500,000 likes and 200,000
comments (`test/perf/photos.py`, [raw report](../../test/perf/photos-linux-x86_64.json)).
A 4-CPU Linux virtual machine that also makes the load; 15 s each, no failures.
Milliseconds.

| Operation, rate | v2 p50 / p95 | pg-gql p50 / p95 | Engine CPU, v2 / pg-gql | DB CPU, v2 / pg-gql |
|---|---|---|---|---|
| Own profile, by key, 200/s | 1.96 / 3.02 | 1.05 / 1.48 | 0.99 / 0.28 | 0.33 / 0.15 |
| Feed page, 100/s | 7.56 / 10.59 | 2.79 / 3.8 | 3.6 / 0.66 | 3.72 / 1.39 |
| One post, 200/s | 5.56 / 8.69 | 1.56 / 2.05 | 2.83 / 0.5 | 2.33 / 0.37 |
| Profile, 100/s | 4.54 / 6.02 | 2.16 / 3.09 | 2.25 / 0.46 | 1.63 / 0.91 |
| One tag, most liked, 40/s | 10.52 / 14.32 | 5.14 / 7.19 | 3.43 / 0.88 | 6.83 / 3.24 |
| Everything, most liked, 1/s | 1280.51 / 1783.22 | 552.7 / 870.99 | 10.93 / 2.0 | 1323.1 / 611.16 |
| People search, 100/s | 2.67 / 4.04 | 1.99 / 2.74 | 1.03 / 0.33 | 0.98 / 0.95 |
| Like, 100/s | 3.6 / 4.72 | 3.21 / 4.37 | 1.36 / 0.47 | 1.3 / 1.64 |
| Comment, 100/s | 3.64 / 4.95 | 2.91 / 4.02 | 1.35 / 0.42 | 1.37 / 1.47 |
| Comment refused, 100/s | 3.05 / 4.17 | 2.73 / 3.72 | 1.19 / 0.41 | 1.24 / 1.5 |
| Share 4 photos (160 KB), 20/s | 10.26 / 12.51 | 6.35 / 8.3 | 5.53 / 1.5 | 3.76 / 3.1 |

The most each answers a second, asked by 32 connections at once:

| Operation | v2 | pg-gql |
|---|---:|---:|
| Own profile, by key | 1,831 | 9,787 |
| Feed page | 299 | 519 |
| One post | 545 | 5,209 |
| Like | 1,042 | 1,814 |

- **Memory:** v2 168 to 189 MB, pg-gql 30 to 33; with 200 subscribers 207 and 44.
- **Live:** 200 people following comments hear of one after 0.6 s on both, for both
  look once a second. Since quiet subscriptions are asked about together, waiting
  costs v2 2.4% of a core and pg-gql 0.2%, and PostgreSQL 1.3% under v2 against
  1.0% here. It was 2.7% and 4.1% before. This line was measured again on another
  machine; the raw report has the figures before.
- **Small writes** (a like, a comment, one refused) cost PostgreSQL more here, until
  they were kept prepared on 26 December 2026. Before and after, 12 s each, on one
  machine but another than the table's:

  | DB CPU, ms | Before | After | v2, beside each |
  |---|---|---|---|
  | Like | 1.22 | 0.52 | 0.93, 1.04 |
  | Comment | 1.26 | 0.57 | 1.18, 1.16 |
  | Comment refused | 1.29 | 0.47 | 1.0, 0.98 |

  A like's p50 went from 2.19 to 1.59 ms.
- "Everything, most liked" counts the likes of every post. Neither can serve that
  often: such a page needs a kept count.

## Location, 24 December 2026

200,000 places, half of them in one city, read as 2,000 people who see the open
ones and their own (`test/perf/places.py`,
[raw report](../../test/perf/places-linux-x86_64.json)). PostGIS 3.4, the same kind
of machine, 15 s each at 100 a second, no failures. Milliseconds.

| Operation | v2 p50 / p95 | pg-gql p50 / p95 | SQL by hand p50 / p95 | Engine CPU, v2 / pg-gql | DB CPU, v2 / pg-gql / SQL |
|---|---|---|---|---|---|
| Within 500 m | 2.38 / 2.89 | 2.04 / 2.68 | 1.7 / 2.09 | 0.92 / 0.31 | 1.07 / 1.25 / 1.81 |
| In an area | 1.95 / 2.37 | 1.39 / 1.72 | 0.76 / 1.03 | 0.91 / 0.29 | 0.66 / 0.67 / 0.72 |
| Nearest 10 | – | 1.93 / 2.87 | 1.35 / 1.9 | – / 0.29 | – / 1.19 / 1.37 |
| Nearest 10 on a map | – | 1.22 / 1.63 | 0.54 / 0.8 | – / 0.29 | – / 0.4 / 0.47 |

**A tie-break after a distance** used to cost the index, before PostgreSQL 17. On
26 December, one caller at a time: "nearest 10, ties by id" fell from 76.6 to 2.1 ms,
and from 147 to 1.4 ms of database CPU. "Nearest 10 within 2 km" takes 0.73 ms of
database CPU, and SQL by hand 0.52.

v2 cannot sort by distance. The SQL is sent by `pgbench` with no HTTP; its database
CPU includes opening 16 connections.

## Documents and shared tenants, 25 December 2026

20,000 documents with vectors of 128 numbers under a row rule, and 100,000 tasks of
200 tenants in the same tables (`test/perf/uses.py`). The same kind of machine, one
caller at a time, so not to be compared with the tables above. Milliseconds.

| Operation | p50 | Engine CPU | DB CPU |
|---|---|---|---|
| Most alike 10, by vector | 2.08 | 0.38 | 1.26 |
| Search by words, ranked | 1.02 | 0.24 | 0.46 |
| Search by a misspelt name | 1.24 | 0.25 | 0.66 |
| One row over REST | 0.3 | 0.12 | 0.08 |
| Cached, from the server's memory | 0.16 | 0.09 | 0.02 |
| Cached, first asked: Redis, then the database, then kept in both | 0.67 | 0.24 | 0.14 |
| A tenant's open tasks | 1.24 | 0.31 | 0.56 |
| A tenant's task and its notes | 0.8 | 0.27 | 0.32 |
| A tenant's totals | 0.73 | 0.22 | 0.31 |
| A tenant's task, changed | 2.23 | 0.44 | 1.02 |

A tenant's request costs one statement more, which looks up the caller's membership.

**A thousand tables** (`test/schema/large_e2e.py`): the server starts in 0.8 s, answers
in 1.2 ms, and describes its whole schema, 20 MB of it, in 0.8 s. That answer takes
its memory to 457 MB; limit introspection to operators on a schema so large.

## A database larger than its memory, 26 December 2026

12 GB of 82 million rows, 2,000 tenants in the same tables and one with a tenth of
them, in PostgreSQL 16 held to 3 GB of memory (`test/perf/large.py`). Blocks of 8 kB
read for one request, against SQL by hand for the same answer. "Small" has 9,000
orders and "large" 2 million.

| Operation | Small, engine | By hand | Large, engine | By hand |
|---|---|---|---|---|
| One order, its account and lines | 19 | 19 | 19 | 19 |
| Newest 20, accounts and lines | 228 | 225 | 228 | 225 |
| Newest 20 of a status | 19 | 16 | 17 | 14 |
| Before a day | 8 | 5 | 8 | 5 |
| An account by its address, with orders and totals | 30 | 27 | 30 | 27 |
| Orders of an account by its address | 21 | 21 | 21 | 21 |
| 20 accounts, a count for each | 91 | 91 | 89 | 89 |
| Lines of a product, with their orders | 26 | 23 | 127 | 124 |
| Count of a status | 11 | 8 | 249 | 246 |
| Newest 20 that a rule through another table allows | 733 | 656 | 1,628 | 1,545 |
| A status changed | 12 | 10 | 12 | 10 |

The three more are the caller's membership. A page of 100 by cursor read 8 to 25
blocks however far along it was. With the data in memory PostgreSQL took at most 4.4 ms.

At a tenth of the size the last read but one took nine times the blocks by hand
for the large tenant, on the plan PostgreSQL keeps for all tenants; see
[decision 0047](../decisions/0047-one-plan-for-tenants-of-all-sizes.md).

## Writes and distance, 29 December 2026

A write now waits for PostgreSQL twice, and waited four times before
([decision 0053](../decisions/0053-a-write-takes-two-trips.md)). One caller at a time on a
MacBook, optimized builds of before and after in turn; the last column through a proxy
that adds 2 ms to each trip. p50 in milliseconds.

| Operation | Trips, before / after | Same machine | 2 ms away |
|---|---|---|---|
| Insert one row | 4 / 2 | 0.89 / 0.55 | 8.65 / 4.61 |
| Insert one row, answered with its person | 5 / 3 | 1.17 / 0.85 | 10.41 / 6.91 |
| Update by key | 4 / 2 | 0.92 / 0.59 | 8.65 / 4.48 |
| Read by key | 1 / 1 | 0.33 / 0.34 | 2.26 / 2.39 |

**On Linux the gain is smaller** where the database is on the same machine, since a trip costs
less there than through Docker on a Mac. CI's comparison, before and after, in ms:

| Operation | p50 | Engine CPU | DB CPU |
|---|---|---|---|
| Like | 0.88 / 0.74 | 0.23 / 0.19 | 0.38 / 0.33 |
| Comment | 0.88 / 0.74 | 0.22 / 0.18 | 0.38 / 0.33 |
| A tenant's task, changed | 1.25 / 1.02 | 0.29 / 0.24 | 0.57 / 0.48 |

v2 takes 5 trips for a write and 1 for a read. `test/mutation/trips_e2e.py` counts ours for
each change.

## Held in CI

- **Every pull request** that touches the server is built beside what it would
  change, and the two answer the application's operations above in turn on one
  machine ([`performance.yml`](../../.github/workflows/performance.yml),
  [`compare.py`](../../test/perf/compare.py)). It fails on 20% more latency, CPU of
  the engine or of PostgreSQL, or memory at rest, on 20% fewer requests a second, or on one more
  statement in two requests. What looks slower is measured again first. Location
  queries are asked too, on PostGIS, and documents and shared tenants. Both sides get
  copies of one database: built twice, a vector index alone differed by 14%. What main cannot answer yet is held to the
  database's cost of the same SQL by hand, within 50% and 0.3 ms: with the index
  kept from the ordering, "nearest" cost 100 times as much, and the check failed.
- **A change that has to cost more** gets the label `accept-slower`. The figures
  stay on the run's page.
- **Every release** is compared so with the one before, and is not published if slower.
- **Every Monday** main runs beside Hasura v2 (`benchmark.yml`), and fails if p95
  is more than 10% behind on anything, location included. The application's writes
  do not wait for the disk (`fsync` off), unlike in the tables above. On 28 December
  pauses of the runner's disk made p95 of a comment 64 ms for v2 and 122 for pg-gql,
  while one refused before it was kept took 3.1 and 1.7. With the same pauses made on
  purpose for both, on another machine, the two were level: 89 and 88.

On your own machine, with a built checkout of each:
`python3 test/perf/compare.py BASE HEAD`.

## Run it again

| What | In GitHub Actions now | On your own machine later |
|---|---|---|
| These tables | Mondays, or label `benchmark` on a pull request (`benchmark.yml`) | start **Benchmark** by hand with your runner's label |
| Rehearsal and soak | label `soak`: 5 hours, the most a hosted runner allows (`soak.yml`) | start **Soak** by hand with your runner's label, `hours` 24 |

A workflow can be started by hand once it is on `main`. Your machine needs Docker,
Python 3, `sudo` and 4 CPUs or more, and nothing else running. This repository is
public: a pull request can change what a workflow runs, so require approval for
every outside contributor (Settings, Actions, General) before you register it,
and remove the runner afterwards.

## Memory of one request

Measured on 23 December 2026 with one worker: a request holds at its peak three
times its answer (0.9 MB: 2.5; 7.2 MB: 22; 16 MB: 49). Two of the three are
libpq's: the buffer it reads into, and the result it makes of it. Small ones do
not show. So with the defaults (5 MB answers, 16 workers)
the worst case is about 240 MB, if every worker builds the largest at once. It
was 1.5 GB with the former limit of 32 MB.
`PG_GQL_MAX_RESULT_BYTES` and `PG_GQL_HTTP_WORKERS` set it.

Large answers leave nothing behind. After 90 of 16 MB, four at a time, a server
that idles at 18 MB:

| | Before | Now |
|---|---:|---:|
| Peak | 383 MB | 215 MB |
| Just after | 212 MB | 84 MB |
| 12 seconds later | 212 MB | 18.5 MB |

`malloc` now maps blocks of a megabyte or more by themselves, so freeing one gives
it back (glibc only; other systems keep their own rule). A connection keeps the
buffer that held its largest row, so one is closed when no row over a megabyte has
used it for 10 seconds. Closing it at once doubled the time of a 1.25 MB answer, 24
to 47 ms: signing in takes that long. As it is, answers of 0.8 to 2 MB take the same
time and CPU as before.

## Findings

- **Large results cost pg-gql 4.6 times v2's CPU** and put p95 37% above it,
  outside the 10% target in [delivery](delivery.md). Fixed since (above): the
  executor parsed PostgreSQL's JSON into a value tree and serialized it again.
- **pg-gql costs PostgreSQL about twice v2's CPU on small reads.** Likely cause:
  its queries are not prepared, so each one is planned. Fixed since: reads that
  repeat are prepared (above).
- **Fixed:** the server used the debug allocator in release builds. Switching
  release builds to `smp_allocator` cut CPU on a point read from 0.58 to 0.33 ms
  in a 5 s run.

Not measured in either run: writes and concurrency 64; no dedicated host. Targets stay
uncalibrated until then. Mixed load and overload are below.

## Release rehearsal limits

14 December 2026, `test/soak/rehearsal.py`, release build of 22d9a68 on the same
shared MacBook (Apple M1, 8 CPUs, 16 GB), PostgreSQL 16 in Docker, 20k rows,
pool of 10, 16 workers. A mixed load of point, list and page reads, stored REST
reads, writes and some refused requests, from 144 connections. The load
generator shares the machine.

| Measure | Result |
|---|---|
| Sustainable rate | 3,417 req/s, p99 41 ms, server 80% of one CPU |
| Limit reached | 5,126 req/s offered and served, p99 503 ms |
| Burst at 6,834 req/s for 60 s | 5,615 req/s served, p99 10.6 s, all 200; back to baseline in 21 s |
| At 100 req/s | p50 6 ms, p99 20 ms, RSS under 40 MB, about 170 descriptors |
| 20 s database outage | 503s, then clean within 10 s; no lease left |

One audit line per write and refusal goes to stderr, about 300 bytes each:
under 1 GB a day at 100 req/s with this mix. Rotate it.

**24-hour soak:** passed twice. The first, 16 to 17 December, ran a release
build of 150d1b2. The second, 17 to 18 December, ran the current build (binary
sha256 `aad84300905d`; `src` is unchanged since) and is the one that counts.
8,624,942 requests at 100 req/s, all 200, none wrong or dropped. Resident
memory 31 MB falling to 18 (peak 52), 160 to 178 descriptors, no lease left.
Mean p99 17 ms in the first tenth and 21 in the last; 15 of 1,437 one-minute
windows passed 100 ms (worst 0.85 s) while a browser, CI and image pulls shared
the host. Drills on the same build: 5,126 req/s sustained; at the limit 5,400
served, p99 4.4 s, server 86% of one CPU; a burst at 10,252 offered served at
5,432 with p99 22 s, every answer 200, back to baseline in 31 s; 200 slow
clients with no failure (5 s); a 20 s database outage clean in 10 s; schema
drift in 5 s; a restore with equal rows and answers. The 14 December table
above (3,417 req/s) was an earlier build under heavier host load.

**On Linux, 22 December,** the 4-CPU virtual machine above, release build
`6f794d10011a`, pool of 10: 2,278 req/s sustained with the load generator on the
same CPUs, 3,413 served at the limit (p99 0.63 s); a
burst at 4,556 offered served at 3,284 with p99 17 s, every answer 200, back to
baseline in 31 s; 200 slow clients with no failure; a 20 s database outage clean
in 10 s; schema drift in 5 s; a restore with equal rows and answers. The soak
lasted only 15 minutes: 89,948 requests, none failed, 43 MB from start to end.

**Memory, found by a longer run the same day.** After the drills one server grew
from 51 to 90 MB in 40 minutes at 100 req/s and was stopped; other runs of the
same build stayed flat. The memory was free but not reused: Zig's
`smp_allocator` keeps what a thread frees for the threads that share its slot,
and threads change slots when they collide. A program of 16 threads that share
nothing grew by half in a minute on it, and not at all on libc's `malloc`, which
release builds now use. The same load, at 1,000 req/s, takes 30 MB with it
against 50, at the same latency. A hundred 815 KB answers in a row take more, 79
MB against 41: each worker's thread keeps what its largest request needed. The
large-result memory in the table above is from before. A run of the
build with `malloc` held 30 MB for 54 minutes, no request failed, and then its
machine was stopped from outside. A longer one is `.github/workflows/soak.yml`.
**It passed for 5 hours** ([run](https://github.com/vsundar17697/zig-graphql/actions/runs/51179450942),
23 December, after every drill above): 1.8 million requests at 100/s, none failed,
28.7 MB in the first minute and 29.1 in the last, p99 2.8 and 2.6 ms.
**With 260 subscriptions it passed for an hour** ([run](https://github.com/vsundar17697/zig-graphql/actions/runs/51393137158), the same day, `e1927cc`):
353,633 requests, none wrong; 222,986 updates, each subscriber's compared with the
database every minute, none wrong or lost, the slowest 0.4 s; two database restarts
heard again within 10 s and nine changes of metadata; 33.3 MB in the first minute,
35.5 in the last. Not yet run for
24 hours: that takes a machine of our own.

**Not yet shown:** a dedicated host, 24 hours of the current build, and more
connections than the held limit under load. **Incident owner: platform on-call**, chosen by the user on 17 December. It owns the alerts, rollback and restore in `delivery.md`, and re-measures these limits on its own hardware.

## Subscriptions

Release build, 1,000 WebSocket connections, each a user of its own with one
subscription, read every second; client, server and PostgreSQL 16 on one
4-core machine. 23 December 2026.

| | Rows all share | Each user's own 20 rows |
|---|---:|---:|
| Queries a second | 1 | 966 |
| Server CPU | 0.7% of a core | 8.4% of a core |
| Memory, from 21 MB idle | 27 MB | 30 MB |
| Threads, at 1,000 connections as at none | 25 | 25 |
| A change has reached the last client after | 0.93 s | 1.13 s |

The second column is from before quiet subscriptions were asked about together:
it is now what they cost when every one of them changes each second.

Read as often as they can be, two readers answered 5,740 of the second column's
queries a second, with 42% of a core. Beyond that, or with slower queries, updates
come later than each second.
