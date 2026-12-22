# API contracts

**Proposed.** REST and GraphQL are peers. Publish each operation through either, both or neither. A REST-only app can omit the GraphQL listener. Use one operation registry, one authorization decision per action and one transaction owner.

## Public surfaces

| Surface | Entry point | Contract |
|---|---|---|
| REST · G3 | /api/v1/reservations | Typed reads and commands, resource JSON, HTTP errors, scoped OpenAPI 3.1.1. Explicit routes only. |
| GraphQL · G3 | /v1/graphql | One role schema. POST for operations, GET for safe reads. Shared global IDs and cursor pages. |
| Tooling · G2–G3 | Scoped CLI and console | Export schema, operations and OpenAPI from the same revision. |

## One operation, two bindings

| Step | REST | GraphQL |
|---|---|---|
| Declare | POST /api/v1/reservations | mutation { reserveSeat(seatId: "S7") { globalId } } |
| Bind | Body {"seatId":"S7"} and Idempotency-Key header | Same typed argument and request key for this single command |
| Authorize | Derive tenant and owner from the verified session | Same command grant, row checks and return-field grants |
| Commit | Lock or conditionally claim S7. Store reservation, replay receipt and intent in one transaction. | Same handler and effects. One winner across both transports. |
| Return | 201 Created, Location /api/v1/reservations/R4, body {"globalId":"R4"} | {"data":{"reserveSeat":{"globalId":"R4"}}} |
| Compete | A different key for the taken seat gets 409 with code seat_taken. | Same domain code in errors[].extensions. No second intent. |

Illustrative IDs. Bind to a stable operation ID, typed inputs, result projection, effects and required grant. No loopback HTTP, GraphQL string construction or implicit CRUD publication. A saved GraphQL document still needs the compiler. REST may bind straight to a typed handler.

## HTTP rules

| Concern | Required behavior | Acceptance probe |
|---|---|---|
| Methods | GET reads. HEAD returns equivalent headers without a body. OPTIONS describes allowed methods. POST creates or executes a command. PUT replaces, PATCH applies a declared patch format, DELETE removes. | Register only supported verbs. Reject unsafe reads. Test repeat PUT and DELETE effects, 405 with Allow, scoped CORS preflight. |
| Input | One source per parameter. Decode path once. Allowlist filter and sort fields. Bound body, page, nesting, query cost and deadline. Distinguish omission from null. | Reject duplicates, unknown fields, encoded separators and malformed JSON. Test 400, 406, 413, 415 and 422. No lease for invalid plans. |
| Results | 200 with representation, 201 with Location for creation, 204 without body. Return 202 only for durable async acceptance with a status URL. | Round-trip through a generated client. Preserve large numbers and timestamps. Never serialize a GraphQL envelope on a native route. |
| Problems | application/problem+json with stable type URI, title, status, code and opaque request ID. Only safe field errors. | 401 with challenge, 403 for forbidden actions, 404 for hidden or missing rows, 409 for conflicts. No SQL or secrets. Test 429 and transient 503 with Retry-After where known. |
| Caching | Default no-store. Private reads with deterministic validators revalidate with private, no-cache and a representation-specific ETag. Vary on negotiated headers. Reauthorize before 304. | If-None-Match returns 304 without a body only for a current visible match. Change role, tenant, projection or content coding. Never reuse another viewer’s result. |
| Concurrent edits | For updates and deletes require a strong If-Match validator. Check version atomically with the write. | Missing precondition gives 428. Stale validator gives 412. Two writers using the same version yield one change. |
| Retries | For effectful POST require Idempotency-Key. Scope by tenant, principal and stable command ID. Fingerprint typed input and contract version. Commit a unique receipt with the effect. | Concurrent duplicate waits within deadline or gets a retryable conflict. Reauthorize before replay. Changed input or incompatible contract gives 409. Resolve unknown commit by receipt. Never blindly retry. |
| Evolution | Generate role-scoped OpenAPI 3.1.1, stable operation IDs, security, parameters, schemas, errors and examples from the registry. Pin document digest with the revision. | CLI and console produce identical specs. Diff by role. Breaking changes require a versioned route and migration window. Verify rollback and no private fields. |
| Operations | Apply shared quotas, tracing, audit and cancellation. Tag by route template, operation ID and outcome. | Flood one route. Other tenants progress. Reject raw paths, tokens, request bodies and idempotency keys in telemetry. |

Publish the receipt retention window. Within it replay the committed outcome under current grants. After expiry require domain uniqueness or reconciliation for non-repeatable effects. A receipt covers one command. A multi-root mutation needs a separate transaction-wide contract.

Use [HTTP semantics](https://www.rfc-editor.org/rfc/rfc9110.html), [caching](https://www.rfc-editor.org/rfc/rfc9111.html), [additional status codes](https://www.rfc-editor.org/rfc/rfc6585.html), [Problem Details](https://www.rfc-editor.org/rfc/rfc9457.html) and [OpenAPI 3.1.1](https://spec.openapis.org/oas/v3.1.1.html). Route prefixes, replay rules and version policy are project choices.

## One-time REST migration

| Stage | Rule | Failure test |
|---|---|---|
| Import · G2 | Resolve each saved operation, path, method and variable. Emit a typed binding and client patch under /api/v1. | Missing collection, ambiguous precedence, unsafe GET or unresolved source. Block cutover. |
| Replay · G4 | Compare migrated requests with source fixtures. Verify permissions, rows and writes. Assert the new status codes and error format separately. | Missing or repeated values, empty flags, nullable inputs, partial errors, old clients. |
| Document · G4 | Regenerate clients using the scoped OpenAPI 3.1.1 export. Retire /api/rest and /api/swagger/json. | Verify old URLs absent. Test generated clients and redacted role docs without source metadata. |

Follow the [v2 REST reference](https://hasura.io/docs/2.0/api-reference/restified/) and [pinned dispatcher](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/Server/Rest.hs). Record the reference response for ambiguous routes even when activation is blocked. Report incompatible projects explicitly.

## Identity and pagination

| Primitive | Contract | Boundary test |
|---|---|---|
| Global ID | Stable opaque ID over durable source ID, type ID, tenant namespace where needed and typed key tuple. Version the codec. Preserve aliases across renames. Recheck visibility on every lookup. | Same object, same ID across APIs. Test composite keys, type confusion, old codecs, deleted and hidden rows. Disable lookup without stable identity. IDs confer no access. |
| Cursor | Keyset page over an explicit total order with null placement and unique tie-breaker. Authenticate the position and bind to scope, filter, sort and ordering version. Bound size and lifetime. | Test tampering, replay across tenants, expiry, rotation and changed ordering. No repeats or gaps on a fixed dataset. Concurrent changes do not imply a snapshot. |
| Page | Accept first with optional after, or last with optional before. Return items, nextCursor and previousCursor. Reverse the scan for backward pages, preserve display order. | Reject mixed directions, invalid size or non-unique order. Test ties, nulls, deleted boundary, empty and final pages. |
| Relay migration | Replace Node lookups and connections in client code. Clear old cache entries. Start new pages using native cursors. | Refetch and page both ways. Reject old IDs and cursors. Neither Relay route is registered. |

**Migration gate.** Inventory URLs, saved operations and captured requests. Block cutover until dependent clients use the new contract. No runtime Relay switch or legacy alias.

Sources include the [Hasura Relay schema](https://hasura.io/docs/2.0/schema/postgres/relay-schema/), [Relay server conventions](https://relay.dev/docs/guides/graphql-server-specification/) and [v2 routes](https://github.com/hasura/graphql-engine/blob/v2.50.3/server/src-lib/Hasura/Server/App.hs).
