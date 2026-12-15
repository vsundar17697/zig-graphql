# Standard revision 1

What this build serves, and what it does not. `pg-gql version` names the
revision. A change to what a project means, or to what is refused, is a new
revision.

One contract: no compatibility switches, no legacy routes. How to build on it is
in [applications.md](applications.md); how to move from Hasura v2, and every
stated difference, in [importing.md](importing.md). PostgreSQL 16 is the version
tested.

## Out of scope

Not built, and not planned in this revision:

- subscriptions, live queries and data streams;
- analytics and OLAP sources;
- scheduling: cron triggers and one-off scheduled events.

## Not provided

Behaviour of Hasura v2, including its Enterprise edition, that this revision
lacks. A conversion that depends on one is blocked and names it, where metadata
says so.

| Area | Absent |
|---|---|
| Sign-in (B1) | A token read from a cookie or from a header other than `Authorization`; `allowed_skew`; a webhook's `Expires` header (its `max-age` is read) |
| Limits (B3) | A time limit per role (timeouts are per server); v2's `api_limits` are not imported, so declare `limits` again |
| Telemetry (B4) | OpenTelemetry metrics and logs; scrape `/metrics` and collect stderr |
| Caching and routing (B5) | A shared cache service such as Redis; connection templates over headers or operation names (routes are declared by role and session variable); mutations on anything but the primary |
| Operator access (B6) | A sign-in page in the console: it takes a bearer token obtained from your provider |
| Metadata (C1) | Per-object management calls and partial bulk changes; `/v1/metadata`, `/v1/query` and `/v2/query` |
| Migrations (C2) | Squash; conversion of v2's migration layout (rename, then `baseline`) |
| Actions (C4) | Asynchronous actions on a project with tenants |
| Remote schemas (C5) | Renamed fields below a remote's query and mutation types; remote relationships from a remote type, or from a table to a database source; `@preset` on a remote input |
| Events (C6) | Automatic cleanup (run `prune` from your scheduler); `response_transform`; a trigger name with `-` |
| Types (A6) | Composite types; extension types other than `citext`, `ltree` and `hstore`, so no PostGIS |
| Sources (C8) | Anything but one PostgreSQL database: Citus, CockroachDB, SQL Server and other connectors are not certified |

Numbers: `numeric` answers as a string. See [importing.md](importing.md).
