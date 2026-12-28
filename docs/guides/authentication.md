# Authentication

`PG_GQL_ADMIN_SECRET` is the operator's credential. To rotate it, set
`PG_GQL_ADMIN_SECRETS` to the new and old values (comma separated, at most
four), move callers over, then drop the old one.

Other callers are identified in one of two ways. Both need an admin secret.

**Tokens.** `PG_GQL_JWT_ISSUER` and `PG_GQL_JWT_AUDIENCE` are enough for a
provider with OpenID Connect discovery: its keys are found from the issuer, which
must be written exactly as the provider writes it, final `/` included. For any
other, add one of `PG_GQL_JWT_JWKS_URL`, `PG_GQL_JWT_JWKS_FILE` or
`PG_GQL_JWT_HS256_KEY`. [Settings by provider](../../examples/auth/README.md) has a
local Keycloak to try. A JWK set accepts RS256, RS384, RS512, PS256, PS384,
PS512, ES256, ES384 and EdDSA (Ed25519). It is read at startup, which fails
without it, and again every `PG_GQL_JWT_JWKS_REFRESH_SECONDS` (60). When it
cannot be read the last keys stay, for at most an hour. A token that names a key
the set lacks is refused and asks for a refresh, at most one every five seconds.

`PG_GQL_JWT_AUDIENCE_CLAIM` (`aud`) names the claim the audience is read from.
Some providers' access tokens name the application in `client_id` or `azp`
instead.

The session is read from the object under `https://hasura.io/jwt/claims`.
`PG_GQL_JWT_CLAIMS` says otherwise, as v2's `claims_namespace`,
`claims_namespace_path`, `claims_format` and `claims_map` do:
`{"namespace": "https://idp/claims"}` or `{"path": "$.app['claims'][0]"}`,
either with `"format": "stringified_json"`, or a map that takes each variable
from its own place:

```json
{"map": {"x-hasura-allowed-roles": {"path": "$.roles", "default": ["user"]},
         "x-hasura-default-role": "user",
         "x-hasura-user-id": {"path": "$.sub"}}}
```

A map names the default and allowed roles, and only mapped variables are set. A
path with `"as": "list"` takes a single string as a list of one, for a provider
that names one role bare. A path that finds nothing, with no default, leaves its
variable unset, so a rule that needs it refuses the request.

**Where the token is.** A token arrives as `Authorization: Bearer`.
`PG_GQL_JWT_HEADER` says otherwise, as v2's `header` does:
`{"type": "Cookie", "name": "session"}` or
`{"type": "CustomHeader", "name": "X-App-Token"}`. A request carries one token;
two, in one place or two, are refused. `PG_GQL_JWT_ALLOWED_SKEW_SECONDS`
(0, at most 600) allows for an issuer whose clock differs.

A browser sends a cookie whichever site asked it to, so a request that proves
who it is by cookie needs an `Origin` listed in `PG_GQL_CORS_ORIGINS` unless it
is a `GET` or `HEAD`, which cannot write. A program that is not a browser sends
the header itself. Listed origins are told they may send credentials. A cookie
beside the admin secret is ignored.

**Several issuers.** `PG_GQL_JWT_PROVIDERS` replaces the variables above with a
list of up to eight, each with its own `issuer` and `audience`, and optionally one
of `hs256_key`, `jwks_url` or `jwks_file`, `audience_claim`, `claims`, `header`
and `allowed_skew`:

```json
[{"issuer": "https://a.example", "audience": "app"},
 {"issuer": "https://b.example", "audience": "app", "hs256_key": "...", "claims": {"namespace": "claims"}}]
```

Where the token was found and its `iss` pick the provider, and only that
provider's keys judge it.
Tenant membership is a pair of issuer and subject, so the same subject from
another issuer is another person.

**When it is refused.** The error has v2's words and `extensions.code`, so a client written
for v2 knows when to get a new token. v2 answers all of these with 200; here the status
says so too, and a 401 has `WWW-Authenticate: Bearer`.

| `code` | Why | Status |
|---|---|---|
| `invalid-jwt` | The token has expired, is not valid yet, is forged, or is for another audience. It must say when it expires | 401 |
| `jwt-invalid-claims`, `jwt-missing-role-claims` | Its session claims are missing or malformed | 401 |
| `invalid-headers` | There is no token, the header is not `Bearer`, or there are two credentials | 401 |
| `access-denied` | The admin secret is missing or wrong, or the hook said no | 401 |
| `access-denied` | The role is not one of the caller's, or this server has none of that name | 403 |
| `unexpected` | The hook did not answer | 503 |

A REST caller gets the same status and a [problem document](rest.md).

**Webhook.** `PG_GQL_AUTH_HOOK` receives the request's headers, as headers
(`PG_GQL_AUTH_HOOK_MODE=GET`, the default) or as `{"headers": {...}}` (`POST`).
It answers 200 with `X-Hasura-Role` and the session variables, or 401; it is not
sent the query. It has
five seconds. A request with no admin secret always goes to the hook, so it
cannot be combined with tokens, tenants or `PG_GQL_UNAUTHORIZED_ROLE`.

Provider and hook URLs must be `https`, or `http` to the same machine. Unlike
v2, neither tokens nor the hook can make an administrator, and `audience` and
`issuer` are required. A hook's answer is reused only for the `max-age` it
gives, up to an hour.
