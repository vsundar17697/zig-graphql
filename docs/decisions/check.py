"""Every decision is listed with its tests, and the tests exist.

    python3 docs/decisions/check.py
"""
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# Records before this one keep their tests in the table alone.
WITH_TESTS = 37


def named(text):
    return re.findall(r"`((?:test|src|console)/[\w./-]+\.\w+)`", text)


def main():
    wrong = []
    listed = {name: tests for name, tests in re.findall(r"^\| \[\d{4}\]\((\S+?)\) \|.*\| (.*?) \|$", (HERE / "README.md").read_text(), re.M)}
    records = {path.name: path.read_text() for path in HERE.glob("[0-9]*.md")}
    wrong += [f"{name} has no line in README.md" for name in sorted(records.keys() - listed.keys())]
    wrong += [f"README.md lists {name}, which does not exist" for name in sorted(listed.keys() - records.keys())]
    for name, tests in listed.items():
        if not named(tests) and not re.match(r"Superseded by \d{4}$|Every end-to-end suite$", tests):
            wrong.append(f"{name} is listed with no test")
        wrong += [f"README.md names {path}, which does not exist" for path in named(tests) if not (ROOT / path).is_file()]
    for name, text in sorted(records.items()):
        if int(name[:4]) < WITH_TESTS:
            continue
        section = text.partition("\n## Tests\n")[2]
        if not named(section):
            wrong.append(f"{name} has no Tests section that names a test")
        wrong += [f"{name} names {path}, which does not exist" for path in named(section) if not (ROOT / path).is_file()]
    if wrong:
        sys.exit("\n".join(wrong))
    print(f"{len(records)} decisions, each with its tests")


if __name__ == "__main__":
    main()
