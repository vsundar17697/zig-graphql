-- Two tenants, one schema each, with the same keys and different rows.
CREATE SCHEMA north;
CREATE SCHEMA south;

CREATE TABLE north.orders (id integer PRIMARY KEY, sku text NOT NULL, quantity integer NOT NULL);
CREATE TABLE south.orders (id integer PRIMARY KEY, sku text NOT NULL, quantity integer NOT NULL);
CREATE TABLE north.order_line (id integer PRIMARY KEY, order_id integer NOT NULL REFERENCES north.orders, label text NOT NULL);
CREATE TABLE south.order_line (id integer PRIMARY KEY, order_id integer NOT NULL REFERENCES south.orders, label text NOT NULL);

INSERT INTO north.orders VALUES (1, 'N-APPLE', 3), (2, 'N-PEAR', 5);
INSERT INTO south.orders VALUES (1, 'S-KIWI', 7), (2, 'S-FIG', 1);
INSERT INTO north.order_line VALUES (1, 1, 'north crate'), (2, 2, 'north box');
INSERT INTO south.order_line VALUES (1, 1, 'south crate'), (2, 2, 'south box');
