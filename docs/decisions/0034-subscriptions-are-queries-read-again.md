# 0034: Subscriptions are queries read again

Status: accepted and implemented. It reverses the exclusion of subscriptions
in the first standard, by the owner, 23 December 2026.

## Decisions

**A subscription is its query, read again every second.** It runs through the
same planner, permissions, limits and tenant routing as the query, so there is
no second place for an access rule to be wrong. The new answer is sent when it
differs from the last one. Reading the replication log instead would mean
deciding, for each changed row, whose answer it changes: the row filters again,
outside PostgreSQL.

**Subscriptions that read the same are read once.** The same means the same
document and variables, role, tenant, revision, and value of every claim that
the role's rules read. A role that can select a remote join shares with nobody
else: the service is told who asks. A thousand users who see the same rows cost one query a
second. A thousand who each see their own cost a thousand; they are not joined
into one statement, as v2 does, because each caller's claims bind its own
transaction for PostgreSQL's row security.

**A connection holds no thread.** It waits where idle HTTP connections do and
takes a worker only when bytes arrive or something is due. Two threads read the
subscriptions, so they use at most two database connections at a time and
cannot starve requests.

**Nothing piles up for a slow client.** One that has not taken its last answer
is not sent another. When it has, it gets the newest. An answer is the whole
state, so none that was skipped is missed.

**Who a caller is gets proved again.** Every 22 seconds or so the credentials
it connected with go through sign-in again: the token's expiry, the membership,
the auth hook. No proof is relied on for more than 30 seconds, and none past
its token's expiry. A caller refused is disconnected; one whose role or claims
changed is told to connect again.

**A changed revision takes effect at the next read.** A subscription the new one
does not allow ends with an error.

**One protocol:** `graphql-transport-ws`, which `graphql-ws`, Apollo and urql
speak. The older `graphql-ws` subprotocol of `subscriptions-transport-ws` has
been unmaintained for years and is refused.

## Limits

- An update arrives up to an interval late, and a change undone within one is not
  seen. This is state, not a log of events.
- A subscription selects one root field. Actions and remote schemas have none.
- `<table>_stream` is [decision 0036](0036-streams-follow-a-cursor.md).
- Two threads bound the reads. When they cannot keep up, updates come later
  instead of the database being asked for more.
