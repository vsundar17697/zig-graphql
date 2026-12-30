# The server and the `pg-gql` command, on a base that gets libpq and TLS fixes.
#   docker build -t pg-gql .
# Rebuild for them: nothing here updates itself.
ARG BASE=ubuntu:24.04
ARG NODE=node:22-bookworm-slim

FROM ${NODE} AS console
WORKDIR /console
COPY console/package.json console/package-lock.json ./
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY console ./
RUN npm run build

FROM ${BASE} AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libpq-dev python3-pip
COPY deploy/container/zig.txt /tmp/zig.txt
RUN pip install --break-system-packages --no-cache-dir --no-deps --require-hashes -r /tmp/zig.txt
WORKDIR /src
COPY build.zig build.zig.zon .zig-version ./
COPY src src
COPY test test
COPY examples examples
# Any CPU of the architecture runs it, not only the one that built it.
RUN python3 -m ziglang build -Doptimize=safe -Dcpu=baseline -p /out
COPY scripts/parts.py scripts/
COPY console/package-lock.json console/
COPY --from=console /console/dist/licenses.txt console/dist/
RUN python3 scripts/parts.py >/out/sbom.cdx.json

FROM ${BASE}
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libpq5 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /out/bin/pg-gql-server /out/bin/pg-gql /usr/local/bin/
# Served where PG_GQL_CONSOLE_DIR names it.
COPY --from=console /console/dist /usr/share/pg-gql/console
COPY LICENSE THIRD_PARTY_NOTICES.md /usr/share/doc/pg-gql/
# Of what is added here. Ubuntu's packages are in the list that dpkg keeps.
COPY --from=build /out/sbom.cdx.json /usr/share/doc/pg-gql/
LABEL org.opencontainers.image.licenses=Apache-2.0
# A number, so that Kubernetes can check runAsNonRoot.
USER 65532:65532
ENV PG_GQL_LISTEN_HOST=0.0.0.0
EXPOSE 8080
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=10s --timeout=3s --start-period=20s \
    CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${PG_GQL_LISTEN_PORT:-8080} && printf 'GET /healthz HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n' >&3 && read -r _ status _ <&3 && [ \"$status\" = 200 ]"]
ENTRYPOINT ["pg-gql-server"]
