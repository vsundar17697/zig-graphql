# Getting started

You will serve a small database, query it, change it, and then add a role that sees
only part of it.

## Before you start

- [Zig 0.17.1](https://ziglang.org/download/), the version in `.zig-version`
- libpq 14 or later: `brew install libpq` on macOS, `apt install libpq-dev` on Debian and Ubuntu.
  If the build does not find it, use `zig build -Dlibpq-prefix=/path/to/libpq`.
- Docker and Python 3

## 1. Start a database and the server

```sh
git clone https://github.com/vsundar17697/zig-graphql.git && cd zig-graphql
docker compose up -d --wait
zig build
python3 test/bind.py pggql
```

The database has two tables, `artist` and `album`. The last command runs `pg-gql setup`
on it: a server serves only a database that is set up.

```sh
PG_GQL_DEV_MODE=true ./zig-out/bin/pg-gql-server
```

Development mode asks for no credentials and permits everything, so it runs only on a
loopback address. If port 8080 is taken, set `PG_GQL_LISTEN_PORT`.

## 2. Query it

In another terminal:

```sh
curl http://127.0.0.1:8080/v1/graphql -H 'Content-Type: application/json' \
  -d '{"query": "{ album(limit: 2) { title artist { name } } }"}'
```

```json
{"data":{"album":[{"title":"For Those About To Rock We Salute You","artist":{"name":"AC/DC"}},{"title":"Let There Be Rock","artist":{"name":"AC/DC"}}]}}
```

Nobody declared `artist` inside `album`: it comes from the foreign key.

## 3. Change it

```sh
curl http://127.0.0.1:8080/v1/graphql -H 'Content-Type: application/json' \
  -d '{"query": "mutation { insert_artist_one(object: {name: \"Aerosmith\"}) { artist_id name } }"}'
```

```json
{"data":{"insert_artist_one":{"artist_id":3,"name":"Aerosmith"}}}
```

## 4. Add a role that sees less

Save this as `metadata.json`. A `visitor` may read titles and artists' names, at most two
albums at a time, and may write nothing:

```json
{
  "version": 1,
  "tables": ["album", "artist"],
  "roles": [{
    "name": "visitor",
    "select": [
      {"collection": "album", "columns": ["title"], "relationships": ["artist"], "predicate": {}, "limit": 2},
      {"collection": "artist", "columns": ["name"], "predicate": {}}
    ]
  }]
}
```

Stop the server and start it without development mode. Callers without credentials
are now visitors:

```sh
PG_GQL_ADMIN_SECRET=dev-only-secret PG_GQL_UNAUTHORIZED_ROLE=visitor \
  PG_GQL_METADATA_FILE=metadata.json ./zig-out/bin/pg-gql-server
```

A visitor who asks for `album_id` is refused, for the column is not in that role's schema:

```sh
curl http://127.0.0.1:8080/v1/graphql -H 'Content-Type: application/json' \
  -d '{"query": "{ album { album_id } }"}'
```

```json
{"errors":[{"message":"field 'album_id' not found in type: 'album'","extensions":{"path":"$.selectionSet.album.selectionSet.album_id","code":"validation-failed"}}]}
```

The administrator still sees everything:

```sh
curl http://127.0.0.1:8080/v1/graphql -H 'Content-Type: application/json' \
  -H 'x-hasura-admin-secret: dev-only-secret' -d '{"query": "{ album { album_id } }"}'
```

```json
{"data":{"album":[{"album_id":1},{"album_id":2},{"album_id":3}]}}
```

## Clean up

```sh
docker compose down -v
```

This deletes the example database.

## Next

- Give people their own rows: [roles and permissions](guides/permissions.md).
- Sign them in: [authentication](guides/authentication.md), with a
  [provider that runs locally](../examples/auth/README.md).
- Use your own database: [isolation and migrations](guides/migrations.md).
- See a whole application: [photos](../examples/photos/README.md).
- Before you deploy: [deployment](operations/deployment.md).
