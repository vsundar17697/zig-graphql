# Next stages

What comes after PR 5, in order. One line says why, one what ends it. Work moves
to the [journal](journal.md) when done. Set 23 December 2026.

| # | Stage | Why | Done when | State |
|---|---|---|---|---|
| 1 | **A limit on request memory** | Six of the largest answers at once pass the 512 MB of `deploy/kubernetes.yaml`, and the server is killed with every request in it | Load of the largest answers never passes the limit; only the requests that ask for too much fail, with a clear error; small ones are served throughout | Design, below. Owner decides |
| 2 | **Prepared statements** | PostgreSQL spends 1.2 to 2.2 times v2's CPU on small reads, likely on planning each one | Database CPU on the point read within 10% of v2, with roles, tenants and schema changes still correct | Open |
| 3 | **Copies of a large answer** | A request holds three times its answer. Two would do if libpq's were freed or read in place | Peak at most twice the answer; CPU on the 815 KB answer at or under v2's | Open, helps 1 |
| 4 | **First release** | Publishing has never run | `v0.1.0` tagged; archives, checksums and image on a draft release, each started once | Later, by the owner |
| 5 | **Figures to publish** | Hosted runners are shared | `benchmark.yml` and a 24-hour `soak.yml` on an idle machine of our own | Waits for the machine |
| 6 | **Auth0 and the Todo client** (G4.06, G4.08) | The provider table is from documentation; Todo's own client has not run | `provider.yml` passes on a tenant; Todo signs in and edits in a browser | Waits for the tenant |
| 7 | **Mac checks that run** | GitHub often has no machine for them, so a pull request ends without its answer | They run nightly and before a release, or have a runner | Open |
| 8 | **Agent efficiency** (G6.08) | Tokens were 2.4 times the control; the target is half | The target is met, or the claim is dropped | Owner decides |
| 9 | **Connectors** (G7) | Only PostgreSQL is certified | [Phases](phases.md) | After 8 |

Subscriptions, analytics and scheduling stay out of scope ([standard](../standard.md)).

## Request memory: what each design costs

Today every request takes what it needs from `malloc` and gives it all back. Rows,
result size, workers and connections have limits; their product does not. At the
defaults it is about 1.5 GB: 16 workers, 32 MB answers, three copies.

| | A · Fixed block per worker | B · One shared limit | C · Small block each, shared limit above it |
|---|---|---|---|
| Taken at start | All of it: 16 × 64 MB = 1 GB of address space for today's largest answer | Nothing | 16 × 1 MB |
| Large answer, others idle | Refused above the block | Served, up to the limit | Served, up to the limit |
| Many large at once | Each has its own block | The later ones are refused | The later ones are refused |
| Small request while large ones fill memory | Safe | **May be refused** | Safe |
| Same request, same outcome | Always | Depends on the load | Small: always. Large: depends |
| Settings | One, hard to choose: too small refuses, too large wastes | One: "at most N MB" | One: the same |
| Work | Small: one allocator per worker | Small: a counter around the allocator | Both, about twice B |

All three share these:

- libpq's copy is outside any of our blocks. B and C can count it, once it has
  arrived. A cannot hold it.
- A write must be refused before it commits, never after. The limit has to be
  checked while the transaction is open.
- An allocation that fails has to become an answer (503 with `Retry-After` for a
  full server, a field error for a request too large on its own). Today it closes
  the connection.
- Metadata, sign-in keys and TLS are outside it, so the process needs room above.

**Recommended: C.** Nearly every request fits in 1 MB and then behaves as in
TigerBeetle: memory taken at start, never waited for, never refused. Only large
answers compete. The [architecture](architecture.md) asks for the same: scratch space at
start, capped arenas for what varies. A alone fits a server whose messages have one size; ours go from
bytes to 32 MB. B alone lets one large report turn away a sign-in.
