"""A shop, with a relationship of every shape and keys of several types. The join
and the random suites both read it.

  region (text key) < customer (uuid key, referred by another customer)
  customer - profile        one to one, sharing its key
  customer < purchase       a composite key, and two more keys to the same table
  purchase < line > product a composite reference; a many to many with columns
  product < product_label > label          a plain many to many
  product < depot.shelf     another schema
  customer / day / product  joined by date, enum, numeric and text, with no key
"""

SEED = """
CREATE EXTENSION citext;
CREATE TYPE tier AS ENUM ('bronze', 'silver', 'gold');
CREATE SCHEMA depot;
CREATE TABLE region (code text PRIMARY KEY, name citext NOT NULL, opened date);
CREATE TABLE customer (id uuid PRIMARY KEY, name text NOT NULL, region_code text REFERENCES region,
    referrer_id uuid REFERENCES customer, tier tier, credit numeric(12,2), active boolean, joined timestamptz,
    tags text[], prefs jsonb);
CREATE TABLE profile (customer_id uuid PRIMARY KEY REFERENCES customer, bio text, birthday date, height real);
CREATE TABLE product (id bigint PRIMARY KEY, sku varchar(20) UNIQUE, price numeric, weight double precision,
    launched timestamp, stock smallint, sizes int[], attrs jsonb, aimed_at tier);
CREATE TABLE purchase (customer_id uuid REFERENCES customer, number int, gift_to_id uuid REFERENCES customer,
    billed_to_id uuid REFERENCES customer, placed_on date NOT NULL, paid boolean, note text, PRIMARY KEY (customer_id, number));
CREATE TABLE line (id int PRIMARY KEY, customer_id uuid, number int, product_id bigint REFERENCES product,
    qty smallint NOT NULL, discount real, FOREIGN KEY (customer_id, number) REFERENCES purchase (customer_id, number));
CREATE TABLE label (id smallint PRIMARY KEY, title text NOT NULL, parent_id smallint REFERENCES label);
CREATE TABLE product_label (product_id bigint REFERENCES product, label_id smallint REFERENCES label, PRIMARY KEY (product_id, label_id));
CREATE TABLE depot.shelf (id int PRIMARY KEY, product_id bigint REFERENCES product, aisle char(2), held int);
CREATE TABLE day (day date PRIMARY KEY, holiday text, rate numeric);

INSERT INTO region VALUES ('eu', 'Europe', '1999-01-01'), ('us', 'America', '2001-05-05'), ('ap', 'Asia', NULL);
INSERT INTO customer SELECT ('00000000-0000-4000-8000-00000000000' || i)::uuid,
    (ARRAY['Ann','bob','Cid','ann','Eve','Flo','Gus','Hal'])[i], (ARRAY['eu','eu','us',NULL,'us','eu',NULL,'us'])[i],
    CASE WHEN i IN (2, 3) THEN '00000000-0000-4000-8000-000000000001' WHEN i = 4 THEN '00000000-0000-4000-8000-000000000002'
         WHEN i = 5 THEN '00000000-0000-4000-8000-000000000004' WHEN i = 6 THEN '00000000-0000-4000-8000-000000000006' END::uuid,
    (ARRAY['gold','silver',NULL,'bronze','gold','silver','bronze','gold'])[i]::tier,
    (ARRAY[100.50, 0, NULL, 100.5, -3.25, 9999999.99, NULL, 7])[i], (ARRAY[true,false,true,NULL,true,false,true,false])[i],
    CASE WHEN i <> 4 THEN '2024-01-01 12:00+00'::timestamptz + (i % 4) * interval '1 day' END,
    (ARRAY['{a,b}','{}',NULL,'{b}','{"x y",a}','{a,b}','{NULL}','{c}'])[i]::text[],
    (ARRAY['{"mail": true, "n": 1}','{}',NULL,'{"mail": false}','{"n": 2, "deep": {"k": [1, 2]}}','[1]','null','{"n": 1}'])[i]::jsonb
  FROM generate_series(1, 8) i;
INSERT INTO profile VALUES ('00000000-0000-4000-8000-000000000001', 'first', '1990-02-28', 1.75),
    ('00000000-0000-4000-8000-000000000003', NULL, '1984-02-29', NULL), ('00000000-0000-4000-8000-000000000006', 'sixth', NULL, 1.5);
INSERT INTO product SELECT i * 1000000000000, (ARRAY['S-1','S-2','S-3','S-4',NULL,'S-6'])[i], (ARRAY[10.50, 10.5, NULL, 0, 99.999, 7])[i],
    (ARRAY[0.5, 1.25, 0.5, NULL, 1e-9, 3])[i], (ARRAY['2023-12-31 23:59:59','2024-01-01','2024-01-02 08:00',NULL,'2024-01-01','2025-01-01'])[i]::timestamp,
    (ARRAY[0, 5, 5, -1, NULL, 300])[i], (ARRAY['{1,2}','{}','{2}','{3,1}',NULL,'{2,1}'])[i]::int[],
    (ARRAY['{"c": "red"}','{"c": "blue", "w": [1]}',NULL,'{}','{"c": "red", "w": []}','{"c": null}'])[i]::jsonb,
    (ARRAY['gold','silver','gold',NULL,'bronze','silver'])[i]::tier FROM generate_series(1, 6) i;
INSERT INTO purchase SELECT ('00000000-0000-4000-8000-00000000000' || c)::uuid, n,
    CASE WHEN (c + n) % 3 = 0 THEN ('00000000-0000-4000-8000-00000000000' || (c % 8 + 1))::uuid END,
    CASE WHEN n % 2 = 0 THEN ('00000000-0000-4000-8000-00000000000' || (9 - c))::uuid END,
    '2024-01-01'::date + (c * n) % 5, CASE WHEN n = 3 THEN NULL ELSE c % 2 = 0 END, CASE WHEN n > 1 THEN 'n' || (c + n) % 4 END
  FROM generate_series(1, 7) c, generate_series(1, 3) n WHERE c <> 5 AND NOT (c = 7 AND n > 1);
INSERT INTO line SELECT row_number() OVER (ORDER BY customer_id, number, p), customer_id, number, NULLIF(p, 0) * 1000000000000,
    (number + p) % 4, CASE WHEN p % 2 = 0 THEN 0.25 * p END
  FROM purchase, generate_series(0, 5) p WHERE (right(customer_id::text, 1)::int + number + p) % 3 = 0;
INSERT INTO line VALUES (100, NULL, 1, 1000000000000, 1, NULL), (101, '00000000-0000-4000-8000-000000000001', NULL, NULL, 2, 0);
INSERT INTO label VALUES (1, 'all', NULL), (2, 'garden', 1), (3, 'tools', 1), (4, 'saws', 3), (5, 'lost', NULL);
INSERT INTO product_label VALUES (1000000000000, 2), (1000000000000, 4), (2000000000000, 4), (3000000000000, 1), (6000000000000, 3), (6000000000000, 4);
INSERT INTO depot.shelf VALUES (1, 1000000000000, 'A1', 10), (2, 1000000000000, 'B', 0), (3, 4000000000000, NULL, NULL), (4, NULL, 'A1', 3);
INSERT INTO day VALUES ('2024-01-01', 'New Year', 10.5), ('2024-01-02', NULL, 0.00), ('2024-01-03', 'x', 7), ('2024-02-29', NULL, NULL);
"""

# As `engines.for_v2` takes them; pg-gql finds and names these by itself.
KEYS = [
    ("customer", ["region_code"], "region", ["code"], "region_by_region_code", "customer_by_region_code"),
    ("customer", ["referrer_id"], "customer", ["id"], "referrer", "customer_by_referrer_id"),
    ("profile", ["customer_id"], "customer", ["id"], "customer", "profile_by_customer_id"),
    ("purchase", ["customer_id"], "customer", ["id"], "customer", "purchase_by_customer_id"),
    ("purchase", ["gift_to_id"], "customer", ["id"], "gift_to", "purchase_by_gift_to_id"),
    ("purchase", ["billed_to_id"], "customer", ["id"], "billed_to", "purchase_by_billed_to_id"),
    ("line", ["customer_id", "number"], "purchase", ["customer_id", "number"], "purchase_by_customer_id_number", "line_by_customer_id_number"),
    ("line", ["product_id"], "product", ["id"], "product", "line_by_product_id"),
    ("label", ["parent_id"], "label", ["id"], "parent", "label_by_parent_id"),
    ("product_label", ["product_id"], "product", ["id"], "product", "product_label_by_product_id"),
    ("product_label", ["label_id"], "label", ["id"], "label", "product_label_by_label_id"),
    ("depot.shelf", ["product_id"], "product", ["id"], "product", "depot_shelf_by_product_id"),
]


def joined(source, name, target, kind, *pairs):
    return {"source": source, "name": name, "target": target, "kind": kind,
            "columns": [{"source": a, "target": b} for a, b in pairs]}


def own(*columns):
    return {"_or": [{column: {"_eq": {"session": "x-hasura-user"}}} for column in columns]}


METADATA = {
    "version": 1,
    "tables": ["region", "customer", "profile", "product", "purchase", "line", "label", "product_label", "depot.shelf", "day"],
    "relationships": [
        joined("customer", "profile", "profile", "object", ("id", "customer_id")),
        joined("purchase", "day", "day", "object", ("placed_on", "day")),
        joined("day", "purchases", "purchase", "array", ("day", "placed_on")),
        joined("customer", "products_for_tier", "product", "array", ("tier", "aimed_at")),
        joined("product", "days_at_price", "day", "array", ("price", "rate")),
        joined("customer", "namesakes", "customer", "array", ("name", "name")),
        joined("purchase", "same_day_and_state", "purchase", "array", ("placed_on", "placed_on"), ("paid", "paid")),
    ],
    # A buyer sees active people and themselves, their own purchases and those
    # given to them, what is in stock, and three lines of each at most.
    "roles": [{"name": "buyer", "select": [
        {"collection": "customer", "columns": ["id", "name", "tier", "joined", "region_code"], "allow_aggregates": True,
         "predicate": {"_or": [{"id": {"_eq": {"session": "x-hasura-user"}}}, {"active": {"_eq": True}}]}},
        {"collection": "region", "columns": ["code", "name"], "allow_aggregates": False, "predicate": {"opened": {"_is_null": False}}},
        {"collection": "purchase", "columns": ["customer_id", "number", "placed_on", "note", "gift_to_id"], "allow_aggregates": True,
         "predicate": own("customer_id", "gift_to_id")},
        {"collection": "line", "columns": ["id", "customer_id", "number", "product_id", "qty"], "allow_aggregates": True, "limit": 3,
         "predicate": {"purchase_by_customer_id_number": own("customer_id", "gift_to_id")}},
        {"collection": "product", "columns": ["id", "sku", "price", "weight", "launched", "aimed_at", "sizes", "attrs"], "allow_aggregates": True,
         "predicate": {"stock": {"_gte": 0}}},
        {"collection": "product_label", "columns": ["product_id", "label_id"], "allow_aggregates": True, "predicate": {}},
        {"collection": "label", "columns": ["id", "title", "parent_id"], "allow_aggregates": True,
         "predicate": {"_not": {"title": {"_eq": "lost"}}}},
    ]}],
}
# v2 lets a role follow every relationship to a table it reads. Here each is granted.
for grant in METADATA["roles"][0]["select"]:
    readable = {one["collection"] for one in METADATA["roles"][0]["select"]}
    grant["relationships"] = [name for source, target, name in (
        [(one["source"], one["target"], one["name"]) for one in METADATA["relationships"]]
        + [(key[0], key[2], key[4]) for key in KEYS] + [(key[2], key[0], key[5]) for key in KEYS])
        if source == grant["collection"] and target in readable]
BUYER = {"x-hasura-role": "buyer", "x-hasura-user": "00000000-0000-4000-8000-000000000001"}
PRIMARY = {"region": ["code"], "customer": ["id"], "profile": ["customer_id"], "product": ["id"], "purchase": ["customer_id", "number"],
           "line": ["id"], "label": ["id"], "product_label": ["product_id", "label_id"], "depot_shelf": ["id"], "day": ["day"]}
