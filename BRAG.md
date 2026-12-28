# What we brag about

pg-gql against Hasura GraphQL Engine v2 on the same PostgreSQL data, with the same
operations and permissions. Every number comes from a recorded run; the
conditions are [at the end](#how-this-was-measured), and so is
[where Hasura is level or ahead](#where-we-do-not-brag).

| | |
|---|---|
| **9.6× the throughput** | One post with its author, likes and comments: 5,209 requests a second against 545 |
| **About a fifth of the memory** | 30 to 33 MB serving a whole application, against 168 to 189 MB |
| **2.9 to 5.7× less engine CPU** | On every one of the application's 11 measured operations |
| **1,000 live subscribers in 27 MB** | On 0.7% of one core, when they watch the same rows |
| **8.6 million requests in 24 hours** | None failed, none wrong, and memory ended lower than it began |

## Faster than Hasura v2

The [photos example](examples/photos/README.md) is a small Instagram: 2,000 people,
50,000 posts, 500,000 likes. One client runs unchanged on both engines.

**The most each answers in a second**, asked by 32 connections at once:

| Operation | Hasura v2 | pg-gql | |
|---|---:|---:|---:|
| One post | 545 | 5,209 | **9.6×** |
| Own profile, by key | 1,831 | 9,787 | **5.3×** |
| Feed page | 299 | 519 | **1.7×** |
| Like (a write) | 1,042 | 1,814 | **1.7×** |

**Latency at the same steady rate**, p95 in milliseconds:

| Operation | Hasura v2 | pg-gql | |
|---|---:|---:|---:|
| One post, 200/s | 8.69 | 2.05 | **4.2× shorter** |
| Feed page, 100/s | 10.59 | 3.80 | **2.8× shorter** |
| Own profile, 200/s | 3.02 | 1.48 | **2.0× shorter** |
| One tag, most liked, 40/s | 14.32 | 7.19 | **2.0× shorter** |
| Share 4 photos (160 KB), 20/s | 12.51 | 8.30 | **1.5× shorter** |
| Like, 100/s | 4.72 | 4.37 | 1.1× shorter |

pg-gql was ahead at p50 and p95 on all 11 operations.

## Small in memory

| Resident memory | Hasura v2 | pg-gql |
|---|---:|---:|
| Serving the photos application | 168–189 MB | **30–33 MB** |
| The same, with 200 live subscribers | 207 MB | **44 MB** |

- **It gives memory back.** After 90 answers of 16 MB, a server that idles at 18 MB
  is at 18.5 MB again 12 seconds later.
- **It stays flat.** Five hours at 100 requests a second: 28.7 MB in the first minute,
  29.1 MB in the last.
- **It has a ceiling.** With the default limits the worst case is about 240 MB, with all
  16 workers building the largest allowed answer at once.

## Easy on CPU

- **The engine:** 2.9 to 5.7 times less CPU for each request than Hasura v2.
- **PostgreSQL:** one post costs it 6.3 times less CPU, a feed page 2.7 times less.
- **Waiting is nearly free:** 200 quiet subscriptions cost the engine 0.2% of a core,
  against 2.4%.

## Holds under load

| What | Result |
|---|---|
| Sustained mixed load, reads and writes, 144 connections | 5,126 requests/s on an 8-CPU M1 laptop; 2,278 on a 4-CPU Linux VM |
| Overload, on the laptop: 10,252 requests/s offered for a server that can do about half | 5,432 served each second, **every answer 200**, back to normal in 31 s. The queue made p99 22 s |
| 1,000 WebSocket subscribers on shared rows | 27 MB, 0.7% of a core, 25 threads (as many as with none) |
| 24 hours at 100 requests/s | 8,624,942 requests, none failed or wrong; 31 MB falling to 18 |
| One hour with 260 subscriptions and two database restarts | 222,986 updates, none wrong or lost |
| A 20-second database outage | Serving cleanly again within 10 s |
| 12 GB, 82 million rows and 2,000 tenants, with PostgreSQL held to 3 GB | Most requests read within 3 blocks of what hand-written SQL reads |

## Where we do not brag

- **Large answers are level.** An 815 KB result takes both engines about 33 ms at p50.
- **Small writes are close.** A like was 1.1 times faster at p95. In that run, small
  writes also cost PostgreSQL *more* CPU here than under Hasura; since they are kept
  prepared, a later run has them costing less.
- **Live updates arrive equally fast.** Both engines look once a second.
- **"Within 500 m" costs PostgreSQL slightly more here:** 1.25 ms of CPU against 1.07.
- **Hasura v2 is proven in production, and pg-gql is not released.** It also serves
  databases other than PostgreSQL. [What pg-gql lacks](docs/standard.md#not-provided).

## How this was measured

- Hasura is **v2.50.3**. The photos comparison ran on 23 December 2026, on a 4-CPU x86-64
  Linux virtual machine, each operation for 15 seconds, with no failures. The 815 KB answers
  were measured the day before and "within 500 m" the day after, on machines of the same kind.
- **It was not a dedicated host.** The load generator shared the machine, so read the
  comparisons as ratios, and the requests a second as neither engine's limit.
- The quiet-subscription CPU figures were measured again later, on another machine.
- The load figures come from several builds and machines. The 24-hour run, of
  17–18 December, was an earlier build on an Apple M1 laptop; the current build's longest
  recorded run is shorter.
- All of it, with the caveats: [performance](docs/production/performance.md).
  Raw reports: [photos](test/perf/photos-linux-x86_64.json),
  [baseline](test/perf/baseline-linux-x86_64.json),
  [places](test/perf/places-linux-x86_64.json).

Check the comparison yourself, with Docker, Zig, Python 3 and Node.js:

```sh
zig build -Doptimize=ReleaseSafe
(cd examples/photos/web && npm ci)
python3 test/perf/photos.py photos.json
```

CI repeats the comparison with Hasura every Monday and fails if pg-gql's p95 is more
than 10% behind on anything. A pull request that makes the server 20% slower fails too.
