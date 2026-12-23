# Sign-in with any provider

pg-gql checks tokens; it does not sign people in. Any provider that issues signed
JWTs works. Three things differ between providers: the issuer, what names your
application, and where the roles are.

## Try it locally

[authentik](authentik) runs with its people and applications already set up. The
password of `alice` (user, editor, operator), `bob` (user) and `carol` (no groups)
is their name. Never run it where others can reach it.

```sh
docker compose -f examples/auth/authentik/compose.yaml up -d   # two minutes, the first time
```

Then, with your database settings and metadata that grants `user` something:

```sh
export PG_GQL_ADMIN_SECRET=$(openssl rand -hex 32)
export PG_GQL_JWT_ISSUER=http://127.0.0.1:9000/application/o/app/
export PG_GQL_JWT_AUDIENCE=app
export PG_GQL_JWT_CLAIMS='{"map": {"x-hasura-allowed-roles": {"path": "$.groups"},
  "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}}'
zig-out/bin/pg-gql-server
```

Give your application the same issuer and the client ID `app`. Any OpenID Connect
library works, with PKCE and no secret, on any port of `localhost`. An application
that signs in from the browser alone, as [photos](../photos) and the console do,
runs on 3000, 4173, 5173 or 5174, or has its address added. The console has the
client ID `console`. To change people or groups, edit
[`blueprint.yaml`](authentik/blueprint.yaml), or sign in at
<http://127.0.0.1:9000> as `akadmin`, password `development-only`.

**Next to Hasura v2.** It takes the same tokens and the same map, so one sign-in
serves both while you move:

```sh
HASURA_GRAPHQL_JWT_SECRET='{"jwk_url": "http://authentik:9000/application/o/app/jwks/",
  "issuer": "http://127.0.0.1:9000/application/o/app/", "audience": "app",
  "claims_map": {"x-hasura-allowed-roles": {"path": "$.groups"},
    "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}}'
```

Run it on the network `authentik_default`, where `authentik` is a name.
`test/corpus/todo_app.py` does this: Hasura's Todo application, in a browser, on
both.

### Keycloak instead

[`realm.json`](realm.json) has the same people, and gives a token to one command:

```sh
docker run --rm -p 127.0.0.1:8081:8080 -v "$PWD/examples/auth:/opt/keycloak/data/import:ro" \
  quay.io/keycloak/keycloak:26.8.4 start-dev --import-realm
```

The issuer is then `http://127.0.0.1:8081/realms/app`, and the roles are at
`$.realm_access.roles`.

```sh
TOKEN=$(curl -s http://127.0.0.1:8081/realms/app/protocol/openid-connect/token \
  -d grant_type=password -d client_id=app -d username=alice -d password=alice | jq -r .access_token)
curl -s http://127.0.0.1:8080/v1/graphql -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -d '{"query": "{ __typename }"}'
```

In your own application use the authorization code flow with PKCE, not the
password grant. `test/http/providers_e2e.py` runs this realm, and Dex, against the
server.

With either, use `127.0.0.1` everywhere: the issuer in a token is the address it was
asked for at. `X-Hasura-Role: editor` picks another role the token allows.

## Settings by provider

authentik, Keycloak and Dex are tested. The others follow each provider's
documentation and have not been run against a live tenant: decode one of your
tokens and compare. If you want more, `test/http/live_provider.py` signs in at
yours once and checks the rest; the workflow `provider.yml` does it in GitHub
Actions and lists the settings.

| Provider | Issuer | Audience | Roles |
| --- | --- | --- | --- |
| authentik | `https://host/application/o/<slug>/`, with the `/` | the client ID | `$.groups`, with the `profile` scope |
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
