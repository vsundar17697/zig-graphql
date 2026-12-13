"""Compare the whole schema each role sees with v2's (G3.02, G3.05).

    zig build && python3 test/mutation/surface_compare.py

Every type v2 publishes must be published alike, apart from the differences
named in `normalize`.
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
sys.path.insert(0, str(ROOT / "test/query"))
import mutation_compare as fixture  # noqa: E402
import replay  # noqa: E402

REF = "type { kind name ofType { kind name ofType { kind name ofType { kind name } } } }"
QUERY = ("{ __schema { types { kind name fields { name args { name defaultValue %s } %s } "
         "inputFields { name defaultValue %s } enumValues { name } } } }") % (REF, REF, REF)
ROLES = {"admin": {}, "writer": {"x-hasura-role": "writer", "x-hasura-user": "u1"}}
# Streaming is out of scope.
STREAMING = ("_stream_cursor_input", "_stream_cursor_value_input", "cursor_ordering", "subscription_root")


def spelled(type_ref):
    if type_ref["kind"] == "NON_NULL":
        return spelled(type_ref["ofType"]) + "!"
    if type_ref["kind"] == "LIST":
        return "[" + spelled(type_ref["ofType"]) + "]"
    return type_ref["name"]


def members(definition):
    """One entry per field, argument list included, or enum value."""
    def typed(value):
        default = value.get("defaultValue")
        return spelled(value["type"]) + (f" = {default}" if default else "")

    out = {}
    for value in definition.get("inputFields") or []:
        out[value["name"]] = typed(value)
    for field in definition.get("fields") or []:
        arguments = sorted(f"{a['name']}: {typed(a)}" for a in field["args"])
        out[field["name"]] = f"({', '.join(arguments)}) {spelled(field['type'])}"
    for value in definition.get("enumValues") or []:
        out[value["name"]] = "="
    return out


def normalize(role, name, found):
    out = dict(found)
    # Exact numerics keep their own scalars until the scalar registry (G3.06).
    if name.endswith("_fields"):
        for key, value in out.items():
            for scalar in ("Float", "Int", "bigint", "numeric"):
                value = value.replace(f") {scalar}", ") number")
            out[key] = value
    if role == "writer":
        for key, value in list(out.items()):
            # A row filter can hide the related row, so it is nullable here.
            if value in ("() author!", "() book!"):
                out[key] = value[:-1]
            # Ordering by a related aggregate needs `allow_aggregates`.
            if name.endswith("_order_by") and key.endswith("_aggregate"):
                del out[key]
    # Declared over a column a foreign key already guarantees.
    if (role, name) == ("admin", "book") and out.get("writer") == "() author!":
        out["writer"] = "() author"
    return out


def main():
    cases = [dict(name=role, query=QUERY, headers=headers) for role, headers in ROLES.items()]
    observed = replay.run_engines(cases, fixture.METADATA, fixture.SEED, fixture.configure)
    failed = []
    for role, result in observed.items():
        types = {engine: {t["name"]: t for t in result[engine]["body"]["data"]["__schema"]["types"]}
                 for engine in ("hasura", "zig")}
        compared = 0
        for name, v2 in types["hasura"].items():
            # Scalars are G3.06's, and aggregate ordering is covered above.
            if name.startswith("__") or name.endswith(STREAMING) or v2["kind"] == "SCALAR":
                continue
            ours = types["zig"].get(name)
            if ours is None:
                if not (role == "writer" and name.endswith("_order_by")):
                    failed.append((role, name, "not published"))
                continue
            compared += 1
            want = normalize(role, name, members(v2))
            got = normalize(role, name, members(ours))
            if want != got:
                failed.append((role, name, {k: (want.get(k), got.get(k))
                                            for k in want.keys() | got.keys() if want.get(k) != got.get(k)}))
        print(f"{role}: {compared} types compared")
    for failure in failed:
        print(*failure)
    assert not failed, f"{len(failed)} types differ"
    print("schema surface comparison passed")


if __name__ == "__main__":
    main()
