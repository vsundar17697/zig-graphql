# Standard revision 1

What this build serves, and what it does not. `pg-gql version` names the
revision. A change to what a project means, or to what is refused, is a new
revision.

One contract: no compatibility switches, no legacy routes. How to build on it is
in [applications.md](applications.md); how to move from Hasura v2, and every
stated difference, in [importing.md](importing.md). PostgreSQL 16 is the version
tested for each change; 18 and 19 passed every suite before the PostGIS merge.

## Out of scope

Not built, and not planned in this revision:

- data streams from logs or brokers
  ([subscriptions](applications.md#subscriptions), `<table>_stream` among them, are served);
- analytics and OLAP sources;
- scheduling: cron triggers and one-off scheduled events.

## Not provided

Behaviour of Hasura v2, including its Enterprise edition, that this revision
lacks. A conversion that depends on one is blocked and names it, where metadata
says so.

| Area | Absent |
|---|---|
| Caching and routing (B5) | A shared cache service such as Redis; connection templates as expressions (routes are declared, matching role, session variables, headers and operation name); mutations on anything but the primary |
| Metadata (C1) | `bulk_keep_going`, since changes are made all or none; `/v1/metadata`, `/v1/query` and `/v2/query` |
| Remote schemas (C5) | Remote relationships from a remote type; to another database; to many, over a nullable column, within this one |
| Events (C6) | `response_transform` |
| Types (A6) | PostGIS `raster`; `max` and `min` of composite columns |
| Sources (C8) | Anything but one PostgreSQL database: Citus, CockroachDB, SQL Server and other connectors are not certified |

Numbers: `numeric` answers as a string. See [importing.md](importing.md).
