# Test report: the kit end to end

**Setup.** One Ubuntu 24.04 host (a WSL2 distro) running everything the kit installs: Gitea 1.27.1 with
PostgreSQL, NetBox 4.7.3, the CI and deploy runners (act_runner 0.2.11), and all three backup roles. One
Arista vEOS switch, reached through two SSH jump hosts with sshuttle (the switch sees the last jump host as the
source). Mail went to a Mailpit instance. All values were test values; the host was deleted afterwards.

**Method.** The scripts ran in the order of [install.md](install.md), unchanged except for the fixes below,
which were made in the kit and the step run again until it passed. Changes to the repositories went through
pull requests with CI.

## Results

| Step | Result |
|---|---|
| `10-gitea.sh` | Gitea up; admin created with a one-time password; SSH host key printed (and matched by the deploy runner later) |
| `20-netbox.sh`, `21-netbox-objects.sh` | NetBox up, superuser created interactively; tag, manufacturer, platform created; second run changes nothing |
| `30-runner.sh ci` / `deploy` | both registered and running under systemd; vault key `0440 root:act-deploy`; checksums of uv and act_runner verified |
| `40-backup.sh` (all roles) | both pulls green with checksums; the pull key gets no shell, cannot write, cannot leave its folder; a failed pull mailed `[iac] backup RED` |
| `45-host-keys.sh` | switch keys collected; identical to the keys reviewed earlier for the same switch |
| `50-repos.sh` | org, teams, bot, secrets, variables, deploy keys, both repositories, branch protection; a second run changes nothing |
| `70-device-secret.sh` | used for the password rotation procedure: a real SSH login test, encrypt, pull request, merge |
| CI on the first push | `checks` green (inventory read from NetBox); `plan` red until the first collection, as documented |
| First drift | GREEN |
| Canary pull request | `plan` showed the one line to send |
| Deploy, one switch | armed, re-collected, verified, confirmed, verified again |
| `rollback_to=previous` | back to the config before that deploy |
| Removal without `allow_removals` | REFUSED, nothing sent, `[iac] deploy RED` mail |
| Removal with `allow_removals` | removed and verified |
| Full deploy, nothing to change | nothing sent; `CONVERGED` stamped |
| Drift after all of it | GREEN |
| Deploy runner **stopped** (systemd stop) while the change was armed | act_runner cancels the job; the workflow's failure path aborts the EOS session at once ("Revert now"), re-collects, mails `[iac] deploy RED: apply did not succeed - reverting ...` |
| Deploy runner **SIGKILLed** while the change was armed | nothing of the pipeline left running (no revert, no mail); 11 minutes later the switch had dropped the line **by itself** (commit timer); drift: `PENDING DEPLOYMENT`, switch equal to the last verified model; Gitea marked the orphaned run failed when the runner returned |
| End of test | canary intent reverted by pull request; drift GREEN; switch as before the test |

## Bugs found and fixed

| # | Where | Problem | Fix |
|---|---|---|---|
| 1 | `20-netbox.sh` | First start: database migrations outlast the 90 s health check; the worker refuses to start and compose fails | `start_period: 600s` for the netbox service |
| 2 | `20-netbox.sh` | Without a terminal, `createsuperuser` skips and exits 0, and the step was marked done | count superusers in the database; refuse to run without a terminal |
| 3 | `20-netbox.sh` | `jq` missing for `21-netbox-objects.sh` | installed with git |
| 4 | `30-runner.sh` | act_runner checksum file does not exist on the gitea.com release page | download binary and `.sha256` from `dl.gitea.com` |
| 5 | `40-backup.sh` | `gitea dump` fails before the first repository exists | create the repositories folder first |
| 6 | `40-backup.sh` | Gitea and NetBox on one VM: the second pull key was never installed | one `authorized_keys` line per backup folder |
| 7 | `45-host-keys.sh` | the "matches the console?" answer was read from the device list, so no switch could ever be added | device list on its own file descriptor |
| 8 | drift, deploy | NetBox plugin warnings (`Permission denied: ...`) on stdout broke the device count | warnings shown in the log, JSON parsed from the first `{` |
| 9 | drift, deploy | the same warnings were taken as device names | host names read only after the `hosts (N):` header |
| 10 | `50-repos.sh` | teams created with no permissions (Gitea wants `units_map`) | `units_map` on both teams |
| 11 | `50-repos.sh` | people could push to `iac-backups` | push allowed for deploy keys only, never force |
| 12 | `50-repos.sh` | a second run asked for the device password again | skip repositories that already have commits |

Bugs 8 and 9 never showed in the earlier lab, because its NetBox token could read every object type. They
are why the runbook now lists the exact view permissions for the pipeline's NetBox user.

## Observed limits (by design, documented)

- A deploy whose runner dies hard sends no mail: nothing is left to send it. The switch is safe (it reverts by
  itself); the person who started the deploy sees the run fail in Gitea. Drift does not alert either, because
  the switch is back on the verified model.
- `plan` stays red until the first drift run has collected the switches (there is nothing to diff against).

## Not covered

- Central switch authentication (TACACS+, RADIUS, LDAP): site configuration on the switch; the test used a
  local account, which is all the pipeline sees either way.
- Separate VMs, TLS, a real mail relay, internet-restricted runners: same scripts, not exercised here.
- More than one switch in this run (the multi-device behaviour is covered by the offline suite and the
  earlier four-device lab).
