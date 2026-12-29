# Decisions to make before 1.0

Twelve choices that a stable release fixes in place, or that are cheaper before one. Each says
what it is about, what could be done, what is recommended, and why not the rest. Set 29 December
2026.

The rule is the one of [0052](0052-one-way-to-say-each-thing.md): what is simpler for people and
agents to read and write, as long as the engine can still be extended. One that is made becomes a
[record](README.md) with its tests and leaves this page. The [way to 1.0](../roadmap.md) says when
each is needed.

| | Decision | Recommended |
|---|---|---|
| 1 | [The metadata format](#1-the-metadata-format) | Group a role's rights by table and action |
| 2 | [The settings](#2-the-settings) | One database URL, and one name for each thing |
| 3 | [`numeric`](#3-numeric) | JSON numbers with every digit |
| 4 | [What 1.0 promises](#4-what-10-promises) | The server and its files |
| 5 | [Names](#5-names) | The repository becomes `pg-gql` |
| 6 | [Error codes](#6-error-codes) | One spelling, GraphQL's |
| 7 | [PostgreSQL versions](#7-postgresql-versions) | 16 to 19 |
| 8 | [Support](#8-support) | The newest 1.x gets the fixes |
| 9 | [Defaults](#9-defaults) | As many database connections as workers |
| 10 | [Version numbers](#10-version-numbers) | Drop `standard` |
| 11 | [The rights of the server's role](#11-the-rights-of-the-servers-role) | `pg-gql setup` grants them |
| 12 | [The old plans](#12-the-old-plans) | Archive them |

## 1. The metadata format

**Background.** Every project has this file, and people and agents write it more than anything
else here. It grew a key at a time. Three things make it hard to get right:

- What a role may do with a table is 28 keys side by side, in a list called `select` that also
  holds its inserts, updates and deletes.
- One idea has several names. The rows a role may touch are `predicate` for reading, and
  `insert_scope`, `update_filter` and `delete_filter` for writing. A value the server fills in is
  under `insert_presets` or `insert_session_presets`, by where it comes from. `owner` says a rule
  and a preset in yet another way.
- What is said about one table is spread over eight lists: `tables`, `collection_names`,
  `column_names`, `root_fields`, `enum_tables`, `pages`, `global_ids` and `entities`.

The same rights today, and as recommended:

```json
{"name": "user", "select": [{"collection": "todo",
  "columns": ["id", "title"], "limit": 100,
  "predicate": {"user_id": {"_eq": {"session": "x-hasura-user-id"}}},
  "insert_columns": ["title"], "insert_session_presets": {"user_id": "x-hasura-user-id"},
  "update_columns": ["title"], "allow_delete": true}]}
```

```json
{"name": "user", "tables": [{"table": "todo",
  "select": {"columns": ["id", "title"], "limit": 100,
             "filter": {"user_id": {"_eq": {"session": "x-hasura-user-id"}}}},
  "insert": {"columns": ["title"], "set": {"user_id": {"session": "x-hasura-user-id"}}},
  "update": {"columns": ["title"]},
  "delete": {}}]}
```

| Choice | For | Against |
|---|---|---|
| A. Keep it | Nothing to do | 1.0 keeps it for years. A right that is misread is a leak, and this is the page where that happens |
| **B. Group by table and action, in v2's words** | Four short parts in place of 28 keys. `columns`, `filter`, `check`, `set` and `limit` mean the same in each, and whoever knows v2 knows them | The largest change on this page: 86 files of source, tests and examples name the old keys |
| C. Take v2's files as they are | The importer nearly vanishes | A role's rights are then scattered over a file for each table, so nobody can read what one role may do. What we have and v2 lacks has no place in them |

**Recommended: B.** What is allowed does not change, only how it is written. One entry for each
table would likewise hold its name, columns, root fields and the rest. A file with an old key is
refused with the new one named, as in 0052. It goes in before `0.1.0`, so nobody has a
file to convert.

## 2. The settings

**Background.** There are 87. Several say what another says, and a few names do not match their
neighbours. A host, a port, a user and a name have to be taken out of the one URL that hosting
platforms hand out. If one is forgotten the server falls back to the development database, with
a warning.

| Now | Then | Why |
|---|---|---|
| `DB_HOST`, `DB_PORT`, `DB_USER`, `DB_NAME`, `DB_SSLMODE`, `DB_SSLROOTCERT`, `DB_CONNECT_TIMEOUT_SECONDS` | `DATABASE_URL` | What platforms hand out. libpq reads it, TLS and timeout with it. Without one, only development mode starts |
| `REPLICA_HOST`, `REPLICA_PORT` | `REPLICA_URL` | The same |
| `ADMIN_SECRET`, `ADMIN_SECRETS` | `ADMIN_SECRET`, with one or several | Two names for one thing |
| Seven `JWT_*` for one provider | `JWT_ISSUER` and `JWT_AUDIENCE`, which are enough for most. The rest in `JWT_PROVIDERS` | It says all that they say |
| `EXPORT_SCHEMA_FILE`, `EXPORT_ENUM_TABLES`, `EXPORT_FUNCTIONS` | A command, `pg-gql catalog` | A server that writes a file and stops is a command |
| `TRACKED_TABLES` | `tables` in the metadata | The same list in two places |
| `TENANCY_PATH`, `OPERATORS_PATH`, `CONNECTIONS_PATH` | `TENANCY_FILE`, and so on | As the other files |
| `OPERATOR_JWKS_URL`, `OTLP_ENDPOINT` | `OPERATOR_JWT_JWKS_URL`, `OTLP_TRACES_ENDPOINT` | As their neighbours. The second takes traces alone |

| Choice | For | Against |
|---|---|---|
| A. Keep them | Nothing to do | Each is a promise from 1.0 on, the doubled ones too |
| **B. The table above** | 68 are left, and the usual server needs three: a URL, a secret and a metadata file | Every example, manifest and test that sets one changes |
| C. A file of settings | Room for structure | A second format to learn, and platforms set the environment anyway |

**Recommended: B.** A retired name stops the server at startup and names its replacement, as a
misspelt one does today.

## 3. `numeric`

**Background.** PostgreSQL's `numeric` holds any number of digits. We answer with text, `"4.5"`,
and with a number for `bigint`, which can also have more digits than JavaScript keeps. The events
we send carry the same `numeric` column as a number. v2 answers with numbers for both, or with
text for both if [a flag](https://hasura.io/docs/2.0/deployment/graphql-engine-flags/reference/)
is set. So we match neither, nor ourselves. It is the one difference that every client of v2
meets: UW Flow's sorted its ratings backwards and took `"0"` for true, without an error. No
record says why it is so.

| Choice | For | Against |
|---|---|---|
| A. Keep it | No digit is lost by a client that does not think about it | Clients that move from v2 go wrong in silence. `bigint` loses digits all the same |
| **B. A JSON number, with every digit** | As v2 and our events. Clients move without a change. A cast less for each value, where v2 is still faster on one large answer | JavaScript keeps 15 to 17 digits of it unless it reads the text of the number, which `JSON.parse` offers |
| C. Text for both | No digit is ever lost | Breaks every `bigint` key of every client of v2 |
| D. A choice for each project | Suits everybody | Two ways, which every client library and test must know |

**Recommended: B.** All digits are in the answer either way. Amounts with more than 15 digits are
rare, and whoever has them can ask for text with a computed field. The
[assessment](../production/assessment.md#trade-offs-and-whether-they-still-hold) said to keep
text. It had not seen that `bigint` and our own events go the other way.

## 4. What 1.0 promises

**Background.** A promise holds until 2.0. The server's side is ready for one once 1 and 2 are
settled. Two others are not. The C interface answers one root field at a time, in the row sets of
an old internal format, not the `{"data": …}` that HTTP answers. The Zig modules are written in a
language that has no 1.0 itself: each of its releases breaks source code.

| Choice | For | Against |
|---|---|---|
| A. Promise all of it | Simple to say | We would break it with the next Zig, or stay on an old one |
| **B. The server, its files and commands** | A promise that can be kept. The [list](../roadmap.md#what-10-means) says it line by line | Whoever embeds the engine must read the changelog |
| C. Drop C and Zig use | Less to test | Business rules in the same transaction are written in Zig. It is how the engine is extended |

**Recommended: B.** The header, the modules and their pages say "experimental". The C interface is
promised once one function answers a request for every way in, which is
[after 1.0](../roadmap.md#after-10).

## 5. Names

**Background.** The command, the settings and the pages say `pg-gql`. The repository says
`zig-graphql`, and so will the address of the image, `ghcr.io/<owner>/zig-graphql`. Inside,
`x-pg-gql-consistency` stands beside `x-pggql-tenant` and the operators' scope `pggql:read`.

| Choice | For | Against |
|---|---|---|
| A. Keep both | Nothing to do | Two names for one thing, in every deployment |
| **B. Rename the repository to `pg-gql`** | GitHub forwards the old address of a repository. Nothing forwards an image's, so this is free today and not after the first one | Links in other places should be changed in time |
| C. A new name for everything | `pg-gql` is close to Supabase's `pg_graphql`, which also turns PostgreSQL into GraphQL. People will mix them up | Settings, headers and pages change once more |

**Recommended: B**, with one rule: `pg-gql` everywhere, `pg_gql` where a dash is not allowed, and
`pggql` only inside PostgreSQL, which keeps names that begin with `pg_` for itself. The tenant's
header and the scopes follow. C is a matter of taste that only the owner can settle, and this is
the last cheap moment for it.

## 6. Error codes

**Background.** The same refusal is `rate-limit-exceeded` over GraphQL and `rate_limit_exceeded`
over REST. The server turns one into the other.

| Choice | For | Against |
|---|---|---|
| A. Keep both | Nothing to do | Two lists to document, and a client of both must know two words |
| **B. REST takes GraphQL's** | One list. GraphQL's are v2's, which clients act on, so it is REST's that can move | REST clients would change, and there are none yet |
| C. GraphQL takes REST's | One list | Breaks clients of v2, which look for `invalid-jwt` |

**Recommended: B.**

## 7. PostgreSQL versions

**Background.** PostgreSQL [supports a version for five years](https://www.postgresql.org/support/versioning/).
14 ended on 12 November 2026. 15 ends in November 2027, 16 in 2028. Each change is tested in full
on 16, and in part on 17 and 18. 19 came out in November and is not tested.

| Choice | For | Against |
|---|---|---|
| A. 15 to 19, all that PostgreSQL supports | Nobody is left out | 15 was never tested here, and has eleven months left |
| **B. 16 to 19** | What is tested, once 19 is added | Whoever is on 15 upgrades first |
| C. The newest two | Less to test | Most hosted databases are older |

**Recommended: B.** Each stays until PostgreSQL ends it. A new one is added within a release of its
coming out.

## 8. Support

**Background.** [`SECURITY.md`](../../SECURITY.md) says that only the latest release gets fixes.
Nothing says how long a release lasts, or how something is taken away.

| Choice | For | Against |
|---|---|---|
| **A. The newest 1.x gets every fix** | 1.x never breaks what is promised, so upgrading is the fix. One line to keep | Whoever cannot upgrade has no fix |
| B. Several releases at once | Kinder to slow upgraders | Each fix is made and tested several times. That is more than one maintainer can keep up |
| C. Say nothing | | Then "stable" says nothing either |

**Recommended: A.** What is to go is still accepted until 2.0, and the server says so when it
starts. After 2.0 the last 1.x gets security fixes for six months.

## 9. Defaults

**Background.** Two defaults date from the first commits and were never measured. The published
figures were made with 16 database connections, and the server starts with 5. With 32 callers,
the median of three runs on a laptop:

| Database connections | 5 | 10 | 16 | 32 |
|---|---|---|---|---|
| Queries that wait 10 ms in PostgreSQL, a second | 414 | 809 | **1,307** | 1,262 |
| The slowest 1 in 100 of them | 214 ms | 85 ms | **31 ms** | 32 ms |
| Lists of 20 orders with their lines, a second | 5,773 | 7,308 | 7,268 | 7,794 |

A connection is closed after 32 requests. With 1,000, one row by its key is read 18,640 times a
second in place of 15,449. The other two loads do not change.

| Choice | For | Against |
|---|---|---|
| A. Keep 5 and 32 | Small on the database | A third of the speed when the database is not next door, for whoever does not read this page |
| **B. As many connections as workers (16), closed after three quiet minutes, and 1,000 requests** | What was measured, and nothing to work out. nginx also closes after 1,000 | PostgreSQL allows 100 connections by default, which is then six servers and not twenty |
| C. 50 connections, as v2 | As v2 | No gain past the number of workers |

**Recommended: B.** A connection is opened when it is needed. Without a limit on how long one may
sit unused (`DB_IDLE_SECONDS`), a busy minute would leave all sixteen open for good, so that
setting gets a default too.

## 10. Version numbers

**Background.** There are five: the release, `standard` (now 1, in `pg-gql version`, in
`release.json` and in each bundle), `version` in the metadata, `format` in the control schema, and
the digests of a project. `standard` was to say which rules a project is held to.

| Choice | For | Against |
|---|---|---|
| A. Keep five | Nothing to do | Nobody can say what `standard` 2 would mean beside release 2.0 |
| **B. Drop `standard`** | From 1.0 the release says it: rules change with the first number alone | A bundle's digest changes once |
| C. Drop all but the release | One number | Files and databases outlive a release, and must say which form they have |

**Recommended: B.**

## 11. The rights of the server's role

**Background.** The server should not own the tables it serves, so it has a role of its own. Each
feature that keeps something needs a grant on a table of `pggql_control`: rate limits, events,
asynchronous actions, receipts, revisions and the audit record. Six pages each name theirs. A
forgotten one stops the server when it starts, or fails a request.

| Choice | For | Against |
|---|---|---|
| A. Keep it, on one page | Little to do | Still by hand, and again after an upgrade that adds a table |
| **B. `pg-gql setup` grants them** | The targets file names the server's role once. `setup` is run at each upgrade anyway, and prints what it granted | `setup` must run as the owner of the control schema, which it does already |
| C. `setup` makes the role too | One step less | Passwords and logins are the operator's |

**Recommended: B.** Rights on the project's own tables stay with its migrations.

## 12. The old plans

**Background.** The plan by phases, G0 to G7, of 13 December is spread over seven pages of
`docs/production` (`phases`, `handoff`, `tracking`, `delivery`, `review`, `parity`, `standards`) and a
dashboard, `view.html`. The last phase, other databases, was dropped by the owner on 24 December. `MISSION.md`
still sends agents through them, so an agent that starts there works on the wrong thing.

| Choice | For | Against |
|---|---|---|
| A. Keep them | Nothing to do | Two plans that disagree |
| **B. Move them to the archive** | One page says what is next. `MISSION.md` keeps its commitments and its way of working, and points to the roadmap | Links in the journal must be mended |
| C. Delete them | Less to keep | Decisions and the journal refer to them |

**Recommended: B.** What still holds stays where it is: tenancy, API contracts, module rules, the
journal, the figures and the assessment. If the dashboard is in use, it can show the roadmap instead.
