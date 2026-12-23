# Photos

A small Instagram: a feed, profiles, private accounts, several photos in a post,
likes, comments, tags, search, notifications and messages. It is one React
application that runs unchanged on Hasura v2 and on pg-gql, and
`test/app/photos_test.py` uses it in a browser on both and compares every screen
and row.

| | |
|---|---|
| [`migrations`](migrations), [`dev/seeds`](dev/seeds) | The tables, the triggers that notify and tag, and somebody to look at |
| [`hasura/metadata.json`](hasura/metadata.json) | Its permissions as a v2 project has them |
| [`project`](project) | What `pg-gql convert` makes of that, with nothing blocked |
| [`web`](web) | The application: Apollo Client, `graphql-ws` and `oidc-client-ts`. Every operation is in [`operations.ts`](web/src/operations.ts) |

What it uses:

- **Queries:** pages that start below the last post seen, relationships,
  aggregates, ordering by a related count, a search function, a computed field.
- **Mutations:** a post with its photos in one request, likes that may be sent
  twice, columns filled from the token, updates and deletes with rules of their own.
- **Subscriptions:** notifications, comments, like counts and new posts as live
  queries; messages as a stream.
- **Permissions:** a private account's posts, and all that hangs on them, are for
  the followers it accepted. The browser is trusted with nothing.

## Run it

Sign-in first ([more](../auth/README.md)); it takes two minutes the first time.
From the root of the repository:

```sh
docker compose -f examples/auth/authentik/compose.yaml up -d
docker run -d --name photos -p 127.0.0.1:15432:5432 -e POSTGRES_USER=pggql -e POSTGRES_PASSWORD=pggql postgres:17

zig build
cd examples/photos
export PGPASSWORD=pggql
../../zig-out/bin/pg-gql setup project/tenancy.json dev/targets.json
../../zig-out/bin/pg-gql migrate project/tenancy.json dev/targets.json migrations
../../zig-out/bin/pg-gql seed project/tenancy.json dev/targets.json dev/seeds

export PG_GQL_DB_HOST=127.0.0.1 PG_GQL_DB_PORT=15432 PG_GQL_DB_USER=pggql PG_GQL_DB_PASSWORD=pggql PG_GQL_DB_NAME=pggql
export PG_GQL_METADATA_FILE=project/metadata.json
export PG_GQL_ADMIN_SECRET=$(openssl rand -hex 32)
export PG_GQL_JWT_ISSUER=http://127.0.0.1:9000/application/o/app/ PG_GQL_JWT_AUDIENCE=app
export PG_GQL_JWT_CLAIMS='{"map": {"x-hasura-allowed-roles": {"path": "$.groups"},
  "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}}'
export PG_GQL_CORS_ORIGINS=http://localhost:5174
../../zig-out/bin/pg-gql-server
```

In another terminal:

```sh
cd examples/photos/web && npm ci && npm run dev
```

Open <http://localhost:5174> and sign in as `alice`, and as `bob` in a private
window. Their passwords are their names. The addresses are in
[`web/public/config.json`](web/public/config.json).

Images are kept in the database as small data URLs, to need nothing else. A real
application keeps them in object storage.
