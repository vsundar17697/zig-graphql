"""authentik for the tests: examples/auth/authentik on a free port, and people
signing in at it the way a browser does.

    with contextlib.ExitStack() as scope:
        provider = Authentik(scope)
        token = provider.ready().sign_in("alice")["access_token"]

Its first start takes two minutes. To try a test again and again, start the
example once and set PG_GQL_TEST_AUTHENTIK=authentik, its Compose project.
"""
import base64
import hashlib
import http.cookiejar
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/replay"))
import replay  # noqa: E402

EXAMPLE = ROOT / "examples/auth/authentik"
REDIRECT = "http://localhost:3000/api/callback"


class Browser(urllib.request.HTTPRedirectHandler):
    """Keeps cookies, and stops at a redirect to say where it leads."""

    def __init__(self):
        self.opener = urllib.request.build_opener(self, urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def redirect_request(self, *_):
        return None

    def ask(self, url, body=None):
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(url, data, {"content-type": "application/json", "accept": "application/json"})
        try:
            with self.opener.open(request, timeout=30) as answer:
                return answer.status, answer.headers.get("location"), answer.read()
        except urllib.error.HTTPError as answer:
            with answer:
                return answer.code, answer.headers.get("location"), answer.read()


class Authentik:
    def __init__(self, scope):
        running = os.environ.get("PG_GQL_TEST_AUTHENTIK")
        self.port = 9000 if running else replay.free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.project = running or "pggql-authentik-" + secrets.token_hex(4)
        self.network = self.project + "_default"
        override = json.dumps({"services": {"authentik": {"ports": [f"127.0.0.1:{self.port}:9000"]}}})
        self.command = ["docker", "compose", "-p", self.project, "-f", str(EXAMPLE / "compose.yaml"), "-f", "-",
                        "--project-directory", str(EXAMPLE)]
        # `!override` has no JSON form: without it the example's own port is taken too.
        self.override = override.replace('"ports": [', '"ports": !override [')
        if not running:
            scope.callback(self.compose, "down", "-v")
            self.compose("up", "-d")

    def compose(self, *args):
        done = subprocess.run([*self.command, *args], input=self.override, text=True, timeout=600, capture_output=True)
        if done.returncode:
            raise RuntimeError(f"docker compose {' '.join(args)}: " + done.stderr[-4000:])

    def issuer(self, client="app"):
        return f"{self.base}/application/o/{client}/"

    def ready(self):
        # Its first start makes its database: two minutes here.
        refused = None
        for _ in range(300):
            if all(replay.http_ok(self.issuer(client) + ".well-known/openid-configuration") for client in ("app", "console")):
                # It names its clients before its sign-in pages are there.
                try:
                    self.sign_in("alice")
                    return self
                except (AssertionError, OSError, ValueError) as error:
                    refused = error
            time.sleep(2)
        logs = subprocess.run([*self.command, "logs", "--tail", "40"], input=self.override, text=True, capture_output=True)
        raise RuntimeError(f"authentik did not start: {refused!r} " + logs.stdout[-4000:])

    def sign_in(self, name, client="app", redirect=REDIRECT, scope="openid email profile"):
        """The authorization code flow with PKCE, filling in its login form."""
        browser, verifier, state = Browser(), secrets.token_urlsafe(48), secrets.token_hex(8)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        wanted = self.base + "/application/o/authorize/?" + urllib.parse.urlencode({
            "client_id": client, "response_type": "code", "redirect_uri": redirect, "scope": scope, "state": state,
            "code_challenge": challenge, "code_challenge_method": "S256"})
        url, seen = wanted, []
        for _ in range(12):
            status, where, text = browser.ask(url)
            seen.append((status, url.split("?")[0]))
            if where:
                url = urllib.parse.urljoin(url, where)
                if url.startswith(redirect):
                    break
                continue
            # A page of its interface: the same steps, as the page itself asks for them.
            place = urllib.parse.urlsplit(url)
            flow = f"{self.base}/api/v3/flows/executor/{place.path.rstrip('/').rsplit('/', 1)[1]}/?" + urllib.parse.urlencode(
                {"query": place.query})
            url = self.steps(browser, flow, name, url)
            if url.startswith(redirect):
                break
        answer = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
        assert url.startswith(redirect) and answer.get("state") == [state] and "code" in answer, (seen, url)
        body = urllib.parse.urlencode({"grant_type": "authorization_code", "code": answer["code"][0], "client_id": client,
                                       "redirect_uri": redirect, "code_verifier": verifier}).encode()
        with urllib.request.urlopen(self.base + "/application/o/token/", body, timeout=30) as given:
            return json.load(given)

    @staticmethod
    def steps(browser, flow, name, page):
        status, where, text = browser.ask(flow)
        for _ in range(8):
            if where:
                status, where, text = browser.ask(urllib.parse.urljoin(flow, where))
                continue
            if status != 200:
                raise ValueError(f"{flow} answered {status}: {text[:200]}")
            step = json.loads(text)
            kind = step["component"]
            assert not step.get("response_errors"), (name, step["response_errors"])
            if kind == "xak-flow-redirect":
                return urllib.parse.urljoin(page, step["to"])
            given = {"ak-stage-identification": {"uid_field": name, "password": name},
                     "ak-stage-password": {"password": name}}.get(kind, {})
            status, where, text = browser.ask(flow, {"component": kind, **given})
        raise AssertionError(("no end to the sign-in", kind))


def claims(token):
    part = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
