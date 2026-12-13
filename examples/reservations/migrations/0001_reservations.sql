CREATE TABLE seat (
    seat_id int PRIMARY KEY,
    available int NOT NULL CHECK (available >= 0)
);
CREATE TABLE reservation (
    reservation_id serial PRIMARY KEY,
    seat_id int NOT NULL REFERENCES seat,
    user_id int NOT NULL,
    quantity int NOT NULL CHECK (quantity > 0)
);
CREATE TABLE reservation_event (
    reservation_event_id serial PRIMARY KEY,
    reservation_id int NOT NULL REFERENCES reservation,
    kind text NOT NULL
);
