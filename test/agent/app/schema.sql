-- The proof application the agent trials (G6.08) change: a small work board.
CREATE TABLE member (
    id serial PRIMARY KEY,
    name text NOT NULL,
    email text NOT NULL,
    salary integer NOT NULL DEFAULT 0
);
CREATE TABLE project (
    id serial PRIMARY KEY,
    name text NOT NULL,
    owner_id integer NOT NULL REFERENCES member (id),
    archived boolean NOT NULL DEFAULT false
);
CREATE TABLE task (
    id serial PRIMARY KEY,
    project_id integer NOT NULL REFERENCES project (id),
    author_id integer NOT NULL REFERENCES member (id),
    assignee_id integer REFERENCES member (id),
    title text NOT NULL,
    status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'doing', 'done')),
    priority integer NOT NULL DEFAULT 3 CHECK (priority BETWEEN 1 AND 5),
    due date,
    internal_note text
);
CREATE TABLE comment (
    id serial PRIMARY KEY,
    task_id integer NOT NULL REFERENCES task (id),
    author_id integer NOT NULL REFERENCES member (id),
    body text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z'
);
CREATE TABLE label (
    id serial PRIMARY KEY,
    name text NOT NULL UNIQUE
);
CREATE TABLE task_label (
    task_id integer NOT NULL REFERENCES task (id),
    label_id integer NOT NULL REFERENCES label (id),
    PRIMARY KEY (task_id, label_id)
);

-- The rest of the product: tables the tasks never touch, as a real project has.
CREATE TABLE team (id serial PRIMARY KEY, name text NOT NULL, lead_id integer REFERENCES member (id), created_at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z');
CREATE TABLE team_member (team_id integer NOT NULL REFERENCES team (id), member_id integer NOT NULL REFERENCES member (id), role text NOT NULL DEFAULT 'member', PRIMARY KEY (team_id, member_id));
CREATE TABLE sprint (id serial PRIMARY KEY, project_id integer NOT NULL REFERENCES project (id), name text NOT NULL, starts_on date NOT NULL, ends_on date NOT NULL, goal text);
CREATE TABLE milestone (id serial PRIMARY KEY, project_id integer NOT NULL REFERENCES project (id), title text NOT NULL, due date, reached boolean NOT NULL DEFAULT false);
CREATE TABLE tag (id serial PRIMARY KEY, name text NOT NULL UNIQUE, colour text NOT NULL DEFAULT 'grey');
CREATE TABLE task_tag (task_id integer NOT NULL REFERENCES task (id), tag_id integer NOT NULL REFERENCES tag (id), PRIMARY KEY (task_id, tag_id));
CREATE TABLE attachment (id serial PRIMARY KEY, task_id integer NOT NULL REFERENCES task (id), uploader_id integer NOT NULL REFERENCES member (id), filename text NOT NULL, bytes integer NOT NULL, content_type text NOT NULL DEFAULT 'application/octet-stream', uploaded_at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z');
CREATE TABLE notification (id serial PRIMARY KEY, member_id integer NOT NULL REFERENCES member (id), task_id integer REFERENCES task (id), kind text NOT NULL, read boolean NOT NULL DEFAULT false, created_at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z');
CREATE TABLE activity (id serial PRIMARY KEY, task_id integer NOT NULL REFERENCES task (id), actor_id integer NOT NULL REFERENCES member (id), action text NOT NULL, detail jsonb NOT NULL DEFAULT '{}', at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z');
CREATE TABLE integration (id serial PRIMARY KEY, project_id integer NOT NULL REFERENCES project (id), kind text NOT NULL, endpoint text NOT NULL, secret text NOT NULL, enabled boolean NOT NULL DEFAULT true);
CREATE TABLE webhook_delivery (id serial PRIMARY KEY, integration_id integer NOT NULL REFERENCES integration (id), status integer NOT NULL, body text, at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z');
CREATE TABLE plan (id serial PRIMARY KEY, name text NOT NULL, seats integer NOT NULL, monthly_cents integer NOT NULL);
CREATE TABLE invoice (id serial PRIMARY KEY, plan_id integer NOT NULL REFERENCES plan (id), period text NOT NULL, amount_cents integer NOT NULL, paid boolean NOT NULL DEFAULT false);
CREATE TABLE setting (key text PRIMARY KEY, value text NOT NULL, secret boolean NOT NULL DEFAULT false);
CREATE TABLE audit_log (id serial PRIMARY KEY, actor_id integer REFERENCES member (id), action text NOT NULL, target text NOT NULL, at timestamptz NOT NULL DEFAULT '2026-01-01T00:00:00Z');
