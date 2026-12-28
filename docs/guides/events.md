# Database events

```json
"event_triggers": [{"name": "order_changed", "table": "orders",
  "insert": {}, "update": {"columns": ["status"]}, "delete": {"payload": ["id"]}}]
```

Each listed operation records an event in `pggql_control.event`, in the
transaction that wrote the row: through this server, another program or `psql`.
A rolled back write records nothing, and neither does `TRUNCATE`.

An update fires when a listed column's value changes, or with no list when
anything in the row does. `payload` names the columns kept of the row; without
it the whole row is kept, under database column names.

The triggers are a migration. Generate it, review it and apply it like any
other, after `pg-gql setup`:

```bash
zig-out/bin/pg-gql event-triggers project/metadata.json catalog.json migrations 0002_events
zig-out/bin/pg-gql migrate tenancy.json targets.json migrations
```

When the declarations change, name the metadata they replace with
`--previous`, so that the undo script restores it. The server does not start a
project whose triggers are missing, disabled, edited or left over, and reports a
lost one as `breaking` drift while it runs.

## Delivering them

```json
{"name": "order_changed", "table": "orders", "insert": {},
 "url": "https://hooks.internal/orders", "headers": [{"name": "x-token", "value_from_env": "HOOK_TOKEN"}],
 "retries": 3, "retry_interval_seconds": 15, "timeout_seconds": 60, "manual": true}
```

With a `url`, each event is posted there with v2's body; `request_transform`
is read as for actions. Delivery is at least once, so treat one `id` as one
event ([0022](../decisions/0022-events-are-delivered-at-least-once.md)). Without a
`url`, events wait in the table for whatever else reads it.

The runtime role needs:

```sql
GRANT SELECT, INSERT, UPDATE, DELETE ON pggql_control.event TO app;
GRANT SELECT, INSERT ON pggql_control.event_invocation TO app;
```

On the management listener, with the admin secret:

| Request | Does |
| --- | --- |
| `GET /events?trigger=&status=&tenant=&limit=` | Backlog by trigger and status, and recent events |
| `GET /events/<id>` | One event and its attempts |
| `POST /events/<id>/redeliver` | Sends it again, with a fresh set of retries |
| `POST /events/invoke` `{"trigger": ..., "payload": ...}` | Sends a payload of your own, for a `manual` trigger |
| `POST /events/prune` `{"older_than_seconds": 604800}` | Removes old delivered and failed events; `"status": ["pending"]` drops a backlog |

With tenants, run `pg-gql setup` after any change of tenants or epochs: an
instance sends only the events of the tenant the database places with it, and
every call it makes names that tenant in `x-pggql-tenant`
([0023](../decisions/0023-effects-keep-their-tenant.md)).

A trigger's `retention_hours` removes its delivered and failed events once they
are that old; pending ones stay. The server looks every
`PG_GQL_EVENT_CLEANUP_SECONDS` (60). Without it, call `prune` from your
scheduler. Either way, watch
the backlog: a trigger with no `url` only grows.
