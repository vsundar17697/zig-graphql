-- Synthetic identities and rows for the Todo pilot. The passwords are placeholders
-- that exist only to prove the field stays hidden.
INSERT INTO users (id, name, created_at, last_seen, password) VALUES
  ('user-alice', 'Alice Example', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z', 'fixture-only-alice'),
  ('user-bob', 'Bob Example', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z', 'fixture-only-bob');
INSERT INTO todos (title, is_completed, created_at, is_public, user_id) VALUES
  ('alice: buy milk', false, '2026-01-02T08:00:00Z', false, 'user-alice'),
  ('alice: file taxes', true, '2026-01-02T09:00:00Z', false, 'user-alice'),
  ('alice: water the plants', false, '2026-01-02T10:00:00Z', true, 'user-alice'),
  ('bob: private note', false, '2026-01-02T11:00:00Z', false, 'user-bob'),
  ('bob: public note', false, '2026-01-02T12:00:00Z', true, 'user-bob'),
  ('bob: done and private', true, '2026-01-02T13:00:00Z', false, 'user-bob');
