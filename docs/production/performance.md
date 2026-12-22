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
| Point read, 200/s | v2 | 1.5 / 2.3 / 3.7 | 0.78 | 0.17 | 165 |
| | pg-gql | 1.3 / 1.8 / 4.3 | 0.33 | 0.37 | 28 |
| Hot tenant, 100/s | v2 | 2.4 / 3.6 / 4.9 | 1.27 | 0.43 | 163 |
| | pg-gql | 1.7 / 2.5 / 5.5 | 0.49 | 0.54 | 28 |
| Uneven join, 100/s | v2 | 2.8 / 3.9 / 5.2 | 1.55 | 0.58 | 162 |
| | pg-gql | 2.0 / 2.9 / 4.9 | 0.55 | 0.85 | 28 |
| Large JSON (815 KB), 5/s | v2 | 36 / 49 / 55 | 5.3 | 33.4 | 173 |
| | pg-gql | 49 / 60 / 74 | 17.1 | 32.0 | 41 |

Large results were profiled: two thirds of the server's work was parsing
PostgreSQL's JSON and a sixth rebuilding rows already in order. A parser for
ordinary documents and reshaping in place halved it: 31 ms of CPU for one such
answer became 15, in runs that took turns. They still cost 3.2 times v2's CPU and
p95 is 24% above it, so **the 10% target is not met for large results**. What is
left is writing the tree out again and the memory it takes. The other
three workloads meet the target. PostgreSQL still spends more on small reads
than under v2, because statements are not prepared.

## Findings

- **Large results cost pg-gql 4.6 times v2's CPU** and put p95 37% above it,
  outside the 10% target in [delivery](delivery.md). Cause, profiled since and
  halved (above):
  the executor parses PostgreSQL's JSON into a value tree and serializes it
  again.
- **pg-gql costs PostgreSQL about twice v2's CPU on small reads.** Likely cause:
  its queries are not prepared, so each one is planned.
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

**Not yet shown:** a dedicated host, this rehearsal on Linux, and more
connections than the held limit under load. **Incident owner: platform on-call**, chosen by the user on 17 December. It owns the alerts, rollback and restore in `delivery.md`, and re-measures these limits on its own hardware.
