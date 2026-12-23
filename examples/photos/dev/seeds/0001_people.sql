-- alice and bob can sign in at examples/auth/authentik. bob has no profile yet:
-- his first visit makes it. mira and nils are only here to be looked at.
INSERT INTO person (id, username, name, bio, private) VALUES
  ('alice', 'alice', 'Alice', 'Mostly mountains', false),
  ('mira', 'mira', 'Mira Holt', 'One picture a day', false),
  ('nils', 'nils', 'Nils Berg', 'Not for everyone', true);
INSERT INTO follow (follower_id, followee_id) VALUES ('alice', 'mira'), ('nils', 'mira');

CREATE FUNCTION pg_temp.picture(hue int, words text) RETURNS text LANGUAGE sql AS $$
  SELECT format('data:image/svg+xml,%%3Csvg xmlns=''http://www.w3.org/2000/svg'' viewBox=''0 0 60 60''%%3E%%3Crect width=''60'' height=''60'' fill=''hsl(%s,60%%25,55%%25)''/%%3E%%3Ccircle cx=''%s'' cy=''22'' r=''9'' fill=''hsl(%s,80%%25,85%%25)''/%%3E%%3Cpath d=''M0 60 L22 30 L36 46 L46 36 L60 60Z'' fill=''hsl(%s,45%%25,30%%25)''/%%3E%%3C/svg%%3E',
                hue, 12 + hue % 36, (hue + 40) % 360, hue)
$$;
INSERT INTO post (author_id, caption, created_at)
  SELECT 'mira', words, '2026-12-01T08:00:00Z'::timestamptz + n * interval '1 day'
  FROM unnest(ARRAY['First light #sunrise', 'Fog on the pass #mountains', 'Harbour, 6 am #sea', 'The long way up #mountains #hiking',
                    'Nobody else here #sea', 'Blue hour #sunset', 'Last snow #mountains #winter']) WITH ORDINALITY AS t (words, n);
INSERT INTO post (author_id, caption, created_at) VALUES
  ('nils', 'Private view #mountains', '2026-12-09T08:00:00Z');
INSERT INTO photo (post_id, position, image, alt) SELECT id, 0, pg_temp.picture(id * 47 % 360, caption), 'A picture: ' || caption FROM post;
INSERT INTO reaction (post_id, person_id) SELECT p.id, w.id FROM post p, person w
  WHERE p.author_id = 'mira' AND ((w.id = 'alice' AND p.caption ~ 'mountains') OR (w.id = 'nils' AND p.caption ~ 'hiking'));
INSERT INTO comment (post_id, author_id, body) SELECT id, 'alice', 'Which trail is this?' FROM post WHERE caption ~ 'hiking';
