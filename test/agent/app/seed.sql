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
INSERT INTO team (name, lead_id) VALUES ('Core', 1), ('Growth', 2);
INSERT INTO team_member VALUES (1, 1, 'lead'), (1, 3, 'member'), (2, 2, 'lead');
INSERT INTO sprint (project_id, name, starts_on, ends_on, goal) VALUES (1, 'S1', '2026-01-05', '2026-01-19', 'ship'), (2, 'S1', '2026-01-05', '2026-01-19', NULL);
INSERT INTO milestone (project_id, title, due, reached) VALUES (1, 'Alpha', '2026-03-01', false), (2, 'Beta', '2026-05-01', false);
INSERT INTO tag (name, colour) VALUES ('urgent', 'red'), ('later', 'blue');
INSERT INTO task_tag VALUES (2, 1), (4, 2);
INSERT INTO attachment (task_id, uploader_id, filename, bytes) VALUES (1, 1, 'spec.pdf', 1024), (4, 2, 'plan.png', 2048);
INSERT INTO notification (member_id, task_id, kind) VALUES (1, 2, 'assigned'), (2, 1, 'commented');
INSERT INTO activity (task_id, actor_id, action) VALUES (1, 1, 'created'), (2, 1, 'created');
INSERT INTO integration (project_id, kind, endpoint, secret) VALUES (1, 'slack', 'https://hooks.example.test/a', 'shh');
INSERT INTO webhook_delivery (integration_id, status, body) VALUES (1, 200, 'ok');
INSERT INTO plan (name, seats, monthly_cents) VALUES ('Team', 10, 5000);
INSERT INTO invoice (plan_id, period, amount_cents, paid) VALUES (1, '2026-01', 5000, true);
INSERT INTO setting VALUES ('theme', 'light', false), ('smtp_password', 'hunter2', true);
INSERT INTO audit_log (actor_id, action, target) VALUES (1, 'login', 'member:1');

