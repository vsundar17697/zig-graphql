# The way to 1.0

Everything between here and a stable release, on one page: the faults to fix, the decisions
that 1.0 would freeze, the release work and the proof. It is the only page that says what comes
next. Set 29 December 2026, after reading every setting, format and interface for what a release
fixes in place, and trying what no test had tried.

**In short.** No feature is missing for one PostgreSQL database. Left are seven faults, twelve
decisions, and proof from outside. The faults need nobody. The decisions need the owner, and two
come first: [the metadata format](decisions/open.md#1-the-metadata-format) and
[the settings](decisions/open.md#2-the-settings). After a release, a change to either breaks
every project.

**How it is kept.** The pull request that finishes a line takes it out, and puts its figures in
the [journal](production/journal.md). What turns up on the way is added only if 1.0 cannot go out
without it. The rest goes under [after 1.0](#after-10).

## What 1.0 means

What somebody has built on it keeps working until 2.0. This list is itself
[a decision](decisions/open.md#4-what-10-promises).

| Promised | Not promised |
|---|---|
| What applications call: GraphQL, REST and subscriptions, with their types, answers and error codes | The C interface and the Zig modules. They stay, marked experimental |
| The files: metadata, tenancy, targets, migrations | The words of messages and logs |
| Settings, commands and their exit codes, and the names of metrics | The management routes, which the command and the console of the same release use. `/healthz`, `/readyz` and `/metrics` are promised |
| What events and actions send, and the `pggql_control` schema as `pg-gql setup` leaves it | The SQL the engine writes |

## Stages

| Release | Goes out when | It is for |
|---|---|---|
| `0.1.0-rc1` | The faults are fixed, and D5 is settled, since the image carries the name | Rehearsing a release, and having one to upgrade from. Not for use |
| `0.1.0` | The decisions are made and built | The pilot |
| `1.0.0-rc1` | The proof is there, and what it found is fixed | A last look. After it only faults are fixed |
| `1.0.0` | Two weeks have found nothing that needs a change | |

## Faults

Found on 29 December by trying them. Each is fixed with a test that fails without the fix.

| | What is wrong | Measured | Done when |
|---|---|---|---|
| F1 | **Slow neighbours stop the server.** A worker waits with a caller who reads slowly, and for the service behind an action, a remote schema or a webhook. With all sixteen waiting, nobody is served | Beside 40 calls to an action that takes 4 s, a lookup by key took 7.5 s instead of 1 ms. So did `/healthz`, which [our own Kubernetes file](../deploy/kubernetes.yaml) gives 3 s. A fault elsewhere can get this server restarted. Beside 16 callers that do not read their 3 MB: 9.4 s | Both take under 0.2 s |
| F2 | **Idle connections shut out new callers.** With every place taken a new connection is closed, however long the others have been idle | Beside 528 idle ones, a new caller was first served after 9.0 s | The one idle longest makes room |
| F3 | **Idle connections close too soon,** after 10 s. A load balancer that keeps them longer sends a request into one that is closing, and answers 502. AWS's keeps them 60 s, and [asks servers to keep them longer](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html) | Of 20 requests sent after 10.0 s of quiet, none was answered | The default is above 60 s, which needs F2 |
| F4 | **Callers waiting for a database connection are not served in turn.** A newcomer may take the one that was given back for whoever waits | With a build running beside it, `ready_e2e.py` failed three times of three: callers gave up after 5 s while later ones were served | First come, first served |
| F5 | **One table can spoil the schema for every tool.** A table named `odd-name` is published so, which GraphQL does not allow. A column named so is left out without a word | GraphQL's own JavaScript library refuses the whole schema | Metadata that lists such a table without naming it is refused, with the key to set. Without metadata it is left out, and the log says so |
| F6 | **Some refusals of metadata do not say what is missing** | `this cannot be read: MissingField`, with no key and no place | Each names the key and where |
| F7 | **Other people's licences are not passed on.** The archive and the image hold the console, made from others' packages and two fonts, and Zig's library, with our licence alone. MIT, ISC, BSD and the OFL ask for theirs to go along | | Both carry the notices, made when they are built |

## Decisions

Each has its background, the choices, what is recommended and why not the rest on
[one page](decisions/open.md).

| | Decision | Recommended | Size |
|---|---|---|---|
| D1 | [The metadata format](decisions/open.md#1-the-metadata-format) | Group a role's rights by table and action | Large |
| D2 | [The settings](decisions/open.md#2-the-settings) | One database URL, and one name for each thing. 87 become 68 | Medium |
| D3 | [`numeric`](decisions/open.md#3-numeric) | JSON numbers with every digit, as in v2 and in our own events | Small |
| D4 | [What 1.0 promises](decisions/open.md#4-what-10-promises) | The server and its files. C and Zig stay experimental | Small |
| D5 | [Names](decisions/open.md#5-names) | The repository becomes `pg-gql` before the first image is published | Small |
| D6 | [Error codes](decisions/open.md#6-error-codes) | One spelling, GraphQL's | Small |
| D7 | [PostgreSQL versions](decisions/open.md#7-postgresql-versions) | 16 to 19 | Small |
| D8 | [Support](decisions/open.md#8-support) | The newest 1.x gets the fixes, and nothing is removed before 2.0 | Words |
| D9 | [Defaults](decisions/open.md#9-defaults) | As many database connections as workers | Small |
| D10 | [Version numbers](decisions/open.md#10-version-numbers) | Drop `standard` | Small |
| D11 | [The rights of the server's role](decisions/open.md#11-the-rights-of-the-servers-role) | `pg-gql setup` grants them | Medium |
| D12 | [The old plans](decisions/open.md#12-the-old-plans) | Archive them | Small |

## Release work

| | What | Needs the owner | Done when |
|---|---|---|---|
| R1 | Protect `main` | To change the setting | It takes pull requests only, with CI green |
| R2 | Turn on private vulnerability reporting, where [`SECURITY.md`](../SECURITY.md) sends people | To change the setting | The form opens |
| R3 | Publish `v0.1.0-rc1` | To approve the tag | The archives and the image are fetched, and each is started once |
| R4 | Prove each upgrade | | [`release_e2e.py`](../test/operations/release_e2e.py) goes to each change from the last release and back, in CI. It can already, but there is no release to start from |
| R5 | Say what is inside, and sign it | | The image is attested as the archives are, and both carry a list of their parts (SBOM) |
| R6 | Test what is promised | | PostgreSQL 19 runs for each change, and every suite runs weekly on each promised version |
| R7 | Say where it runs | | The README names Linux on x86-64 and arm64 with glibc 2.35 or later, and macOS to develop on |

## Proof

| | What | Needs the owner | Done when |
|---|---|---|---|
| P1 | **A pilot** | To name where it runs | A private application of the owner's runs on `0.1.0` for two weeks, its database is restored from a backup once, and every fault is fixed. It has run beside v2 on made-up rows already |
| P2 | **A look by somebody else** | To enrol | An outside security review is answered. [`.oss-scanner`](../.oss-scanner) is set up for one |
| P3 | **A long run** | To supply a machine that does nothing else | 24 hours of `soak.yml` on the release candidate. The longest since subscriptions were added is one |
| P4 | **Figures that hold** | The same machine | Those in the README and [BRAG](../BRAG.md) come from it, with a network between server and database |

## Reference

| | What | Done when |
|---|---|---|
| W1 | **Every key of the metadata,** with its type and default, and a JSON Schema that editors check while one types. After D1 | Both are made from the types in the code, so neither can fall behind |
| W2 | **Error codes, metrics and headers** | Each is listed, and CI fails on one that is not, as it does for settings and commands |
| W3 | **What a new version may change,** and which versions get fixes. After D4 and D8 | One page, linked from the README and `SECURITY.md` |
| W4 | **Records that are no longer true:** [0004](decisions/0004-schema-reconciliation-runtime-validation.md), [0013](decisions/0013-graphql-type-system.md), [0014](decisions/0014-graphql-post-endpoint.md), [0015](decisions/0015-connection-pool.md) and [0016](decisions/0016-adopt-libpq.md) in part | Each says what holds now |

## Looked at again, and kept

| Choice | Why it stays |
|---|---|
| A thread for each request being answered | One that waits for PostgreSQL holds a connection of PostgreSQL's whatever the server does, so threads are not what runs out. F1 adds some only while others are slow |
| [libpq](decisions/0016-adopt-libpq.md) | TLS and sign-in that others maintain. A client in Zig is worth its risk after 1.0, not before |
| [PostgreSQL makes the JSON](decisions/0003-json-shaping-sql-in-generator.md) | One round trip, little memory, and it is what makes the engine fast |
| [Subscriptions are read again each second](decisions/0034-subscriptions-are-queries-read-again.md) | One place for an access rule to be right. 200 subscribers cost PostgreSQL less than under v2 |
| `x-hasura-*` names in tokens and rules | The clients and sign-in services of a v2 project send them already. Names of our own would be a second way to say the same |
| One statement for each root field | Simple, and roots fail alone. Two may see two moments of the data, which is documented |
| No TLS on the public port | A proxy or the platform has it, and renews the certificates |
| A check that compares with null refuses the write | Nothing slips past a rule. The importer names each |
| Settings in the environment | Every platform can set them. A file would be a second way |
| [One queue of events for each trigger, in the database](decisions/0044-shared-tenants-have-their-own-effects.md) | An event is kept or lost with the write that made it, and there is no broker to run |
| [Queries as data, for Zig programs](decisions/0052-one-way-to-say-each-thing.md) | How the engine is extended. Its module is still named after NDC, and gets a name of its own when it is next changed |

## After 1.0

Ordered again after the pilot, by what it lacked.

| Work | Why | Done when |
|---|---|---|
| **One function that answers a request** | Answering lives in the server's GraphQL route, so C answers one root field at a time, in a form of its own | HTTP, subscriptions, REST and C all call it, and the C interface can be promised |
| **A PostgreSQL client in Zig** (`zigpg`) | libpq holds two copies of a large answer and calls `malloc` itself | Every suite passes on it, and an answer is held once |
| **Root fields sent together** | Each costs a trip, which shows when the database is far away | Two roots take one trip |
| **Agent efficiency** | Tokens were 2.4 times the control. The target is half | The target is met, or the claim is dropped |
| **A memory pool** | Set aside by the owner: with page limits the worst case is 238 MB | Taken up if memory must be guaranteed at start. [The design](archive/roadmap-december.md#the-memory-pool) is kept |
| **Smaller parts** | The importer, the server and the GraphQL route are the largest files | Only where [a split earns its place](modules.md#when-to-split) |

Analytics, scheduled jobs, an MCP server and other databases stay [out of scope](standard.md).
