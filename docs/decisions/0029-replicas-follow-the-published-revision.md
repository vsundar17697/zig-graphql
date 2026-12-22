# 0029: Replicas follow the published revision

Status: accepted and implemented for G6.07.

## Context

Each replica was activated on its own, so one that was missed kept serving
access that had been taken back. C7 asks for metadata synchronization.

## Decisions

**With `PG_GQL_SYNC_SECONDS`, the database says what is served.** An activation
is written to `pggql_control.published` with the next sequence, and only if the
replica had taken up the one before. The metadata file becomes its copy.

**Replicas poll.** There is no notification to lose; one that was away finds the
latest on its next look, and a starting one takes it before it listens.

**A replica that cannot serve what was published leaves service**: `/readyz`
answers 503 and it keeps what it had. A starting one does not start.

## Limits

Revocation reaches the others within the interval plus the requests already
running. A removed database leaves replicas serving what they have, with nothing
to read. The role needs `SELECT, INSERT, UPDATE ON pggql_control.published`.
Each tenant database holds its own publication.
