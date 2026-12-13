#!/usr/bin/env bash
# Run the integration suite against a disposable TLS-only PostgreSQL container,
# once negotiating TLS 1.3 and once with the server pinned to TLS 1.2.
# Local equivalent of the CI tls-integration job. Needs docker and openssl.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
certs="$(mktemp -d)"
name="pggql-tls-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$certs"' EXIT
./test/tls/gen-certs.sh "$certs" >/dev/null

for version in TLSv1.3 TLSv1.2; do
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" -p 127.0.0.1::5432 \
    -e POSTGRES_USER=pggql -e POSTGRES_DB=pggql -e POSTGRES_HOST_AUTH_METHOD=trust \
    -v "$certs:/certs:ro" -v "$root/test/tls/pg_hba.tls.conf:/certs-hba.conf:ro" \
    -v "$root/test/fixtures:/docker-entrypoint-initdb.d:ro" \
    --entrypoint bash postgres:16 -c "
      install -o postgres -g postgres -m 0600 /certs/server.key /tmp/server.key &&
      install -o postgres -g postgres -m 0644 /certs/server.crt /tmp/server.crt &&
      install -o postgres -g postgres -m 0644 /certs-hba.conf /tmp/pg_hba.conf &&
      exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/server.crt \
        -c ssl_key_file=/tmp/server.key -c hba_file=/tmp/pg_hba.conf \
        -c ssl_max_protocol_version=$version" >/dev/null
  port="$(docker port "$name" 5432/tcp | head -1 | sed 's/.*://')"
  # The init-time server listens on the Unix socket only, so a TCP probe
  # succeeds once seeding has finished.
  for _ in $(seq 60); do
    docker exec "$name" pg_isready -q -h 127.0.0.1 && break
    sleep 1
  done
  if docker exec "$name" psql "host=127.0.0.1 user=pggql dbname=pggql sslmode=disable" -c 'SELECT 1' >/dev/null 2>&1; then
    echo "server accepted a plaintext connection" >&2
    exit 1
  fi
  echo "== $version on port $port"
  PGGQL_TEST_HOST=localhost PGGQL_TEST_PORT="$port" PGGQL_TEST_SSLMODE=verify-full \
    PGGQL_TEST_SSLROOTCERT="$certs/ca.crt" PGGQL_TEST_EXPECT_TLS_VERSION="$version" \
    zig build test-integration --summary all
done
echo "TLS 1.3 and 1.2 passed"
