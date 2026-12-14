"""`pg-gql dev`, `ops` and `call` from a fresh app (G2.08).

    zig build && python3 test/cli/dev_e2e.py
"""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/replay"))
from replay import free_port, http_ok  # noqa: E402

PG_GQL = str(ROOT / "zig-out/bin/pg-gql")


def cli(*args, expect=0):
    done = subprocess.run([PG_GQL, *map(str, args)], capture_output=True, text=True, timeout=120)
    assert done.returncode == expect, (args, done.returncode, done.stdout, done.stderr)
    return json.loads(done.stdout)


class Dev:
    """One `pg-gql dev` process, run until stopped."""

    def __init__(self, app, port, management, *extra):
        self.log = []
        self.process = subprocess.Popen(
            [PG_GQL, "dev", str(app), "--port", port, "--management-port", management, *extra],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.reader = threading.Thread(target=lambda: self.log.extend(self.process.stdout), daemon=True)
        self.reader.start()
        # The first start builds the app.
        deadline = time.monotonic() + 600
        while not http_ok("http://127.0.0.1:" + port + "/readyz"):
            if self.process.poll() is not None or time.monotonic() > deadline:
                raise AssertionError("dev did not start: " + self.stop())
            time.sleep(0.25)

    def stop(self):
        self.process.terminate()
        self.process.wait(timeout=30)
        self.reader.join(timeout=10)
        return "".join(self.log)


def main():
    with tempfile.TemporaryDirectory() as temporary:
        app = Path(temporary) / "app"
        cli("new", app, "--engine", ROOT, "--isolation", "database")
        subprocess.run(["git", "init", "-q"], cwd=app, check=True)
        port, management = free_port(), free_port()
        assert cli("ops", app, expect=1) == {"error": "DevNotStarted"}

        running = None
        try:
            # A busy port is reported before a database is created.
            with socket.socket() as busy:
                busy.bind(("127.0.0.1", 0))
                busy.listen()
                conflict = cli("dev", app, "--port", busy.getsockname()[1], "--management-port", management, expect=2)
                assert conflict == {"error": "PortInUse"}, conflict
                assert not (app / ".pg-gql/dev.json").exists()

            # One command from a fresh app.
            running = Dev(app, port, management)
            state = app / ".pg-gql/dev.json"
            assert state.stat().st_mode & 0o777 == 0o600
            ignored = subprocess.run(["git", "check-ignore", "-q", ".pg-gql/dev.json"], cwd=app)
            assert ignored.returncode == 0, "the dev secrets are not ignored"

            operations = {operation["id"]: operation for operation in cli("ops", app)}
            assert set(operations) == {"reserveSeat", "seatAvailability", "getReservation", "changeReservation"}, operations
            assert operations["reserveSeat"]["module"] == "reservations"
            assert operations["reserveSeat"]["claims"] == ["x-hasura-user-id"]

            for headers in ({}, {"x-hasura-admin-secret": "wrong"}):
                request = urllib.request.Request("http://127.0.0.1:" + management + "/operations", headers=headers)
                try:
                    urllib.request.urlopen(request, timeout=10)
                    raise AssertionError("operations listed without the secret")
                except urllib.error.HTTPError as error:
                    assert error.code == 401, error.code

            def available():
                answer = cli("call", app, "seatAvailability", "--args", '{"seat_id":7}', "--role", "viewer")
                return answer["data"]["seatAvailability"]["available"]

            assert available() == 5
            reserve = ["call", app, "reserveSeat", "--args", '{"seat_id":7,"quantity":2}']
            session = '{"x-hasura-user-id":"1"}'
            made = cli(*reserve, "--role", "member", "--session", session)
            assert made["data"]["reserveSeat"]["reservation_id"] == 1, made
            assert available() == 3
            assert "errors" in cli(*reserve, "--role", "viewer", "--session", session, expect=2)
            assert cli("call", app, "dropSeat", expect=2) == {"error": "UnknownOperation"}
            assert cli("call", app, "seatAvailability", expect=2) == {"error": "MissingArgument"}
            assert cli("call", app, "seatAvailability", "--args", '{"seat_id":7,"x":1}', expect=2) == {
                "error": "UnknownArgument"}
            assert cli(*reserve, "--session", '{"x-hasura-role":"member"}', expect=2) == {"error": "InvalidSession"}
            assert available() == 3

            log = running.stop()
            running = None
            assert "applied 0001_reservations.sql" in log and "applied seed" in log, log
            assert cli("ops", app, expect=1) == {"error": "DevNotRunning"}

            # A repeat start keeps the data and applies nothing again.
            running = Dev(app, port, management)
            assert available() == 3
            log = running.stop()
            running = None
            assert "applied " not in log, log

            # An edited seed or migration is refused, not skipped.
            seed = app / "dev/seed.sql"
            original = seed.read_text()
            seed.write_text(original + "INSERT INTO seat VALUES (9, 1);\n")
            assert cli("dev", app, "--port", port, "--management-port", management, expect=2) == {
                "error": "StaleFixture"}

            # A failing migration leaves no half-applied state; reset rebuilds.
            seed.write_text(original)
            added = app / "migrations/0002_note.sql"
            added.write_text("CREATE TABLE note (note_id int PRIMARY KEY);\nSELECT broken;\n")
            assert cli("dev", app, "--port", port, "--management-port", management, expect=1) == {"error": "SqlFailed"}
            added.write_text("CREATE TABLE note (note_id int PRIMARY KEY);\n")
            running = Dev(app, port, management)
            log = running.stop()
            running = None
            assert "applied 0002_note.sql" in log, log

            seed.write_text(original + "INSERT INTO seat VALUES (9, 1);\n")
            running = Dev(app, port, management, "--reset")
            assert available() == 5
        finally:
            if running:
                running.stop()
            if (app / ".pg-gql/dev.json").exists():
                container = json.loads((app / ".pg-gql/dev.json").read_text())["container"]
                subprocess.run(["docker", "rm", "-f", "-v", container], stdout=subprocess.DEVNULL, check=True)
    print("dev e2e passed")


if __name__ == "__main__":
    main()
