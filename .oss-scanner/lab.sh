#!/usr/bin/env bash
# A server to attack, in the scan's image and without a network: examples/photos on PostgreSQL 16.
#   .oss-scanner/lab.sh start          http://127.0.0.1:8080, management on 8081
#   .oss-scanner/lab.sh token <user>   a token for alice, mira, nils (a private account) or anybody else
#   .oss-scanner/lab.sh stop
#   .oss-scanner/lab.sh test           the integration tests, on a database of their own
# The secrets below are for this alone. Run it as root, and not where port 15432 is in use.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state=/tmp/pg-gql-lab
bin=/usr/lib/postgresql/16/bin
export PGHOST=127.0.0.1 PGPORT=15432 PGUSER=pggql PGPASSWORD=pggql
signing=lab-signing-key-lab-signing-key-0123
admin=lab-admin-secret-lab-admin-secret-0123

database() {
  if ! pg_isready -q; then
    mkdir -p "$state" && chown postgres "$state"
    [ -d "$state/data" ] || su postgres -c "$bin/initdb -D $state/data -U pggql --auth=trust" >/dev/null
    su postgres -c "$bin/pg_ctl -D $state/data -o '-p $PGPORT -k $state -c listen_addresses=127.0.0.1' -l $state/postgres.log -w start" >/dev/null
  fi
  psql -q -d postgres -c "DROP DATABASE IF EXISTS pggql WITH (FORCE)" -c "CREATE DATABASE pggql"
}

server_stop() {
  [ -f "$state/pid" ] || return 0
  local pid; pid="$(cat "$state/pid")"
  rm -f "$state/pid"
  kill "$pid" 2>/dev/null || return 0
  for _ in $(seq 100); do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.1; done
  kill -9 "$pid" 2>/dev/null || true
}

case "${1:-}" in
  start)
    server_stop
    database
    cd "$root/examples/photos"
    pg_gql="$root/zig-out/bin/pg-gql"
    "$pg_gql" setup project/tenancy.json dev/targets.json >/dev/null
    "$pg_gql" migrate project/tenancy.json dev/targets.json migrations >/dev/null
    "$pg_gql" seed project/tenancy.json dev/targets.json dev/seeds >/dev/null
    env PG_GQL_DB_HOST=$PGHOST PG_GQL_DB_PORT=$PGPORT PG_GQL_DB_USER=pggql PG_GQL_DB_PASSWORD=pggql PG_GQL_DB_NAME=pggql \
      PG_GQL_METADATA_FILE=project/metadata.json PG_GQL_ADMIN_SECRET=$admin PG_GQL_MANAGEMENT_PORT=8081 \
      PG_GQL_JWT_ISSUER=lab PG_GQL_JWT_AUDIENCE=app PG_GQL_JWT_HS256_KEY=$signing \
      PG_GQL_JWT_CLAIMS='{"map": {"x-hasura-allowed-roles": {"path": "$.groups"}, "x-hasura-default-role": "user", "x-hasura-user-id": {"path": "$.sub"}}}' \
      setsid "$root/zig-out/bin/pg-gql-server" >"$state/server.log" 2>&1 </dev/null &
    echo $! >"$state/pid"
    for _ in $(seq 100); do
      if curl -fs http://127.0.0.1:8080/readyz >/dev/null 2>&1; then
        echo "http://127.0.0.1:8080 is ready; its log is $state/server.log; admin secret $admin"
        exit 0
      fi
      sleep 0.2
    done
    cat "$state/server.log" >&2
    exit 1 ;;
  token)
    part() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
    now=$(date +%s)
    body="$(printf '{"alg":"HS256","typ":"JWT"}' | part).$(jq -cn --arg sub "${2:?a user}" --argjson now "$now" \
      '{iss: "lab", aud: "app", sub: $sub, groups: ["user"], iat: $now, exp: ($now + 86400)}' | tr -d '\n' | part)"
    echo "$body.$(printf %s "$body" | openssl dgst -sha256 -hmac "$signing" -binary | part)" ;;
  stop)
    server_stop
    if [ -d "$state/data" ]; then su postgres -c "$bin/pg_ctl -D $state/data -m fast -w stop" >/dev/null || true; fi ;;
  test)
    server_stop
    database
    psql -q -d pggql -v ON_ERROR_STOP=1 -f "$root/test/fixtures/seed.sql"
    cd "$root"
    status=0; zig build test-integration || status=$?
    "$0" stop
    exit "$status" ;;
  *) sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
