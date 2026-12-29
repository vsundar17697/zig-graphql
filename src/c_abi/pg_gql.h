#ifndef PG_GQL_H
#define PG_GQL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * pg-gql C ABI. Ownership and threading rules: docs/embedding.md.
 *
 * A connection serves one thread at a time (pg_gql_cancel excepted). A schema
 * is immutable and may be shared by any number of threads and connections.
 * Results borrow from neither and may outlive both.
 *
 * Every *_free_* function below must be called exactly once per successful
 * handle-returning call; each handle owns its own arena, so freeing it is
 * cheap regardless of how much was allocated while it was alive.
 *
 * Every handle-returning function returns NULL on failure. Call
 * pg_gql_last_error() to get a human-readable message for the most recent
 * failure on the calling thread. That of a GraphQL document starts with the
 * code the server would answer with and a colon, "validation-failed: ...".
 */

typedef struct PgGqlConnection PgGqlConnection;
typedef struct PgGqlSchema PgGqlSchema;
typedef struct PgGqlQueryResult PgGqlQueryResult;

const char *pg_gql_last_error(void);

PgGqlConnection *pg_gql_connect(
    const char *host,
    uint16_t port,
    const char *user,
    const char *password,
    const char *database
);
/* The same over TLS that verifies the server's certificate and hostname against
 * the CA file at `ssl_root_cert`. Use it for any database on another host:
 * pg_gql_connect encrypts only if the server offers it and verifies nothing. */
PgGqlConnection *pg_gql_connect_verified(
    const char *host,
    uint16_t port,
    const char *user,
    const char *password,
    const char *database,
    const char *ssl_root_cert
);
void pg_gql_close(PgGqlConnection *connection);

/* Asks the server to abort the statement `connection` is running, failing that
 * call. Safe from another thread while the connection is open. It does nothing
 * between statements, so to stop a call, repeat until the call returns. */
void pg_gql_cancel(PgGqlConnection *connection);

/* A database must be set up (`pg-gql setup`) before either of these loads it.
 * Where it holds several tenants, nothing runs until pg_gql_require_tenancy. */
/* Introspects the live Postgres schema (see docs/archive/roadmap.md for scope: a
 * single "public" schema, tables/views, foreign-key-derived relationships). */
PgGqlSchema *pg_gql_introspect_schema(PgGqlConnection *connection);
void pg_gql_free_schema(PgGqlSchema *schema);

/* Parses and runs a GraphQL query against `schema`, returning the result as
 * an NDC-shaped RowSet JSON document (`{"rows": [...]}`). */
PgGqlQueryResult *pg_gql_query_graphql(
    PgGqlConnection *connection,
    PgGqlSchema *schema,
    const char *query_text
);

/* Requires a tenant for every later call on this schema. The manifest is
 * {"project", "isolation", "serves", "tenants": [{"id","target","epoch"}],
 *  "members": [{"issuer","subject","tenant","roles"}]}. The claims of each
 * _as call must then carry the verified "iss" and "sub". Returns 0 or -1. */
int pg_gql_require_tenancy(PgGqlSchema *schema, const char *manifest_json);

/* pg_gql_query_graphql above is trusted operator access with no policy.
 *
 * To serve an end user, load the server's metadata JSON with
 * pg_gql_load_project, then call the *_as functions with that user's role and
 * authenticated claims, e.g. {"x-hasura-user-id": "1"}. The caller is trusted
 * to have verified them. Rows and denials match the server's.
 *
 * A mutation failing with "commit-unknown" may or may not have been applied.
 * Verify before retrying, and reconnect. */
PgGqlSchema *pg_gql_load_project(PgGqlConnection *connection, const char *metadata_json);

PgGqlQueryResult *pg_gql_query_graphql_as(
    PgGqlConnection *connection,
    PgGqlSchema *schema,
    const char *role,
    const char *claims_json,
    const char *query_text
);

PgGqlQueryResult *pg_gql_mutate_graphql_as(
    PgGqlConnection *connection,
    PgGqlSchema *schema,
    const char *role,
    const char *claims_json,
    const char *mutation_text
);

/* Returned pointer is owned by `result` and valid until pg_gql_free_result
 * is called -- do not free it separately. */
const char *pg_gql_result_json(PgGqlQueryResult *result);
void pg_gql_free_result(PgGqlQueryResult *result);

#ifdef __cplusplus
}
#endif

#endif /* PG_GQL_H */
