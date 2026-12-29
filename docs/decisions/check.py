"""Every decision is listed with its tests, and the tests exist. So are the uses the
README recommends (0040), whose tests must also run for each change. No page links
nowhere, and the reference lists every setting and command.

    python3 docs/decisions/check.py
"""
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# Records before this one keep their tests in the table alone.
WITH_TESTS = 37


def named(text):
    return re.findall(r"`((?:test|src|console)/[\w./-]+\.\w+)`", text)


def headings(path):
    """As GitHub makes them into anchors."""
    text = re.sub(r"^```.*?^```", "", path.read_text(), flags=re.M | re.S)
    return {re.sub(r"[^\w\- ]", "", line.strip().lower().replace("`", "")).replace(" ", "-") for line in re.findall(r"^#+ (.*)$", text, re.M)}


def broken(page):
    """Links of a page that lead nowhere."""
    for text, target in re.findall(r"\[([^\]]*)\]\(([^)\s]+)\)", re.sub(r"^```.*?^```|`[^`\n]+`(?!\])", "", page.read_text(), flags=re.M | re.S)):
        if re.match(r"\w+:", target):
            continue
        name, _, anchor = target.partition("#")
        path = (page.parent / name).resolve() if name else page
        if not path.exists():
            yield f"{page.relative_to(ROOT)} links to {target}, which does not exist"
        elif anchor and path.suffix == ".md" and anchor not in headings(path):
            yield f"{page.relative_to(ROOT)} links to {target}, and there is no such heading"


def ran():
    """What every change is put through: the two workflows, and what they run in turn."""
    text = "\n".join((ROOT / ".github/workflows" / name).read_text() for name in ("ci.yml", "performance.yml"))
    text += "".join((ROOT / path).read_text() for path in set(re.findall(r"scripts/[\w-]+\.sh", text)))
    found = set(re.findall(r"test/[\w/]+\.py", text))
    for folders in re.findall(r"^ +- ((?:[a-z]+ ?)+)$", text.partition("        folders:\n")[2].partition("    steps:")[0], re.M):
        listed = subprocess.check_output([sys.executable, "scripts/run-suites.py", "--list", *folders.split()], cwd=ROOT, text=True)
        found |= {f"test/{name}" for name in listed.split()}
    if "test/perf/compare.py" in found:
        found |= {f"test/perf/{name}.py" for name in re.findall(r"^import (\w+)", (ROOT / "test/perf/compare.py").read_text(), re.M)}
    return found


def uses():
    """The README's recommended uses, each with a test that is run."""
    text = (ROOT / "README.md").read_text().partition("\n## What to use it for\n")[2].partition("\n### ")[0]
    rows = [line for line in text.splitlines() if line.startswith("| **")]
    if not rows:
        yield "README.md recommends no use"
    running = ran()
    for row in rows:
        tests = re.findall(r"\]\((test/[\w/]+\.py)\)", row.rpartition(" | ")[2])
        if not tests:
            yield f"README.md recommends without a test: {row[:70]}"
        yield from (f"README.md relies on {test}, which is not run for each change" for test in tests if test not in running)


def pages():
    """Every page of the repository, new ones too."""
    names = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "*.md"], cwd=ROOT, text=True)
    return [path for path in map(ROOT.joinpath, sorted(set(names.splitlines()))) if path.is_file()]


def unlisted():
    """Settings and commands that the reference leaves out, or that are gone."""
    server = (ROOT / "src/http_server/server.zig").read_text()
    settings = {"PG_GQL_" + name for name in re.findall(r'\.name = "([A-Z0-9_]+)", \.help = ', server)}
    usage = (ROOT / "src/cli/main.zig").read_text()
    commands = {name for names in re.findall(r"^\s*\\\\(?:usage:|      ) pg-gql ([\w|-]+)", usage, re.M) for name in names.split("|")}
    for page, real, found in (("configuration", settings, r"^\| `(PG_GQL_\w+)`"), ("cli", commands, r"^\| `([\w-]+)")):
        said = set(re.findall(found, (ROOT / f"docs/reference/{page}.md").read_text(), re.M))
        if not real:
            yield f"check.py finds nothing to compare docs/reference/{page}.md with"
        yield from (f"docs/reference/{page}.md does not list {name}" for name in sorted(real - said))
        yield from (f"docs/reference/{page}.md lists {name}, which does not exist" for name in sorted(said - real))


def aside():
    """Sources that JSON a caller nested deeply could end the process through (0055)."""
    for path in sorted(path for folder in ("src", "examples") for path in (ROOT / folder).rglob("*.zig")):
        if path.parent != ROOT / "src/json" and not {".zig-cache", "zig-pkg"} & set(path.parts):
            for number, line in enumerate(path.read_text().splitlines(), 1):
                if re.search(r"json\.Stringify|parseFrom(Slice|TokenSource|Value)(Leaky)?\((std\.json\.)?Value\b", line):
                    yield f"{path.relative_to(ROOT)}:{number} reads or writes JSON without the module json (0055)"


def main():
    wrong = [*(fault for page in pages() for fault in broken(page)), *uses(), *unlisted(), *aside()]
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
    print(f"{len(records)} decisions, each with its tests; every recommended use has one that runs")


if __name__ == "__main__":
    main()
