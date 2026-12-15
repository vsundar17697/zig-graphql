# 0032: Declared names and public roles in a tenant

Status: accepted and implemented for G3.07.

## Context

UW Flow's `review.user` is a manual relationship to a view that exposes only
who wrote a review, and the app queries it by that name. A foreign key on the
same column derives a `user` relationship too, so the engine refused the
project. UW Flow also reads public data with no sign-in, which a project with
tenants refused outright.

## Decisions

**A declaration holds its name.** A relationship the metadata declares keeps its
name on its collection; the foreign key that would have taken it is published
under its qualified name (`user_by_user_id`), as when a column holds the short
name. The importer declares a relationship only when it differs from the key's
derived one, and says so in its report. A name nobody declared never changes
([0012](0012-permanent-relationship-naming.md)).

**A tenanted server serves its configured unauthenticated role.** With
`PG_GQL_UNAUTHORIZED_ROLE` set, a caller with no credentials is that role in the
tenant this process holds, at the epoch it was placed, with the tenant claim set
by the server. A role header, a user header, the admin secret or a bad token
still end in 401 or 403, and without the setting nothing changes.

## Limits

An unauthenticated caller never has a member, so the directory is not asked and
its answer is not relied on for 30 seconds, as the local directory's is.
Identity-dependent policies see no user claim and match nothing.
