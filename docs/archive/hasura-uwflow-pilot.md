# UW Flow compatibility pilot

> **Archived.** This describes the project as it was. See [what replaced it](README.md).

UW Flow is a University of Waterloo course discovery and review application. This pilot used upstream commit `fa9f11d1ea3a1af49f2902e188dd76f3fbaee0ce`, PostgreSQL 16, Hasura v2.50.3, and Zig GraphQL at `31d39f6`. Data was synthetic and the database was isolated. [Pinned upstream repository](https://github.com/UWFlow/uwflow/tree/fa9f11d1ea3a1af49f2902e188dd76f3fbaee0ce)

| Check | Observed result |
| --- | --- |
| Clean install | All 14 upstream SQL migrations applied in order. Hasura accepted the upstream source metadata, including tracked functions, custom relationships, role permissions, and tracked objects across schemas. |
| Course detail | The original Apollo query with its five fragments succeeded under the anonymous role. The current course code and former code both resolved to the same course through different root paths. |
| Search | The original Explore query invoked tracked PostgreSQL functions and used the upstream search result fragments. The expected course appeared in the result. |
| Review upsert | The original mutation ran twice under the user role. Both responses returned the same review ID and the second changed its rating. The fixture included a course enrollment record required by the database trigger. |
| Populated migration | The final upstream professor-merge migration rolled down and up on a populated database. The review row survived, Hasura reported consistent metadata after reload, and the original course and review operations passed again. |
| Zig startup | The process failed with `UnknownPgType` before opening the HTTP listener. Catalog inspection found arrays, `tsvector`, and the `join_source` enum in scanned public objects. The exception reports neither the column nor the type. |

This run verified Hasura's data API and Zig startup against the unchanged schema. It did not run the original React UI, sign-in, background workers, or Constellation. Hasura role tests used local session headers with the admin secret. Zig API replay could not start.

The immediate blocker is catalog discovery over a real database. Tracked metadata should define which objects and columns are exposed. Unsupported types on a tracked field should identify the exact relation, column, and type during validation. For this app, passing startup would still leave requirements around custom relationships, multi-schema metadata, tracked functions, role-scoped access, and Hasura-shaped upserts. The startup failure should not be addressed by changing UW Flow's migrations or dropping its search objects.

## Follow-up verification with explicit tracking

With `PG_GQL_TRACKED_TABLES=course,course_alias,review`, Zig starts and
advertises those three collections against the unchanged UW Flow database.
An adapted GraphQL query resolved the former course code through the
foreign-key relationship and returned the expected review count. Explicitly
tracking `course_search_index` still rejects its unsupported columns and
reports their qualified names and PostgreSQL types, including
`public.course_search_index.document` of type `tsvector`. The full UW Flow
query with its metadata-defined relationships and search functions remains
outside the supported Zig surface.

## Follow-up verification with file-backed relationships

A v1 Zig metadata file tracked `course`, `course_alias`, and `review` and
declared UW Flow's `course.aliases` field with the catalog column mapping.
On the same PostgreSQL data, a reduced course lookup using both root paths
returned identical GraphQL data from Hasura and Zig for `cs135` and
`old135`. A candidate file with a missing relationship target stopped Zig
before startup. The reduced lookup used a Hasura anonymous session and
unrestricted access on Zig, so the matched data covers relationship
semantics. Role enforcement and the full course document remain separate
checks.

## Follow-up verification for review upsert

Replayed the original Apollo `upsertLikedReview` document over Zig HTTP
against the same UW Flow migrations. With one temporary student and a
course-taken record, the first call inserted the review and the second
updated the same review ID. A database query confirmed one row for that
course and student. The temporary rows were removed afterward.

The Zig schema derives `on_conflict` constraint enums from PostgreSQL's
valid, non-deferrable primary and unique constraints. Empty
`update_columns` ignores a conflicting row. The verification ran using
unrestricted Zig access. Conditional conflict filters, role-specific
upsert checks, and full scalar schema parity remain separate work.

## Conditional upsert across three engines

A local Constellation 0.8.2 instance read the pilot's Hasura catalog
metadata and connected to the same PostgreSQL database. I ran the same
conditional review mutation against Hasura, Constellation, and Zig with a
temporary student. For each engine, a new review was inserted despite the
conflict filter, a false filter affected zero rows and returned an empty
array, and a true filter updated the original review ID. A direct database
read confirmed the final row and value each time.

Zig binds `on_conflict.where` to the stored row and supports scalar
comparisons and boolean composition. The integration suite also rejects
an omitted comparison value. Hasura and Constellation ran under the app's
user role. Zig ran with its unrestricted execution context, so this result
establishes conditional mutation semantics only.

## Signed user upsert

The unchanged `upsertLikedReview` operation ran under restricted user
access on Hasura, Constellation, and Zig. Zig used a signed bearer session
and a metadata grant allowing the explicit owner only when it matched
the session. On all three engines, the second request updated the review
created by the first request, and PostgreSQL confirmed one row. The Zig
role exposed only the granted conflict update column. A separate
PostgreSQL integration test confirmed a unique-key conflict with another
owner affects zero rows and returns no row.

## Scoped relationship reads

Hasura, Constellation, and Zig returned the same UW Flow course for a
query that filtered on the former course code through `aliases` and
selected the course again through the reverse object relationship.
Zig used a signed session and a grant for both directions. The role
schema exposed the object relationship as nullable and excluded reviews.
PostgreSQL tests also verified target-row scope for nested selections and
existence checks, zero row limits, and correct same-table correlation.
