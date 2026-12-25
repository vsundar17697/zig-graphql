"""Sets up a test database as a project's one database, as `pg-gql setup`
does for a real one. A server serves no other kind. Also a script:
`python3 test/bind.py <database>`, with PGGQL_TEST_* saying where."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def bind(database, host=None, port=None, user=None, password=None, project=ROOT / "test/fixtures/project.json"):
    def setting(value, name, default):
        return str(value if value is not None else os.getenv("PGGQL_TEST_" + name, default))

    target = {"host": setting(host, "HOST", "127.0.0.1"), "port": int(setting(port, "PORT", "15432")),
              "user": setting(user, "USER", "pggql"), "database": database}
    for key in ("SSLMODE", "SSLROOTCERT"):
        if "PGGQL_TEST_" + key in os.environ:
            target[key.lower()] = os.environ["PGGQL_TEST_" + key]
    with tempfile.NamedTemporaryFile("w", suffix=".json") as targets:
        json.dump({"main": target}, targets)
        targets.flush()
        done = subprocess.run(
            [str(ROOT / "zig-out/bin/pg-gql"), "setup", str(project), targets.name],
            env=dict(os.environ, PGPASSWORD=setting(password, "PASSWORD", "")), capture_output=True, text=True, timeout=60)
    assert done.returncode == 0, (database, done.stdout, done.stderr[-2000:])


if __name__ == "__main__":
    bind(sys.argv[1])
