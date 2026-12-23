# pg-gql console

| Page | For |
|---|---|
| **Overview** | Whether the server is well: what the database lost or gained, what could not be delivered, which release and revision runs |
| **GraphQL** | Documents beside the schema, completed and checked as you type. Follows a subscription until you stop it |
| **Data** | Rows: filter, sort, insert, edit, delete. A field sends its text, null, or on insert nothing. Numbers a browser would round are kept as written |
| **SQL** | Writes a script as the next migration and applies it |
| **Permissions** | What each role may do with each table, and the metadata as JSON. Changes gather in a draft, which is checked before it is activated |
| **REST** | The `/api/v1/` routes: see, add and try them |
| **Events** | What event triggers sent and could not, and sends one again |

## Open it

A release archive holds the console under `share/console`, the image under
`/usr/share/pg-gql/console`. The management listener serves it:

```bash
PG_GQL_MANAGEMENT_PORT=9000 PG_GQL_CONSOLE_DIR=share/console pg-gql-server
# http://127.0.0.1:9000/console/
```

The page itself is public to whoever reaches that listener; everything it asks
for needs the admin secret or an operator's token. It works only under a name
for your own machine: reach a remote server through a tunnel to both of its
ports. Where the port you open is not the one the server listens on, add that
origin to `PG_GQL_CORS_ORIGINS`.

Credentials stay in memory and are dropped on reload. Requests run as the
administrator, or as the role you pick under **Requests run as**.

### Sign in

OpenID Connect's authorization code flow with PKCE. Register the console as a
public client whose redirect URI is the console's own address, and let the
provider answer that origin (CORS). Enter the issuer URL, client ID and scopes
once, or build them in: `VITE_OIDC_ISSUER`, `VITE_OIDC_CLIENT_ID`,
`VITE_OIDC_SCOPE`. The ID token is sent as the bearer token, so the server must
accept that client as audience: `PG_GQL_OPERATOR_JWT_AUDIENCE` for Overview,
Permissions, REST and Events, `PG_GQL_JWT_AUDIENCE` for data. The token is not
refreshed; sign in again when it expires.

### SQL

The server never changes the schema. A runner on your machine does, beside the
migrations, with the role that may:

```bash
PGPASSWORD=... pg-gql sql tenancy.json targets.json migrations --origin http://127.0.0.1:9000
```

Paste the token it prints. It listens on 127.0.0.1 only and answers that one
origin. A script PostgreSQL refuses leaves no file. Commit the files it writes,
as any migration.

## Work on it

```bash
npm ci && npm run dev
```

Its origin is then another, `http://localhost:5173`: name it in
`PG_GQL_CORS_ORIGINS` and `PG_GQL_CONSOLE_ORIGIN`.

```bash
npm test && npm run lint && npm run build
python3 ../test/operations/console_e2e.py   # every page in a browser, against a real server
```
