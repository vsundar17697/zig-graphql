# What Anthropic's OSS Scanner builds and looks at (https://github.com/anthropics/oss-scanner).
# Not the image that ships: that is ../Dockerfile.
#   docker build -f .oss-scanner/Dockerfile -t pg-gql-scan .
# The scan has no network, so all it needs is fetched and built here.
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gcc git gdb jq libc6-dev libpq-dev openssl postgresql-16 procps python3 python3-pip \
    && rm -rf /var/lib/apt/lists/*
COPY deploy/container/zig.txt /tmp/zig.txt
RUN pip install --break-system-packages --no-cache-dir --no-deps --require-hashes -r /tmp/zig.txt \
    && printf '#!/bin/sh\nexec python3 -m ziglang "$@"\n' > /usr/local/bin/zig && chmod +x /usr/local/bin/zig

COPY . /src
WORKDIR /src
# Debug: symbols, and every safety check on. A release is built with -Doptimize=safe, which keeps the checks.
RUN zig build
# Both suites run, which also leaves them compiled for the scan. Neither stops the build.
RUN zig build test || echo "WARNING: unit tests failed"
RUN .oss-scanner/lab.sh test || echo "WARNING: integration tests failed"
