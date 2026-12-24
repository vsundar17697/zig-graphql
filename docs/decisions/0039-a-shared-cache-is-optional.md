# 0039: A shared cache is optional, and trusted with nothing

Status: accepted and implemented, 24 December 2026.

Each server keeps its own `@cached` answers ([0025](0025-cached-answers.md)), so ten
servers ask the database ten times, and a restarted one starts with none. A Redis
can hold what they share. It is also one more thing to fail, and to read from.

## Decisions

**Setting `PG_GQL_REDIS_URL` is all it takes.** The same queries are cached, for as
long. A server looks in its own memory, then in the Redis, then asks the database,
and puts a new answer in both. Any Redis or Valkey does: it uses `GET`, `PTTL` and
`SET … PX`, and `AUTH` and `SELECT` where the URL has a password or a database.

**An answer is found only by a server that would give the same one.** Its name is a
keyed hash of 0025's key and of the server's version, the metadata, the schema as
read, the database (its `system_identifier`, host, name and user) and the tenant's
place. A changed permission, an upgrade or another environment looks elsewhere, and
nothing needs clearing. A server that cannot learn which database it has shares
nothing. The role was in the key by its address in memory; it is now by name.

**What is in the Redis is sealed**, with a key made from `PG_GQL_REDIS_KEY`, which is
required: XChaCha20-Poly1305 over the answer and its expiry, bound to its name. Whoever
reads the Redis sees sizes and times, not questions or answers. Whoever writes to it
can remove an answer, not make one, move one to another caller, or bring an old one
back. Trusting the network was the alternative: a Redis is often shared with other
applications, and one write would then have decided what a user sees.

**Losing it costs time only.** One thread opens connections; a request only borrows
one that is ready, and never waits for one. A command has 25 ms in all
(`PG_GQL_REDIS_TIMEOUT_MS`). The first failure retires every connection that was open,
so a Redis that hangs is waited for once by each request that was using it. The
server starts, serves and is ready without it, and tries again every 2 seconds.

**An answer keeps its age.** Taken from the Redis it is kept in memory for the time
it had left. Redis measures that, so servers' clocks may differ; the sealed expiry
only shortens it.

**It is written here**, about 400 lines, for five commands. A client library would
have brought its own threads, pools and retries.

## Limits

- A write clears nothing, as in 0025.
- Rotating the key starts the cache afresh; while servers have different ones, they
  do not share.
- Clocks that differ by more than an answer's `ttl` keep it from being shared.
- One address: no Cluster or Sentinel. Managed services give one that follows a
  failover.
- An authentication hook's answers stay in each server's memory: they are sessions.
- Rate limits stay in PostgreSQL ([0024](0024-one-budget-in-the-database.md)).

## Tests

| What | Where |
|---|---|
| A second server answers from the first one's work, on Redis and on Valkey over TLS, and forgets when the first would | `test/operations/shared_cache_e2e.py` |
| Another user, role, claim, question, database, key, or metadata never gets it | `test/operations/shared_cache_e2e.py` |
| Nothing readable is stored; a swapped, altered, replaced, oversized or replayed entry is not believed | `test/operations/shared_cache_e2e.py` |
| Hung, killed and restarted under load: no error, no long wait, and used again by itself | `test/operations/shared_cache_e2e.py` |
| Full, absent, refusing the password, or with a certificate that is not its own: served without | `test/operations/shared_cache_e2e.py` |
| Tenants that share tables get their own from it | `test/cli/shared_rows_e2e.py` |
| Every changed or missing byte, another name and another key fail to open | `src/http_server/shared_cache.zig` |
| Addresses and replies are parsed strictly, within bounds | `src/http_server/redis.zig` |
