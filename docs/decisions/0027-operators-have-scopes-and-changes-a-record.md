# 0027: Operators have scopes, and every change has a record

Status: accepted and implemented for G6.05.

## Context

B6 asks for SSO or a directory bridge, separated administrative roles, service
credentials that are not the admin secret, and an auditable record of changes.
The admin secret was the only way in.

## Decisions

**Four scopes, none including another:** `metrics` scrapes, `read` looks,
`operate` handles events, `deploy` activates revisions. Raw connector routes and
application data stay with the admin secret.

**People sign in with the operator's identity provider**: a bearer token it
signed for `PG_GQL_OPERATOR_JWT_AUDIENCE`, naming scopes as `pggql:read` and
the like in `scope`. A directory is bridged by the provider mapping its groups to
those scopes, or, where it cannot sign scopes, by `PG_GQL_OPERATOR_GROUP_SCOPES`
(`group=scope,...`) over the claim `PG_GQL_OPERATOR_GROUPS_CLAIM`. The audit names
a person by `sub`, or `PG_GQL_OPERATOR_NAME_CLAIM` (Dex's `sub` is an opaque
encoding of the directory entry). Keys come from `PG_GQL_OPERATOR_JWKS_URL`, cached as the
application's are.

**Services have their own tokens** in `PG_GQL_OPERATORS_PATH`: a name, the
token's SHA-256, scopes and an expiry. The file is read for each request, so
removing one is at once.

**A change is recorded before it is made**, in `pggql_control.admin_audit` with
who made it, and marked with how it ended. Where it cannot be recorded it is not
made. `GET /audit` lists the latest.

## Limits

A person's access ends when their token does: keep tokens short. A record with
no status is one whose outcome was not recorded. Retention and export of the
table are the database operator's. The server's role needs
`SELECT, INSERT, UPDATE ON pggql_control.admin_audit`, and a role that may write
the table may alter the record: ship it elsewhere where that matters. SAML and
directory sync are the provider's job.
