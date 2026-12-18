-- Disposable tables for the external embedding consumers.
DROP TABLE IF EXISTS embed_line, embed_note;
CREATE TABLE embed_note (
    embed_note_id serial PRIMARY KEY,
    owner_id int NOT NULL,
    body text NOT NULL
);
CREATE TABLE embed_line (
    embed_line_id serial PRIMARY KEY,
    owner_id int NOT NULL,
    note_id int NOT NULL REFERENCES embed_note ON DELETE CASCADE,
    text text NOT NULL
);
INSERT INTO embed_note (embed_note_id, owner_id, body) VALUES (1, 1, 'mine'), (2, 2, 'theirs');
INSERT INTO embed_line (owner_id, note_id, text) VALUES (1, 1, 'first'), (2, 2, 'hidden');
SELECT setval('embed_note_embed_note_id_seq', 100);

-- A body of 'slow' holds its insert open, for shutdown with work in flight.
CREATE OR REPLACE FUNCTION embed_slow() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_sleep(20);
    RETURN NEW;
END $$;
CREATE TRIGGER embed_slow BEFORE INSERT ON embed_note FOR EACH ROW
    WHEN (NEW.body = 'slow') EXECUTE FUNCTION embed_slow();
