-- Synthetic data for the UW Flow pilot: invented people, courses and reviews, and
-- addresses that cannot receive mail. Password hashes are placeholders.
INSERT INTO term (id, start_date, end_date) VALUES
  (1261, '2026-01-05', '2026-04-10'), (1265, '2026-05-04', '2026-08-07');

INSERT INTO "user" (id, secret_id, first_name, last_name, program, picture_url, email, join_source, join_date) VALUES
  (1, 'syntheticsecr001', 'Ada', 'Example', 'Software Engineering', NULL, 'ada@example.test', 'email', '2026-01-01T00:00:00Z'),
  (2, 'syntheticsecr002', 'Ben', 'Example', 'Mathematics', NULL, 'ben@example.test', 'google', '2026-01-01T00:00:00Z');
SELECT setval('user_id_seq', 2);
INSERT INTO secret.user_email (user_id, email, password_hash) VALUES
  (1, 'ada@example.test', rpad('fixture-only-hash-1', 60, 'x')), (2, 'ben@example.test', rpad('fixture-only-hash-2', 60, 'x'));

INSERT INTO prof (id, code, name, picture_url) VALUES
  (1, 'grace_example', 'Grace Example', NULL), (2, 'alan_example', 'Alan Example', NULL);
SELECT setval('prof_id_seq', 2);

INSERT INTO course (id, code, name, description, prereqs, coreqs, antireqs, authoritative) VALUES
  (1, 'cs135', 'Designing Functional Programs', 'Functional programming with recursion and structured data.', NULL, NULL, 'cs115, cs145', true),
  (2, 'cs136', 'Elementary Algorithm Design and Data Abstraction', 'Imperative programming and elementary algorithms.', 'Prereq: cs135', NULL, 'cs116', true),
  (3, 'math135', 'Algebra for Honours Mathematics', 'Proofs, divisibility and complex numbers.', NULL, NULL, 'math145', true);
SELECT setval('course_id_seq', 3);
INSERT INTO course_alias (code, course_id) VALUES ('cs135old', 1);
INSERT INTO course_prerequisite (course_id, prerequisite_id, is_corequisite) VALUES (2, 1, false);

INSERT INTO course_section (id, class_number, course_id, term_id, section_name, enrollment_capacity, enrollment_total, updated_at, is_online) VALUES
  (1, 1001, 1, 1261, 'LEC 001', 100, 90, '2026-01-02T00:00:00Z', false),
  (2, 1002, 1, 1261, 'TUT 101', 30, 30, '2026-01-02T00:00:00Z', false),
  (3, 1003, 2, 1261, 'LEC 001', 80, 40, '2026-01-02T00:00:00Z', true),
  (4, 2001, 1, 1265, 'LEC 001', 100, 10, '2026-01-02T00:00:00Z', false);
SELECT setval('course_section_id_seq', 4);
INSERT INTO section_meeting (section_id, prof_id, location, start_seconds, end_seconds, start_date, end_date, days, is_cancelled, is_closed, is_tba) VALUES
  (1, 1, 'EXAMPLE 101', 36000, 39000, '2026-01-05', '2026-04-10', ARRAY['M', 'W', 'F'], false, false, false),
  (2, 1, 'EXAMPLE 102', 43200, 46200, '2026-01-05', '2026-04-10', ARRAY['T'], false, false, false),
  (3, 2, 'EXAMPLE 201', 50400, 53400, '2026-01-05', '2026-04-10', ARRAY['T', 'R'], false, false, false),
  (4, 1, NULL, NULL, NULL, '2026-05-04', '2026-08-07', ARRAY[]::text[], false, false, true);

INSERT INTO user_course_taken (course_id, user_id, term_id, level) VALUES
  (1, 1, 1261, '1A'), (2, 1, 1261, '1B'), (1, 2, 1261, '1A'), (2, 2, 1261, '1B');
INSERT INTO user_schedule (user_id, section_id, location) VALUES (1, 1, 'EXAMPLE 101'), (1, 3, 'EXAMPLE 201');

INSERT INTO review (id, course_id, prof_id, user_id, liked, course_easy, course_useful, course_comment, prof_clear, prof_engaging, prof_comment, public, created_at, updated_at) VALUES
  (1, 1, 1, 1, 1, 4, 4, 'Clear and well paced.', 4, 4, 'Explains recursion well.', true, '2026-01-10T00:00:00Z', '2026-01-10T00:00:00Z'),
  (2, 1, 1, 2, 0, 2, 3, 'Heavy on proofs.', 3, 3, NULL, true, '2026-01-11T00:00:00Z', '2026-01-11T00:00:00Z'),
  (3, 2, 2, 2, 1, 3, 4, 'Good assignments.', 4, 4, 'Engaging lectures.', true, '2026-01-12T00:00:00Z', '2026-01-12T00:00:00Z');
SELECT setval('review_id_seq', 3);

INSERT INTO shared_group (id, name, created_by) VALUES (1, 'Seeded study group', 1);
SELECT setval('shared_group_id_seq', 1);
INSERT INTO shared_group_member (group_id, user_id, status) VALUES (1, 1, 'member');

REFRESH MATERIALIZED VIEW materialized.course_rating;
REFRESH MATERIALIZED VIEW materialized.course_review_rating;
REFRESH MATERIALIZED VIEW materialized.prof_rating;
REFRESH MATERIALIZED VIEW materialized.prof_review_rating;
REFRESH MATERIALIZED VIEW materialized.prof_teaches_course;
REFRESH MATERIALIZED VIEW materialized.course_search_index;
REFRESH MATERIALIZED VIEW materialized.prof_search_index;
