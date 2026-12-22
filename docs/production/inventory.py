"""Print v2 reference candidates from an unpacked graphql-engine v2.50.3 tree."""
import csv
from pathlib import Path
import re
import sys


def excluded_area(name):
    key = name.lower()
    if re.search("scheduled_event|cron_trigger", key):
        return "excluded-scheduler"
    if re.search("websocket|_ws_|live_queries|streaming_queries|subscription", key):
        return "excluded-streaming"
    if re.search("bigquery|snowflake|redshift|clickhouse|athena", key):
        return "excluded-olap"
    return None


def inventory(root):
    docs = root / "docs/docs"
    hs = root / "server/src-lib/Hasura"
    api = hs / "Server/API"
    entries = {}

    def add(surface, name, file, group=""):
        row = entries.setdefault((surface, name), [set(), set()])
        row[0].add(str(file.relative_to(root)))
        if group:
            row[1].add(group)

    for file in sorted((docs / "api-reference/metadata-api").glob("*.mdx")):
        for name in re.findall(r"^## ([a-z][a-z0-9_]+)\b", file.read_text(), re.M):
            add("metadata", name, file, file.stem)
        if file.stem == "index":
            for name in re.findall(r"^\| (?:\[|\*\*)([a-z][a-z0-9_]+)", file.read_text(), re.M):
                add("metadata", name, file)

    file = api / "Metadata/Instances.hs"
    for name in re.findall(r'^\s*"([a-z_]+)" -> ', file.read_text(), re.M):
        add("metadata", name, file)
    file = api / "Metadata/Types.hs"
    for name in ("ReplaceMetadata", "ExportMetadata"):
        assert "RMV2" + name in file.read_text()
        add("metadata.v2", name.replace("Metadata", "_metadata").lower(), file, "manage-metadata")

    parser = api / "Backend.hs"
    blocks = re.split(r"^(\w+Commands) =\n", parser.read_text(), flags=re.M)
    commands = dict(zip(blocks[1::2], blocks[2::2]))
    for backend, prefixes in [("Postgres", ["pg", "citus", "cockroach"]),
                              ("MSSQL", ["mssql"]), ("BigQuery", ["bigquery"])]:
        file = hs / "Backends" / backend / "Instances/API.hs"
        pieces = file.read_text().split("metadataV1CommandParsers =")[1:]
        assert len(pieces) == len(prefixes)
        for prefix, piece in zip(prefixes, pieces):
            for group in re.findall(r"(\w+Commands) @", piece):
                for name in re.findall(r'commandParser(?:WithBackendKind)?\s+"([a-z_]+)"', commands[group]):
                    add("metadata", prefix + "_" + name, parser, group)
                    add("metadata", prefix + "_" + name, file)
            for name in re.findall(r'commandParser\s+"([a-z_]+)"', piece):
                add("metadata", prefix + "_" + name, file, "table-view")

    file = api / "V2Query.hs"
    for name in re.findall(r'^\s*"([a-z_]+)" -> RQ', file.read_text(), re.M):
        add("query.v2", name, file)
    if 'T.stripSuffix "_run_sql"' in file.read_text():
        add("query.v2", "<connector>_run_sql", file)
    for file in sorted((docs / "hasura-cli/commands").glob("hasura*.mdx")):
        add("cli", file.stem.replace("_", " "), file)
    file = docs / "deployment/graphql-engine-flags/reference.mdx"
    for line in file.read_text().splitlines():
        if "Env var" in line:
            for name in re.findall(r"HASURA_GRAPHQL_[A-Z_0-9]+", line):
                add("setting", name, file)

    for (surface, name), (paths, groups) in sorted(entries.items()):
        if name.startswith(("mssql_", "citus_", "cockroach_", "dc_", "<connector>")) or name in ("list_source_kinds", "get_source_kind_capabilities"):
            area = "backends"
        elif surface in ("setting", "cli"):
            area = "configuration" if surface == "setting" else "tooling"
        elif re.search("remote_|action|custom_types|webhook_transform|apollo_", name):
            area = "extensions"
        elif "event" in name:
            area = "events"
        elif re.search("function|computed|logical_model|native_query", name):
            area = "postgres"
        elif re.search("query_tags|opentelemetry|metrics", name):
            area = "observability"
        elif re.search("permission|inherited_role|introspection|api_limits|tls_allowlist", name):
            area = "policy"
        elif re.search("rest_endpoint|collection|allowlist", name):
            area = "operations"
        else:
            area = "control"
        origin = ("both" if len({x.split("/")[0] for x in paths}) > 1
                  else "source" if any(x.startswith("server/") for x in paths) else "docs")
        yield surface, name, excluded_area(name) or area, origin, ",".join(sorted(groups)), ",".join(sorted(paths))


if __name__ == "__main__":
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow(["surface", "name", "area", "origin", "families", "reference_paths"])
    writer.writerows(inventory(Path(sys.argv[1])))
