/* External C consumer: compiled by the system C compiler against the installed
 * header and shared library only (G0.04). Needs the seeded fixture DB. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <pg_gql.h>

static const char *env_or(const char *name, const char *fallback) {
    const char *v = getenv(name);
    return v && *v ? v : fallback;
}

static int fail(const char *stage) {
    fprintf(stderr, "c-consumer: %s: %s\n", stage, pg_gql_last_error());
    return 1;
}

int main(void) {
    PgGqlConnection *conn = pg_gql_connect(
        env_or("PGGQL_TEST_HOST", "127.0.0.1"),
        (uint16_t)atoi(env_or("PGGQL_TEST_PORT", "55432")),
        "pggql", "pggql", "pggql");
    if (!conn) return fail("connect");

    PgGqlSchema *schema = pg_gql_introspect_schema(conn);
    if (!schema) return fail("introspect");

    PgGqlQueryResult *result = pg_gql_query_graphql(conn, schema, "{ artist(limit: 1) { artist_id name } }");
    if (!result) return fail("query");

    const char *json = pg_gql_result_json(result);
    if (!json) return fail("result_json");
    if (!strstr(json, "\"rows\"")) {
        fprintf(stderr, "c-consumer: unexpected result: %s\n", json);
        return 1;
    }
    puts("c-consumer: ok");

    pg_gql_free_result(result);
    pg_gql_free_schema(schema);
    pg_gql_close(conn);
    return 0;
}
