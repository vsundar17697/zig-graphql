#!/usr/bin/env python3
"""The work of others in a release, as a list that scanners read: an SBOM, in CycloneDX.

    scripts/parts.py >sbom.cdx.json

Run it once the console is built, which says what its scripts hold. npm's own list has
twice as many packages, most of which only build it. What a release loads from the system,
libpq above all, is not in it: `release.json` names that, and an image its packages.
"""
import json
from pathlib import Path
import re
from urllib.parse import quote

ROOT = Path(__file__).resolve().parents[1]
# In the console's styles, of which its build says nothing.
STYLES = ("@fontsource-variable/geist", "@fontsource-variable/geist-mono", "tailwindcss", "tw-animate-css")


def part(name, licence, version=None, source=None, **more):
    """One part. Those that were copied, and not installed, have no version."""
    said = {"type": "library", "name": name, "licenses": [{"expression": licence} if " " in licence else {"license": {"id": licence}}]}
    if version:
        said |= {"version": version, "purl": f"pkg:{source}/{quote(name)}@{version}"}
    return said | more


def main():
    locked = json.loads((ROOT / "console/package-lock.json").read_text())["packages"]
    scripts = re.findall(r"^## (\S+) - (\S+) \((.+)\)$", (ROOT / "console/dist/licenses.txt").read_text(), re.M)
    styles = [(name, locked["node_modules/" + name]["version"], locked["node_modules/" + name]["license"]) for name in STYLES]
    zig = part("zig", "MIT", (ROOT / ".zig-version").read_text().strip(), "generic",
               components=[part("musl", "MIT"), part("go", "BSD-3-Clause")])
    release = part("pg-gql", "Apache-2.0", re.search(r'\.version = "(.+)"', (ROOT / "build.zig.zon").read_text())[1], "generic", type="application")
    print(json.dumps({
        "bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1, "metadata": {"component": release},
        "components": [zig, part("shadcn/ui", "MIT")] + [part(name, licence, version, "npm") for name, version, licence in sorted(scripts + styles)],
    }, indent=1))


if __name__ == "__main__":
    main()
