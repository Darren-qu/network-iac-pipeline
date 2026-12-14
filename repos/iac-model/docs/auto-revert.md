# Auto-revert: every push undoes itself unless the run confirms it

`playbooks/apply.yml` never leaves a change on a device on its own authority. Each push is **armed**:
the device itself undoes it after `revert_after_min` minutes (default 10) unless the pipeline confirms.
The pipeline confirms only after the re-collect, the convergence gate and the port-state check passed
(`playbooks/confirm.yml`, the last play of `apply.yml`). So a change that breaks the device, or cuts the
pipeline off from it, comes back out by itself, even if the runner is gone.

| Platform | Armed with | Confirm (keep, then save) | Revert now (`revert.yml`) |
|---|---|---|---|
| EOS | `configure session <id>` ... `commit timer 00:MM:00` | `configure session <id> commit`, `copy running-config startup-config`, then `show running-config diffs` must be empty | `configure session <id> abort` |
| NX-OS | checkpoint `<id>`, scheduler job `rollback running-config checkpoint <id>` at `+MM`, checkpoint again, the lines | remove the schedule, the job and the checkpoint | the rollback, then remove them |
| Cumulus | `nv config apply --confirm MMm -y` (the remediation footer) | `nv config apply --confirm-yes`, `nv config save` | `nv config apply --confirm-no` |
| IOS | `configure terminal revert timer MM` | `configure confirm`, `write memory` | `configure revert now` |

`<id>` is `iac-<change_id>`: the deploy workflow passes its run id, so revert and confirm act on exactly
this change. Nothing is saved to startup before the confirm.

All four were tested on the lab devices (2026-10-24): armed change gone after the timer, confirmed
change kept, armed change gone at once with the revert-now command.

## Device prerequisites

Checked before every push; a missing one stops the device with `PREREQUISITE MISSING` and nothing is sent.

- **NX-OS:** `feature scheduler`. The scheduler job runs as the user who created it (the pipeline account).
- **IOS:** `archive` with `path flash:iac-archive` and `maximum 3` (the revert timer needs the archive).

## Limits

- The timer must cover push, re-collect and checks of every device of one run (about 3-5 minutes for the
  lab). Raise `revert_after_min` (2..59) for a large `limit`.
- A confirm that arrives after the timer fails; the device has already reverted, and the run is red.
- NX-OS keeps the rollback time as an absolute time on its own clock. A clock that NTP corrects while the
  change is armed makes the rollback fire at once. apply.yml refuses to arm a switch whose clock is off by
  more than 2 minutes (`CLOCK SKEW`; override `-e allow_clock_skew=true`), and checks the final config again
  after the confirm, so a change that was rolled back under the confirm turns the run red.
- NX-OS: while armed, the running config holds the `scheduler` job and schedule (not owned by the model).
- Cumulus: a revert (timer or `--confirm-no`) leaves the change in NVUE's *pending* config, and the next
  `nv config apply` would send it again. `revert.yml` runs `nv config detach` after `--confirm-no`, and every
  push starts with `nv config detach`, so a push always starts from the applied config.
