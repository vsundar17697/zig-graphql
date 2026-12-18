"""Action transforms (G5.01): the substitution transforms v2 holds, imported,
make the same HTTP calls and give the same answers, synchronous and not.

    zig build && python3 test/mutation/transform_compare.py
"""
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import threading
import time
from urllib.parse import parse_qsl, urlsplit

ROOT = Path(__file__).resolve().parents[2]
for directory in ("test/replay", "test/query", "test/mutation"):
    sys.path.insert(0, str(ROOT / directory))
import replay  # noqa: E402
from action_compare import imported  # noqa: E402
from query_compare import same  # noqa: E402

SEED = "CREATE TABLE todo (id serial PRIMARY KEY, title text);"
CALLS = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def take(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0)).decode()
        parts = urlsplit(self.path)
        engine, _, path = parts.path.lstrip("/").partition("/")
        CALLS.append({"engine": engine, "method": self.command, "path": path,
                      "query": sorted(parse_qsl(parts.query, keep_blank_values=True)), "body": body,
                      "headers": {k.lower(): v for k, v in self.headers.items()
                                  if k.lower() == "content-type" or k.lower().startswith("x-")}})
        status, answer = 200, {"data": {"name": "N", "n": 5}}
        if path.startswith("refuse"):
            status, answer = 400, {"message": "no", "extensions": {"code": "nope"}}
        elif path.startswith("wrapped"):
            status, answer = 400, {"data": {"message": "wrapped", "extensions": {"code": "nope"}}}
        data = json.dumps(answer).encode()
        with contextlib.suppress(OSError):
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    do_POST = do_GET = do_PUT = do_PATCH = do_DELETE = take


def body(template):
    return {"body": {"action": "transform", "template": template}}


ANSWER = {"body": {"action": "transform", "template": '{"label": "{{$body.data.name}}-{{$body.data.n}}", "n": {{$body.data.n}}}'}}
TRANSFORMS = {  # name: (request, response)
    "whole": (body('{"all": {{$body.input}}, "name": {{$body.action.name}}, "who": {{$session_variables[\'x-hasura-user-id\']}}, '
                   '"sess": {{$body.session_variables}}, "q": {{$body.request_query}}, "base": "{{$base_url}}", "lit": [1, true, null, 1.5]}'), ANSWER),
    "strings": (body('{"text": "a {{$body.input.s}} {{$body.input.n}} b", "obj": "{{$body.input.o}}", "none": "{{$body.input.m}}", '
                     '"both": "{{$body.input.n}}{{$body.input.s}}", "value": {{$body.input.m}}, "uni": "\\u00e9\\n"}'), ANSWER),
    "scalar": (body("{{$body.input.s}}"), ANSWER),
    "moved": ({"method": "PUT", "url": "{{$base_url}}/u/{{$body.input.s}}/{{$body.input.n}}?k=v",
               "query_params": {"q": "{{$body.input.s}} {{$body.input.n}}", "z": "lit&x=y", "nul": "{{$body.input.m}}", "obj": "{{$body.input.o}}"},
               "body": {"action": "remove"}}, ANSWER),
    "get": ({"method": "GET", "url": "{{$base_url}}/g", "body": {"action": "remove"}}, ANSWER),
    "patched": ({"method": "PATCH"}, ANSWER),
    "headers": ({"request_headers": {"add_headers": {"X-Static": "override", "x-n": "{{$body.input.n}}", "x-nul": "{{$body.input.m}}"},
                                     "remove_headers": []}}, ANSWER),
    "removed": ({"request_headers": {"add_headers": {"x-a": "lit"}, "remove_headers": ["x-static", "content-type"]}}, ANSWER),
    "form": ({"body": {"action": "x_www_form_urlencoded",
                       "form_template": {"a": "{{$body.input.s}} &=", "b": "{{$body.input.o}}", "c": "{{$body.input.n}}"}}}, ANSWER),
    "kept": ({"url": "{{$base_url}}?fixed=1&s={{$body.input.s}}"}, ANSWER),
    "replaced": ({"url": "{{$base_url}}?gone=1", "query_params": {"only": "this"}}, ANSWER),
    # The handler URL's own query: kept unless parameters are declared.
    "replaced_own": ({"query_params": {"only": "this"}}, ANSWER),
    # A response template also rewrites a refusal: one that fits it, one that does not.
    "wrapped": ({"url": "{{$base_url}}/wrapped"}, body("{{$body.data}}")),
    "refuse": ({"url": "{{$base_url}}/refuse"}, ANSWER),
}
ARGUMENTS = [{"name": "s", "type": "String"}, {"name": "n", "type": "Int"}, {"name": "o", "type": "O"}, {"name": "m", "type": "String"}]
GIVEN = '(s: "ab", n: 3, o: {k: "v"}, m: null)'

CASES = [dict(name=name, query="mutation { %s%s { label n } }" % (name, GIVEN), headers={"x-hasura-user-id": "u1"})
         for name in TRANSFORMS]
# A path the data does not have: both refuse, and neither calls.
CASES.append(dict(name="absent", query="mutation { whole_absent { label } }", headers={"x-hasura-user-id": "u1"}))
CASES.append(dict(name="later", query="LATER", headers={"x-hasura-user-id": "u1"}))


def deferred(send, url, headers):
    submitted = send(url, {"query": "mutation { later%s }" % GIVEN}, headers)
    ident = submitted["body"]["data"]["later"]
    ask = {"query": '{ later(id: "%s") { output { label n } errors } }' % ident}
    deadline = time.time() + 30
    while True:
        answer = send(url, ask, headers)
        found = answer["body"]["data"]["later"]
        if found["output"] is not None or found["errors"] is not None:
            return answer
        assert time.time() < deadline, found
        time.sleep(0.2)


def readable(call):
    """A call as a handler reads it: JSON and form bodies by their content."""
    out = dict(call, query=[list(pair) for pair in call["query"]])
    del out["engine"]
    if out["path"].startswith("form"):
        out["body"] = sorted(map(list, parse_qsl(out["body"])))
    elif out["body"]:
        out["body"] = json.loads(out["body"])
    return out


def main():
    server = ThreadingHTTPServer(("0.0.0.0" if sys.platform == "linux" else "127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    handler_port = server.server_address[1]

    def configure(_, admin):
        def call(kind, **args):
            admin({"type": kind, "args": args})

        call("pg_track_table", source="default", table="todo")
        call("set_custom_types", input_objects=[{"name": "O", "fields": [{"name": "k", "type": "String"}]}],
             objects=[{"name": "Out", "fields": [{"name": "label", "type": "String"}, {"name": "n", "type": "Int"}]}])
        declared = dict(TRANSFORMS, whole_absent=(body("{{$body.input.s}}"), ANSWER), later=TRANSFORMS["whole"])
        for name, (request, response) in declared.items():
            call("create_action", name=name, definition={
                "kind": "asynchronous" if name == "later" else "synchronous", "type": "mutation", "output_type": "Out",
                # The form's path says how to read its body.
                "handler": f"http://host.docker.internal:{handler_port}/hasura" + ("/form" if name == "form" else "")
                + ("?own=1" if name in ("patched", "replaced_own") else ""),
                "arguments": [] if name == "whole_absent" else ARGUMENTS,
                "headers": [{"name": "x-static", "value": "v"}],
                "request_transform": dict(request, version=2, template_engine="Kriti"),
                "response_transform": dict(response, version=2, template_engine="Kriti")})

    def prepare(admin, environment):
        return imported(admin, environment, handler_port)

    calls = {}
    original = replay.post

    def post(url, sent, headers):
        start = len(CALLS)
        answer = deferred(original, url, headers) if sent.get("query") == "LATER" else original(url, sent, headers)
        for found in CALLS[start:]:
            calls.setdefault((sent["query"], found["engine"]), []).append(found)
        return answer

    replay.post = post
    try:
        observed = replay.run_engines(CASES, None, SEED, configure, prepare)
    finally:
        replay.post = original
        server.shutdown()

    failed = []
    for spec in CASES:
        result = observed[spec["name"]]
        old, new = result["hasura"]["body"], result["zig"]["body"]
        made = {engine: [readable(c) for c in calls.get((spec["query"], engine), [])] for engine in ("hasura", "zig")}
        # The base URL each engine was given differs only by its own name.
        text = json.dumps(made["hasura"], sort_keys=True).replace("/hasura", "/zig").replace("host.docker.internal", "127.0.0.1")
        made["hasura"] = json.loads(text)
        if spec["name"] == "absent":
            agree = not made["hasura"] and not made["zig"] and old.get("errors") and new.get("errors")
        elif spec["name"] == "refuse":
            # The template does not fit the refusal: both lose it, in their own words.
            agree = old.get("errors") and new.get("errors") and "no" not in [e["message"] for e in new["errors"]] \
                and made["hasura"] == made["zig"] and len(made["zig"]) == 1
        else:
            agree = same(old, new) and made["hasura"] == made["zig"] and len(made["zig"]) == 1
        if not agree:
            failed.append(spec["name"])
            print("CASE", spec["name"], json.dumps(old), json.dumps(new), json.dumps(made["hasura"]), json.dumps(made["zig"]), sep="\n  ")
    assert not failed, failed
    print(f"transforms passed: {len(CASES)} requests make v2's calls and give its answers")


if __name__ == "__main__":
    main()
