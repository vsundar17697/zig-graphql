# 0031: The console's SQL runs where the migrations are

Status: accepted and implemented for G3.13.

## Context

The console must change the schema and end where the CLI would. The server
holds no role that may, and giving it one would let an admin secret drop tables.

## Decisions

**`pg-gql sql` is the CLI listening.** It takes the tenancy manifest, the
targets and the migrations directory `migrate` takes, and `PGPASSWORD`. A
script is written as the next numbered file and applied to every target, so its
ledger checksum is the one `pg-gql migrations` computes.

**Only its operator can ask.** It listens on 127.0.0.1, requires a token made
at each start, answers one browser origin and refuses any other `Host`.

**One script at a time, and only that one.** A target with other migrations
pending is refused. A script no target ran leaves no file; one that some target
ran, or that committed for itself, is kept for the operator to finish.

## Limits

There are no query results: reading is the Data page's. A script is one
transaction per target. The role in the targets file decides what SQL can do,
so whoever holds the token holds that role. Connections are not limited.
