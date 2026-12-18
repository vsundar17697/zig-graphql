# 0018: Actions are declared HTTP operations

Status: accepted for G5.01. All six steps implemented.

## Context

A v2 Action is a typed query or mutation field answered by an application's HTTP
handler, synchronously or through a stored result. A converted client must call
it unchanged: same field, argument and output types, roles, handler payload and
error shape. Application commands are compiled into the server, so they cannot
carry a project's existing handlers.

## Decision

Metadata declares `action_types` and `actions`. Activation compiles them into
the admin schema and into the schema of each listed role, or refuses the project.

**Types.** Input objects, output objects, enums and custom scalars. A name that
is already a table's, a command's or a built-in type's is refused.

**Calls.** The handler gets v2's payload: `action.name`, `input`,
`session_variables` and `request_query`. The URL, headers, forwarded client
headers, timeout and environment values follow the input validation webhook
rules (`https`, or loopback). Redirects are not followed.

**Answers.** A 2xx body is checked against the output type: a missing non-null
field or a wrong type is an error, and undeclared fields are dropped. A 4xx body
`{message, extensions}` is passed to the caller. Anything else is one opaque
error, logged with the trace ID.

**Transactions.** An operation that runs an action holds only actions and
`__typename`. A handler cannot join the request's database transaction, so a
document mixing the two is refused rather than half applied.

**Asynchronous.** The mutation stores the call and returns its ID. A worker
delivers it, sending the ID as `Idempotency-Key`. The field of the same name in
`query_root` returns `id`, `created_at`, `output` and `errors` to the same
role and session variables that asked, and to the operator; others see no row.
v2 does not restrict this. A delivery whose outcome is unknown after a restart
is recorded as an error and not sent again, unless the action declares
`idempotent`. Calls are kept in the application's database, so any instance
delivers them. Tenant deployments refuse asynchronous actions until G5.06
carries the tenant through delivery.

**Transforms.** A request or response template is JSON with `{{$path}}`
substitutions over the payload, the session variables and `$base_url`. The
importer converts templates of that form and blocks conditionals, loops and
functions. A template URL keeps the declared host: it starts with `$base_url`,
and substitutions are percent-encoded, where v2 puts them in as they are. v2
drops a query written in a URL template, so the importer does too and a native
declaration may not have one.

**OpenAPI.** A command writes declarations to be reviewed and committed, rather
than the server reading a document at start: the contract an application serves
then changes only when its metadata does, and no role or credential is inferred.

**Output relationships.** The handler's rows are read as rows of the joined
table through the path a mutation's `returning` takes, so one planner applies
permissions to both. Only the type an action answers may have them, as in v2.

## Order of work

1. Types, permissions and synchronous calls.
2. Import from v2, compared with v2 against one handler.
3. Asynchronous delivery, ownership and restart.
4. Transforms.
5. Relationships from an output type to a table.
6. Actions from an OpenAPI document.

G5.01 is not Verified until all six pass.

## Consequences

A project whose clients mix an action and a table in one document has to split
it. Kriti beyond substitution must move into the handler. Both block the
conversion by path, so neither is found after the switch.
