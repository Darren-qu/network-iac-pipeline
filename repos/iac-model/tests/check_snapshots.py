#!/usr/bin/env python3
"""Offline end-to-end: render the model, diff it against fixture snapshots, check the summaries."""
import json
import os
import subprocess
import sys
from pathlib import Path

# snapshot -> host -> (missing, extra)
CASES = {
    "configured": {"Leaf01": (0, 0)},
    "clean": {"Leaf01": (2, 0)},
    # one right, one foreign server: add the missing one, remove the foreign one. Logging, VLANs,
    # interfaces and routing in the same snapshot are not owned and never counted.
    "wrong": {"Leaf01": (1, 1)},
}

# Rollback: (device snapshot, rollback target) -> host -> (missing, extra). The target replaces the model.
ROLLBACK = {
    ("configured", "configured"): {"Leaf01": (0, 0)},
    ("clean", "configured"): {"Leaf01": (2, 0)},
    ("configured", "clean"): {"Leaf01": (0, 2)},
}
RUNS = [(case, (), expected) for case, expected in CASES.items()]
RUNS += [(device, ("-e", "rollback_dir=" + str(Path("tests/snapshots", target).resolve())), expected)
         for (device, target), expected in ROLLBACK.items()]

errors = []
for case, extra_args, expected in RUNS:
    env = dict(os.environ, IAC_BACKUP_DIR=str(Path("tests/snapshots", case).resolve()))
    run = subprocess.run(["ansible-playbook", "-i", "tests/inventory/fixture.yml", "playbooks/diff.yml", *extra_args], env=env, capture_output=True, text=True)
    case = case + (" rollback to " + extra_args[1].rsplit("/", 1)[1] if extra_args else "")
    if run.returncode:
        errors.append(f"{case}: diff.yml failed\n{run.stdout[-600:]}{run.stderr[-600:]}")
        continue
    for host, want in expected.items():
        got = json.loads(Path("remediation", f"{host}.json").read_text())
        if (got["missing"], got["extra"]) != want:
            errors.append(f"{case} {host}: missing/extra {got['missing']}/{got['extra']}, expected {want[0]}/{want[1]}")

for error in errors:
    print("FAIL", error)
print(f"{len(errors)} problem(s)")
sys.exit(1 if errors else 0)
