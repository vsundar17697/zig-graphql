#!/usr/bin/env python3
"""Run the end-to-end suites of some folders of `test/`, or of all.

    zig build && python3 scripts/run-suites.py [--list] [--jobs 2] [query http ...]

Every suite runs, whatever fails before it. The output of those that failed is
printed, and they are listed at the end. A new suite in one of the folders is
found by its name: `*_e2e.py`, `*_compare.py` or `*_calls.py`.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
FOLDERS = ("cli", "event", "federation", "function", "http", "import", "mutation", "operations",
           "permission", "query", "remote", "scalar", "schema", "types")
# These need more than Docker, Node and libpq, and have jobs of their own.
ELSEWHERE = {"operations/console_e2e.py", "operations/container_e2e.py", "operations/kubernetes_e2e.py"}


def suites(folders=FOLDERS):
    found = [path.relative_to(ROOT / "test").as_posix() for folder in folders for path in sorted((ROOT / "test" / folder).glob("*.py"))
             if path.stem.endswith(("_e2e", "_compare", "_calls"))]
    return [name for name in found if name not in ELSEWHERE]


def run(name):
    began = time.monotonic()
    done = subprocess.run([sys.executable, f"test/{name}"], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    print(f"{'ok    ' if done.returncode == 0 else 'FAILED'} {name} ({time.monotonic() - began:.0f} s)", flush=True)
    return name, done.returncode, done.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folders", nargs="*", help="folders of `test/`; all if none is named")
    parser.add_argument("--jobs", type=int, default=2, help="how many run at once")
    parser.add_argument("--list", action="store_true", help="only name them")
    given = parser.parse_args()
    unknown = set(given.folders) - set(FOLDERS)
    if unknown:
        parser.error(f"no such folder: {', '.join(sorted(unknown))}")
    chosen = suites(given.folders or FOLDERS)
    if given.list:
        return print("\n".join(chosen))
    with ThreadPoolExecutor(given.jobs) as pool:
        failed = [(name, output) for name, code, output in pool.map(run, chosen) if code]
    for name, output in failed:
        print(f"\n===== {name}\n{output[-20000:]}")
    print(f"\n{len(chosen) - len(failed)} of {len(chosen)} suites passed." + "".join(f"\nFAILED test/{name}" for name, _ in failed))
    sys.exit(bool(failed))


if __name__ == "__main__":
    main()
