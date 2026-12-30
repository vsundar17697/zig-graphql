# Deployment

## Running in production

The root `Dockerfile` builds an image with the server and `pg-gql`: no root, no
writable disk needed, `/healthz` as its health check.
[`deploy/kubernetes.yaml`](../../deploy/kubernetes.yaml) runs two of them.
`test/operations/kubernetes_e2e.py` applies it to a cluster: a rollout and an
eviction lose no request, and a database outage restarts nothing.

Before the first request:

| | |
|---|---|
| Database role | Its own, without ownership of the tables or the right to change the schema. `pg-gql migrate` uses another |
| Connection | `PG_GQL_DB_HOST`, `_PORT`, `_NAME` and `_USER` all set, `verify-full` with the authority's certificate, the password in a passfile |
| Connections | Replicas during a rollout × `PG_GQL_POOL_SIZE`, plus migrations and operators, below `max_connections` |
| Sign-in | A provider ([Authentication](../guides/authentication.md)). The admin secret is for operators, never in a client |
| TLS | Ended by the proxy in front; the server speaks plain HTTP |
| Management port | Reached by operators and Prometheus only |
| Limits | [Controls](../guides/permissions.md#api-controls) for depth, rate and size, or registered operations alone |
| Watching | Scrape `/metrics`, load [`deploy/monitoring`](../../deploy/monitoring), keep standard error: it is the audit record |
| Recovery | Backups of the database, restored once as a rehearsal. The server keeps nothing itself |

`/healthz` answers while the process is well, `/readyz` only while it can reach
a database it may serve. A server whose connections are all busy is still ready,
unless none has come back for five seconds. Restart on the first, route on the second. In
Kubernetes set `enableServiceLinks: false`: for a Service named `pg-gql` it
otherwise adds `PG_GQL_…` variables, and the server refuses names it does not
know.

## Health checks

Deployment probes can use `GET /healthz` for HTTP liveness and
`GET /readyz` for PostgreSQL readiness. Readiness returns HTTP 503 when
PostgreSQL cannot be reached; a server that is only busy stays ready. Both probes return
status only and are accessible without credentials.

## Releases, upgrades and restores

`scripts/package.sh <dir> <ssh-signing-key>` builds `pg-gql-<version>-<os>-<arch>.tar.gz`
with its checksum and signature; `scripts/verify-release.sh <dir>
<allowed-signers>` checks both before you unpack. The binaries use the host's
libpq, 14 or later, and need its C library or a later one: build on the oldest system you
run. A tag `v<version>` makes the archives, for Linux and macOS, and the image
in CI, once the unit tests pass on macOS too, and leaves the release as a draft.

| To learn | Look at |
|---|---|
| Which release runs | `pg-gql version`, `GET /revision` or `pg_gql_build_info` |
| Which commit it came from | `gh attestation verify <archive> --repo <owner>/<repository>`, with `oci://ghcr.io/<owner>/<repository>:<version>` for the image |
| What is inside | `sbom.cdx.json`, a CycloneDX list that scanners read. What is loaded from the system, libpq above all, is in `release.json`, and in an image's own list of packages |
| The licences of others' work in it | `THIRD_PARTY_NOTICES.md`, and the console's `licenses.txt`. Pass them on with a release |

In the image these files are under `/usr/share/doc/pg-gql`.

- **Upgrade and go back.** Run `pg-gql setup` with the new release: it only adds
  to `pggql_control`, so the release before it still reads the database. A
  release that changes the record's form is refused by older ones
  (`UnsupportedRecord`).
- **Stop.** SIGTERM answers the requests in progress, then exits.
- **Restore.** `pg_dump -Fc` of the database includes the migration ledger,
  receipts, events and published revision. After `pg_restore` the same release
  serves the same revision; `pg-gql migrate` applies nothing twice.

## Promoting a release

One build moves from environment to environment; only `PG_GQL_*` settings and
the database differ.

1. Where it was tested, read `contract` from `GET /revision` on the management
   listener. It covers role schemas and policies, command signatures, REST
   bindings and persisted documents, not handler bodies.
2. Make the next database with `pg-gql setup` and `pg-gql migrate`.
   `pg-gql migrations` exits 2 while one is pending.
3. Start the same binary with `PG_GQL_CONTRACT` set to that digest.

A build or database that gives another contract does not start
(`IncompatibleContract`), and metadata that would change it cannot be
activated. So an old binary, a handler with a new signature, or an altered
table stops at startup, not at a client. Idempotency receipts live in the
database, so a request replayed across the restart still commits once.

## Failover

Point the server at a name that follows the primary. Requests fail within their
deadline while it is away, and a retry with the same `Idempotency-Key` finds
what had committed.

- Replicate synchronously if no acknowledged write may be lost.
- Stop the old primary. A running process refuses to open a connection on an
  older timeline, but that does not fence it for others
  ([0030](../decisions/0030-failover-and-idle-connections.md)).
- `PG_GQL_DB_IDLE_SECONDS` returns the connections of a quiet tenant.
