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

Schema changes are not made here: write a migration and run `pg-gql migrate`.

```bash
npm test
```
