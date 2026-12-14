"""Offline stand-in for act_runner: runs one workflow job's steps with bash -e.

Substitutes ${{ }} expressions, honours `if:` for the forms these workflows use (an `if:` without
always()/failure() also needs every earlier step to have succeeded), and $GITHUB_OUTPUT.
The clone step ("Model at main ...") is skipped: the test has already put model/ and backups/ in place.
Usage: run_wf.py <workflow.yml> <workspace> [input=value ...]
"""
import os
import re
import subprocess
import sys
import tempfile

import yaml

wf_path, workspace = sys.argv[1], sys.argv[2]
inputs = dict(a.split("=", 1) for a in sys.argv[3:])
wf = yaml.safe_load(open(wf_path))
job = next(iter(wf["jobs"].values()))
outputs, outcomes = {}, {}


def expr(e):
    e = e.strip()
    m = re.fullmatch(r"steps\.(\w+)\.outputs\.(\w+)", e)
    if m:
        return outputs.get(m[1], {}).get(m[2], "")
    m = re.fullmatch(r"steps\.(\w+)\.outcome", e)
    if m:
        return outcomes.get(m[1], "")
    m = re.fullmatch(r"github\.event\.inputs\.(\w+)", e)
    if m:
        return inputs.get(m[1], "")
    if e == "github.workspace":
        return workspace
    m = re.fullmatch(r"vars\.(\w+)", e)
    if m:
        return os.environ.get("TEST_VAR_" + m[1], "test-" + m[1].lower())
    if e == "github.repository_owner":
        return "netops"
    if e == "github.workflow":
        return wf["name"]
    if e == "github.run_id":
        return "4242"
    if e.startswith("secrets."):
        return "dummy"
    if e.startswith("github."):
        return "X"
    raise SystemExit(f"unknown expression {e}")


def sub(s):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: expr(m[1]), str(s))


def cond(c, failed):
    if c is None:
        return not failed
    if not re.search(r"always\(\)|failure\(\)", c) and failed:
        return False
    c = re.sub(r"\benv\.(\w+)", lambda m: repr(env.get(m[1], "")), c)
    c = re.sub(r"\b(steps\.\w+\.(?:outputs\.\w+|outcome)|github\.[\w.]+)", lambda m: repr(expr(m[1])), c)
    c = c.replace("always()", "True").replace("failure()", repr(failed)).replace("&&", " and ").replace("||", " or ")
    return bool(eval(c))


env = {**os.environ, **{k: sub(v) for k, v in wf.get("env", {}).items()}}
env["ANSIBLE_VAULT_PASSWORD_FILE"] = os.environ["TEST_VAULT"]  # the runner's real key is not here
if "TEST_ALERT_SMTP" in os.environ:
    env["ALERT_SMTP"] = os.environ["TEST_ALERT_SMTP"]  # alert mail goes to a file, not to an SMTP server
failed = False
for step in [s for s in job["steps"] if not s["name"].startswith("Model at main")]:
    name = step["name"]
    if not cond(step.get("if"), failed):
        print(f"--- SKIP  {name}")
        continue
    print(f"--- RUN   {name}", flush=True)
    out = tempfile.NamedTemporaryFile(delete=False).name
    senv = {**env, **{k: sub(v) for k, v in step.get("env", {}).items()}, "GITHUB_OUTPUT": out}
    cwd = os.path.join(workspace, step.get("working-directory", "."))
    # Like act_runner's bash: -e and pipefail, so a pipeline that fails here fails on the runner too.
    rc = subprocess.run(["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", sub(step["run"])], cwd=cwd, env=senv).returncode
    sid = step.get("id")
    if sid:
        outputs[sid] = dict(line.split("=", 1) for line in open(out).read().splitlines() if "=" in line)
        outcomes[sid] = "success" if rc == 0 else "failure"
    print(f"--- {'OK  ' if rc == 0 else 'FAIL'}  {name} (exit {rc}) outputs={outputs.get(sid, {})}", flush=True)
    failed |= rc != 0
print("JOB", "FAILED" if failed else "SUCCEEDED")
