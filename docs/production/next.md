# Next stages

What comes after PR 5, in order. One line says why, one what ends it. Work moves
to the [journal](journal.md) when done. Set 23 December 2026.

| # | Stage | Why | Done when | State |
|---|---|---|---|---|
| 1 | **A limit on request memory** | Six of the largest answers at once pass the 512 MB of `deploy/kubernetes.yaml`, and the server is killed with every request in it | Load of the largest answers never passes the limit; only the requests that ask for too much fail, with a clear error; small ones are served throughout | Design below, from the owner. Not started |
| 2 | **Prepared statements** | PostgreSQL spends 1.2 to 2.2 times v2's CPU on small reads, likely on planning each one | Database CPU on the point read within 10% of v2, with roles, tenants and schema changes still correct | Open |
| 3 | **Copies of a large answer** | A request holds three times its answer. Two would do if libpq's were freed or read in place | Peak at most twice the answer; CPU on the 815 KB answer at or under v2's | Open, helps 1 |
| 4 | **First release** | Publishing has never run | `v0.1.0` tagged; archives, checksums and image on a draft release, each started once | Later, by the owner |
| 5 | **Figures to publish** | Hosted runners are shared | `benchmark.yml` and a 24-hour `soak.yml` on an idle machine of our own | Waits for the machine |
| 6 | **Auth0 and the Todo client** (G4.06, G4.08) | The provider table is from documentation; Todo's own client has not run | `provider.yml` passes on a tenant; Todo signs in and edits in a browser | Waits for the tenant |
| 7 | **Mac checks that run** | GitHub often has no machine for them, so a pull request ends without its answer | They run nightly and before a release, or have a runner | Open |
| 8 | **Agent efficiency** (G6.08) | Tokens were 2.4 times the control; the target is half | The target is met, or the claim is dropped | Owner decides |
| 9 | **Connectors** (G7) | Only PostgreSQL is certified | [Phases](phases.md) | After 8 |

Subscriptions, analytics and scheduling stay out of scope ([standard](../standard.md)).

## Request memory: the design

Today every request takes what it needs from `malloc`. Rows, result size, workers
and connections have limits; their product does not. At the defaults it is about
1.5 GB: 16 workers, 32 MB answers, three copies.

**One pool for the process, taken at start.** A request draws from it as it needs
and gives everything back when it ends. Each has a maximum; nothing is set aside
for it beforehand.

| Setting (names and sizes to be measured) | Means | First guess |
|---|---|---|
| `PG_GQL_MEMORY_MB` | The pool. Reserved and touched at start; if the machine cannot give it, the server does not start | 256 |
| `PG_GQL_REQUEST_MEMORY_MB` | The most one request may hold | 64: two copies of a 32 MB answer |

| When | Then |
|---|---|
| One request passes its maximum | It alone fails, with a clear error, the same at any load |
| The pool is empty | A new draw fails with 503 and `Retry-After`. Never wait while holding memory: two requests could wait for each other |
| The pool is nearly empty | The last part, about 1 MB a worker, is only for small requests, so a large report cannot turn away a sign-in |

What it costs:

- **The memory is held when idle.** 256 MB where a quiet server uses 30 today.
- **Gaps.** A large answer needs one unbroken piece. Pieces in powers of two
  rejoin when freed, which keeps gaps from building up, but round up: a request
  can take nearly twice what it uses. To be measured, before choosing.
- **Outside the pool:** libpq's copy of a result, TLS, metadata and keys. libpq's
  is at most one largest answer for each database connection. Stage 3 shrinks it;
  until then the process needs room above the pool.
- **Speed** should not change much either way: the database takes most of a request.

What has to be built: the pool; a clear answer when memory runs out, where today
the connection is closed; writes refused before they commit, never after; pool use
and refusals in the metrics; the sizes in `deploy/kubernetes.yaml`.

Set aside: a block per worker (1 GB to fit today's largest answer, most of it idle)
and a limit that only counts (nothing reserved, so the machine can still run out).
