#!/usr/bin/env python3
"""Requests that cannot run, compared with Hasura v2: the message, where in the
request it points, and the code. Where pg-gql says something else on purpose, the
case holds what it says.

    zig build && python3 test/query/error_compare.py [--report]
"""
from concurrent.futures import ThreadPoolExecutor
import json
import re
import sys

import engines
import replay
import shop

# A query, its variables and, where it differs from v2 on purpose, what pg-gql
# answers: a `(message, path, code)`, or DATA.
DATA = "data"
READS = [
    # Fields.
    ("{ nothing { id } }",),
    ("{ customer { id nope } }",),
    ("{ customer { region_by_region_code { nope } } }",),
    ("{ c: customer { n: nope } }",),
    ("{ customer }",),
    ("{ customer { region_by_region_code } }",),
    ("{ customer { id { x } } }",),
    ("{ customer { id(a: 1) } }",),
    ("{ customer { prefs(nope: 5) } }",),
    ("{ customer { prefs(path: 5) } }",),
    ("{ customer_aggregate { aggregate { nope } } }",),
    ("{ customer_aggregate { aggregate { max { nope } } } }",),
    ("{ customer_aggregate { aggregate { count(columns: nope) } } }",),
    ("{ customer { __typename(a: 1) } }", None, ("'__typename' has no argument named 'a'", "$.selectionSet.customer.selectionSet.__typename", "validation-failed")),
    ("{ customer { __typename { x } } }", None, ("unexpected subselection set for non-object field", "$.selectionSet.customer.selectionSet.__typename", "validation-failed")),
    ("{ __typename { x } }", None, ("unexpected subselection set for non-object field", "$.selectionSet.__typename", "validation-failed")),
    ("{ __schema { nope } }",),
    ("{ __schema }",),
    ("{ __type { name } }",),
    ("{ __type(name: 5) { name } }",),
    ("{ __type(nope: 5) { name } }",),
    ("{ __type(name: \"customer\") { fields { nope } } }",),
    ("subscription { customer { id } product { id } }",),
    ("subscription { nothing { id } }",),
    ("subscription { __typename }",),
    ("subscription { customer(limit: 1) { id } }",),
    ("{ __type(name: \"nope\") { name } }",),
    ("{ __type(name: \"customer\") { fields(nope: 1) { name } } }",),
    ("{ __type(name: \"customer\") { fields(includeDeprecated: \"x\") { name } } }",),
    ("{ __type(name: \"customer\") { kind { x } } }",),
    ("{ __type(name: \"customer\") { __typename } __typename }",),
    ("{ customer { prefs(path: \"$.a[\") } }", None, ("a path is written like $.name[0] or $[\"any name\"]", "$", "validation-failed")),
    ("{ customer { prefs(path: \"$.a[x]\") } }", None, ("a path is written like $.name[0] or $[\"any name\"]", "$", "validation-failed")),
    ("{ customer { prefs(path: \"\") } }", None, DATA),
    ("{ customer { prefs(path: \"$..a\") } }", None, ("a path is written like $.name[0] or $[\"any name\"]", "$", "validation-failed")),
    ("{ customer_aggregate { aggregate { count(columns: []) } } }", None, ("\"columns\" names no column to count", "$", "validation-failed")),
    ("{ customer_aggregate { aggregate { count(columns: null) } } }", None, DATA),
    ("{ customer_stream(batch_size: 1, cursor: {initial_value: {name: \"x\"}}) { id } }",),
    ("subscription { customer_stream(batch_size: 1, cursor: {initial_value: {name: \"x\", id: \"5\"}}) { id } }", None, ("subscriptions are not supported over HTTP, use websockets instead", "$", "unexpected-payload")),
    # Arguments.
    ("{ customer(nope: 1) { id } }",),
    ("{ customer(limit: \"x\") { id } }",),
    ("{ customer(limit: 1.5) { id } }",),
    ("{ customer(limit: -1) { id } }",),
    ("{ customer(limit: 3000000000) { id } }",),
    ("{ customer(limit: 99999999999999999999) { id } }",),
    ("{ customer(offset: -1) { id } }", None, ("expected a non-negative 32-bit integer for type 'Int', but found an integer", "$.selectionSet.customer.args.offset", "validation-failed")),
    ("{ customer(offset: \"x\") { id } }", None, ("expected a non-negative 32-bit integer for type 'Int', but found a string", "$.selectionSet.customer.args.offset", "validation-failed")),
    ("{ customer(offset: 3000000000) { id } }", None, ("expected a non-negative 32-bit integer for type 'Int', but found an integer", "$.selectionSet.customer.args.offset", "validation-failed")),
    ("{ customer(limit: 1, limit: 2) { id } }", None, ("'limit' is given more than once", "$.selectionSet.customer.args.limit", "validation-failed")),
    ("{ customer(distinct_on: nope) { id } }",),
    ("{ customer(distinct_on: 5) { id } }",),
    ("{ customer(distinct_on: name, order_by: {id: asc}) { id } }", None, ("\"distinct_on\" columns must match initial \"order_by\" columns", "$", "validation-failed")),
    ("{ customer(limit: 0) { id } }",),
    ("{ customer(offset: null, limit: null, distinct_on: null, distinct_on: []) { id } }", None, ("'distinct_on' is given more than once", "$.selectionSet.customer.args.distinct_on", "validation-failed")),
    ("{ customer(offset: null, limit: 1, distinct_on: []) { id } }",),
    ("{ customer(offset: \"1\") { id } }", None, ("expected a non-negative 32-bit integer for type 'Int', but found a string", "$.selectionSet.customer.args.offset", "validation-failed")),
    ("{ customer(offset: 1.5) { id } }", None, ("expected a non-negative 32-bit integer for type 'Int', but found a float", "$.selectionSet.customer.args.offset", "validation-failed")),
    ("{ product_by_pk { id } }",),
    ("{ product_by_pk(id: null) { id } }",),
    ("{ product_by_pk(id: \"x\") { id } }",),
    ("{ customer_by_pk(id: \"zz\") { id } }",),
    ("{ customer_by_pk(id: 5) { id } }",),
    # Filters.
    ("{ customer(where: 5) { id } }",),
    ("{ customer(where: [{}]) { id } }",),
    ("{ customer(where: {nope: {_eq: 1}}) { id } }",),
    ("{ customer(where: {name: {_nope: 1}}) { id } }",),
    ("{ customer(where: {name: 5}) { id } }",),
    ("{ customer(where: {name: null}) { id } }",),
    ("{ customer(where: {region_by_region_code: null}) { id } }",),
    ("{ customer(where: {region_by_region_code: {nope: {}}}) { id } }",),
    ("{ customer(where: {_and: null}) { id } }",),
    ("{ customer(where: {_or: null}) { id } }",),
    ("{ customer(where: {_not: null}) { id } }",),
    ("{ customer(where: {_or: [null]}) { id } }",),
    ("{ customer(where: {_and: [{name: {_eq: \"x\"}}, {nope: {}}]}) { id } }",),
    ("{ customer(where: {name: {_eq: \"a\"}, name: {_eq: \"b\"}}) { id } }", None, ("'name' is given more than once", "$.selectionSet.customer.args.where.name", "validation-failed")),
    ("{ customer(where: {name: {_eq: null}}) { id } }",),
    ("{ customer(where: {name: {_is_null: null}}) { id } }", None, ("unexpected null value for type 'Boolean'", "$.selectionSet.customer.args.where.name._is_null", "validation-failed")),
    ("{ customer(where: {name: {_in: null}}) { id } }",),
    ("{ customer(where: {name: {_in: [null]}}) { id } }",),
    ("{ customer(where: {active: {_is_null: 5}}) { id } }",),
    ("{ customer(where: {purchase_by_customer_id_aggregate: {count: {}}}) { id } }",),
    ("{ customer(where: {purchase_by_customer_id_aggregate: {count: {predicate: {_gt: \"x\"}}}}) { id } }", None, ("expected a 32-bit integer for type 'Int', but found a string", "$.selectionSet.customer.args.where.purchase_by_customer_id_aggregate.count.predicate._gt", "validation-failed")),
    ("{ customer(where: {purchase_by_customer_id_aggregate: {bool_and: {arguments: paid, predicate: {_eq: 5}}}}) { id } }",),
    ("{ customer(where: {purchase_by_customer_id_aggregate: {bool_and: {predicate: {_eq: true}}}}) { id } }",),
    ("{ customer(where: {purchase_by_customer_id_aggregate: {count: {arguments: [nope], predicate: {_eq: 1}}}}) { id } }",),
    ("{ product(where: {id: {}}) { id } }",),
    ("{ product(where: {_or: []}) { id } }",),
    ("{ product(where: {_and: {}}) { id } }",),
    # Values of a column.
    ("{ customer(where: {name: {_eq: 1}}) { id } }",),
    ("{ customer(where: {name: {_eq: [\"x\"]}}) { id } }",),
    ("{ customer(where: {name: {_eq: {}}}) { id } }",),
    ("{ customer(where: {name: {_eq: true}}) { id } }",),
    ("{ customer(where: {name: {_eq: x}}) { id } }", None, ("expected a string for type 'String', but found an enum value", "$.selectionSet.customer.args.where.name._eq", "validation-failed")),
    ("{ customer(where: {name: {_in: 5}}) { id } }",),
    ("{ customer(where: {name: {_in: [\"x\", 5]}}) { id } }",),
    ("{ customer(where: {id: {_eq: \"zz\"}}) { id } }",),
    ("{ customer(where: {id: {_eq: 5}}) { id } }",),
    ("{ customer(where: {id: {_in: [\"zz\"]}}) { id } }",),
    ("{ customer(where: {active: {_eq: 1}}) { id } }",),
    ("{ customer(where: {active: {_eq: \"x\"}}) { id } }", None, ("expected a boolean for type 'Boolean', but found a string", "$.selectionSet.customer.args.where.active._eq", "validation-failed")),
    ("{ customer(where: {credit: {_eq: \"x\"}}) { id } }",),
    ("{ customer(where: {credit: {_eq: true}}) { id } }",),
    ("{ customer(where: {joined: {_eq: 5}}) { id } }",),
    ("{ customer(where: {joined: {_eq: \"soon\"}}) { id } }",),
    ("{ customer(where: {tier: {_eq: \"tin\"}}) { id } }",),
    ("{ customer(where: {tier: {_eq: 5}}) { id } }",),
    ("{ customer(where: {tags: {_eq: 5}}) { id } }",),
    ("{ customer(where: {tags: {_eq: [5]}}) { id } }",),
    ("{ customer(where: {tags: {_eq: \"a\"}}) { id } }",),
    ("{ customer(where: {prefs: {_has_key: 5}}) { id } }",),
    ("{ customer(where: {prefs: {_has_keys_any: [5]}}) { id } }",),
    ("{ product(where: {id: {_eq: 1.5}}) { id } }",),
    ("{ product(where: {id: {_eq: true}}) { id } }",),
    ("{ product(where: {id: {_eq: \"x\"}}) { id } }",),
    ("{ product(where: {id: {_eq: {a: 1}}}) { id } }",),
    ("{ product(where: {id: {_eq: [1]}}) { id } }",),
    ("{ product(where: {stock: {_eq: 40000}}) { id } }",),
    ("{ product(where: {weight: {_eq: \"x\"}}) { id } }",),
    ("{ product(where: {weight: {_eq: true}}) { id } }",),
    ("{ product(where: {sizes: {_eq: [true]}}) { id } }",),
    ("{ purchase(where: {number: {_eq: 3000000000}}) { note } }",),
    ("{ purchase(where: {number: {_eq: \"x\"}}) { note } }", None, ("expected a 32-bit integer for type 'Int', but found a string", "$.selectionSet.purchase.args.where.number._eq", "validation-failed")),
    ("{ purchase(where: {number: {_eq: 1.5}}) { note } }",),
    ("{ product(where: {id: {_in: [1, null]}}) { id } }",),
    ("{ product(where: {id: {_in: [1, [2]]}}) { id } }",),
    ("{ customer(where: {tags: {_eq: [\"a\", null]}}) { id } }",),
    ("{ customer(where: {prefs: {_cast: {String: {_eq: 5}}}}) { id } }",),
    ("{ customer(where: {name: {_like: \"a\\\\\"}}) { id } }",),
    ("{ customer(where: {name: {_regex: \"(\"}}) { id } }",),
    ("{ customer(where: {name: {_similar: \"(\"}}) { id } }",),
    ("{ booking(where: {price: {_eq: \"1e200000\"}}) { id } }",),
    ("{ booking(where: {nick: {_eq: \"too long\"}}) { id } }",),
    ("{ booking(where: {during: {_eq: \"[5\"}}) { id } }",),
    # Order.
    ("{ customer(order_by: null) { id } }",),
    ("{ customer(order_by: {name: null}) { id } }",),
    ("{ customer(order_by: 5) { id } }",),
    ("{ customer(order_by: {nope: asc}) { id } }",),
    ("{ customer(order_by: {name: up}) { id } }",),
    ("{ customer(order_by: {name: 5}) { id } }",),
    ("{ customer(order_by: {name: \"asc\"}) { id } }",),
    ("{ customer(order_by: {region_by_region_code: asc}) { id } }",),
    ("{ customer(order_by: [{name: asc}, null]) { id } }",),
    # Variables.
    ("query($a: Int!) { customer(limit: $a) { id } }", {}),
    ("query($a: Int!) { customer(limit: $a) { id } }", {"a": None}),
    ("query($a: Int!) { customer(limit: $a) { id } }", {"a": "x"}),
    ("query($a: Int!) { customer(limit: $a) { id } }", {"a": 1.5}),
    ("query($a: String) { customer(limit: $a) { id } }", {"a": "x"}),
    ("query($a: [Int]) { customer(limit: $a) { id } }", {"a": [1]}),
    ("query($a: Nope) { customer(limit: $a) { id } }", {"a": 1}),
    ("query($a: Nope) { customer { id } }", {}),
    ("query($a: customer) { customer { id } }", {}),
    ("query($a: Int) { customer { id } }", {"a": "x"}),
    ("query($a: Int) { customer(limit: $a) { id } }", {"a": 1, "zzz": 2}, DATA),
    ("query($a: Int, $a: Int) { customer(limit: $a) { id } }", {}),
    ("{ customer(limit: $a) { id } }",),
    ("query($a: String) { customer(where: {name: {_eq: $a}}) { id } }", {}),
    ("query($a: String) { customer(where: {name: {_eq: $a}}) { id } }", {"a": None}),
    ("query($a: [String]) { customer(where: {name: {_in: $a}}) { id } }", {"a": ["x"]}, ("variable 'a' is declared as '[String]', but used where '[String!]' is expected", "$.selectionSet.customer.args.where.name._in", "validation-failed")),
    ("query($a: [bigint!]) { product(where: {id: {_in: $a}}) { id } }", {"a": [1, None]}),
    ("query($a: [bigint!]) { product(where: {id: {_in: $a}}) { id } }", {"a": [1, {}]}),
    ("query($a: [Int!]) { product(where: {id: {_in: $a}}) { id } }", {"a": [1]}),
    ("query($w: customer_bool_exp) { customer(where: $w) { id } }", {"w": {"nope": {}}}),
    ("query($w: customer_bool_exp) { customer(where: $w) { id } }", {"w": {"name": {"_eq": 1}}}),
    ("query($w: customer_bool_exp) { customer(where: $w) { id } }", {"w": {"name": 5}}),
    ("query($w: customer_bool_exp) { customer(where: $w) { id } }", {"w": 5}),
    ("query($w: String_comparison_exp) { customer(where: {name: $w}) { id } }", {}),
    ("query($o: order_by) { customer(order_by: {name: $o}) { id } }", {"o": "up"}),
    ("query($o: order_by) { customer(order_by: {name: $o}) { id } }", {"o": 5}),
    ("query($a: uuid!) { customer_by_pk(id: $a) { id } }", {"a": "zz"}),
    ("query($a: Int = \"x\") { customer(limit: $a) { id } }", {}),
    ("query($a: Int! = null) { customer(limit: $a) { id } }", {}, ("null value found for non-nullable type: \"Int!\"", "$", "validation-failed")),
    ("query($a: Int! = 1) { customer(limit: $a) { id } }", {}),
    ("query($a: Int! = 1) { customer(limit: $a) { id } }", {"a": None}),
    ("query($a: bigint) { purchase(where: {number: {_gt: $a}}) { note } }", {"a": 1}),
    ("query($a: bigint = 1) { product_by_pk(id: $a) { id } }", {}),
    ("query($a: bigint) { product_by_pk(id: $a) { id } }", {"a": 1}),
    ("query($a: bigint = 1) { product_by_pk(id: $a) { id } }", {"a": None}),
    ("query($a: [String!]) { customer(where: {tags: {_eq: $a}}) { id } }", {"a": ["a", None]}),
    ("query($x: Int) { customer(where: {prefs: {_contains: {a: $x}}}) { id } }", {}),
    # Fragments and directives.
    ("{ customer { ...F } }",),
    ("{ customer { ...F } } fragment F on customer { nope }",),
    ("{ customer { ... on customer { nope } } }",),
    ("{ customer { ...F } } fragment F on product { id }", None, ("a fragment on 'product' never applies to 'customer'", "$.selectionSet.customer.selectionSet", "validation-failed")),
    ("{ customer { ...F } } fragment F on nope { id }", None, ("a fragment on 'nope' never applies to 'customer'", "$.selectionSet.customer.selectionSet", "validation-failed")),
    ("{ customer { ...F } } fragment F on customer { ...G }",),
    ("{ customer { ...F } } fragment F on customer { ...F }",),
    ("{ customer { ...F } } fragment F on customer { ...G } fragment G on customer { ...F }",),
    ("{ customer { ...F } } fragment F on customer { id } fragment F on customer { id }",),
    ("{ customer { id } } fragment F on customer { id }",),
    ("{ customer @nope { id } }",),
    ("{ customer { id @deprecated } }",),
    ("{ customer { ... @nope { id } } }",),
    ("{ customer { id @include } }",),
    ("{ customer { id @skip(if: 5) } }",),
    ("{ customer { id @skip(if: null) } }",),
    ("{ customer { id @skip(if: true, x: 1) } }",),
    ("{ customer { id @skip(if: $a) } }",),
    ("{ customer { id @skip(if: true) @skip(if: true) } }",),
    ("{ customer { id @skip(if: true, if: true) } }", None, ("'if' is given more than once", "$.selectionSet.customer.selectionSet.skip.args.if", "validation-failed")),
    ("{ customer { id @skip(if: \"true\") } }",),
    ("query($a: Boolean = true) { customer(limit: 1) { id @skip(if: $a) } }", {"a": None}),
    ("query @skip(if: true) { customer { id } }",),
    ("query @cached(ttl: \"x\") { customer { id } }",),
    ("query @cached(ttl: -1) { customer { id } }", None, ("an answer is kept for 1 to 300 seconds", "$.cached.args.ttl", "validation-failed")),
    ("query @cached(ttl: null) { customer { id } }", None, ("unexpected null value for type 'Int'", "$.cached.args.ttl", "validation-failed")),
    ("query @cached(nope: 1) { customer { id } }",),
    ("query @cached(refresh: 5) { customer { id } }",),
    ("query @cached @cached { customer { id } }",),
    ("mutation @cached { delete_customer(where: {id: {_in: []}}) { affected_rows } }",),
    ("{ customer @cached { id } }",),
    ("query($a: Boolean) { customer { id @skip(if: $a) } }", {"a": True}),
    ("query($a: Boolean!) { customer { id @skip(if: $a) } }", {"a": 5}),
    ("query @nope { customer { id } }",),
    ("query($a: Int @nope) { customer(limit: $a) { id } }",),
    ("{ customer { ...F } } fragment F on customer @nope { id }", None, ("not a valid graphql query: unexpected '@' at line 1, column 46", "$.query", "validation-failed")),
    # One answer under one name.
    ("{ customer { a: id a: name } }",),
    ("{ a: customer { id } a: product { id } }",),
    ("{ customer(limit: 1) { id } customer(limit: 2) { id } }",),
    ("{ customer { a: purchase_by_customer_id(limit: 1) { note } a: purchase_by_customer_id(limit: 2) { note } } }",),
    ("{ customer { id nope @skip(if: true) } }", None, ("field 'nope' not found in type: 'customer'", "$.selectionSet.customer.selectionSet.nope", "validation-failed")),
    # Documents.
    ("query A { customer { id } } query B { customer { id } }",),
    ("query A { customer { id } } query A { customer { id } }", None, ("multiple definitions for operation \"A\"", "$", "validation-failed")),
    ("query A { customer { id } } { customer { id } }",),
    ("",),
    ("{ }",),
    ("nonsense",),
    ("{ customer { id ",),
    ("{ customer { id } } }",),
    ("{ customer(where: {name: {_eq: \"x}}) { id } }",),
    ("{ customer(limit: 1. ) { id } }", None, ("not a valid graphql query: malformed number at line 1, column 19", "$.query", "validation-failed")),
    ("{ customer(limit: ) { id } }",),
    ("{ customer { id ? } }",),
]
# Whole bodies.
BODIES = [
    ({"query": "query A { customer { id } }", "operationName": "B"},),
    ({"query": "{ customer { id } }", "operationName": "C"},),
    ({"query": "{ customer { id } }", "operationName": ""}, None, ("operationName cannot be used when an anonymous operation exists in the document", "$", "validation-failed")),
    ({"query": "fragment F on customer { id }"},),
    ({"query": "{ customer { id } }", "variables": [1]},),
    ({"query": "{ customer { id } }", "variables": "x"},),
    ({"query": 5},),
    ({},),
]
WRITES = [
    ("mutation { __typename }",),
    ("mutation { a: __typename delete_label(where: {id: {_in: []}}) { affected_rows } b: __typename }",),
    ("mutation { __schema { queryType { name } } }",),
    ("mutation { nothing { id } }",),
    ("mutation { insert_nope(objects: []) { affected_rows } }",),
    ("mutation { insert_customer { affected_rows } }",),
    ("mutation { insert_customer(objects: 5) { affected_rows } }",),
    ("mutation { insert_customer(objects: null) { affected_rows } }",),
    ("mutation { insert_customer(objects: [{nope: 1}]) { affected_rows } }",),
    ("mutation { insert_customer(objects: [{name: 5}]) { affected_rows } }",),
    ("mutation { insert_customer(objects: []) { returning { nope } } }",),
    ("mutation { insert_customer(objects: [], on_conflict: {constraint: nope, update_columns: []}) { affected_rows } }",),
    ("mutation { insert_customer(objects: [], on_conflict: {update_columns: []}) { affected_rows } }",),
    ("mutation { insert_customer(objects: [{name: \"x\", region_by_region_code: {data: {nope: 1}}}]) { affected_rows } }",),
    ("mutation { insert_customer(objects: [{name: \"x\", region_by_region_code: {}}]) { affected_rows } }",),
    ("mutation { insert_customer_one(object: []) { id } }",),
    ("mutation { update_customer(_set: {name: \"x\"}) { affected_rows } }",),
    ("mutation { update_customer(where: {}, _set: {nope: 1}) { affected_rows } }",),
    ("mutation { update_customer(where: {}, _set: {id: {}}) { affected_rows } }",),
    ("mutation { update_customer(where: {}, _set: {id: \"zz\"}) { affected_rows } }",),
    ("mutation { update_customer(where: {}, _inc: {name: 1}) { affected_rows } }",),
    ("mutation { update_customer(where: {}, _set: {credit: 1}, _inc: {credit: 1}) { affected_rows } }", None, ("a column is in more than one update operator", "$", "validation-failed")),
    ("mutation { update_customer_by_pk(pk_columns: {}, _set: {name: \"x\"}) { id } }",),
    ("mutation { update_customer_by_pk(_set: {name: \"x\"}) { id } }",),
    ("mutation { delete_customer { affected_rows } }",),
    ("mutation { delete_customer(where: null) { affected_rows } }",),
    ("mutation { delete_customer_by_pk { id } }",),
    ("mutation($w: String_comparison_exp) { delete_customer(where: {name: $w}) { affected_rows } }", {}),
    # What the database refuses.
    ("mutation { insert_region_one(object: {code: \"eu\", name: \"again\"}) { code } }",),
    ("mutation { insert_region_one(object: {code: \"xx\"}) { code } }",),
    ("mutation { insert_label_one(object: {id: 9, title: \"x\", parent_id: 77}) { id } }",),
    ("mutation { delete_region(where: {code: {_eq: \"eu\"}}) { affected_rows } }",),
    ("mutation { insert_product_one(object: {id: 5, sku: \"longer than twenty characters\"}) { id } }",),
    ("mutation { insert_product_one(object: {id: 5, stock: 40000}) { id } }",),
    ("mutation { update_product(where: {}, _inc: {stock: 32767}) { affected_rows } }",),
    ("mutation { insert_line_one(object: {id: 1, qty: 1}) { id } }",),
    ("mutation { insert_label_one(object: {id: 1, title: \"x\"}, on_conflict: {constraint: label_pkey, update_columns: [nope]}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 1, room: 5}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 10}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 10, room: 1, price: -1}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 10, room: 1, during: \"[2024-01-05,2024-01-06)\"}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 10, room: 1, parent_id: 99}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 10, room: 1, nick: \"too long\"}) { id } }",),
    ("mutation { insert_booking_one(object: {id: 10, room: 1, code: \"abcd\"}) { id } }",),
    *[("mutation { insert_booking_one(object: {id: 10, room: %d}) { id } }" % room,) for room in range(77, 82)],
    ("mutation { insert_booking_one(object: {id: 10, room: 82}) { id } }", None,
     ("the database does not permit this", "$.selectionSet.insert_booking_one.args.object", "permission-error")),
    ("mutation { insert_booking(objects: [{id: 20, room: 5}, {id: 1, room: 6}]) { affected_rows } }",),
    ("mutation { insert_booking(objects: [{id: 20, room: 5}, {id: 20, room: 6}]) { affected_rows } }",),
    ("mutation { insert_booking(objects: [{id: 20, room: 5}, {id: 20, room: 6}], on_conflict: {constraint: booking_pkey, update_columns: [room]}) { affected_rows } }", None, ("ON CONFLICT DO UPDATE command cannot affect row a second time", "$.selectionSet.insert_booking.args.objects", "data-exception")),
    ("mutation { a: insert_booking_one(object: {id: 20, room: 5}) { id } b: insert_booking_one(object: {id: 1, room: 5}) { id } }", None, ("Uniqueness violation. duplicate key value violates unique constraint \"booking_pkey\"", "$", "constraint-violation")),
    ("mutation { insert_booking(objects: [{id: 20, room: 5, booking_by_parent_id: {data: [{id: 1, room: 9}]}}]) { affected_rows } }", None, ("Uniqueness violation. duplicate key value violates unique constraint \"booking_pkey\"", "$.selectionSet.insert_booking.args.objects", "constraint-violation")),
    ("mutation { insert_booking(objects: [{id: 20, room: 5, booking_by_parent_id: {data: [{id: 21, room: 9, parent_id: 3}]}}]) { affected_rows } }", None, ("a nested insert gives a column that its relationship already determines", "$", "validation-failed")),
    ("mutation { insert_booking(objects: [{id: 20, room: 5, parent_id: 1, parent: {data: {id: 21, room: 9}}}]) { affected_rows } }", None, ("a nested insert gives a column that its relationship already determines", "$", "validation-failed")),
    ("mutation { insert_booking(objects: [{id: 20, room: 5, parent: {data: {id: 1, room: 9}, on_conflict: {constraint: booking_pkey, update_columns: []}}}]) { affected_rows } }", None, ("a nested insert needs the key of a row that its on_conflict did not write", "$.selectionSet.insert_booking.args.objects", "not-supported")),
    ("mutation { update_booking(where: {id: {_eq: 2}}, _set: {id: 1}) { affected_rows } }",),
    ("mutation { update_booking(where: {id: {_eq: 2}}, _set: {room: null}) { affected_rows } }", None, ("Not-NULL violation. null value in column \"room\" of relation \"booking\" violates not-null constraint", "$", "constraint-violation")),
    ("mutation { update_booking(where: {id: {_eq: 2}}, _set: {price: \"0\"}) { affected_rows } }",),
    ("mutation { update_booking(where: {id: {_eq: 2}}) { affected_rows } }",),
    ("mutation { update_booking(where: {id: {_eq: 2}}, _set: {}) { affected_rows } }",),
    ("mutation { update_booking(where: {id: {_eq: 2}}, _set: null) { affected_rows } }", None, DATA),
    ("mutation { update_booking_by_pk(pk_columns: {id: 2}, _set: {parent_id: 55}) { id } }",),
    ("mutation { update_booking_by_pk(pk_columns: {id: 2}, _set: {}) { id } }",),
    ("mutation { update_booking_by_pk(pk_columns: {id: 2}) { id } }",),
    ("mutation { delete_booking_by_pk(id: 1) { id } }",),
    ("mutation { delete_booking(where: {id: {}, room: {_eq: 99}}) { affected_rows } }", None, ("a filter compares its column with nothing", "$", "validation-failed")),
    ("mutation { insert_booking(objects: [], on_conflict: null) { affected_rows } }", None, DATA),
    ("mutation { insert_booking(objects: [null]) { affected_rows } }",),
    ("mutation { insert_booking_one(object: null) { id } }",),
    ("mutation { insert_booking(objects: {}) { returning } }",),
]
BUYERS = [
    ("{ customer { nope } }",),
    ("{ customer { credit } }",),
    ("{ nothing { id } }",),
    ("{ day { rate } }",),
    ("mutation { delete_customer(where: {}) { affected_rows } }",),
    ("mutation { __typename }",),
]
# Callers without what the rule asks for, and what each is told where it is not v2's words.
CALLERS = [
    ({"x-hasura-role": "buyer"}, ('missing session variable: "x-hasura-user"', "$", "access-denied")),
    ({"x-hasura-role": "buyer", "x-hasura-user": "zz"}, None),
    ({"x-hasura-role": "buyer", "x-hasura-user": ""}, ('a session variable is not what its column holds: "x-hasura-user"', "$", "access-denied")),
    ({"x-hasura-role": "nobody"}, ("requested role is unavailable", "$", "access-denied")),
]


# Tables whose constraints and trigger refuse writes in every way PostgreSQL has.
SEED = shop.SEED + """
CREATE EXTENSION btree_gist;
CREATE DOMAIN short AS text CHECK (length(VALUE) < 5);
CREATE TABLE booking (id int PRIMARY KEY, room int NOT NULL, during daterange, price numeric CHECK (price > 0), nick short,
    code char(3), parent_id int REFERENCES booking ON DELETE RESTRICT, EXCLUDE USING gist (room WITH =, during WITH &&));
CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
    CASE NEW.room
        WHEN 77 THEN RAISE EXCEPTION 'room % is closed', NEW.room;
        WHEN 78 THEN RAISE EXCEPTION 'room % is taken', NEW.room USING ERRCODE = 'unique_violation';
        WHEN 79 THEN RAISE EXCEPTION 'room % is odd', NEW.room USING ERRCODE = '22000';
        WHEN 80 THEN RAISE EXCEPTION 'room % is mine', NEW.room USING ERRCODE = 'AB123';
        WHEN 81 THEN PERFORM 1 / 0;
        WHEN 82 THEN RAISE EXCEPTION 'not you' USING ERRCODE = '42501';
        ELSE NULL;
    END CASE;
    RETURN NEW;
END $$;
CREATE TRIGGER refuse BEFORE INSERT OR UPDATE ON booking FOR EACH ROW EXECUTE FUNCTION refuse();
INSERT INTO booking VALUES (1, 1, '[2024-01-01,2024-02-01)', 5, 'abc', 'A', NULL), (2, 2, NULL, 5, NULL, NULL, 1);
"""
METADATA = {**shop.METADATA, "tables": shop.METADATA["tables"] + ["booking"]}
KEYS = shop.KEYS + [("booking", ["parent_id"], "booking", ["id"], "parent", "booking_by_parent_id")]


def said(answer):
    if not isinstance(answer, dict) or "errors" not in answer:
        return DATA
    error = answer["errors"][0]
    return error["message"], error.get("extensions", {}).get("path"), error.get("extensions", {}).get("code")


CHOICE = re.compile(r"expected one of the values \[(.*)\] for (.*)")


def agrees(v2, ours):
    """Whether two refusals say the same. pg-gql adds where a document stops being
    one and which SQLSTATE the database gave, and has words of its own where v2
    shows the text of a Haskell parser."""
    if v2 == ours or DATA in (v2, ours):
        return v2 == ours
    (theirs, place, code), (words, at, kind) = v2, ours
    if theirs in ("not a valid graphql query", "database query error"):
        return words.startswith(theirs) and (at, kind) == (place, code)
    if code == "parse-failed":
        return kind in ("validation-failed", "parse-failed") and at.startswith(place) or kind == "data-exception"
    choices = [CHOICE.match(text) for text in (theirs, words)]
    return (at, kind) == (place, code) and None not in choices and choices[0][2] == choices[1][2] and (
        sorted(choices[0][1].split(", ")) == sorted(choices[1][1].split(", ")))


def check(both):
    def answer(case):
        (query, *rest), headers = case
        body = query if isinstance(query, dict) else {"query": query, **({"variables": rest[0]} if rest and rest[0] is not None else {})}
        return [said(replay.post(both.urls[engine] + "/v1/graphql", body, {"x-hasura-admin-secret": both.key, **headers})["body"])
                for engine in ("hge", "zig")]

    # Writes in turn: one that is refused changes nothing, and one that is not may.
    cases = [(case, {}) for case in READS + BODIES] + [(case, shop.BUYER) for case in BUYERS] + [
        (("{ customer { id } }", None, ours), headers) for headers, ours in CALLERS]
    writes = [(case, {}) for case in WRITES]
    with ThreadPoolExecutor(8) as pool:
        answers = [*pool.map(answer, cases), *map(answer, writes)]
    differ = 0
    for ((query, *rest), headers), (v2, ours) in zip(cases + writes, answers):
        wanted = rest[1] if len(rest) > 1 else None
        # One that differs on purpose must differ.
        right = agrees(v2, ours) if wanted is None else ours == wanted and not agrees(v2, ours)
        differ += not right
        if not right or "--report" in sys.argv:
            print(f"{'same   ' if right else 'DIFFERS'} {query} {json.dumps(rest[0]) if rest and rest[0] is not None else ''} {headers or ''}"
                  f"\n  v2     {v2}\n  ours   {ours}" + (f"\n  wanted {wanted}" if wanted else ""))
    print(f"{len(cases) + len(writes)} requests: {differ} differ")
    assert not differ or "--report" in sys.argv


if __name__ == "__main__":
    engines.run(METADATA, KEYS, SEED, check)
