# 0052: One way to say each thing

Status: accepted and implemented, 29 December 2026, before 0.1.0 makes removals costly.

What is simpler for people and agents to read and write is chosen, as long as the engine can
still be extended. Two things were said twice.

## Decisions

**Data goes through GraphQL and REST alone.** `POST /query` and `/mutation` took NDC, the format
between Hasura v3 and its connectors, from administrators. The console, the examples and the
guides did not use them. They had a parser and errors of their own, and no tenants.
`GET /schema` and `/capabilities` described only them, and are gone too.

| Instead of | Use |
|---|---|
| `POST /query`, `/mutation` | `POST /v1/graphql` |
| `GET /schema` | GraphQL introspection, or `GET /openapi` |
| `GET /capabilities` | [What is served](../standard.md); the version is in `GET /metrics` |

**A rule is written as a condition.** `row_filter`, `insert_check` and `update_check` could say only that
a column has a value, which `predicate`, `insert_predicate` and `update_predicate` say too. Both
held at once, so whoever read one could miss the other. Metadata that has a removed key is
refused, by its path and with the key that replaces it. Nothing is dropped or converted
silently, since what is lost would be a permission.

## Not chosen

- **A finished NDC connector.** It would serve Hasura v3, which this project does not depend on.
- **Converting the short forms when they are loaded.** The file would still have two forms.

## Kept

Zig programs still build queries as data, with `query_builder`, and run one for many sets of
variables ([0009](0009-query-variables.md)). That is how the engine is extended, and no HTTP
format is needed for it.

## Tests

| What | Where |
|---|---|
| A removed key is refused by the CLI, the server, the C library and `POST /revision`, and names its replacement | `test/cli/standard_e2e.py` |
| The removed routes answer 404 on both listeners | `test/integration/snapshot_e2e.py` |
