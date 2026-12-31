#!/usr/bin/python3
"""Offline test of the project template's main run (factory/templates/ts-go).

It runs the steps of the jobs staging, smoke, promote and revert against a stand-in of
factoryd and a real git repository, with a clock that only sleep moves. The jobs pass on
what Forgejo passes on: a job that fails has a result and no outputs, and a job that runs
again takes the jobs that need it along. Needs a Go toolchain, node, git, curl and PyYAML.

    /usr/bin/python3 scripts/project-ci-test/test.py
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
TEMPLATE = HERE.parent.parent / "factory/templates/ts-go"
OLD, NEW = "sha256:" + "a" * 64, "sha256:" + "b" * 64
JOBS = ["staging", "smoke", "promote", "revert"]
BOTH = ["deploy/staging", "deploy/prod"]


def render(file, envs):
    run = subprocess.run(
        ["go", "run", str(HERE / "render.go"), str(TEMPLATE / file), *envs],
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
        self.alert_after_prod_roll: dict[str, str] | None = None
        self.starts = {"staging": True, "prod": True}
        self.held = self.down_after_prod_roll = False
        self.notes = []
        self.needs = {"image": {"result": "success", "outputs": {"digest": NEW}}}
        self.log = ""
        self.repo = self.tmp / "forge/demo/demo.git"
        self.git("init", "-q", "-b", "main", str(self.repo))
        (self.repo / ".forgejo").mkdir()
        (self.repo / ".forgejo/roll.sh").write_text(render(".forgejo/roll.sh", BOTH))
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
        self.git("checkout", "-q", "-b", "deploy")
        self.write_deploy()
        self.git("checkout", "-q", "main")
        self.stubs()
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
        )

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

    def write_deploy(self):
        for env, digest in self.runs.items():
            d = self.repo / "deploy" / env
            d.mkdir(parents=True, exist_ok=True)
            k = render("deploy/staging/kustomization.yaml", BOTH)
            (d / "kustomization.yaml").write_text(re.sub("sha256:0{64}", digest, k))
        self.git("add", "-A")
        self.commit("deploy")

    def stubs(self):
        clock, stubs = self.tmp / "clock", self.tmp / "bin"
        clock.write_text("0")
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
        h.wfile.write(json.dumps(body).encode())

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
        if env == "prod" and self.rolled["prod"]:
            if self.down_after_prod_roll:
                return self.answer(h, 502, "cannot read the alerts")
            if self.alert_after_prod_roll:
                self.alerts["prod"].append(self.alert_after_prod_roll)
                self.alert_after_prod_roll = None
        out = list(self.alerts[env])
        if q.get("digest", self.runs[env]) != self.runs[env] or not self.starts[env]:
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
        env, revert = form["env"], form["revert"] == "true"
        if revert:
            self.notes.append(f"{env}: {form.get('note', '')}")
        if env == "prod" and not revert and self.runs["staging"] != form["digest"]:
            self.answer(h, 409, "staging does not hold this image")
            return
        if revert != self.rolled[env]:
            self.answer(
                h, 200, {"outcome": "as it is", "superseded": False, "held": False}
            )
            return
        self.rolled[env], self.runs[env] = not revert, OLD if revert else form["digest"]
        self.git("checkout", "-q", "deploy")
        self.write_deploy()
        self.git("checkout", "-q", "main")
        self.answer(h, 200, {"outcome": "done", "superseded": False, "held": False})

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
        work = Path(tempfile.mkdtemp(dir=self.tmp))
        exported = {}
        for step in job["steps"]:
            if failed or not self.expression(step.get("if", "True"), steps):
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
            failed = done.returncode != 0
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


def smoke_runs(world):
    f = world.tmp / "smoke-runs"
    return len(f.read_text().splitlines()) if f.exists() else 0


ALERT = {"name": "errors", "source": "signoz", "summary": "5xx rate\nabove 1 %"}


def main():
    worlds = []

    def new(envs=2):
        tmp = tempfile.TemporaryDirectory()
        worlds.append(tmp)
        return World(tmp.name, envs)

    w = new()
    case(
        "a run without a fault rolls both",
        "success success success skipped",
        (NEW, NEW),
        w.run("staging"),
        w,
    )

    w = new()
    w.alerts["staging"] = [ALERT]
    red = "success success success failure"
    note = "staging: an alert fired in staging after the 15 minutes: errors: 5xx rate above 1 %"
    case(
        "an alert in staging takes staging back",
        red,
        (OLD, OLD),
        w.run("staging"),
        w,
        [note],
    )
    w.alerts["staging"] = []
    case(
        "the failed job of that run stays red",
        red,
        (OLD, OLD),
        w.run("revert"),
        w,
        [note, note],
    )

    w = new()
    w.alerts["prod"] = [
        {"name": "old", "source": "signoz", "summary": "fires since yesterday"}
    ]
    w.alert_after_prod_roll = ALERT
    case(
        "a new alert in prod takes prod back alone",
        red,
        (NEW, OLD),
        w.run("staging"),
        w,
        [
            "prod: a new alert fired in prod in the 10 minutes after its roll: errors: 5xx rate above 1 %"
        ],
    )

    w = new()
    w.starts["prod"] = False
    case(
        "an image that does not start in prod is taken back",
        red,
        (NEW, OLD),
        w.run("staging"),
        w,
        [
            "prod: prod did not run the image 10 minutes after its roll: rollout_not_ready: deployment demo is not rolled out"
        ],
    )

    w = new()
    w.held = True
    case(
        "a hold keeps prod",
        "success success success skipped",
        (NEW, OLD),
        w.run("staging"),
        w,
    )

    w = new()
    w.down_after_prod_roll = True
    case(
        "a watch that reads nothing is red and takes nothing back",
        "success success failure skipped",
        (NEW, NEW),
        w.run("staging"),
        w,
    )

    w = new()
    w.starts["staging"] = False
    case(
        "an image that does not start in staging is taken back",
        "failure skipped skipped failure",
        (OLD, OLD),
        w.run("staging"),
        w,
        ["staging: staging did not run the image"],
    )

    for envs, results in (
        (1, "success failure failure"),
        (2, "success failure skipped failure"),
    ):
        w = new(envs)
        (w.tmp / "smoke-red").touch()
        note = "staging: the smoke test failed"
        case(
            f"a red smoke test takes staging back, {envs} environments",
            results,
            (OLD, OLD),
            w.run("staging"),
            w,
            [note],
        )

    # the case above goes on: the test would pass on the image that the revert brought back
    (w.tmp / "smoke-red").unlink()
    case(
        "the failed jobs of that run stay red",
        "success failure skipped failure",
        (OLD, OLD),
        w.run("smoke"),
        w,
        [note, note],
    )
    if smoke_runs(w) != 1:
        FAILED.append("smoke")
        print("FAIL the smoke test ran against another run's image")
    case(
        "the job staging run again rolls and tests the image",
        "success success success skipped",
        (NEW, NEW),
        w.run("staging"),
        w,
        [note, note],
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
