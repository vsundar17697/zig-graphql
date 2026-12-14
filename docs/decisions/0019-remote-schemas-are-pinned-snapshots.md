# 0019: Remote schemas are pinned snapshots

Status: accepted and implemented. Covers G5.02. Remote joins are G5.03.

## Context

v2 introspects each remote GraphQL service when it loads metadata, so what
clients see changes when the service does. A v2 export holds the URL, headers
and role permissions, not the schema. pg-gql publishes a contract that changes
only when metadata does (ADR 0018), and has no interfaces or unions, which
remote services and Apollo Federation both use.

## Decisions

**The schema is committed.** A `remote_schemas` entry holds the service's SDL
beside its URL, headers, timeout and customization. A command writes the SDL
from the service, and reports where the live service differs from the
committed one. The server does not introspect at start, so a service that is
away stops its own fields and nothing else.

**Composition refuses collisions.** A root field or type name a table, command,
action or other remote already has fails compilation. A namespace or prefix
resolves it, as v2's customization does.

**A role sees only what its SDL declares.** The role's SDL is a subset of the
committed one; `@preset` fixes an argument from a literal or a session
variable, and the argument leaves the role's schema. A role without an entry
has no remote field. The operator has all of them.

**One request per service per operation.** The fields of one remote go in one
document, with fragments expanded and variables written in. Its errors are
returned with their paths, beside what local fields answered. A mutation with
local and remote fields, or fields of two services, is refused: nothing makes
them one transaction.

**Destinations are declared.** HTTPS or loopback, no redirects, header values
from the metadata or the environment under the same rules as an action's, and
client headers only where declared.

**Federation is a subgraph.** A table with a primary key may be declared an
entity, which adds `_service` and `_entities`. `_entities` reads under the
caller's permissions like any other query.

**As v2, in what reaches the service.** It is sent the session variables as
headers. A role's preset values go in the document's variables. Unlike v2, a
caller's own `x-hasura-*` header is never forwarded: for a signed session it
would read as a claim nobody signed.

Differences from v2, none visible in an answer or a permission: fields of one
service go in one request where v2 sends one each; `__typename` of a namespace
is not asked of the service; `x-forwarded-host`, `x-forwarded-user-agent` and
`x-request-id` are not added to forwarded headers; an inherited role whose
parents' permissions differ only in how they are written has none of the
service, where v2 compares what they mean.

A representation is one by-key read, so it is bounded as an alias is: it counts
against a node limit, and equal keys are read once. Unlike v2, a role that cannot
read a key has no entity: v2 reads by it, telling which keys exist. v2 also
refuses a representation whose type no fragment names; here it answers what was
selected.

## Order of work

1. Interfaces and unions in the type system, introspection and validation; an
   SDL reader and writer.
2. Declarations, the snapshot and drift command, composition and collisions.
3. Forwarding: one document per service, timeouts, headers, errors.
4. Role SDL and presets.
5. Import from v2 with its SDL files, compared with v2 against one service,
   with namespaces shaped as v2 names them.
6. Federation subgraph.

G5.02 is Verified when all six pass.

## Consequences

Descriptions and deprecations in a remote schema are not passed on.

A service that changes its schema needs its snapshot written again and the
change reviewed. An import from v2 needs each service reachable once to write
its SDL.
