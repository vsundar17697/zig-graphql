/* External C consumer: compiled by the system C compiler against the installed
 * header and shared library only. Runs under scripts/embedding-test.sh, which
 * creates the embed_* tables. */
#define _POSIX_C_SOURCE 200809L
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <pg_gql.h>

#define CALLERS 8
#define ROUNDS 25

static const char *env_or(const char *name, const char *fallback) {
    const char *v = getenv(name);
    return v && *v ? v : fallback;
}

static void require(int ok, const char *stage) {
    if (ok) return;
    fprintf(stderr, "c-consumer: %s: %s\n", stage, pg_gql_last_error());
    exit(1);
}

static PgGqlConnection *connect_fixture(void) {
    PgGqlConnection *conn = pg_gql_connect(
        env_or("PGGQL_TEST_HOST", "127.0.0.1"),
        (uint16_t)atoi(env_or("PGGQL_TEST_PORT", "15432")),
        "pggql", "pggql", "pggql");
    require(conn != NULL, "connect");
    return conn;
}

static char *read_file(const char *path) {
    FILE *file = fopen(path, "rb");
    require(file != NULL, path);
    static char buffers[2][4096];
    static int next;
    char *text = buffers[next++ % 2];
    size_t length = fread(text, 1, sizeof buffers[0] - 1, file);
    text[length] = 0;
    fclose(file);
    return text;
}

/* Runs one call and checks the result holds `wanted` and not `unwanted`. */
static void expect(PgGqlQueryResult *result, const char *wanted, const char *unwanted, const char *stage) {
    require(result != NULL, stage);
    const char *json = pg_gql_result_json(result);
    require(json != NULL, stage);
    if (!strstr(json, wanted) || (unwanted && strstr(json, unwanted))) {
        fprintf(stderr, "c-consumer: %s: unexpected %s\n", stage, json);
        exit(1);
    }
    pg_gql_free_result(result);
}

struct caller {
    PgGqlSchema *schema; /* shared and read-only */
    int user;
};

/* Each thread has its own connection and only ever sees its own rows. */
static void *call(void *argument) {
    struct caller *caller = argument;
    PgGqlConnection *conn = connect_fixture();
    char claims[64], mutation[128], mine[64];
    snprintf(claims, sizeof claims, "{\"x-hasura-user-id\":\"%d\"}", caller->user);
    snprintf(mine, sizeof mine, "c-%d", caller->user);
    snprintf(mutation, sizeof mutation,
             "mutation{insert_embed_note(objects:[{body:\"%s\"}]){affected_rows}}", mine);
    for (int round = 0; round < ROUNDS; round++) {
        expect(pg_gql_mutate_graphql_as(conn, caller->schema, "owner", claims, mutation),
               "\"affected_rows\":1", NULL, "concurrent insert");
        PgGqlQueryResult *result =
            pg_gql_query_graphql_as(conn, caller->schema, "owner", claims, "{embed_note{body owner_id}}");
        require(result != NULL, "concurrent read");
        const char *json = pg_gql_result_json(result);
        int rows = 0;
        for (const char *at = json; (at = strstr(at, "\"body\"")); at++) rows++;
        require(rows == round + 1 && strstr(json, mine), "concurrent isolation");
        pg_gql_free_result(result);
    }
    pg_gql_close(conn);
    return NULL;
}

static void *call_little(void *argument) {
    *(const char **)argument = pg_gql_last_error();
    return NULL;
}

struct slow {
    PgGqlConnection *conn;
    PgGqlSchema *schema;
    atomic_int finished;
    int refused;
};

static void *call_slow(void *argument) {
    struct slow *slow = argument;
    PgGqlQueryResult *result = pg_gql_mutate_graphql_as(
        slow->conn, slow->schema, "owner", "{\"x-hasura-user-id\":\"1\"}",
        "mutation{insert_embed_note(objects:[{body:\"slow\"}]){affected_rows}}");
    slow->refused = result == NULL;
    if (result) pg_gql_free_result(result);
    atomic_store(&slow->finished, 1);
    return NULL;
}

int main(int argc, char **argv) {
    require(argc == 3, "usage: consumer owner.json auditor.json");
    /* Verification fails closed: the fixture offers no TLS. */
    require(!pg_gql_connect_verified("127.0.0.1", (uint16_t)atoi(env_or("PGGQL_TEST_PORT", "15432")),
                                     "pggql", "pggql", "pggql", argv[1]),
            "unverified connection accepted");
    /* The library leaves the stacks of the program's threads alone. */
    pthread_attr_t small;
    pthread_t little;
    const char *said = NULL;
    require(pthread_attr_init(&small) == 0 && pthread_attr_setstacksize(&small, 256 * 1024) == 0, "small stack");
    require(pthread_create(&little, &small, call_little, &said) == 0, "a thread of 256 KB");
    pthread_join(little, NULL);
    require(said != NULL, "called from a thread of 256 KB");
    PgGqlConnection *conn = connect_fixture();
    /* Two engines: the same role name means different things in each. */
    PgGqlSchema *owner = pg_gql_load_project(conn, read_file(argv[1]));
    require(owner != NULL, "load owner");
    PgGqlSchema *auditor = pg_gql_load_project(conn, read_file(argv[2]));
    require(auditor != NULL, "load auditor");
    const char *user = "{\"x-hasura-user-id\":\"1\"}";

    expect(pg_gql_query_graphql_as(conn, owner, "owner", user,
                                   "{embed_note{body embed_line_by_note_id{text}}}"),
           "\"first\"", "hidden", "nested read");
    expect(pg_gql_query_graphql_as(conn, owner, "owner", user, "{embed_line{text note{body}}}"),
           "\"mine\"", "theirs", "nested parent read");
    expect(pg_gql_mutate_graphql_as(conn, owner, "owner", user,
                                    "mutation{update_embed_note(where:{},_set:{body:\"edited\"}){affected_rows}}"),
           "\"affected_rows\":1", NULL, "filtered update");
    expect(pg_gql_query_graphql(conn, owner, "{embed_note(where:{owner_id:{_eq:2}}){body}}"),
           "\"theirs\"", NULL, "other owner untouched");

    require(!pg_gql_mutate_graphql_as(conn, owner, "owner", user,
                                      "mutation{insert_embed_note(objects:[{body:\"x\",owner_id:2}]){affected_rows}}"),
            "forged owner accepted");
    require(!pg_gql_query_graphql_as(conn, auditor, "owner", user, "{embed_note{body}}"),
            "auditor read a hidden column");
    require(!pg_gql_mutate_graphql_as(conn, auditor, "owner", user,
                                      "mutation{delete_embed_note(where:{}){affected_rows}}"),
            "auditor wrote");
    expect(pg_gql_query_graphql_as(conn, auditor, "owner", user, "{embed_note{embed_note_id}}"),
           "\"embed_note_id\":1", "body", "auditor read");
    expect(pg_gql_mutate_graphql_as(conn, owner, "owner", user,
                                    "mutation{delete_embed_note(where:{}){affected_rows}}"),
           "\"affected_rows\":1", NULL, "filtered delete");

    pthread_t threads[CALLERS];
    struct caller callers[CALLERS];
    for (int i = 0; i < CALLERS; i++) {
        callers[i] = (struct caller){.schema = owner, .user = 10 + i};
        require(pthread_create(&threads[i], NULL, call, &callers[i]) == 0, "thread");
    }
    for (int i = 0; i < CALLERS; i++) pthread_join(threads[i], NULL);

    /* Shutting down with a call in flight: cancel until it returns, join, close. */
    struct slow slow = {.conn = connect_fixture(), .schema = owner};
    pthread_t running;
    time_t started = time(NULL);
    require(pthread_create(&running, NULL, call_slow, &slow) == 0, "thread");
    while (!atomic_load(&slow.finished)) {
        nanosleep(&(struct timespec){.tv_nsec = 50 * 1000 * 1000}, NULL);
        pg_gql_cancel(slow.conn);
    }
    pthread_join(running, NULL);
    require(slow.refused && time(NULL) - started < 10, "cancel");
    pg_gql_close(slow.conn);
    expect(pg_gql_query_graphql(conn, owner, "{embed_note(where:{body:{_eq:\"slow\"}}){body}}"),
           "\"rows\":[]", NULL, "cancelled write left nothing");

    /* One tenant: every call needs a current member of it. */
    PgGqlSchema *tenanted = pg_gql_load_project(conn, read_file(argv[1]));
    require(tenanted != NULL, "load tenanted");
    require(pg_gql_require_tenancy(tenanted, "{}") != 0, "empty manifest accepted");
    require(pg_gql_require_tenancy(tenanted,
                "{\"project\":\"fixture\",\"isolation\":\"database\",\"serves\":\"north\","
                "\"tenants\":[{\"id\":\"north\",\"target\":\"main\",\"epoch\":1}],"
                "\"members\":[{\"issuer\":\"host\",\"subject\":\"ann\",\"tenant\":\"north\",\"roles\":[\"owner\"]}]}") == 0,
            "require tenancy");
    const char *ann = "{\"iss\":\"host\",\"sub\":\"ann\",\"x-hasura-user-id\":\"2\"}";
    expect(pg_gql_query_graphql_as(conn, tenanted, "owner", ann, "{embed_note{body}}"),
           "\"theirs\"", NULL, "member read");
    require(!pg_gql_query_graphql(conn, tenanted, "{embed_note{body}}"), "operator read without a tenant");
    require(!pg_gql_query_graphql_as(conn, tenanted, "owner", "{\"x-hasura-user-id\":\"2\"}", "{embed_note{body}}"),
            "read without an identity");
    require(!pg_gql_query_graphql_as(conn, tenanted, "owner",
                                     "{\"iss\":\"host\",\"sub\":\"bob\",\"x-hasura-user-id\":\"2\"}",
                                     "{embed_note{body}}"),
            "read by a stranger");
    require(!pg_gql_mutate_graphql_as(conn, tenanted, "owner",
                                      "{\"iss\":\"host\",\"sub\":\"ann\",\"x-hasura-user-id\":\"2\","
                                      "\"x-hasura-tenant-id\":\"south\"}",
                                      "mutation{delete_embed_note(where:{}){affected_rows}}"),
            "wrote to another tenant");
    pg_gql_free_schema(tenanted);

    /* Results do not borrow from the schema or the connection. */
    PgGqlQueryResult *kept = pg_gql_query_graphql_as(conn, owner, "owner", "{\"x-hasura-user-id\":\"2\"}",
                                                     "{embed_note{body}}");
    require(kept != NULL, "kept result");
    pg_gql_free_schema(auditor);
    pg_gql_free_schema(owner);
    pg_gql_close(conn);
    expect(kept, "\"theirs\"", NULL, "result after shutdown");

    puts("c-consumer: ok");
    return 0;
}
