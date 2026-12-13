/* pg_gql_connect_verified against scripts/tls-test.sh: the right name
 * connects, a name the certificate does not carry is refused. */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>

#include <pg_gql.h>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    uint16_t port = (uint16_t)atoi(argv[1]);
    PgGqlConnection *conn = pg_gql_connect_verified("localhost", port, "pggql", "pggql", "pggql", argv[2]);
    if (!conn) {
        fprintf(stderr, "c-tls: %s\n", pg_gql_last_error());
        return 1;
    }
    pg_gql_close(conn);
    setenv("PGHOSTADDR", "127.0.0.1", 1);
    if (pg_gql_connect_verified("db.invalid", port, "pggql", "pggql", "pggql", argv[2])) {
        fprintf(stderr, "c-tls: accepted a certificate for another host\n");
        return 1;
    }
    puts("c-tls: ok");
    return 0;
}
