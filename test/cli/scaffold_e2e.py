"""`pg-gql new` and `upgrade` never overwrite an edited file (G2.07).

    zig build && python3 test/cli/scaffold_e2e.py
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
STARTER = ROOT / "examples/reservations"
MODULE = "src/features/reservations/module.zig"
RULES = "src/features/reservations/rules.zig"
MAIN = "src/main.zig"


def cli(*args, expect=0):
    done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), *map(str, args)],
                          capture_output=True, text=True, timeout=60)
    assert done.returncode == expect, (args, done.returncode, done.stdout, done.stderr)
    return json.loads(done.stdout)


def statuses(report):
    return {entry["path"]: entry["status"] for entry in report["files"]}


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def main():
    with tempfile.TemporaryDirectory() as temporary:
        app = Path(temporary) / "app"
        # The choice is part of creating an app, and only once.
        assert cli("new", app, "--engine", ROOT, expect=2) == {"error": "MissingIsolation"}
        assert cli("new", app, "--engine", ROOT, "--isolation", "rows", expect=2) == {"error": "UnknownIsolation"}
        done = subprocess.run([str(ROOT / "zig-out/bin/pg-gql"), "new", str(app), "--engine", str(ROOT),
                               "--isolation", "database", "--isolation", "schema"], capture_output=True, text=True, timeout=60)
        assert done.returncode == 1 and "given twice" in done.stderr and not app.exists(), done.stderr
        cli("new", app, "--engine", ROOT, "--isolation", "database")
        declared = app / "project/tenancy.json"
        assert json.loads(declared.read_text())["isolation"] == "database"
        declared.write_text(declared.read_text().replace('"main"', '"home"'))
        record_path = app / ".pg-gql/scaffold.json"
        for command in (["zig", "build", "test"], ["zig", "build"]):
            subprocess.run(command, cwd=app, check=True, timeout=600)
        assert cli("new", app, "--engine", ROOT, "--isolation", "schema", expect=2) == {"error": "DirectoryNotEmpty"}
        assert set(statuses(cli("upgrade", app)).values()) == {"unchanged"}
        assert '"home"' in declared.read_text()

        def record():
            return json.loads(record_path.read_text())

        def offered_before(path, content):
            """Pretend an earlier starter had `content` here."""
            changed = record()
            changed["files"][path] = digest(content)
            record_path.write_text(json.dumps(changed))

        # An edit survives when the starter did not change.
        edited = (app / RULES).read_text() + "// ours\n"
        (app / RULES).write_text(edited)
        assert statuses(cli("upgrade", app))[RULES] == "kept"
        assert (app / RULES).read_text() == edited

        # An untouched file follows the starter.
        (app / MAIN).write_text("// an earlier starter\n")
        offered_before(MAIN, "// an earlier starter\n")
        assert statuses(cli("upgrade", app))[MAIN] == "updated"
        assert (app / MAIN).read_text() == (STARTER / MAIN).read_text()

        # Both changed: neither is lost, and it stays reported until merged.
        ours = (app / MODULE).read_text() + "// ours\n"
        (app / MODULE).write_text(ours)
        offered_before(MODULE, "// an earlier starter\n")
        for _ in range(2):
            report = cli("upgrade", app, expect=2)
            assert statuses(report)[MODULE] == "conflict" and report["conflicts"] == 1, report
        assert (app / MODULE).read_text() == ours
        proposed = app / ".pg-gql/upgrade" / MODULE
        assert proposed.read_text() == (STARTER / MODULE).read_text()
        (app / MODULE).write_text(proposed.read_text())
        assert statuses(cli("upgrade", app))[MODULE] == "unchanged"

        # A deleted file stays deleted.
        (app / RULES).unlink()
        assert statuses(cli("upgrade", app))[RULES] == "removed"
        assert not (app / RULES).exists()

        # Repinning changes the engine path and nothing else.
        other = Path(temporary) / "engine-next"
        other.mkdir()
        (other / "build.zig.zon").write_text("")
        package = app / "build.zig.zon"
        package.write_text("// our note\n" + package.read_text())
        before = package.read_text()
        cli("upgrade", app, "--engine", other)
        assert package.read_text() == before.replace(
            json.dumps(os.path.relpath(ROOT, app.resolve())), json.dumps("../engine-next")), package.read_text()

        # A record from a newer engine is left alone.
        newer = record()
        newer["engine"] = "99.0.0"
        record_path.write_text(json.dumps(newer))
        (app / MAIN).write_text("// ours\n")
        offered_before(MAIN, "// ours\n")
        snapshot = record_path.read_text()
        assert cli("upgrade", app, expect=2) == {"error": "UnknownScaffold"}
        assert (app / MAIN).read_text() == "// ours\n" and record_path.read_text() == snapshot
    print("scaffold e2e passed")


if __name__ == "__main__":
    main()
