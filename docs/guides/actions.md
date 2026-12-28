# Actions

An action is a typed query or mutation field that your HTTP handler answers:

```json
"action_types": [
  {"name": "OrderInput", "kind": "input", "fields": [{"name": "sku", "type": "String!"}]},
  {"name": "OrderResult", "kind": "object", "fields": [{"name": "id", "type": "Int!"}]}
],
"actions": [{
  "name": "place_order", "operation": "mutation",
  "arguments": [{"name": "order", "type": "OrderInput!"}], "output": "OrderResult",
  "url": "https://orders.internal/place", "roles": ["user"]
}]
```

`action_types` kinds are `input`, `object`, `enum` (with `values`) and `scalar`.
A `url` must be HTTPS or loopback. `headers`, `forward_client_headers` and
`value_from_env` work as for input validation. `timeout_seconds` defaults to 30,
at most 300, and never outlasts the request.

Only the operator and the listed roles see the field. An inherited role may call
what any parent may.

The handler receives v2's body: `action.name`, `input`, `session_variables` and
`request_query`. A 2xx answer must be JSON of the declared type. Undeclared
fields are dropped; a missing non-null field, or a value of the wrong type or
outside its enum, fails the request. v2 passes some wrong scalar and enum values
on to the client. A 4xx answer `{"message": …, "extensions": …}` reaches the
caller. Anything else is one opaque error, logged with the trace ID.

The handler runs outside any database transaction, so an operation that selects
an action can select only actions and `__typename`. Actions run in order and the
first failure ends the request; earlier calls are not undone. There is no
`Idempotency-Key` receipt, so a request with the header is refused.

A saved endpoint under `/api/v1/` may call an action. A handler's refusal is a
400 problem with code `action_refused`, its message as `detail` and its
`extensions`; any other failure is a 500 `action_failed`.

`pg-gql import` and `convert` read v2's actions and custom types. Stored results
in `hdb_catalog.hdb_action_log` are not copied. A
role that only calls actions is kept, with no table. These stop the conversion:
a transform beyond substitution, a relationship on a type nested in another, an
environment template as the handler URL, a custom list of ignored headers, and
actions across tenants.

## Asynchronous actions

`"kind": "asynchronous"` on a mutation action makes the mutation answer a `uuid`
at once. A query field of the same name takes that `id` and answers `id`,
`created_at`, `output` and `errors`; the last two are null until the handler has
answered. `errors` is `{code, error, path}`, as v2 stores it.

Only the role and session variables that made a call can read it, and the
operator. v2 lets any permitted caller read any ID.

Calls are kept in `pggql_control.action_call`. Run `pg-gql setup` again on an
existing database, and grant the server's role
`SELECT, INSERT, UPDATE ON pggql_control.action_call`, or it does not start.
What is sent to the handler, including forwarded client headers, is stored until
the call ends and then erased. Results are kept until you delete them.

With tenants, a call carries its schema and tenant: only that tenant's instance
sends or reads it, and only while setup places the tenant there at the
instance's epoch. A disabled tenant's calls wait, and removing a tenant ends its
unsent ones. Row security keeps a tenant's role to its own schema's calls.

Any instance delivers, eight calls at a time, with the call's ID as
`Idempotency-Key`. A call that fails or times out is not retried. A stop waits
ten seconds for calls in flight. If an instance dies while sending, or a stop
outlasts that wait, the call ends with `delivery outcome unknown` once its
lease lapses (`timeout_seconds` plus ten). Set `"idempotent": true` on an action
whose handler acts once per `Idempotency-Key`, and it is sent again instead.

## Transforms

`request_transform` changes the HTTP call and `response_transform` the answer.
They are v2's transforms, as far as substitution goes:

```json
"request_transform": {
  "method": "PUT",
  "url": "{{$base_url}}/orders/{{$body.input.id}}",
  "query_params": {"by": "{{$session_variables['x-hasura-user-id']}}"},
  "add_headers": {"x-order": "{{$body.input.id}}"},
  "remove_headers": ["content-type"],
  "body": "{\"order\": {{$body.input}}}"
},
"response_transform": "{\"id\": {{$body.data.id}}}"
```

`?.` reads a step that may be absent as null. A template reads `$body`, which is the payload above, `$session_variables` and
`$base_url`, the action's `url`. A lone `{{…}}` is its JSON value; inside a
string, a string is put in as it is and anything else as JSON. A path the data
does not have, and no `?.` marks, fails the call. Conditionals, loops and
functions are not read, and `form` (fields) or `remove_body` may stand in place of `body`. GET and
DELETE need `remove_body`.

A `url` starts with `{{$base_url}}` followed by a path, and each value put into
it is percent-encoded, so an argument cannot change the host or the path's
shape; an empty value, or one that would make a `.` or `..` segment, fails the
call. It holds no query: declared `query_params` are the whole query, and
without them the action URL's own stays. A parameter that is one null
substitution is left out. An added header whose value has a line break fails the
call. As in v2, `response_transform` also rewrites a refusal, so a template that
fits only the answer hides the handler's message.

## Relationships from an answer

An `object` type that an action answers itself, alone or in lists, may lead to
tables:

```json
{"name": "Placed", "kind": "object",
 "fields": [{"name": "buyer_id", "type": "Int"}],
 "relationships": [{"name": "buyer", "kind": "object", "target": "person",
                    "columns": [{"source": "buyer_id", "target": "id"}]}]}
```

`source` is a field of the type and `target` a column of the collection, which
is a table or view. An
`array` relationship takes the arguments a table's does, and has
`<name>_aggregate` where the role may aggregate. A role has the field only where
it may read the table, and its row filter and limit apply to each answer. It
need not be able to read the joining column, nor select the field that holds the
key. A null or absent key gives `null`, or an empty list; v2 answers `null` for
the list, against its own type. Each selected relationship field is one query
after the handler answers, outside the action's call.

## From an OpenAPI document

```sh
pg-gql openapi-actions service.yaml https://service.internal/v1 actions.json
```

writes `action_types` and `actions` for the operations of an OpenAPI 3 document,
JSON or YAML, or for those in `--operations a,b`. Merge the two lists into the
metadata. No role is granted and no credential written: add `roles`, and
`headers` with `value_from_env` where the service asks for one.

A `GET` is a query and everything else a mutation, named for its
`operationId`. Path, query and required header parameters become arguments, a
JSON request body the argument `body`, and the JSON of the first 200, 201, 202
or 2XX response the output. `int64` is the scalar `Int64`, and a schema GraphQL
cannot say (a union, a map) the scalar `JSON`. The answer is checked against the
types, so a required property the service leaves out fails the call.

The report lists what was left out: operations with no JSON response or a
required body that is not JSON, cookie parameters, optional headers, list
parameters, and properties that are not GraphQL names. The command exits 2 when
an operation it was asked for made no action. References outside the document
are not followed.
