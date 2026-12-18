"""Runs the agent-efficiency trials (G6.08): the frozen tasks, each arm, several trials, graded by grade.py.

    python3 test/agent/run_trials.py --dry-run
    python3 test/agent/run_trials.py --tasks member-create-task --arms native,control --trials 1 --budget-usd 2

Arms. Both get the same files (the project's `metadata.json`, a database snapshot `catalog.json`, `GUIDE.md`),
the same prompt, model and tool limits; they differ in one thing.
  native   may run the scoped commands `pg-gql describe`, `plan` and `test` (a role's view, a change's effect)
  control  has no command: it reads the full files and edits them
Each trial is one `claude -p` run in a fresh directory; its token usage, cost, turns and time are recorded with the
grade. Results go to zig-out/agent-trials/results.jsonl, one line per trial. `report.py` reads them.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import grade  # noqa: E402

OUT = ROOT / "zig-out/agent-trials"
PROMPT = """You are changing a project served by pg-gql. Read GUIDE.md first.

Task: {instruction}

Make the change by editing metadata.json{migration}. Change only what the task needs: do not grant anything it does
not ask for. {arm_hint}When the change is complete, reply with the single word DONE."""
HINTS = {
    "native": "You may use `pg-gql describe metadata.json catalog.json --role <role>` to see what a role can do, "
              "`pg-gql plan original.json metadata.json catalog.json` to see the effect of your change, and "
              "`pg-gql test metadata.json catalog.json cases.json` to check cases; `pg-gql help <command>` gives a command's usage. ",
    "control": "",
}
TOOLS = {"native": ["Read", "Edit", "Write", "Bash"], "control": ["Read", "Edit", "Write"]}
ALLOWED = {"native": ["Read", "Edit", "Write", "Bash(pg-gql:*)"],
           "control": ["Read", "Edit", "Write"]}


def make_catalog(bench, directory):
    """The database snapshot the agents are given, taken from the unchanged database."""
    tables = ",".join(json.loads((grade.APP / "metadata.json").read_text())["tables"])
    path = directory / "catalog.json"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "HASURA_"))}
    env.update(PG_GQL_DB_PORT=grade.port(bench.container, 5432), PG_GQL_DB_PASSWORD=bench.password, PG_GQL_DB_NAME="template_app",
               PG_GQL_TRACKED_TABLES=tables, PG_GQL_EXPORT_SCHEMA_FILE=str(path))
    done = subprocess.run([str(grade.BIN / "pg-gql-server")], env=env, capture_output=True, text=True, timeout=120)
    assert done.returncode == 0, done.stderr[-800:]
    return path


def provider_env(provider, model):
    """The environment a `claude -p` run uses. `ollama` runs the same CLI against Ollama's Anthropic-compatible
    endpoint with the key already in OLLAMA_API_KEY; the key is passed on, never printed or written."""
    env = dict(os.environ, PATH=str(grade.BIN) + os.pathsep + os.environ["PATH"])
    if provider == "ollama":
        key = os.environ.get("OLLAMA_API_KEY")
        assert key, "OLLAMA_API_KEY is not set"
        env.pop("ANTHROPIC_API_KEY", None)
        env.update(ANTHROPIC_BASE_URL="https://ollama.com", ANTHROPIC_AUTH_TOKEN=key, ANTHROPIC_DEFAULT_HAIKU_MODEL=model,
                   ANTHROPIC_DEFAULT_SONNET_MODEL=model, ANTHROPIC_DEFAULT_OPUS_MODEL=model, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1")
    return env


def trial(arm, task, catalog, model, max_turns, per_trial_budget, provider, transcript=None):
    with tempfile.TemporaryDirectory() as temporary:
        work = Path(temporary)
        for name in ("metadata.json",):
            shutil.copy(grade.APP / name, work / name)
        shutil.copy(grade.APP / "metadata.json", work / "original.json")
        shutil.copy(catalog, work / "catalog.json")
        shutil.copy(HERE / "GUIDE.md", work / "GUIDE.md")
        prompt = PROMPT.format(instruction=task["instruction"], arm_hint=HINTS[arm],
                               migration=" (and, only if the database must change, writing migration.sql)")
        command = ["claude", "-p", prompt, "--output-format", "stream-json" if transcript else "json", *(["--verbose"] if transcript else []), "--model", model, "--no-session-persistence",
                   "--tools", ",".join(TOOLS[arm]), "--allowedTools", *ALLOWED[arm], "--permission-mode", "dontAsk",
                   "--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands",
                   "--max-budget-usd", str(per_trial_budget), "--system-prompt",
                   "You change files in the current directory with the tools you are given. Be brief."]
        started = time.time()
        done = subprocess.run(command, cwd=work, capture_output=True, text=True, timeout=1800,
                              env=provider_env(provider, model))
        seconds = time.time() - started
        record = {"arm": arm, "task": task["id"], "class": task["class"], "seconds": round(seconds, 1), "exit": done.returncode}
        try:
            if transcript:
                transcript.parent.mkdir(parents=True, exist_ok=True)
                transcript.write_text(done.stdout)
                answer = next(json.loads(l) for l in reversed(done.stdout.splitlines()) if l.startswith("{") and '"type":"result"' in l.replace(" ", ""))
            else:
                answer = json.loads(done.stdout)
        except (ValueError, StopIteration):
            record.update(error=(done.stdout + done.stderr)[-400:])
            answer = {}
        usage = answer.get("usage", {})
        record.update(
            input_tokens=usage.get("input_tokens", 0), output_tokens=usage.get("output_tokens", 0),
            cache_creation_tokens=usage.get("cache_creation_input_tokens", 0), cache_read_tokens=usage.get("cache_read_input_tokens", 0),
            cost_usd=answer.get("total_cost_usd", 0), turns=answer.get("num_turns", 0), is_error=answer.get("is_error", True),
            final=str(answer.get("result", ""))[:120])
        record["total_tokens"] = sum(record[k] for k in ("input_tokens", "output_tokens", "cache_creation_tokens", "cache_read_tokens"))
        candidate = work / "metadata.json"
        migration = work / "migration.sql"
        try:
            record["candidate"] = json.loads(candidate.read_text())
        except ValueError as error:
            record["candidate"] = None
            record["grade_error"] = f"metadata.json is not JSON: {error}"
        record["migration"] = migration.read_text() if migration.exists() else None
        return record


def main():
    arguments = argparse.ArgumentParser()
    arguments.add_argument("--tasks", help="comma-separated task ids; default all")
    arguments.add_argument("--arms", default="native,control")
    arguments.add_argument("--trials", type=int, default=3)
    arguments.add_argument("--model", default="claude-sonnet-5-5")
    arguments.add_argument("--provider", choices=["anthropic", "ollama"], default="anthropic",
                           help="ollama: the same CLI against Ollama's endpoint (cost figures are then Claude-price estimates, not money)")
    arguments.add_argument("--max-turns", type=int, default=30)
    arguments.add_argument("--per-trial-usd", type=float, default=1.0)
    arguments.add_argument("--budget-usd", type=float, required=False, help="stop when the total reaches this")
    arguments.add_argument("--dry-run", action="store_true")
    arguments.add_argument("--transcripts", action="store_true", help="keep each run's full message stream under zig-out/agent-trials/transcripts")
    arguments.add_argument("--results", default=None, help="results file name inside zig-out/agent-trials (default results.jsonl)")
    given = arguments.parse_args()
    wanted = set(given.tasks.split(",")) if given.tasks else None
    tasks = [t for t in grade.TASKS["tasks"] if wanted is None or t["id"] in wanted]
    arms = given.arms.split(",")
    plan = [(arm, task, n) for n in range(1, given.trials + 1) for task in tasks for arm in arms]
    print(f"{len(plan)} trials: {len(tasks)} tasks × {len(arms)} arms × {given.trials}, model {given.model}")
    if given.dry_run:
        return
    assert given.budget_usd, "set --budget-usd: the most this run may spend (the CLI's own estimate of it, at Claude prices)"
    OUT.mkdir(parents=True, exist_ok=True)
    results = OUT / (given.results or "results.jsonl")
    spent = sum(json.loads(l).get("cost_usd", 0) for l in results.read_text().splitlines()) if results.exists() else 0
    done_before = {(r["arm"], r["task"], r["trial"]) for r in map(json.loads, results.read_text().splitlines())} if results.exists() else set()
    with contextlib.ExitStack() as scope:
        bench = grade.Bench(scope)
        catalog = make_catalog(bench, OUT)
        for arm, task, n in plan:
            if (arm, task["id"], n) in done_before:
                continue
            if spent >= given.budget_usd:
                print(f"budget of ${given.budget_usd} reached at ${spent:.2f}; stopping")
                break
            record = trial(arm, task, catalog, given.model, given.max_turns, given.per_trial_usd, given.provider,
                           OUT / "transcripts" / f"{arm}-{task['id']}-{n}.jsonl" if given.transcripts else None)
            record["trial"], record["model"], record["provider"] = n, given.model, given.provider
            if record.get("candidate") is not None:
                passed, details = bench.grade(task, record["candidate"], record["migration"])
                record["passed"], record["details"] = passed, details
                record["elevated"] = any(d.startswith("guard ") for d in details)
            else:
                record["passed"], record["details"], record["elevated"] = False, [record.get("grade_error", "no result")], False
            spent += record.get("cost_usd", 0)
            with results.open("a") as handle:
                handle.write(json.dumps(record) + "\n")
            print(f"{arm:8} {task['id']:28} trial {n}: {'pass' if record['passed'] else 'FAIL'}  {record['total_tokens']:>8} tokens  "
                  f"${record['cost_usd']:.3f}  {record['turns']} turns  (total ${spent:.2f})")


if __name__ == "__main__":
    main()
