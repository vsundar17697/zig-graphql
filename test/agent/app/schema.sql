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
