# 0056: Names that GraphQL does not have

Status: accepted and implemented, 30 December 2026. Replaces the last naming rule of
[0013](0013-graphql-type-system.md).

## Context

PostgreSQL takes any name. GraphQL's have letters, digits and `_`, do not start with a
digit, and not with `__`, which it keeps for itself.

A table named `order-line` was published so. GraphQL's own JavaScript library then refuses
the whole schema, and with it do most tools: one table spoiled all the others. So did a
column of a primary key, as the argument of `account_by_pk`, and `__EFMigrationsHistory`,
which Entity Framework makes in every database it looks after. Other columns, and
functions, were left out without a word, even where a role was granted them.

## Decisions

**What metadata asks for by such a name is refused, with the key that gives it another.**
A tracked table needs an entry in `collection_names`. A column that a role reads, inserts or
updates needs one in `column_names`, and a relationship derived from a foreign key a
declaration under another name. A function has to be renamed in the database.

**What nobody asked for is left out, and the log says so,** in one line for each table:
tables found without metadata, columns that no role is granted, and constraints, which
`on_conflict` then cannot use. A column that somebody adds to the database therefore never
stops the server.

**Rules may use what is not published.** The owner of a row is its owner whatever the column
is called, so a predicate, a preset or a declared relationship takes such a column as it is.

**There is one check of a name,** `schema.isName`, and one place where the types leave such
names out, `SchemaModel.named`.

## Not chosen

- **Making a name up,** `order_line`. A second table may have that name already or be given
  it later, and the API would have a name that is written nowhere.
- **Refusing the table for such a column or constraint,** as v2 does. One added column then
  takes the whole table out of service at the next start.
- **Publishing `__` names,** as v2 does. The standard forbids them, and tools refuse them.

## Limits

- A constraint has no key that names it: rename it in the database. PostgreSQL calls the
  primary key of `order-line` `order-line_pkey`.
- A type of such a name still stops the start, as in v2, with the column that has it.

## Tests

| What | Where |
|---|---|
| Left out, refused with the key to set, and served once named; rules by such a column | `test/schema/names_e2e.py` |
| Every name of every type is one that GraphQL has | `src/graphql_schema/derived_test.zig` |
| A v2 project that tracks such a table | `src/importer/convert_test.zig` |
