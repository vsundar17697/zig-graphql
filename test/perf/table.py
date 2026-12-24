"""A report of baseline.py, photos.py or places.py as a Markdown table.

    python3 test/perf/table.py baseline.json [--check]

`--check` fails if pg-gql is over the target: p95 within 10% of v2.
"""
import json
import sys

report = json.load(open(sys.argv[1]))
over = []


def held(name, v2, ours):
    if ours["p95"] > 1.1 * v2["p95"] or ours["failures"]:
        over.append(name)


if "loads" in report:
    print(f"{report['system']}, {report['cpus']} CPUs, load {report['load_before'][0]:.1f} before. {report['seconds']} s each. "
          "v2 / pg-gql, latency in ms. Beside SQL written by hand where v2 cannot.\n")
    print("| Operation, rate | p50 | p95 | Failures | Engine CPU ms | DB CPU ms | RSS MB |\n|---|---|---|---|---|---|---|")
    for name, entry in report["loads"].items():
        v2, ours = entry.get("hge", {}), entry["zig"]
        beside = v2 or entry["sql"]
        print(f"| {name}, {entry['rate']}/s | " + " | ".join(
            f"{beside.get(key, '–')} / {ours[key]}" for key in ("p50", "p95", "failures", "engine_cpu_ms", "db_cpu_ms", "engine_rss_mb")) + " |")
        held(name, v2 or {"p95": float("inf")}, ours)
    if report["fastest"]:
        print("\n| Most a second | v2 | pg-gql |\n|---|---:|---:|")
    for name, most in report["fastest"].items():
        print(f"| {name} | {most['hge'][0]:,} | {most['zig'][0]:,} |")
else:
    host = report["host"]
    print(f"{host['system']}, {host['cpus']} CPUs, load {host['load_before'][0]:.1f} before. "
          f"{report['seconds_per_paced_run']} s each. Latency in ms.\n")
    print("| Workload, rate | Engine | p50 / p95 / p99 | Failures | Engine CPU ms | DB CPU ms | RSS MB |\n|---|---|---|---|---|---|---|")
    for name, entry in report["workloads"].items():
        for engine, title in (("sql", "SQL"), ("v2", "v2"), ("zig", "pg-gql")):
            result, paced = entry[engine], entry[engine]["paced"]
            print(f"| {name + ', ' + str(entry['rate']) + '/s' if engine == 'sql' else ''} | {title} | {paced['p50']} / {paced['p95']} / {paced['p99']} "
                  f"| {paced.get('failures', '–')} | {result.get('engine_cpu_ms_per_request', '–')} | {result['db_cpu_ms_per_request']} | {result.get('engine_rss_mb', '–')} |")
        held(name, entry["v2"]["paced"], entry["zig"]["paced"])
print("\nOver the target (p95 within 10% of v2): " + (", ".join(over) or "none") + ".")
if over and "--check" in sys.argv:
    sys.exit(1)
