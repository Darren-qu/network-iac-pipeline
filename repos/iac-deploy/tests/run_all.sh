#!/usr/bin/env bash
# Every check of the workflows, offline: bash -n on each run block, then the three scenario suites in
# parallel (each has its own temp dir, fake model and backups repo; nothing is shared).
# Run from the repo root: uv run --locked tests/run_all.sh
set -u
cd "$(dirname "$0")/.."
rc=0

echo "== bash -n on every run: block"
python3 - <<'EOF' || rc=1
import glob, re, subprocess, sys, yaml
bad = 0
for f in sorted(glob.glob(".gitea/workflows/*.yml")):
    for name, job in yaml.safe_load(open(f))["jobs"].items():
        for step in job["steps"]:
            if "run" not in step:
                continue
            src = re.sub(r"\$\{\{.*?\}\}", "X", step["run"])
            r = subprocess.run(["bash", "-n", "-c", src], capture_output=True, text=True)
            if r.returncode:
                bad += 1
                print(f"FAIL {f} {name}: {step['name']}: {r.stderr.strip()}")
print(f"bash -n: {bad} problem(s)")
sys.exit(1 if bad else 0)
EOF

out=$(mktemp -d)
start=$SECONDS
for suite in drift deploy rollback; do
  bash "tests/$suite.sh" > "$out/$suite.log" 2>&1 &
  echo "$!" > "$out/$suite.pid"
done
for suite in drift deploy rollback; do
  wait "$(cat "$out/$suite.pid")" || rc=1
  echo "== $suite"
  cat "$out/$suite.log"
done
rm -rf "$out"
echo "suites took $((SECONDS - start))s (in parallel)"
[ "$rc" -eq 0 ] && echo "ALL PASSED" || echo "SOME CHECKS FAILED"
exit "$rc"
