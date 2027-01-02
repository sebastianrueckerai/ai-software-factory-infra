#!/usr/bin/python3
"""Offline test of the project template's main run (factory/templates/ts-go).

It runs the steps of the jobs staging, smoke, promote and revert against a stand-in of
factoryd and a real git repository, with a clock that only sleep moves. The jobs pass on
what Forgejo passes on: a job that fails has a result and no outputs, and a job that runs
again takes the jobs that need it along. It also runs the build steps of both workflows,
whose build machine must get no login, and the script that deletes Forgejo's signing
secret at each start of its pod. Needs a Go toolchain, node, git, curl and PyYAML.

    /usr/bin/python3 scripts/project-ci-test/test.py
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from collections.abc import Callable
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
TEMPLATE = HERE.parent.parent / "factory/templates/ts-go"
OLD, NEW, NEXT = ("sha256:" + c * 64 for c in "abc")
START = 1_800_000_000
JOBS = ["staging", "smoke", "promote", "revert"]
BOTH = ["deploy/staging", "deploy/prod"]


BUILT = tempfile.TemporaryDirectory()
RENDER = str(Path(BUILT.name) / "render")
subprocess.run(["go", "build", "-o", RENDER, str(HERE / "render.go")], check=True)


def render(file, envs):
    run = subprocess.run(
        [RENDER, str(TEMPLATE / file), *envs],
        capture_output=True,
        text=True,
        check=True,
    )
    return run.stdout


WORKFLOWS = {
    n: yaml.safe_load(render(".forgejo/workflows/ci.yml", BOTH[:n])) for n in range(3)
}


class World:
    """One project whose environments run OLD, and the run that built NEW."""

    def __init__(self, tmp, envs=2):
        self.tmp, self.jobs = Path(tmp), WORKFLOWS[envs]["jobs"]
        self.runs = dict.fromkeys(("staging", "prod"), OLD)
        self.rolled = dict.fromkeys(("staging", "prod"), False)
        self.alerts = {"staging": [], "prod": []}
        # what an alerts request sees that comes so many seconds after the run
        # rolled the environment: "late", "down", "alert" or nothing
        self.sees: dict[str, Callable[[int], str]] = dict.fromkeys(
            ("staging", "prod"), lambda _: ""
        )
        self.rolled_at = {"staging": 0, "prod": 0}
        self.reverted_after = {"staging": 0, "prod": 0}
        # the seconds that an environment needs to run what deploy holds
        self.lag = 0
        self.queue_before_promote = 0
        self.record_fails = False
        self.judged = False
        # the step after which promote's runner dies in silence
        self.dies_after = ""
        self.before_prod_roll: Callable[[], object] = lambda: None
        self.first_prod_roll = self.held = False
        self.notes = []
        self.needs = {"image": {"result": "success", "outputs": {"digest": NEW}}}
        self.log = ""
        self.repo = self.tmp / "forge/demo/demo.git"
        self.stubs()
        self.git("init", "-q", "-b", "main", str(self.repo))
        self.git("config", "uploadpack.allowAnySHA1InWant", "true")
        (self.repo / ".forgejo").mkdir()
        for f in "overtaken.sh", "roll.sh", "wait.sh", "watch.sh":
            (self.repo / ".forgejo" / f).write_text(render(f".forgejo/{f}", BOTH))
        (self.repo / "deploy").mkdir()
        (self.repo / "deploy/smoke.sh").write_text(
            f"echo ran >>{self.tmp}/smoke-runs\ntest ! -e {self.tmp}/smoke-red\n"
        )
        self.git("add", "-A")
        self.commit("app")
        self.sha = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=self.repo,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        self.main = self.sha
        self.git("branch", "deploy")
        self.write_deploy("Roll staging to 0000000")
        world = self

        class Factoryd(BaseHTTPRequestHandler):
            def do_GET(self):
                world.get(self)

            def do_POST(self):
                world.post(self)

            def log_message(self, format, *args):
                pass

        self.server = HTTPServer(("127.0.0.1", 0), Factoryd)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def git(self, *args):
        subprocess.run(
            ["git", *args],
            cwd=self.repo if self.repo.exists() else self.tmp,
            check=True,
            env=os.environ
            | dict.fromkeys(
                ("GIT_AUTHOR_DATE", "GIT_COMMITTER_DATE"), f"{self.now()} +0000"
            )
            # no machine's own git settings, so the test runs the same everywhere
            | {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"},
        )

    def sleep(self, seconds):
        (self.tmp / "clock").write_text(str(self.now() + seconds))

    def now(self):
        return int((self.tmp / "clock").read_text())

    def alert(self, name, at):
        since = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))
        return {"name": name, "source": "signoz", "since": since, "summary": SUMMARY}

    def overtake(self):
        """The next push to main has rolled staging. Answers what sees sees."""
        if self.runs["staging"] == NEXT:
            return ""
        self.commit("next")
        self.main = "the next commit"
        self.rolled["staging"], self.runs["staging"] = False, NEXT
        self.write_deploy("Roll staging to 1111111")
        return ""

    def commit(self, message):
        self.git(
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            message,
        )

    def write_deploy(self, subject):
        self.git("checkout", "-q", "deploy")
        for env, digest in self.runs.items():
            d = self.repo / "deploy" / env
            d.mkdir(parents=True, exist_ok=True)
            k = render("deploy/staging/kustomization.yaml", BOTH)
            (d / "kustomization.yaml").write_text(re.sub("sha256:0{64}", digest, k))
        self.git("add", "-A")
        self.commit(subject)
        self.git("checkout", "-q", "main")

    def stubs(self):
        clock, stubs = self.tmp / "clock", self.tmp / "bin"
        clock.write_text(str(START))
        stubs.mkdir()
        for name, body in {
            "sleep": f"echo $(($(cat {clock}) + $1)) >{clock}.new && mv {clock}.new {clock}",
            "date": f"cat {clock}",
        }.items():
            (stubs / name).write_text("#!/bin/sh\n" + body + "\n")
            (stubs / name).chmod(0o755)
        logins = self.tmp / "logins"
        logins.mkdir()
        for name in ("factory-token", "staging-secrets", "staging-masks"):
            (logins / name).write_text("")

    # factoryd's part: internal/projects/deploy.go and internal/intake

    def answer(self, h, code, body):
        h.send_response(code)
        h.end_headers()
        h.wfile.write(json.dumps(body, separators=(",", ":")).encode())

    def get(self, h):
        url = urllib.parse.urlparse(h.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        if url.path.endswith("/release"):
            return self.answer(
                h, 200, {"held": self.held, "reason": "plan #12 is open on main"}
            )
        if not url.path.endswith("/alerts"):
            return self.answer(h, 200, "the app")
        env = q["namespace"].removeprefix("demo-")
        sees = (
            self.sees[env](self.now() - self.rolled_at[env]) if self.rolled[env] else ""
        )
        if sees == "down":
            return self.answer(h, 502, "cannot read the alerts")
        if sees == "alert" and not self.alerts[env]:
            self.alerts[env].append(self.alert("errors", self.now()))
        out = list(self.alerts[env])
        if self.rolled_at[env] and self.now() - self.rolled_at[env] < self.lag:
            sees = "late"
        if q["digest"] != self.runs[env] or sees == "late":
            out.append(
                {
                    "name": "rollout_not_ready",
                    "source": "factoryd",
                    "summary": "deployment demo is not rolled out",
                }
            )
        self.answer(h, 200, out)

    def post(self, h):
        form = dict(
            urllib.parse.parse_qsl(
                h.rfile.read(int(h.headers["Content-Length"])).decode()
            )
        )
        env, revert = form["env"], "revert" in form
        same = {"outcome": "as it is", "superseded": False, "held": False}
        if "judged" in form and self.record_fails:
            self.answer(h, 409, "no")
            return
        if "judged" in form:
            if self.rolled[env] and not self.judged:
                self.judged = True
                self.write_deploy(f"Keep {env} at {self.sha[:7]}")
            self.answer(h, 200, same)
            return
        if revert:
            self.notes.append(f"{env}: {form.get('note', '')}")
        if env == "staging" and not revert and self.main != self.sha:
            self.answer(h, 200, same | {"superseded": True})
            return
        if env == "prod" and not revert:
            self.before_prod_roll()
            if self.runs["staging"] != form["digest"]:
                moved = self.main != self.sha
                body = (
                    {"outcome": "main moved", "superseded": True}
                    if moved
                    else "taken back"
                )
                self.answer(h, 200 if moved else 409, body)
                return
        if revert and env == "prod" and self.judged:
            self.answer(h, 200, same)
            return
        if revert and self.rolled[env] and env == "prod" and self.first_prod_roll:
            self.answer(h, 409, "there is no earlier digest to return to")
            return
        if revert != self.rolled[env]:
            self.answer(h, 200, same)
            return
        self.rolled[env], self.runs[env] = not revert, OLD if revert else form["digest"]
        if revert:
            self.reverted_after[env] = self.now() - self.rolled_at[env]
        self.rolled_at[env] = self.now()
        subject = "Revert the roll of" if revert else "Roll"
        self.write_deploy(f"{subject} {env} to {self.sha[:7]}")
        body = {"outcome": "done", "superseded": False, "held": False}
        self.answer(h, 200, body | ({"returned": OLD} if revert else {}))

    # Forgejo's part

    def value(self, text, steps=None):
        """text with each ${{ }} replaced; an if is one expression."""
        return re.sub(
            r"\$\{\{(.*?)\}\}", lambda m: str(self.expression(m[1], steps)), text
        )

    def expression(self, text, steps):
        def look(m):
            at = {"needs": self.needs, "steps": steps}
            for key in m[0].split("."):
                at = at.get(key, {})
            return repr(at or "")

        text = re.sub(r"\b(needs|steps)(\.\w+)+", look, text)
        text = text.replace("&&", " and ").replace("||", " or ")
        ok = all(n["result"] == "success" for n in self.needs.values())
        return eval(text.strip(), {"always": lambda: True, "success": lambda: ok})

    def run(self, *jobs):
        """Runs jobs and the jobs that need them, and answers the results."""
        again = set(jobs)
        for name in [j for j in JOBS if j in self.jobs]:
            job = self.jobs[name]
            needed = [job["needs"]] if isinstance(job["needs"], str) else job["needs"]
            if name not in again and not again & set(needed):
                continue
            again.add(name)
            if name == "revert" and self.dies_after:
                # Forgejo leaves the jobs after a silent death blocked
                self.needs[name] = {"result": "blocked", "outputs": {}}
                continue
            every = self.needs
            self.needs = {n: every[n] for n in needed}
            wanted = self.expression(job.get("if", "success()"), None)
            every[name] = (
                self.job(name, job) if wanted else {"result": "skipped", "outputs": {}}
            )
            self.needs = every
        return {n: self.needs[n]["result"] for n in JOBS if n in self.needs}

    def job(self, name, job):
        steps, failed = {}, False
        if name == "promote":
            self.sleep(self.queue_before_promote)
        work = Path(tempfile.mkdtemp(dir=self.tmp))
        exported = {}
        for step in job["steps"]:
            wanted = step.get("if", "True")
            if (
                failed
                and "always()" not in wanted
                or not self.expression(wanted, steps)
            ):
                continue
            base = f"http://127.0.0.1:{self.server.server_port}"
            files = {
                n: work.with_name(work.name + n)
                for n in ("GITHUB_OUTPUT", "GITHUB_ENV")
            }
            for f in files.values():
                f.write_text("")
            env = {k: self.value(str(v), steps) for k, v in step.get("env", {}).items()}
            if "STAGING_URL" in env:
                env["STAGING_URL"] = base
            env = {
                "PATH": f"{self.tmp}/bin:{os.environ['PATH']}",
                "HOME": str(self.tmp),
                "RUN_LOGINS": f"{self.tmp}/logins",
                "FACTORY_URL": base,
                "DEPLOY_URL": f"{base}/projects/demo/deploy",
                "FORGEJO_TOKEN": "t",
                "FORGEJO_SERVER_URL": f"file://{self.tmp}/forge",
                "FORGEJO_REPOSITORY": "demo/demo",
                "GITHUB_SHA": self.sha,
                "ROLLOUT_SECONDS": str(WORKFLOWS[2]["env"]["ROLLOUT_SECONDS"]),
                **{k: str(v) for k, v in files.items()},
                **exported,
                **env,
            }
            script = self.value(step["run"], steps)
            done = subprocess.run(
                ["bash", "-e", "-c", script],
                cwd=work,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
            self.log += f"--- {name}: {step['name']} ({done.returncode})\n{done.stdout}"
            exported |= pairs(files["GITHUB_ENV"])
            failed = failed or done.returncode != 0
            if name == "promote" and step["name"] == self.dies_after:
                return {"result": "failure", "outputs": {}}
            if "id" in step:
                steps[step["id"]] = {"outputs": pairs(files["GITHUB_OUTPUT"])}
        if failed:
            return {"result": "failure", "outputs": {}}
        return {
            "result": "success",
            "outputs": {
                k: self.value(v, steps) for k, v in job.get("outputs", {}).items()
            },
        }


def pairs(file):
    return dict(line.split("=", 1) for line in file.read_text().splitlines())


FAILED = []


def case(name, want_results, want_runs, results, world, notes=()):
    """want_results are those of JOBS, want_runs what staging and prod run after."""
    got = (" ".join(results.values()), world.runs, world.notes)
    want = (
        want_results,
        dict(zip(("staging", "prod"), want_runs, strict=True)),
        list(notes),
    )
    if got != want:
        FAILED.append(name)
        print(f"FAIL {name}\n  got  {got}\n  want {want}\n{world.log}")


def equal(name, got, want):
    if got != want:
        FAILED.append(name)
        print(f"FAIL {name}\n  got  {got}\n  want {want}")


def smoke_runs(world):
    f = world.tmp / "smoke-runs"
    return len(f.read_text().splitlines()) if f.exists() else 0


SUMMARY = '5xx "rate"\nabove 1 %, größer'
ERRORS = 'errors: 5xx "rate" above 1 %, größer'
CLEAN = "success success success skipped"
FAULT = "success success success failure"
BROKE = "success success failure failure"
LATE = "rollout_not_ready: deployment demo is not rolled out"
UNJUDGED = "prod: the run ended before it had judged prod"


# buildctl tells what its login folder holds, curl refuses a login in its command line
BUILD_STUBS = {
    "buildctl": "for a; do case $a in debug|build) call=$a ;; esac; done\n"
    'if [ -d "$DOCKER_CONFIG" ]; then held=$(ls -A "$DOCKER_CONFIG"); else held="no folder"; fi\n'
    'echo "$call: ${held:-empty}" >>"$CALLS"',
    "curl": 'case "$*" in *cnVu*) echo "curl: login in the command line" >>"$CALLS" ;; esac\n'
    'while [ $# -gt 0 ]; do [ "$1" != -K ] || cat "$2" >>"$CALLS"; shift; done\n'
    """echo '{"token": "bearer"}'""",
    "crane": 'echo "crane: $(cat "$DOCKER_CONFIG/config.json")" >>"$CALLS"\n'
    f"echo registry/demo@{NEW}",
}


def build(file, tmp):
    """The steps of file's job image that build and push, and what each program saw."""
    job = yaml.safe_load(render(f".forgejo/workflows/{file}", BOTH))["jobs"]["image"]
    for d in ("bin", "logins", "home/.docker", "tmp", "workspace"):
        (tmp / d).mkdir(parents=True)
    for name, body in BUILD_STUBS.items():
        (tmp / "bin" / name).write_text("#!/bin/sh\n" + body + "\n")
        (tmp / "bin" / name).chmod(0o755)
    login = '{"auths":{"registry":{"auth":"cnVu"}}}'
    (tmp / "logins/config.json").write_text(login)
    (tmp / "home/.docker/config.json").write_text(login)

    def here(text):
        return re.sub(r"(?<![\w$}])/(tmp|workspace)\b", rf"{tmp}/\1", text)

    env = {
        "PATH": f"{tmp}/bin:{os.environ['PATH']}",
        "HOME": f"{tmp}/home",
        "DOCKER_CONFIG": f"{tmp}/home/.docker",
        "TMPDIR": f"{tmp}/tmp",
        "CALLS": f"{tmp}/calls",
        "RUN_LOGINS": f"{tmp}/logins",
        "GITHUB_OUTPUT": f"{tmp}/output",
        "GITHUB_SHA": "1" * 40,
        "FORGEJO_TOKEN": "t",
        "BUILDKIT_HOST": "tcp://vm:1234",
        "BUILDKIT_TLS_DIR": "/tls",
        "BUILDKIT_TLS_SERVERNAME": "vm",
        "REGISTRY": "registry",
        "REPOSITORY": "demo",
        "IMAGE": "demo",
        **{k: here(str(v)) for k, v in job.get("env", {}).items()},
    }
    for step in job["steps"]:
        if "buildctl" in step.get("run", ""):
            more = {k: here(str(v)) for k, v in step.get("env", {}).items()}
            subprocess.run(
                ["bash", "-e", "-c", here(step["run"])],
                cwd=tmp,
                env=env | more,
                capture_output=True,
                check=True,
            )
    return job["steps"], (tmp / "calls").read_text().splitlines()


def logins_of_the_builds(tmp):
    no_login = ["debug: empty", "build: empty"]
    _, calls = build("ci.yml", tmp / "ci")
    equal(
        "main's build gives buildctl no login, and curl reads the run's from a file",
        calls,
        [
            *no_login,
            'header = "Authorization: Basic cnVu"',
            'crane: {"auths":{"registry":{"registrytoken":"bearer"}}}',
        ],
    )
    steps, calls = build("pr.yml", tmp / "pr")
    equal("a pull request's build gives buildctl no login", calls, no_login)
    equal(
        "the checkout that the build machine reads holds no token",
        [
            (s.get("with") or {}).get("persist-credentials")
            for s in steps
            if s.get("uses", "").startswith("actions/checkout@")
        ],
        [False],
    )


def signing_secret(tmp):
    """The HelmRelease's own script, on a sample in place of Forgejo's app.ini."""
    release = HERE.parent.parent / "k8s/platform/forgejo/helmrelease.yaml"
    script = next(
        d["spec"]["values"].get("initPreScript", "")
        for d in yaml.safe_load_all(release.read_text())
        if d["kind"] == "HelmRelease"
    )
    ini = tmp / "app.ini"
    # the chart writes a comment right behind the script's last character
    script = script.replace("/data/gitea/conf/app.ini", str(ini)) + "# END"

    def after(text):
        ini.unlink(missing_ok=True)
        if text is not None:
            ini.write_text(text)
        done = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", script],
            stdin=subprocess.DEVNULL,
            check=False,
        )
        return done.returncode, ini.read_text() if ini.exists() else None

    rest = "[server]\nLFS_JWT_SECRET = lfs\n\n[oauth2]\n"
    for line in ("JWT_SECRET = old\n", "JWT_SECRET=old\n", "JWT_SECRET     = old\n"):
        equal(f"a start deletes {line!r} alone", after(rest + line), (0, rest))
    equal("a start leaves a file without the line", after(rest), (0, rest))
    equal("a first start has no file", after(None), (0, None))


def main():
    with tempfile.TemporaryDirectory() as tmp:
        logins_of_the_builds(Path(tmp))
        signing_secret(Path(tmp))

    worlds = []

    def new(envs=2):
        tmp = tempfile.TemporaryDirectory()
        worlds.append(tmp)
        return World(tmp.name, envs)

    w = new()
    case("a run without a fault rolls both", CLEAN, (NEW, NEW), w.run("staging"), w)

    w = new()
    w.sees["staging"] = lambda t: "alert" if t >= 900 else ""
    note = f"staging: an alert began in staging after its roll: {ERRORS}"
    case(
        "an alert in staging takes staging back",
        FAULT,
        (OLD, OLD),
        w.run("staging"),
        w,
        [note],
    )
    w.sees["staging"] = lambda _: ""
    case(
        "the same alert at the run's second try",
        FAULT,
        (OLD, OLD),
        w.run("staging"),
        w,
        [note, note],
    )
    w.alerts["staging"] = []
    case(
        "a second try without the alert",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
        [note, note],
    )

    w = new()
    w.alerts["staging"] = [w.alert("errors", START - 1)]
    case("an alert from before staging's roll keeps prod and takes nothing back",
         BROKE, (NEW, OLD), w.run("staging"), w, [UNJUDGED])  # fmt: skip
    equal(
        "no claim that the older alert's roll did not hold",
        "did not hold" in w.log,
        False,
    )
    w.alerts["staging"] = []
    case(
        "the image ended the alert", CLEAN, (NEW, NEW), w.run("staging"), w, [UNJUDGED]
    )

    w = new()
    w.sees["staging"] = lambda t: "late" if 900 <= t < 940 else ""
    case(
        "a pod of staging that moves is no fault",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
    )
    w = new()
    w.sees["staging"] = lambda t: "late" if t >= 900 else ""
    case("a rollout of staging that stays late is one", FAULT, (OLD, OLD), w.run("staging"), w,
         [f"staging: the image was not ready in staging for 5 minutes: {LATE}"])  # fmt: skip

    w = new()
    w.alerts["prod"] = [w.alert("old", START - 86400)]
    case("an old alert in prod is no fault", CLEAN, (NEW, NEW), w.run("staging"), w)

    w = new()
    w.sees["prod"] = lambda t: "alert" if t >= 100 else ""
    note = f"prod: an alert began in prod after its roll: {ERRORS}"
    case(
        "a new alert in prod takes prod back alone",
        FAULT,
        (NEW, OLD),
        w.run("staging"),
        w,
        [note],
    )
    w.sees["prod"] = lambda _: ""
    case(
        "the same alert at the second try",
        FAULT,
        (NEW, OLD),
        w.run("staging"),
        w,
        [note, note],
    )

    w = new()
    w.sees["prod"] = lambda _: "late"
    case("an image that does not start in prod is taken back", FAULT, (NEW, OLD), w.run("staging"), w,
         [f"prod: the image was not ready in prod for 5 minutes: {LATE}"])  # fmt: skip
    # read at 0, 45 and so on: 315 is the first at least 300 after the first
    equal("seconds until such an image is taken back", w.reverted_after["prod"], 315)
    equal(
        "the log of revert names the fault",
        f"This run is red: the image was not ready in prod for 5 minutes: {LATE}.\n"
        in w.log,
        True,
    )

    w = new()
    w.dies_after = "roll prod"
    w.run("staging")
    w.dies_after = ""
    (w.tmp / "smoke-red").touch()
    case("an unjudged prod is taken back when the re-run ends before promote",
         "success failure skipped failure", (OLD, OLD), w.run("staging"), w,
         ["staging: the smoke test failed", UNJUDGED])  # fmt: skip

    # promote's runner dies after prod's roll, and a plan holds prod by the re-run
    note = f"prod: an alert began in prod after its roll: {ERRORS}"
    w = new()
    w.dies_after = "roll prod"
    died = "success success failure blocked"
    case("a runner that dies in silence", died, (NEW, NEW), w.run("staging"), w)
    w.dies_after, w.held = "", True
    w.sees["prod"] = lambda _: "alert"
    began = w.now()
    case("the re-run judges prod first", FAULT, (NEW, OLD), w.run("staging"), w, [note])
    equal("seconds that the re-run waited", w.now() - began, 0)
    w = new()
    w.dies_after = "roll prod"
    w.run("staging")
    w.dies_after = ""
    began = w.now()
    case(
        "a good image is watched to its 10 minutes",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
    )
    # the reads at 0, 45 and so on: 630 is the first at least 600 after the roll
    equal("seconds of that watch", w.now() - began, 630)

    w = new()
    w.sees["prod"] = lambda t: (
        "late" if t < 60 or 600 <= t < 640 else "down" if t < 600 else ""
    )
    case(
        "a restart at the watch's end is no fault",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
    )

    w = new()
    w.sees["prod"] = lambda _: "down"
    case(
        "prod that nobody could watch is taken back",
        BROKE,
        (NEW, OLD),
        w.run("staging"),
        w,
        [UNJUDGED],
    )
    w = new()
    w.first_prod_roll = True
    w.sees["prod"] = lambda _: "down"
    case(
        "the first roll of prod stays, and the run is red",
        BROKE,
        (NEW, NEW),
        w.run("staging"),
        w,
        [UNJUDGED],
    )
    w.alerts["prod"] = [w.alert("errors", w.rolled_at["prod"] + 5)]
    w.sees["prod"] = lambda _: ""
    case(
        "its second try sees the alert of the first",
        FAULT,
        (NEW, NEW),
        w.run("staging"),
        w,
        [UNJUDGED, note],
    )

    equal(
        "revert's last words after a refusal name the fault",
        w.log.rsplit("--- revert: revert prod", 1)[1].count(
            f"This run is red: {note.removeprefix('prod: ')}."
        ),
        1,
    )

    w = new()
    w.sees["staging"] = lambda t: "alert" if t >= 900 else ""
    w.run("staging")
    w.alerts["staging"] = []
    late = f"staging: the image was not ready in staging for 5 minutes: {LATE}"
    case(
        "promote run again by hand does not reach prod",
        FAULT,
        (OLD, OLD),
        w.run("promote"),
        w,
        [f"staging: an alert began in staging after its roll: {ERRORS}", late],
    )
    w = new()
    w.before_prod_roll = lambda: w.runs.update({"staging": OLD})
    case(
        "prod refuses an image that staging does not hold",
        BROKE,
        (OLD, OLD),
        w.run("staging"),
        w,
        [UNJUDGED],
    )

    w = new()
    w.held = True
    case("a hold keeps prod", CLEAN, (NEW, OLD), w.run("staging"), w)

    w = new()
    w.sees["staging"] = lambda t: w.overtake() if t >= 900 else ""
    case(
        "a run that the next one overtook in the 15 minutes",
        CLEAN,
        (NEXT, OLD),
        w.run("staging"),
        w,
    )
    # the clock moves in the 15 minutes alone: the first read ends the watch
    equal("seconds of an overtaken run", w.now() - START, 900)
    w = new()
    w.before_prod_roll = w.overtake
    case(
        "a run that the next one overtook at prod's roll",
        CLEAN,
        (NEXT, OLD),
        w.run("staging"),
        w,
    )

    w = new()
    w.sees["staging"] = lambda _: "late"
    case("an image that does not start in staging is taken back",
         "failure skipped skipped failure", (OLD, OLD), w.run("staging"), w,
         ["staging: staging did not run the image", UNJUDGED])  # fmt: skip

    for envs, results in (
        (1, "success failure failure"),
        (2, "success failure skipped failure"),
    ):
        w = new(envs)
        (w.tmp / "smoke-red").touch()
        notes = ["staging: the smoke test failed", UNJUDGED][:envs]
        case(
            f"a red smoke test takes staging back, {envs} environments",
            results,
            (OLD, OLD),
            w.run("staging"),
            w,
            notes,
        )

    # the case above goes on: the test would pass on the image that the revert brought back
    (w.tmp / "smoke-red").unlink()
    case(
        "the failed jobs of that run stay red",
        "success failure skipped failure",
        (OLD, OLD),
        w.run("smoke"),
        w,
        notes * 2,
    )
    if smoke_runs(w) != 1:
        FAILED.append("smoke")
        print("FAIL the smoke test ran against another run's image")
    case(
        "the job staging run again rolls and tests the image",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
        notes * 2,
    )

    # an alert hours after the roll is another cause's, whoever runs promote again
    w = new()
    w.run("staging")
    w.alerts["prod"] = [w.alert("errors", w.now() + 7200)]
    w.sleep(10800)
    case(
        "promote run again after prod was judged good",
        CLEAN,
        (NEW, NEW),
        w.run("promote"),
        w,
    )
    (w.tmp / "smoke-red").touch()
    case("a red re-run of smoke leaves prod that was judged good", "success failure skipped failure",
         (OLD, NEW), w.run("smoke"), w, ["staging: the smoke test failed", UNJUDGED])  # fmt: skip
    # a roll that nobody judged answers for each alert until it is read
    note = f"prod: an alert began in prod after its roll: {ERRORS}"
    w = new()
    w.dies_after = "roll prod"
    w.run("staging")
    w.dies_after = ""
    w.alerts["prod"] = [w.alert("errors", w.rolled_at["prod"] + 3000)]
    w.sleep(3600)
    case(
        "an alert long after a roll that nobody judged",
        FAULT,
        (NEW, OLD),
        w.run("staging"),
        w,
        [note],
    )
    w = new()
    w.held = True
    w.run("staging")
    w.held = False
    w.alerts["staging"] = [w.alert("errors", w.now() + 7200)]
    w.sleep(10800)
    case("an alert in the hold, before anybody judged staging", FAULT, (OLD, OLD), w.run("promote"), w,
         [f"staging: an alert began in staging after its roll: {ERRORS}"])  # fmt: skip
    # the read comes 25 minutes after the roll, the alert in minute 22
    w = new()
    w.sees["staging"] = lambda t: "alert" if t >= 1320 else ""
    w.queue_before_promote = 600
    case("promote waits 10 minutes for its pod, and an alert begins", FAULT, (OLD, OLD), w.run("staging"), w,
         [f"staging: an alert began in staging after its roll: {ERRORS}"])  # fmt: skip

    # promote's runner dies after prod's roll, the next run rolls staging, and
    # the re-run of this one ends at staging
    w = new()
    w.dies_after = "roll prod"
    w.run("staging")
    w.dies_after = ""
    w.overtake()
    case("an overtaken run takes back the prod that nobody judged", "success skipped skipped success",
         (NEXT, OLD), w.run("staging"), w, [UNJUDGED])  # fmt: skip

    w = new()
    w.record_fails = True
    case(
        "a judgement that is not recorded leaves a good prod",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
    )

    # main moves on in prod's 10 minutes, and this run goes on to its judgement
    equal("the runs of two commits", WORKFLOWS[2]["concurrency"],
          {"group": "main-${{ github.sha }}", "cancel-in-progress": False})  # fmt: skip
    for sees, results, prod, notes in (
        ("", CLEAN, NEW, []),
        (
            "alert",
            FAULT,
            OLD,
            [f"prod: an alert began in prod after its roll: {ERRORS}"],
        ),
    ):
        w = new()
        w.sees["prod"] = lambda t, w=w, sees=sees: (
            w.overtake() or sees if t >= 100 else ""
        )
        case(f"the next run rolls staging in prod's watch, then {sees or 'nothing'}",
             results, (NEXT, prod), w.run("staging"), w, notes)  # fmt: skip

    w = new()
    w.sees["staging"] = lambda t: w.overtake() or "late"
    case("the next run rolls staging before it runs this image", "success skipped skipped success",
         (NEXT, OLD), w.run("staging"), w, [UNJUDGED])  # fmt: skip
    equal("seconds that its job staging waited", w.now() - START, 0)

    w = new()
    w.lag = 280
    case(
        "an image that needs most of the 5 minutes",
        CLEAN,
        (NEW, NEW),
        w.run("staging"),
        w,
    )
    w = new()
    w.sees["staging"] = lambda t: "late" if t < 360 else ""
    case("an image that needs more fails before prod", "failure skipped skipped failure", (OLD, OLD), w.run("staging"), w,
         ["staging: staging did not run the image", UNJUDGED])  # fmt: skip

    w = new()
    (w.tmp / "smoke-red").touch()
    w.lag = 60
    w.run("staging")
    both = new()
    both.dies_after = "roll prod"
    both.run("staging")
    both.dies_after = ""
    (both.tmp / "smoke-red").touch()
    both.lag = 60
    both.run("staging")
    equal(
        "revert asks for both environments before it waits",
        both.rolled_at["prod"] - both.rolled_at["staging"],
        0,
    )
    equal(
        "revert ends once the earlier image runs",
        (w.now() - w.rolled_at["staging"], f"staging runs {OLD}\n" in w.log),
        (60, True),
    )

    if sorted(WORKFLOWS[0]["jobs"]) != ["checks"]:
        FAILED.append("jobs")
        print(
            "FAIL a project without an environment has the jobs", *WORKFLOWS[0]["jobs"]
        )
    for tmp in worlds:
        tmp.cleanup()
    if FAILED:
        sys.exit(1)
    print("ok")


main()
