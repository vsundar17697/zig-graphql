"""A report of baseline.py as a Markdown table.

    python3 test/perf/table.py baseline.json
"""
import json
import sys

report = json.load(open(sys.argv[1]))
host = report["host"]
print(f"{host['system']}, {host['cpus']} CPUs, load {host['load_before'][0]:.1f} before. "
      f"{report['seconds_per_paced_run']} s each. Latency in ms.\n")
print("| Workload, rate | Engine | p50 / p95 / p99 | Failures | Engine CPU ms | DB CPU ms | RSS MB |\n|---|---|---|---|---|---|---|")
over = []
for name, entry in report["workloads"].items():
    for engine, title in (("sql", "SQL"), ("v2", "v2"), ("zig", "pg-gql")):
        result, paced = entry[engine], entry[engine]["paced"]
        print(f"| {name + ', ' + str(entry['rate']) + '/s' if engine == 'sql' else ''} | {title} | {paced['p50']} / {paced['p95']} / {paced['p99']} "
              f"| {paced.get('failures', '–')} | {result.get('engine_cpu_ms_per_request', '–')} | {result['db_cpu_ms_per_request']} | {result.get('engine_rss_mb', '–')} |")
    if entry["zig"]["paced"]["p95"] > 1.1 * entry["v2"]["paced"]["p95"]:
        over.append(name)
print("\nOver the target (p95 within 10% of v2): " + (", ".join(over) or "none") + ".")
