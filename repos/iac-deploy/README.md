# iac-deploy

The workflows that log in to the switches. They run only on the `deploy` runner, which holds the vault key.

- **drift** (every 30 minutes, or by hand): collect every managed switch into `iac-backups`, compare the owned
  lines with the model at `main`, mail on red. One unreachable switch does not stop the others; it turns the
  run red after 60 minutes (`ALERT_AFTER_MIN`).
- **deploy** (by hand): collect, plan, refuse removals unless `allow_removals`, apply armed (the switch
  reverts by itself unless confirmed), re-collect, verify, confirm. `rollback_to` = `previous` or an
  `iac-backups` commit puts the owned lines back as they were.
- **ci**: the workflows tested offline on every push (`uv run --locked tests/run_all.sh`): fake devices,
  a local backups repo, no secrets.

Changes reach `main` through a pull request with one approval and green CI.
