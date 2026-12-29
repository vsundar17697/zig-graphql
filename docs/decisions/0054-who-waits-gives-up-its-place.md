# 0054: Who waits for somebody outside gives up its place

Status: accepted and implemented, 30 December 2026. Replaces
[0017](0017-connections-wait-off-workers.md).

## Context

The server works on a set number of requests at a time, `PG_GQL_HTTP_WORKERS` (16). That
bounds the memory requests take and how many of them ask the database at once. Idle
connections had been taken off these threads in 0017. Other waiting was still done on
them, and sixteen that waited stopped everybody else:

| What 40 others were doing | A lookup by key took | It takes now |
|---|---:|---:|
| Waiting for a service that answers after 4 seconds | 7.5 s | 3 ms |
| Sending 60 KB slowly | 19.3 s | 4 ms |
| Not reading an answer of 3 MB | 19.5 s | 3 ms |

`/healthz` took as long. Kubernetes, set up as in `deploy/kubernetes.yaml`, asks it every 10
seconds, waits 3, and restarts a server that has failed three times. So one slow service,
or a migration that locks a table for half a minute, could have every replica restarted.

Connections had a fault of the same kind. With all of them taken by clients that were idle,
each new caller was refused: 200 of 200 that came at once.

## Decisions

**Places are counted, not threads.** As many requests as before are worked on at a time. One
that waits for a service it called, or for a client that is still sending, gives up its
place, and another thread answers somebody else in it. It goes on once it has a place again,
first come, first served. A thread is started when there is a request and a place but nobody
to take them, and ends when it is one too many. What followed from the number still does.

**What a client does not take at once is sent later,** by the thread that watches all
connections. The one that made the answer is free. A client that takes nothing for
`PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS` (10) is let go; one that is slow but goes on is not.

**What waits is bounded in bytes.** Requests that have given up their place may hold as much
together as sixteen answers of the largest size, 80 MB by default
(`PG_GQL_HTTP_WORKERS` × `PG_GQL_MAX_RESULT_BYTES`). One that would make it more keeps its
place while it waits. Answers not yet taken may be as much again. Over that, the client that
has taken nothing for longest is let go.

**Health checks have threads of their own,** one for `/healthz` and two for `/readyz`.
Whatever keeps the others busy does not get the server taken for dead.

**An idle connection makes room for a new one.** The one that has been idle for longest is
closed. A new one is refused only when none is idle. A WebSocket is never idle in this sense.

**So idle connections are kept for 75 seconds,** not 10. They are no longer in anybody's way,
and a server that closes first cuts off the request that is just being sent. Load balancers
therefore ask servers to wait longer than they do themselves. Those of
[AWS](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html)
wait 60 seconds, as nginx does. Those of
[Google Cloud](https://docs.cloud.google.com/load-balancing/docs/https/request-distribution)
wait 600, for which the setting must be raised.

**The server takes as many open files as it may.** It raises its own limit to the highest the
system allows (`ulimit -Hn`), and counts two for each connection: its own, and that of a
service called for it.

## Not chosen

- **More workers.** With 64, quick queries were a fifth slower, the most memory requests can
  take was four times as much, and the 65th that waits would still stop everybody.
- **Waiting for PostgreSQL without a place.** Each such query has a database connection, and
  there are fewer of those than places. It cost 13% of the throughput, and callers who had
  waited in line were refused because the pool's own wait ran out.
- **Threads added when nothing has moved for a while.** Every stall costs that while first, and
  queries that wait for the database would bring more queries.
- **Slow readers on threads of the crew.** Each would keep three times its answer in memory.
- **One thread for both health checks.** `/readyz` may take ten seconds to find out that the
  database is gone, and would hold up `/healthz` as long.
- **Requests counted by the size of their body.** JSON takes up to a hundred times its text once
  it is read, depending on its shape. What the request has really taken is known, so that counts.
- **No threads at all,** with every wait an event. Calls to services and libpq would have to be
  written anew for it. Threads that wait cost memory, and it is enough for 500.

## Limits

- **A locked table can still hold up other queries.** Queries that wait for it keep their places,
  for up to `PG_GQL_DB_STATEMENT_TIMEOUT_MS`. Once they have all, other requests wait too. Health
  checks do not. A migration run by `pg-gql` waits 5 seconds for its own lock, but may then hold it.
- **A request that waits for a service takes about 0.5 MB,** for four threads and what it holds.
  With every place taken by the largest request allowed and every other connection waiting for a
  service, a server took 930 MB. `deploy/kubernetes.yaml` allows it 1.5 GB.
- **Large requests to a slow service keep their places.** 400 KB of small JSON objects take 28 MB
  once read, and more is set aside for them. Of 40 such requests at once, one waited without a
  place.
- A route of an application that calls a service by its own means keeps its place.
- A lone `GET /healthz` or `/readyz` goes to the threads of its own. One with a query string, or
  with another request right behind it, is answered with everything else.
- One thread watches all connections with `poll`, which looks at each every time. Thousands would
  want `kqueue` and `epoll`.

## Tests

| What | Where |
|---|---|
| Slow services, slow senders and slow readers all at once: a lookup and both health checks stay quick, and every slow one gets its whole answer | `test/http/connections_e2e.py` |
| Health checks beside queries on a locked table | `test/http/connections_e2e.py` |
| An idle connection makes room; a new one is refused only when none is idle; too much unsent lets go the client that has taken nothing for longest; a stop lets clients read on | `test/http/connections_e2e.py` |
| A WebSocket that goes on asking and reads nothing holds up nobody | `test/http/subscriptions_e2e.py` |
| Places are never exceeded, are taken in turn, and are kept past the bytes allowed | `src/http_transport/crew.zig` |
| An answer from a service takes the memory it needs, up to what is allowed | `src/http_client/root.zig` |
