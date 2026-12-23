# Security

Report a vulnerability privately with
[GitHub's form](https://github.com/vsundar17697/zig-graphql/security/advisories/new),
not in an issue. Say which version (`pg-gql version`), the settings that matter
and how to reproduce it. Leave real data and secrets out.

Only the latest release gets fixes. PostgreSQL's client library, which does the
TLS, is the host's or the image's: update that too, and rebuild the image for it.

In scope: reading or writing rows a role may not, crossing tenants, getting past
authentication, taking the server down with a request, SQL injection, and secrets
or row values in logs. Not in scope: `PG_GQL_DEV_MODE`, which permits everything
on loopback, and what an admin secret or a registered command is allowed to do.
