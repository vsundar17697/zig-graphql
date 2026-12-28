"""Joins of every shape on Hasura v2 and pg-gql: one to one, one to many, many to
many, a table with itself, several keys between two tables, composite and
half-null keys, another schema, and joins with no key at all. Each is followed,
filtered through, ordered by and aggregated, by an administrator and by a role
that may see only some of the rows on the other side.

    zig build && python3 test/query/join_compare.py [--report]
"""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from engines import run  # noqa: E402
import shop  # noqa: E402

CASES = []
ID = "00000000-0000-4000-8000-00000000000"


def case(name, query, variables=None):
    """Asked as an administrator, and again as a buyer."""
    CASES.append({"name": name, "query": query, "variables": variables or {}})
    CASES.append({"name": name + ", as a buyer", "query": query, "variables": variables or {}, "headers": shop.BUYER})


# One column, of each type a key has here.
case("text key, both ways", "{ customer(order_by: {id: asc}) { name region_by_region_code { name customer_by_region_code(order_by: {id: asc}) { name } } } }")
case("uuid key, both ways", "{ customer(order_by: {id: asc}) { name purchase_by_customer_id(order_by: {number: asc}) { number customer { name } } } }")
case("bigint key, both ways", "{ product(order_by: {id: asc}) { sku line_by_product_id(order_by: {id: asc}) { id product { id } } } }")
case("a null key reaches nothing", "{ line(where: {product_id: {_is_null: true}}, order_by: {id: asc}) { id product { sku } } }")
case("an empty side", "{ product(where: {_not: {line_by_product_id: {}}}, order_by: {id: asc}) { id line_by_product_id { id } line_by_product_id_aggregate { aggregate { count max { id } } nodes { id } } } }")

# A table with itself. Customer 6 was referred by themselves.
case("three levels up", "{ customer(order_by: {id: asc}) { name referrer { name referrer { name referrer { name } } } } }")
case("three levels down", "{ customer(where: {referrer_id: {_is_null: true}}, order_by: {id: asc}) { name customer_by_referrer_id(order_by: {id: asc}) "
     "{ name customer_by_referrer_id(order_by: {id: asc}) { name customer_by_referrer_id(order_by: {id: asc}) { name } } } } }")
case("up, down and up again", "{ customer(order_by: {id: asc}) { name referrer { customer_by_referrer_id(order_by: {id: asc}) { name referrer { name } } } } }")
case("filter two levels up", '{ customer(where: {referrer: {referrer: {name: {_eq: "Ann"}}}}) { name } }')
case("filter two levels down", '{ customer(where: {customer_by_referrer_id: {customer_by_referrer_id: {name: {_eq: "ann"}}}}) { name } }')
case("a row that is its own parent", "{ customer(where: {referrer: {referrer: {referrer: {referrer: {tier: {_eq: \"silver\"}}}}}}) { name } }")
case("order by a grandparent", "{ customer(order_by: [{referrer: {referrer: {name: desc_nulls_last}}}, {referrer: {name: asc}}, {id: asc}]) { name } }")
case("a tree of labels", "{ label(where: {parent_id: {_is_null: true}}, order_by: {id: asc}) { title label_by_parent_id(order_by: {id: desc}) { title label_by_parent_id { title parent { parent { title } } } } } }")

# One to one.
case("one to one", "{ profile(order_by: {customer_id: asc}) { bio height customer { name profile { bio } } } }")
case("one to one from the other side", "{ customer(order_by: {id: asc}) { name profile { bio birthday } } }")
case("missing in a one to one", "{ customer(where: {_not: {profile: {}}}, order_by: {id: asc}) { name } }")
case("order by a one to one", "{ customer(order_by: [{profile: {height: asc_nulls_first}}, {id: desc}]) { name } }")
case("a null value or no row", "{ customer(where: {profile: {bio: {_is_null: true}}}) { name } }")

# Three keys from one table to another.
case("three keys to one table", "{ purchase(order_by: [{customer_id: asc}, {number: asc}]) { number customer { name } gift_to { name } billed_to { name } } }")
case("two keys to one table", "{ purchase(order_by: [{customer_id: asc}, {number: asc}]) { number customer { name } gift_to { name } } }")
case("two keys in one filter", '{ purchase(where: {customer: {tier: {_eq: "gold"}}, gift_to: {active: {_neq: true}}}) { number } }')
case("either of two keys", '{ purchase(where: {_or: [{customer: {name: {_like: "A%"}}}, {gift_to: {name: {_like: "E%"}}}]}, order_by: [{customer_id: asc}, {number: asc}]) { customer_id number } }')
case("order by two keys", "{ purchase(order_by: [{gift_to: {name: asc_nulls_last}}, {customer: {name: desc}}, {number: asc}]) { number gift_to { name } } }")
case("each key counted", "{ customer(order_by: {id: asc}) { a: purchase_by_customer_id_aggregate { aggregate { count } } b: purchase_by_gift_to_id_aggregate { aggregate { count } } } }")

# A composite key, wholly or half null.
case("composite, both ways", "{ purchase(order_by: [{customer_id: asc}, {number: asc}]) { number line_by_customer_id_number(order_by: {id: asc}) { id purchase_by_customer_id_number { number } } } }")
case("a half-null composite key", "{ line(where: {id: {_gte: 100}}, order_by: {id: asc}) { id customer_id number purchase_by_customer_id_number { note } } }")
case("filter through a composite key", '{ line(where: {purchase_by_customer_id_number: {note: {_in: ["n1", "n3"]}}}, order_by: {id: asc}) { id } }')
case("order through a composite key", "{ line(order_by: [{purchase_by_customer_id_number: {placed_on: desc_nulls_last}}, {id: asc}]) { id } }")
case("by a composite primary key", '{ purchase_by_pk(customer_id: "%s1", number: 2) { note line_by_customer_id_number(order_by: {id: asc}) { qty product { sku } } } }' % ID)

# Many to many, plainly and through a table with columns of its own.
case("many to many", "{ product(order_by: {id: asc}) { sku product_label_by_product_id(order_by: {label_id: asc}) { label { title parent { title } } } } }")
case("many to many, reversed", "{ label(order_by: {id: asc}) { title product_label_by_label_id(order_by: {product_id: asc}) { product { sku price } } } }")
case("having one of two", '{ product(where: {product_label_by_product_id: {label: {title: {_in: ["saws", "garden"]}}}}, order_by: {id: asc}) { id } }')
case("having both", '{ product(where: {_and: [{product_label_by_product_id: {label: {title: {_eq: "saws"}}}}, {product_label_by_product_id: {label: {title: {_eq: "garden"}}}}]}) { id } }')
case("having one but not the other", '{ product(where: {product_label_by_product_id: {label: {title: {_eq: "saws"}}}, _not: {product_label_by_product_id: {label: {title: {_eq: "garden"}}}}}, order_by: {id: asc}) { id } }')
case("having only", '{ product(where: {product_label_by_product_id: {}, _not: {product_label_by_product_id: {_not: {label: {title: {_eq: "saws"}}}}}}) { id } }')
case("sold with", "{ product(order_by: {id: asc}) { sku line_by_product_id(order_by: {id: asc}) { purchase_by_customer_id_number { line_by_customer_id_number(where: {product_id: {_is_null: false}}, order_by: {id: asc}) { product { sku } } } } } }")

# Another schema, and joins by a date, an enum, a numeric, a text and two columns.
case("another schema", "{ product(order_by: {id: asc}) { sku depot_shelf_by_product_id(order_by: {id: asc}) { aisle held product { sku } } } }")
case("filter through another schema", '{ product(where: {depot_shelf_by_product_id: {aisle: {_eq: "A1"}, held: {_gt: 0}}}) { id } depot_shelf(where: {product: {price: {_eq: "10.5"}}}, order_by: {id: asc}) { id } }')
case("by a date", "{ day(order_by: {day: asc}) { day holiday purchases(order_by: [{customer_id: asc}, {number: asc}]) { number day { holiday } } } }")
case("by an enum", "{ customer(order_by: {id: asc}) { name tier products_for_tier(order_by: {id: asc}) { sku aimed_at } } }")
case("by a numeric of another scale", "{ product(order_by: {id: asc}) { price days_at_price { day rate } } }")
case("by a text", "{ customer(order_by: {id: asc}) { name namesakes(order_by: {id: asc}) { id } } }")
case("by two columns, one null", "{ purchase(order_by: [{customer_id: asc}, {number: asc}]) { number same_day_and_state(order_by: [{customer_id: asc}, {number: asc}]) { customer_id number } } }")
case("filter by a join with no key", '{ customer(where: {products_for_tier: {attrs: {_contains: {c: "red"}}}}, order_by: {id: asc}) { name } }')

# Every type of filter, on the far side of a join.
for name, table, condition in (
        ("text pattern", "purchase", 'customer: {name: {_ilike: "a%"}}'), ("numeric", "line", 'product: {price: {_gte: "10.50"}}'),
        ("float", "line", "product: {weight: {_lt: 0.6}}"), ("timestamp", "line", 'product: {launched: {_gt: "2024-01-01T00:00:00"}}'),
        ("timestamptz", "purchase", 'customer: {joined: {_lte: "2024-01-02T07:00:00-05:00"}}'), ("boolean", "purchase", "customer: {active: {_neq: true}}"),
        ("enum", "purchase", 'customer: {tier: {_nin: ["gold", "bronze"]}}'), ("array", "purchase", 'customer: {tags: {_contains: ["a"]}}'),
        ("jsonb", "purchase", "customer: {prefs: {_contains: {n: 1}}}"), ("jsonb key", "line", 'product: {attrs: {_has_key: "w"}}'),
        ("citext", "customer", 'region_by_region_code: {name: {_eq: "EUROPE"}}'), ("date", "customer", 'region_by_region_code: {opened: {_lt: "2000-01-01"}}'),
        ("uuid", "purchase", 'customer: {referrer_id: {_eq: "%s1"}}' % ID), ("bigint", "line", "product: {id: {_gt: 2000000000000}}"),
        ("smallint", "line", "product: {stock: {_in: [0, 5]}}"), ("int array", "line", "product: {sizes: {_contained_in: [1, 2]}}")):
    keys = "customer_id number" if table == "purchase" else "id"
    order = ", ".join("{%s: asc}" % key for key in keys.split())
    case(f"far {name}", "{ %s(where: {%s}, order_by: [%s]) { %s } none: %s(where: {_not: {%s}}, order_by: [%s]) { %s } }"
         % (table, condition, order, keys, table, condition, order, keys))

# Depth, and arguments at each level.
case("seven levels", "{ region(order_by: {code: asc}) { name customer_by_region_code(order_by: {id: asc}) { name purchase_by_customer_id(order_by: {number: asc}) "
     "{ number line_by_customer_id_number(order_by: {id: asc}) { qty product { sku product_label_by_product_id(order_by: {label_id: asc}) { label { title } } } } } } } }")
case("a filter seven levels away", '{ region(where: {customer_by_region_code: {purchase_by_customer_id: {line_by_customer_id_number: {product: '
     '{product_label_by_product_id: {label: {parent: {title: {_eq: "tools"}}}}}}}}}, order_by: {code: asc}) { code } }')
case("arguments at each level", "{ region(order_by: {code: desc}, limit: 2) { code customer_by_region_code(order_by: {name: asc}, offset: 1) { name purchase_by_customer_id"
     "(where: {number: {_gt: 1}}, order_by: {number: desc}, limit: 1) { number line_by_customer_id_number(distinct_on: qty, order_by: [{qty: desc}, {id: asc}]) { id qty } } } } }")
case("one relationship twice", "{ customer(order_by: {id: asc}) { first: purchase_by_customer_id(order_by: {number: asc}, limit: 1) { number } last: purchase_by_customer_id(order_by: {number: desc}, limit: 1) "
     "{ number line_by_customer_id_number_aggregate { aggregate { count } } } } }")
case("fields renamed over each other", "{ customer(order_by: {id: asc}) { id: name name: id tier: region_by_region_code { code: name name: code } } }")
case("related arrays page alone", "{ customer(order_by: {id: asc}, limit: 3, offset: 1) { name purchase_by_customer_id(order_by: {number: asc}, limit: 1, offset: 1) { number } } }")

# Aggregates over what is joined.
SUMS = "aggregate { count sum { qty } avg { qty } max { id } min { qty } }"
case("aggregate of a composite key", "{ purchase(order_by: [{customer_id: asc}, {number: asc}]) { line_by_customer_id_number_aggregate { %s nodes { id product { sku } } } } }" % SUMS)
case("aggregate filtered and paged", "{ product(order_by: {id: asc}) { line_by_product_id_aggregate(where: {qty: {_gt: 0}}, order_by: {id: desc}, limit: 1) { %s nodes { id } } } }" % SUMS)
case("filter by a count two joins away", "{ customer(where: {purchase_by_customer_id: {line_by_customer_id_number_aggregate: {count: {predicate: {_gte: 2}}}}}, order_by: {id: asc}) { name } }")
case("a count that filters by a join", '{ customer(where: {purchase_by_customer_id_aggregate: {count: {filter: {line_by_customer_id_number: {product: {price: {_gt: 10}}}}, predicate: {_gte: 1}}}}, order_by: {id: asc}) { name } }')
case("order by an aggregate two joins away", "{ line(order_by: [{product: {line_by_product_id_aggregate: {count: desc}}}, {id: asc}]) { id } }")
case("order by each aggregate", "{ a: product(order_by: [{line_by_product_id_aggregate: {sum: {qty: desc_nulls_last}}}, {id: asc}]) { id } "
     "b: product(order_by: [{line_by_product_id_aggregate: {avg: {qty: asc_nulls_first}}}, {id: asc}]) { id } c: product(order_by: [{line_by_product_id_aggregate: {max: {id: desc_nulls_last}}}, {id: asc}]) { id } }")
case("root aggregate through joins", '{ line_aggregate(where: {product: {aimed_at: {_eq: "gold"}}, purchase_by_customer_id_number: {customer: {region_code: {_eq: "eu"}}}}) { %s } }' % SUMS)
case("aggregate of an aggregate's nodes", "{ customer_aggregate(order_by: {id: asc}) { aggregate { count } nodes { name purchase_by_customer_id_aggregate { aggregate { count } nodes { line_by_customer_id_number_aggregate { aggregate { count } } } } } } }")

# The same through variables.
case("a joined filter as a variable", "query($w: line_bool_exp!, $o: [line_order_by!]) { line(where: $w, order_by: $o) { id product { sku } } }",
     {"w": {"product": {"aimed_at": {"_in": ["gold", "silver"]}, "launched": {"_gte": "2024-01-01T00:00:00"}},
            "purchase_by_customer_id_number": {"_or": [{"customer": {"name": {"_eq": "Ann"}}}, {"note": {"_is_null": True}}]}},
      "o": [{"product": {"price": "desc_nulls_last"}}, {"id": "asc"}]})
case("one variable at three depths", "query($n: Int!, $id: uuid!) { customer(where: {id: {_neq: $id}}, order_by: {id: asc}, limit: $n) { name purchase_by_customer_id(where: {gift_to_id: {_neq: $id}}, order_by: {number: asc}, limit: $n) "
     "{ number line_by_customer_id_number(order_by: {id: asc}, limit: $n) { id } } } }", {"n": 2, "id": ID + "3"})


def main():
    def observe(engines):
        differ = engines.compare(CASES)
        assert not differ or "--report" in sys.argv, [case["name"] for case, _, _ in differ]

    run(shop.METADATA, shop.KEYS, shop.SEED, observe)


if __name__ == "__main__":
    main()
