# 0028: One replacement of the metadata, and native control calls

Status: accepted and implemented for G6.06.

## Context

C1–C3 ask for v2's metadata operations, bulk modes, reload, inconsistency
reports, schema and query tooling, and explain.

## Decisions

**The metadata is one document, replaced whole.** `POST /revision` is the atomic
bulk mode; there is no partial one (`bulk_keep_going`, per-object tracking
calls). One bad entry leaves what was served. A writer names the revision it
replaces.

**Reload is a replacement that names no document**: the active one is compiled
against the database as it is now, under the same breaking-change check.

**Inconsistencies are never served.** `GET /inconsistencies` says whether the
active metadata would still compile, with the error and the tables and columns
it names that are gone.

**Explain compiles and asks Postgres to plan**; it does not run. It is the
administrator's: the statement shows the role's rules.

**v2 management paths answer 404 with what does the same here.** They are not
emulated.

## Limits

Explain covers query roots, not mutations or commands. A report of the database
reads the whole catalog, as drift does. Missing functions and changed column
types are reported by the error alone.
