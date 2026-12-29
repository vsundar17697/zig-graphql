"""Random queries over the shop, asked of both engines, as an administrator and as
a role with rules. They nest relationships of every shape, filter by every type
at any depth, order by columns, relations and aggregates, page, take distinct
rows, aggregate, and pass arguments as literals or variables. What the two
disagree on is cut down to the least query that still shows it.

    zig build && python3 test/query/random_compare.py [--cases 2000] [--seed 1]

A failure names its seed and its number; `--seed S --only N` asks that one again.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import random
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from engines import Name, literal, run, same  # noqa: E402
import shop  # noqa: E402

DIRECTIONS = [Name(name) for name in ("asc", "desc", "asc_nulls_first", "asc_nulls_last", "desc_nulls_first", "desc_nulls_last")]
PATTERNS = {"like": ["%a%", "S-%", "_n%", "n_"], "similar": ["(Ann|bob)%", "S-[1-3]"], "regex": ["^[A-C]", "n", "[0-9]$"]}
JSON = {"_contains": [{"c": "red"}, {"mail": True}, {}, [1]], "_contained_in": [{"c": "red", "w": [], "x": 1}, {"mail": True, "n": 1}],
        "_has_key": ["c", "mail", "zz"], "_has_keys_any": [["w", "n"], []], "_has_keys_all": [["c", "w"], []]}
KIND = "kind name ofType { kind name ofType { kind name ofType { kind name } } }"
INTROSPECTION = "{ __schema { types { name kind fields { name args { name } type { %s } } inputFields { name type { %s } } } } }" % (KIND, KIND)


def base(kind):
    """The name of a type under its wrappers, and whether it is a list."""
    listed = False
    while kind.get("ofType"):
        listed = listed or kind["kind"] == "LIST"
        kind = kind["ofType"]
    return kind["name"], listed


class Shape:
    """What a role may ask, read from v2's schema, and the values stored."""

    def __init__(self, engines, headers):
        types = {one["name"]: one for one in engines.ask(INTROSPECTION, headers=headers)[0]["data"]["__schema"]["types"]}
        roots = {field["name"] for field in types["query_root"]["fields"]}
        self.columns, self.relations, self.aggregates, self.operators, self.results, self.arrays = {}, {}, {}, {}, {}, {}
        for table in shop.PRIMARY:
            if table not in roots:
                continue
            self.columns[table], self.relations[table], self.aggregates[table] = {}, {}, {}
            for field in types[table]["fields"]:
                target, listed = base(field["type"])
                if field["name"].endswith("_aggregate"):
                    self.aggregates[table][field["name"]] = target[:-len("_aggregate")]
                elif target in shop.PRIMARY:
                    self.relations[table][field["name"]] = (target, listed)
                else:
                    self.columns[table][field["name"]], self.arrays[table, field["name"]] = target, listed
            compared = {field["name"]: base(field["type"])[0] for field in types[table + "_bool_exp"]["inputFields"]}
            self.operators[table] = {column: [one["name"] for one in types[compared[column]]["inputFields"]] for column in self.columns[table]}
            fields = types.get(table + "_aggregate_fields")
            # PostgreSQL 16 has no least or greatest uuid, though v2 offers it.
            self.results[table] = {} if not fields or table + "_aggregate" not in roots else {
                one["name"]: [field["name"] for field in types[base(one["type"])[0]]["fields"] if base(field["type"])[0] != "uuid"]
                for one in fields["fields"] if one["name"] != "count"}
        # An administrator's rows: a role is asked for values it may not see, too.
        self.values = {}
        for table, columns in self.columns.items():
            rows = engines.ask("{ %s { %s } }" % (table, " ".join(columns)))[0]["data"][table]
            for column in columns:
                self.values[table, column] = [row[column] for row in rows if row[column] is not None]
        self.roots = [table for table in self.columns]


class Maker:
    """One random query. Its parts are plain dicts and lists, so that `smaller`
    can leave any of them out; `written` turns them into GraphQL."""

    def __init__(self, shape, rng):
        self.shape, self.rng = shape, rng

    def some(self, items, most):
        items = list(items)
        return self.rng.sample(items, min(len(items), self.rng.randint(0, most)))

    def comparison(self, table, column):
        operator = self.rng.choice(self.shape.operators[table][column])
        values = self.shape.values[table, column]
        for word, patterns in PATTERNS.items():
            if operator.endswith(word):
                return {operator: self.rng.choice(patterns)}
        if operator == "_is_null":
            return {operator: self.rng.random() < 0.5}
        if operator in JSON and self.shape.columns[table][column] == "jsonb":
            return {operator: self.rng.choice(JSON[operator])}
        if operator.startswith(("_cast", "_jsonb")) or not values:
            return {"_is_null": False}
        listed = isinstance(values[0], (list, dict))
        if operator in ("_in", "_nin"):  # v2 fails on lists of arrays and of jsonb
            return {operator: self.rng.sample(values, min(len(values), self.rng.randint(0, 3)))} if not listed and \
                self.shape.columns[table][column] != "jsonb" else {"_eq": self.rng.choice(values)}
        return {operator: self.rng.choice(values)}

    def where(self, table, depth=0):
        roll, relations = self.rng.random(), self.shape.relations[table]
        if depth < 4 and roll < 0.12:
            return {self.rng.choice(["_and", "_or"]): [self.where(table, depth + 1) for _ in range(self.rng.randint(0, 3))]}
        if depth < 4 and roll < 0.2:
            return {"_not": self.where(table, depth + 1)}
        if depth < 4 and roll < 0.42 and relations:
            name, (target, _) = self.rng.choice(sorted(relations.items()))
            return {name: self.where(target, depth + 1)}
        if depth < 3 and roll < 0.52 and self.shape.aggregates[table]:
            name, target = self.rng.choice(sorted(self.shape.aggregates[table].items()))
            count = {"predicate": {self.rng.choice(["_eq", "_neq", "_gt", "_gte", "_lt", "_lte"]): self.rng.randint(0, 4)}}
            if self.rng.random() < 0.4:
                count["filter"] = self.where(target, depth + 1)
            if self.rng.random() < 0.3:
                count["arguments"] = [Name(self.rng.choice(sorted(self.shape.columns[target])))]
            return {name: {"count": count}}
        return {column: self.comparison(table, column) for column in self.some(self.shape.columns[table], 2)}

    def order(self, table, depth=0):
        roll, relations = self.rng.random(), {k: v for k, v in self.shape.relations[table].items() if not v[1]}
        if depth < 3 and roll < 0.25 and relations:
            name, (target, _) = self.rng.choice(sorted(relations.items()))
            return {name: self.order(target, depth + 1)}
        if roll < 0.45 and self.shape.aggregates[table]:
            name, target = self.rng.choice(sorted(self.shape.aggregates[table].items()))
            functions = {k: v for k, v in self.shape.results.get(target, {}).items() if v}
            if functions and self.rng.random() < 0.6:
                function = self.rng.choice(sorted(functions))
                return {name: {function: {self.rng.choice(functions[function]): self.rng.choice(DIRECTIONS)}}}
            return {name: {"count": self.rng.choice(DIRECTIONS)}}
        # v2 fails on an order by a related row's array when one is empty.
        columns = [name for name in sorted(self.shape.columns[table]) if depth == 0 or not self.shape.arrays[table, name]]
        return {self.rng.choice(columns): self.rng.choice(DIRECTIONS)}

    def arguments(self, table):
        out = {}
        if self.rng.random() < 0.6:
            out["where"] = self.where(table)
        if self.rng.random() < 0.5:
            # v2 fails on two orders by one aggregate relationship: each is used once.
            orders = [self.order(table) for _ in range(self.rng.randint(1, 3))]
            out["order_by"] = [order for index, order in enumerate(orders) if "_aggregate" not in str(order)
                               or not any("_aggregate" in str(other) for other in orders[:index])]
        if self.rng.random() < 0.15:
            out["distinct_on"] = [Name(name) for name in self.rng.sample(sorted(self.shape.columns[table]), self.rng.randint(1, 2))]
        if self.rng.random() < 0.3:
            out["limit"] = self.rng.randint(0, 5)
        if self.rng.random() < 0.15:
            out["offset"] = self.rng.randint(0, 3)
        return out

    def rows(self, table, name, depth, listed=True):
        node = {"table": table, "name": name, "columns": self.some(self.shape.columns[table], 4), "nested": []}
        if listed:
            node["arguments"] = self.arguments(table)
            node["variables"] = self.some(node["arguments"], 1)
        if depth < 4:
            for relation, (target, many) in self.some(self.shape.relations[table].items(), 2 if depth < 2 else 1):
                node["nested"].append(self.rows(target, relation, depth + 1, many))
            for relation, target in self.some(self.shape.aggregates[table].items(), 1):
                if self.rng.random() < 0.5:
                    node["nested"].append(self.aggregate(target, relation, depth + 1))
        return node

    def aggregate(self, table, name, depth):
        node = {"table": table, "name": name, "arguments": self.arguments(table), "variables": [], "summaries": [], "nested": []}
        for function, columns in self.some(self.shape.results[table].items(), 3):
            node["summaries"] += [[function, column] for column in self.some(columns, 2)]
        for column in self.some(self.shape.columns[table], 1):
            node["summaries"].append(["count", column, self.rng.random() < 0.5])
        if self.rng.random() < 0.5:
            node["nodes"] = self.rows(table, "nodes", depth + 1, False)
        return node

    def query(self):
        roots = []
        for _ in range(self.rng.choice([1, 1, 1, 2])):
            table = self.rng.choice(self.shape.roots)
            if self.shape.results[table] and self.rng.random() < 0.25:
                roots.append(self.aggregate(table, table + "_aggregate", 0))
            elif self.rng.random() < 0.1 and all(self.shape.values.get((table, key)) for key in shop.PRIMARY[table]):
                root = self.rows(table, table + "_by_pk", 0, False)
                root["key"] = {key: self.rng.choice(self.shape.values[table, key]) for key in shop.PRIMARY[table]}
                roots.append(root)
            else:
                roots.append(self.rows(table, table, 0))
        return roots


def written(roots):
    """The document and its variables. Every list is given a whole order here,
    whatever was left out of the query, so the two answers can be compared."""
    declared, variables, count = [], {}, [0]

    def called(node):
        arguments = dict(node.get("key") or node.get("arguments", {}))
        if "arguments" in node:
            distinct = arguments.get("distinct_on", [])
            arguments["order_by"] = [{str(column): Name("asc")} for column in distinct] + arguments.get("order_by", []) + [
                {column: Name("asc")} for column in shop.PRIMARY[node["table"]]]
        kinds = {"where": node["table"] + "_bool_exp", "order_by": f"[{node['table']}_order_by!]", "limit": "Int", "offset": "Int",
                 "distinct_on": f"[{node['table']}_select_column!]"}
        for name in node.get("variables", []):
            if name in arguments:
                variable = f"v{len(declared)}"
                declared.append(f"${variable}: {kinds[name]}")
                variables[variable] = arguments[name]
                arguments[name] = Name("$" + variable)
        return "(%s)" % ", ".join(f"{name}: {literal(value)}" for name, value in arguments.items()) if arguments else ""

    def fields(node):
        out = list(node["columns"]) + [field(child) for child in node["nested"]]
        return " ".join(out or ["__typename"])

    def field(node, alias=True):
        count[0] += 1
        prefix = f"f{count[0]}: " if alias else ""
        if "summaries" not in node:
            return f"{prefix}{node['name']}{called(node)} {{ {fields(node)} }}"
        shown = ["count"]
        for index, summary in enumerate(node["summaries"]):
            if summary[0] == "count":
                shown.append(f"c{index}: count(columns: {summary[1]}, distinct: {literal(summary[2])})")
            else:
                shown.append(f"s{index}: {summary[0]} {{ {summary[1]} }}")
        nodes = " " + field(node["nodes"], False) if node.get("nodes") else ""
        return f"{prefix}{node['name']}{called(node)} {{ aggregate {{ {' '.join(shown)} }}{nodes} }}"

    body = " ".join(field(root) for root in roots)
    return ("query(%s) " % ", ".join(declared) if declared else "") + "{ " + body + " }", variables


def smaller(part, key=None):
    """Every way to leave one thing out of a query."""
    if isinstance(part, dict):
        for name, value in part.items():
            if name in ("table", "name", "columns", "nested", "summaries", "key", "predicate") or (name == "arguments" and "table" in part):
                pass
            else:
                yield {k: v for k, v in part.items() if k != name}
            for less in smaller(value, name):
                yield {**part, name: less}
    elif isinstance(part, list) and key != "summary":
        for index, value in enumerate(part):
            yield part[:index] + part[index + 1:]
        for index, value in enumerate(part):
            if isinstance(value, (dict, list)) and key != "summaries":
                for less in smaller(value, "item"):
                    yield part[:index] + [less] + part[index + 1:]


def main():
    options = argparse.ArgumentParser()
    options.add_argument("--cases", type=int, default=2000)
    options.add_argument("--seed", type=int, default=1)
    options.add_argument("--only", type=int)
    options.add_argument("--refused", action="store_true", help="show what both refuse")
    given = options.parse_args()

    def observe(engines):
        shapes = [(None, Shape(engines, None)), (shop.BUYER, Shape(engines, shop.BUYER))]

        def disagree(roots, headers):
            document, variables = written(roots)
            v2, ours = engines.ask(document, variables, headers)
            refused = "errors" in v2 and "errors" in ours
            if refused and given.refused:
                print("refused", document, json.dumps(variables), json.dumps(v2["errors"][0])[:420], json.dumps(ours["errors"][0])[:200], sep="\n  ")
            return None if refused or same(v2, ours) else (document, variables, v2, ours), refused

        def one(number):
            headers, shape = shapes[number % 2]
            roots = Maker(shape, random.Random(f"{given.seed}/{number}")).query()
            return number, headers, roots, *disagree(roots, headers)

        numbers = range(given.cases) if given.only is None else [given.only]
        with ThreadPoolExecutor(8) as pool:
            results = list(pool.map(one, numbers))
        found = [(number, headers, roots) for number, headers, roots, differs, _ in results if differs]
        for number, headers, roots in found[:12]:
            tried, again = 0, True
            while again and tried < 400:
                again = False
                for less in smaller(roots):
                    tried += 1
                    if less and disagree(less, headers)[0]:
                        roots, again = less, True
                        break
            document, variables, v2, ours = disagree(roots, headers)[0]
            print(f"DIFFERS --seed {given.seed} --only {number}{' as a buyer' if headers else ''}\n  {document}"
                  + (f"\n  with {json.dumps(variables)}" if variables else "")
                  + f"\n  v2   {json.dumps(v2)[:400]}\n  ours {json.dumps(ours)[:400]}")
        refused = sum(result[4] for result in results)
        print(f"{len(results)} random queries, seed {given.seed}: {len(results) - len(found) - refused} agree, "
              f"{refused} refused by both, {len(found)} differ")
        assert not found
        # A generator that mostly wrote refused queries would test nothing.
        assert given.only is not None or refused < len(results) / 20, refused

    run(shop.METADATA, shop.KEYS, shop.SEED, observe)


if __name__ == "__main__":
    main()
