# pg-gql console

```bash
npm run dev
```

Connect with the GraphQL URL and, as needed, the admin secret with a role, or a
bearer token. Credentials stay in memory and are dropped on reload. The server
must list this origin in `PG_GQL_CORS_ORIGINS`.

- **GraphiQL** runs documents beside a schema explorer.
- **Data** pages rows by their whole primary key and inserts, edits and deletes
  them. A field sends its text, null, or (on insert) nothing. Numbers a browser
  would round are kept as written.
- **Access** edits the active metadata and activates it; the revision is the one
  `pg-gql apply` gives for the same metadata. It needs
  `PG_GQL_CONSOLE_ORIGIN` on the server.

- **SQL** writes a script as the next migration and applies it, through a
  runner on your machine. The server never changes the schema. Start it beside
  the migrations, with the role that may, and paste the token it prints:

  ```bash
  PGPASSWORD=... pg-gql sql tenancy.json targets.json migrations
  ```

  It listens on 127.0.0.1 only and answers the origin in `--origin`
  (`http://localhost:5173`). A script PostgreSQL refuses leaves no file. Commit
  the files it writes, as any migration.

```bash
npm test
```
