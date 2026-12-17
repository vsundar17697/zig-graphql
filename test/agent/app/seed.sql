INSERT INTO member (name, email, salary) VALUES
    ('Ada', 'ada@example.test', 100), ('Ben', 'ben@example.test', 90),
    ('Cy', 'cy@example.test', 80), ('Dee', 'dee@example.test', 70);
INSERT INTO project (name, owner_id, archived) VALUES ('Alpha', 1, false), ('Beta', 2, false), ('Gamma', 1, true);
INSERT INTO task (project_id, author_id, assignee_id, title, status, priority, due, internal_note) VALUES
    (1, 1, 2, 'Write spec', 'done', 2, '2026-02-01', 'ada only'),
    (1, 1, 1, 'Build it', 'doing', 1, '2026-03-01', 'tight'),
    (1, 2, NULL, 'Test it', 'open', 3, NULL, NULL),
    (2, 2, 2, 'Plan launch', 'open', 4, '2026-04-01', 'secret'),
    (2, 1, 3, 'Review copy', 'doing', 3, NULL, NULL),
    (3, 1, 1, 'Archive me', 'done', 5, NULL, NULL);
INSERT INTO comment (task_id, author_id, body) VALUES
    (1, 2, 'Looks good'), (2, 1, 'Started'), (2, 2, 'Need help'), (4, 2, 'Draft ready');
INSERT INTO label (name) VALUES ('bug'), ('feature'), ('chore');
INSERT INTO task_label VALUES (1, 2), (2, 2), (3, 1), (4, 3);
