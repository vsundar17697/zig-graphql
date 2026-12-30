# 0049: A refusal says what is wrong and where, in v2's words

Status: accepted and implemented, 29 December 2026. Found while comparing refused requests
with Hasura v2.

A request that did not fit the schema was answered `invalid GraphQL selection:
UnknownOutputField`: our name for the fault, and not the field. A broken constraint was
only an SQLSTATE. A token that had expired had no code. Applications written for v2 read
all three: a client refreshes its token on `invalid-jwt`, and a form shows which field to
correct from the constraint's name.

## Decisions

**v2's message, path and code, for what v2 refuses too.** The path is of field names, as
`$.selectionSet.author.args.where`. Both engines are sent the same bad requests and must
say the same; where we differ on purpose the test holds our answer.

*Not words of our own, though some would be clearer:* v2's are what clients match on and
what a search finds.

**One walk checks a request.** Fields, arguments, variables and directives are each held
against the role's schema once, by `src/graphql_types/validate.zig`, which leaves every
value in the form its place takes. There were three passes, each with its own idea of
which values a type takes, and requests that fell between them. The way to a fault is kept
on the stack and written out only for a refusal, so a request that is right does not pay
for it.

**A database error says what happened, and never what a row holds.** PostgreSQL's words are
told when a constraint is broken, when they are about a value the request itself gave, and
when the application's own function raised them with a code of class 22 or 23. Of any other
failure the caller is told the SQLSTATE.

*Not always the words:* `invalid input syntax for type integer: "..."` can quote a row that
the caller may not see. We tell what we recognize, so a message new to us is kept back.
*Not in logs, as before:* the words can quote the request.

**Metadata that is refused says the same of itself:** the key, as `$.actions[0].url`, and what
was expected there. The words are ours, for v2 has no such metadata. Each rule writes them
where it finds the fault, because only there is it known which column or role was meant. The
error keeps its name beside them, for programs.

*Not one table of errors with their texts, as there was:* it could say `InvalidAction` in
other words, and not which of twenty rules an action had broken.

**A failed sign-in has v2's words and code, and a status that says so.** v2 answers 200 to
all of them. Here a token that is not accepted is a 401 with `WWW-Authenticate`, a role
that is not allowed is a 403, and a webhook or key set that cannot be asked is a 503:
proxies, browsers and REST callers read the status. A REST caller gets a problem document.

## Limits

- What a schema cannot say, such as a `distinct_on` that does not match its `order_by`, is
  found later and has the path `$`.
- There are no `locations`, which the GraphQL specification suggests. v2 has none.
- A constraint's name is told to whoever may write to its table, even if it names a column
  the role may not read, as under v2. Name constraints accordingly.
- Where PostgreSQL's messages are not in English, fewer are recognized and told.

## Tests

| What | Where |
|---|---|
| Over 300 bad requests, writes and callers say the same as v2, or what the test says we answer on purpose | `test/query/error_compare.py` |
| Each kind of refusal, with its words and path | `src/graphql_types/validate_test.zig`, `src/graphql/request.zig` |
| Each rule of the metadata, with its words and path | `src/engine/refused_test.zig`, `src/engine/rules_test.zig`, `src/graphql_types/sdl_read_test.zig` |
| Which of PostgreSQL's words are told | `src/pg_wire/connection.zig`, `src/engine/refusal.zig` |
| Nothing hidden changes an answer, failures included | `test/permission/hidden_e2e.py` |
| Failed sign-ins: status, code and words, for GraphQL and for REST | `test/http/auth_e2e.py`, `src/http_server/jwt_session.zig` |
