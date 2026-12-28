# Remote schemas and federation

## Remote schemas

`remote_schemas` puts another GraphQL service's root fields beside the tables:

```json
{"remote_schemas": [{
  "name": "pets",
  "url": "https://pets.internal/graphql",
  "sdl": "type Query { pet(id: ID!): Pet } type Pet { name: String }",
  "headers": [{"name": "x-api-key", "value_from_env": "PETS_KEY"}],
  "timeout_seconds": 10,
  "root_fields": {"prefix": "pets_"},
  "type_names": {"prefix": "Pets", "mapping": {"Pet": "Animal"}}
}]}
```

`sdl` is the service's schema as committed, and is what clients see. Write it,
and later check the live service against it, with

```sh
pg-gql remote-schema metadata.json pets --out pets.graphql
```

which exits 2 and lists what differs. Only what changed in `sdl` is published.

A root field or type name already published, by a table, a command, an action or
an earlier service, stops compilation; `root_fields` and `type_names` rename
with a `prefix`, `suffix` or `mapping`; `mutation_fields` renames mutations
unlike queries. `field_names` renames the fields of the service's other object
and interface types, by the type's own name
(`{"Pet": {"mapping": {"name": "called"}}}`); a type must name an interface's
fields as the interface does. Permissions and relationships still use the
service's own names. A `namespace` puts a service's root fields under one field of
that name, as v2's `root_fields_namespace` does. Scalars of one name are one
scalar, and two services, or a table and a service's enum or input type, may
declare the same type alike.

The fields an operation takes from one service go to it as one document, their
argument values as variables. Its errors come back with their paths, beside what
the database answered; no answer, a late one, a redirect or a status other than
2xx fails that service's fields only, with code `remote-schema-error`. A mutation
may select the fields of one service and nothing else. `https` or loopback only;
a service gets the declared headers, the session variables, and the caller's own
headers only with `forward_client_headers`, without any `x-hasura-*` one: what
is not in the session is not said for it. Each selection of a namespace is a
document of its own.

The operator has all of a service. A role has what `roles` gives it, as part of
`sdl` in the service's own names, and nothing without an entry; an inherited role
needs its own, which [the importer](../importing.md) writes as v2 would give it.

```json
"roles": [{"role": "user", "sdl":
  "type Query { pet(id: ID!, owner: ID @preset(value: \"x-hasura-user-id\")): Pet } type Pet { name: String }"}]
```

`@preset(value: ...)` takes an argument out of the role's schema and fills it:
a session variable where the string starts `x-hasura-`, unless `static: true`,
and otherwise the value as written. A request without the variable is refused.
A permission may only leave things out, and not a required argument or input
field. An interface's field and its implementers' must be preset alike, since
either way of selecting it must fill the same values.

A preset on an input object's field works as v2's does. The field leaves the
role's schema and is put into every object of that type the call sends, at any
depth; an argument the caller leaves out stays out. Where every field of a type
is preset, arguments of that type leave the schema too and are always sent. A
list of such a type is refused.

A service's own subscriptions are not published.

### A service's field on a table

```json
"remote_relationships": [{"source": "todo", "name": "owner", "remote_schema": "people",
  "field": {"user_by_pk": {"arguments": {"id": "$owner_id"}}}}]
```

`todo { owner { name } }` then answers the service's field for each row. `field`
is the path of the service's fields, in its own names, as v2's `remote_field`;
`"$column"` is that column of the row. Arguments the declaration does not bind
stay the caller's, and input objects it binds in part are merged.

The service gets one document with each distinct key once, after the rows are
read and with no database connection held. A row with a null key is not asked
about. `max_keys`, 1000 unless set, limits the distinct keys of one field; past
it the field is an error and nothing is sent.

A role needs no grant on a bound column: the value goes to the service and not
to the caller, and row filters still choose the rows. It does need the service's
field, with every bound argument, in its `sdl`; a preset on a bound argument
removes the join for that role.

The joined field is always nullable. When the service fails, only that field is
lost, with an error at the row's path. After a mutation the error says the write
was committed and carries `extensions.committed`; a REST endpoint answers
`committed_remote_schema_error`. Do not retry such a write.

Not yet: joins from a service's type, and joins beneath an action.

## Apollo Federation

`entities` makes pg-gql a subgraph. Each listed table needs a primary key:

```json
{"entities": ["author", "line"]}
```

`_service { sdl }` answers the caller's own schema with `@key` on each entity,
and is refused where introspection is disabled. `_entities(representations:)`
reads each named row as `<table>_by_pk` would for the caller, so a row it may
not see is `null`. A role has an entity only where it can read every column of
the key. Representations count against a role's node limit as aliases would.
Compose from the schema of a role that may read what the graph is to offer.
