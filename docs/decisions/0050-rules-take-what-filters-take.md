# 0050: A rule takes what a filter takes, and is read once

Status: accepted and implemented, 29 December 2026. Found while comparing permission rules
with Hasura v2, for every operator and every type of column.

A query could filter a column of any type by every operator v2 has. A role's rule had nine
operators, for integers, text, `uuid`, booleans and enums, so an import from v2 stopped at
the rest.
Each request parsed its role's rules from JSON again. A rule that could not be kept stopped
the server with `InvalidGrant`, and nothing on which of a few hundred it was.

## Decisions

**One table says what compares a column.** `src/schema/operators.zig` is read by the
published types, the SQL generator, the rules and the `/schema` page. There were four such
lists, and an operator added to one was missing from another.

**Rules are compiled when the metadata is loaded,** by `src/engine/rules.zig`, into the
conditions that queries are made of, with a gap where a session variable stands. A request
only fills the gaps. What cannot be kept is refused then, by role, table, place and reason,
in the log, in the command line and in the answer to `POST /revision`.

**A session variable is held to its column's type, as a literal is.** Text is any type's,
for PostgreSQL to read. A number, a list or an object from a token must be what the column
takes.

*Not turned into text where it is something else*, as PostgreSQL's `->>` would: a claim
that is mapped wrongly would match no row, or be stored by a preset, and nobody would be told.

**A check that is neither true nor false refuses the row.** Comparing with a null gives
that. v2 writes the row, as a `CHECK` constraint lets it by. PostgreSQL's row security does
not, and a rule is the latter: it says who may write what. The importer names every check
that this can happen to.

**Nothing in a rule compares with null.** `_is_null` says it. In v2 `{"_neq": null}` is true
of every row, of none or of those with a value, by where it stands. The importer converts
it where v2 finds rows by it, and stops where v2 decides nothing.

**A column may be compared with another,** by v2's `_ceq` and the like, also with one of
the row the rule is about: `["$", "org_id"]`. The compiled rule names that row by how many
tables further out it is, and a statement names its inner tables by their depth. By their own
names one could hide another: a table may come twice, and PostgreSQL drops what is over 63
bytes. The rule would then compare a row with itself, and let it by. Only rules may do this.
The other column of a caller's filter could be one the caller may not read.

**The importer translates, and the engine judges.** Every rule of an export is put into
the engine's words and compiled, and all that is refused is in one report, by its path in
the export. Each write of an imported role states its own rows. The importer used to prove
that a shorter form meant the same, and stopped where it could not.

## Limits

- A session variable cannot be the whole list of `_in` or `_nin` on an array, `geometry` or
  `geography` column. Name one variable for each.
- As in v2, a rule cannot count or add up related rows. A view can.
- `row_filter`, `insert_check` and `update_check` say nothing that `predicate` and its
  like do not. They stay, for the projects that have them.
- A rule is at most 32 levels deep.

## Tests

| What | Where |
|---|---|
| Every operator on 40 types, as a filter and as a check, with values, session variables and other columns, and each way v2 has of writing them: the same rows as v2, and the same rules refused | `test/permission/rule_compare.py` |
| The same for places | `test/types/spatial_compare.py` |
| What is refused, with its words and place | `src/engine/rules_test.zig`, `src/importer/convert_test.zig` |
| What a session variable may hold | `src/executor/session.zig`, `test/http/auth_e2e.py` |
| The rule's own row is found from any depth | `src/sql_gen/root.zig` |
