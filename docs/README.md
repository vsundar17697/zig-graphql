# Documentation

New here? Start with [getting started](getting-started.md). It takes about ten minutes
once the tools are installed.

## Learn

- [Getting started](getting-started.md): a server, a query, and a role that sees less.
- [Photos](../examples/photos/README.md): a small Instagram with sign-in, private accounts and live comments.
- [Reservations](../examples/reservations): an application with a business rule of its own, in Zig.
- [What to use it for, and what not](../README.md#what-to-use-it-for).

## Build

- [Tables, relationships and functions](guides/schema.md)
- [Roles and permissions](guides/permissions.md)
- [Authentication](guides/authentication.md), and [settings for each provider](../examples/auth/README.md)
- [All guides](guides/README.md)

## Operate

- [Deployment](operations/deployment.md): before the first request, upgrades, restores, failover.
- [Managing metadata](operations/metadata.md): change what is served without a restart.
- [The HTTP server and its limits](operations/http-server.md)
- [Poolers, replicas and rotated secrets](operations/scaling.md)
- [Telemetry](operations/telemetry.md): traces, metrics, logs and the audit record.
- [Operator access](operations/operators.md), and [the console](../console/README.md)

## Look up

- [Settings](reference/configuration.md)
- [Commands](reference/cli.md)
- [What is served, and what is not](standard.md)
- [Modules](modules.md) and [embedding](embedding.md), from Zig or C

## Move from Hasura v2

- [Importing a project](importing.md), its clients and the cutover
- [The market, feature by feature](feature-comparison.md)
- [Performance against Hasura v2](../BRAG.md), and [an assessment of both](production/assessment.md)

## Understand and contribute

- [The way to 1.0](roadmap.md): what is left, who does it, and when it is done
- [Architecture](architecture.md)
- [Decisions](decisions/README.md): why it is built so, with the tests that hold each.
  [Twelve are still to be made](decisions/open.md)
- [What is tested](testing.md), and what is not
- [Contributing](../CONTRIBUTING.md)

**For maintainers.** [`production/`](production/README.md) has the specifications the project is
built by, [measurements](production/performance.md) and a journal. [`archive/`](archive/README.md)
has plans that were replaced.
