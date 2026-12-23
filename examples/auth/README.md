# Sign-in with any provider

pg-gql checks tokens; it does not sign people in. Any provider that issues signed
JWTs works. Three things differ between providers: the issuer, what names your
application, and where the roles are.

## Try it locally

[`realm.json`](realm.json) is a Keycloak realm for development. The password of
`alice` (user, editor, operator), `bob` (user) and `carol` (no roles) is their
name. Never import it into a server others can reach.

```sh
docker run --rm -p 127.0.0.1:8081:8080 -v "$PWD/examples/auth:/opt/keycloak/data/import:ro" \
  quay.io/keycloak/keycloak:26.8.4 start-dev --import-realm
```

Then, with your database settings and metadata that grants `user` something:

```sh
export PG_GQL_ADMIN_SECRET=$(openssl rand -hex 32)
export PG_GQL_JWT_ISSUER=http://127.0.0.1:8081/realms/app
export PG_GQL_JWT_AUDIENCE=app
export PG_GQL_JWT_CLAIMS='{"map": {"x-hasura-allowed-roles": {"path": "$.realm_access.roles"},
  "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}}'
zig-out/bin/pg-gql-server
```

```sh
TOKEN=$(curl -s http://127.0.0.1:8081/realms/app/protocol/openid-connect/token \
  -d grant_type=password -d client_id=app -d username=alice -d password=alice | jq -r .access_token)
curl -s http://127.0.0.1:8080/v1/graphql -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -d '{"query": "{ __typename }"}'
```

Use `127.0.0.1` in both places: the issuer in a token is the address it was asked
for at. `X-Hasura-Role: editor` picks another role the token allows. In your own
application use the authorization code flow with PKCE, not the password grant.

`test/http/providers_e2e.py` runs this realm, and Dex, against the server.

## Settings by provider

Keycloak and Dex are tested. The others follow each provider's documentation and
have not been run against a live tenant: decode one of your tokens and compare.
`test/http/live_provider.py` signs in at yours once and checks the rest; the
workflow `provider.yml` does it in GitHub Actions and lists the settings. With
Auth0: an API (its identifier is `LIVE_AUDIENCE`) and an application allowed to
use it. That is enough for the application's own sign-in; for a person's, turn on
the Password grant and set the tenant's default directory.

| Provider | Issuer | Audience | Roles |
| --- | --- | --- | --- |
| Keycloak | `https://host/realms/<realm>` | an audience mapper's value, or the client with `AUDIENCE_CLAIM=azp` | `$.realm_access.roles` |
| Dex | as configured | the client ID | `$.groups` |
| Auth0 | `https://<tenant>.auth0.com/`, with the `/` | the API identifier | a namespaced claim an Action adds |
| Okta | `https://<org>.okta.com/oauth2/<server>` | the authorization server's audience | `$.groups`, once added as a claim |
| Microsoft Entra ID | `https://login.microsoftonline.com/<tenant id>/v2.0` | the application ID | `$.roles` |
| Amazon Cognito | `https://cognito-idp.<region>.amazonaws.com/<pool>` | the client ID; for access tokens `AUDIENCE_CLAIM=client_id` | `$['cognito:groups']` |
| Firebase | `https://securetoken.google.com/<project>` | the project ID | a custom claim |
| Supabase | `https://<ref>.supabase.co/auth/v1` | `authenticated` | `$.role`, with `"as": "list"` |

A person needs the default role among their allowed ones, or the token is
refused. Where everyone who signs in is a user, write the roles as values:
`"x-hasura-allowed-roles": ["user"]`. No token can grant `admin`.
