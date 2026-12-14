# Architecture and design decisions

How the pipeline is put together, why each part is the way it is, and what happens when a part fails.

## Components

```mermaid
flowchart LR
  eng[Engineers] -- "branch, pull request, review" --> gitea[(Gitea<br/>iac-model · iac-deploy · iac-backups)]
  gitea -- "jobs: checks, plan" --> ci[CI runner<br/>label ci]
  gitea -- "jobs: drift, deploy" --> dep[Deploy runner<br/>label deploy]
  ci -- "read-only token" --> nb[(NetBox)]
  dep -- "read-only token" --> nb
  dep -- "SSH, service account<br/>(the only login path)" --> sw[EOS switches]
  dep -- "push collected configs<br/>(deploy key)" --> gitea
  bk[Backup VM] -- "pull nightly, read-only" --> gitea
  bk -- "pull nightly, read-only" --> nb
  dep -- "red runs" --> mail[Mail relay]
  bk -- "failed backups" --> mail
```

| Component | Role | Holds |
|---|---|---|
| Gitea | Source of truth for intent and code; runs Actions; review and branch protection | `iac-model` (intent, templates, playbooks), `iac-deploy` (workflows), `iac-backups` (every switch's running config, history) |
| NetBox | Source of truth for **which** devices exist and how to reach them (platform, role, primary IP, tag `iac-managed`) | nothing about intended config |
| CI runner | Runs `checks` and `plan` for every push | no device credentials, no route to devices needed |
| Deploy runner | Runs `drift` (every 30 min) and `deploy` (by hand) | the vault key, the two repository deploy keys; the only host that logs in to switches |
| Backup VM | Pulls Gitea and NetBox dumps nightly, keeps 14 days | read-only pull keys |

## The model: owned lines

The pipeline does not manage whole configurations. Each platform declares which lines it **owns**
(`owned_regex` in `inventory/group_vars/eos/vars.yml`; here `^ntp server `). For every switch:

1. **Render** the intent (`intent.yml` → `templates/eos/`) into the lines it should have.
2. **Collect** `show running-config` and keep only the owned lines.
3. **Diff**: `missing` = rendered but not on the switch; `extra` = on the switch, owned, but not rendered.
4. **Remediation** = the missing lines, plus `no <line>` for each extra line.

Lines the model does not own are never read for decisions and never sent. That is what makes it safe to
start with one small domain (NTP) on switches that are otherwise managed by hand, and to widen the scope one
`owned_regex` at a time. An empty intent list is refused, so a typo cannot mean "delete every NTP server".

## A change, end to end

```mermaid
sequenceDiagram
  participant E as Engineer
  participant G as Gitea
  participant C as CI runner
  participant D as Deploy runner
  participant S as Switch
  E->>G: push branch (intent change)
  G->>C: checks: syntax, lint, inventory, unit tests, offline snapshots
  G->>C: plan: diff against the last collected configs (no credentials)
  C-->>G: exact lines per switch
  E->>G: pull request, one approval, merge
  E->>G: run deploy (limit, allow_removals)
  G->>D: deploy job
  D->>S: collect (pre-deploy), plan again
  Note over D: refuse if a target was not collected,<br/>or the plan removes lines without allow_removals
  D->>S: configure session + commit timer (armed, reverts itself in 10 min)
  D->>S: re-collect, convergence gate, state checks
  D->>S: confirm the session, re-collect, verify again
  D->>G: commit post-deploy configs to iac-backups
```

Guards, each tested in the offline workflow suite:

- **Inputs** are checked against a strict pattern before they reach `--limit` or git.
- **No plan against a stale snapshot**: deploy collects first; a target that was not collected stops the run
  before anything is sent.
- **Removals need a second key**: a plan that removes lines is refused unless `allow_removals` is set. A removal
  can mean someone added a line by hand, which deserves a look.
- **Armed apply**: EOS `configure session` + `commit timer`. If the run dies, loses the switch, or a check fails,
  the switch undoes the change by itself. The run confirms only after the re-collect, the convergence gate and
  the state checks passed, then verifies once more after the confirm.
- **Rollback** (`rollback_to=previous` or an `iac-backups` commit) uses the same armed path, with an old
  config's owned lines as the target.

## Drift detection

Every 30 minutes the deploy runner collects every managed switch and compares the owned lines with the model
at `main`.

- One unreachable switch does not stop the others: each is collected on its own, and the PLAY RECAP decides
  per device.
- A switch that was not collected keeps its last file and is **left out** of the comparison: an old snapshot
  is never reported as the present.
- `STATUS` in `iac-backups` records `ok | unreachable | failed since <time>` per switch. Unreachable turns the run
  red after 60 minutes; a failed task, an untrusted host key, or half the fleet unreachable at once
  (management network, runner) is red immediately.
- Red runs mail the most important problem as the subject (`HOST KEY NOT TRUSTED`, `COLLECTION OUTAGE`,
  `DRIFT`, `UNREACHABLE`, ...). Green runs are silent.

## Credentials and trust

| Secret | Lives | Who can use it |
|---|---|---|
| Switch service account password | `secrets/eos.yml` in `iac-model`, ansible-vault encrypted | only playbooks that log in, only where the vault key is |
| Vault key | `/etc/iac/vault_pass` on the deploy runner (0440 root:act-deploy) | the deploy runner; never a Gitea secret, never in CI |
| NetBox token | Gitea org secret, read-only user | both runners |
| `BACKUPS_TOKEN` | Gitea org secret, bot account with read on `iac-backups` only | CI `plan` |
| Deploy keys | deploy runner: `model_ro` (read), `backups_rw` (write) | drift and deploy |
| Pull keys | backup VM; each limited by `rrsync -ro` to one folder | nightly backup |

CI checks on every run that `plan` cannot decrypt the device secret. People cannot push to `iac-backups`, and
nobody can force-push it; only the deploy runner's key writes there.

**Switch host keys.** Ansible's `network_cli` accepts any host key in a non-interactive run. So every login is
preceded by a strict OpenSSH check against `inventory/known_hosts` in the model, and a changed or unknown key
stops that switch (`HOST KEY NOT TRUSTED`) before credentials are sent. New keys enter by pull request, after
a check against the switch console.

## When something fails

| Failure | Effect | What you see |
|---|---|---|
| Deploy runner dies mid-change (crash, power, SIGKILL) | switches revert by themselves when the commit timer runs out | deploy run red or missing; switch back to its old lines |
| A check fails after the push, or the job is cancelled / the runner stopped | the run aborts the armed session at once, re-collects | `apply did not succeed - reverting` |
| One switch unreachable | others collected and compared normally | `UNREACHABLE` after 60 min |
| Management network or runner path down | nothing classified | `COLLECTION OUTAGE` at once |
| Someone edits an owned line by hand | reported, not overwritten | `DRIFT` mail with the line |
| NetBox down or token wrong | nothing collected | `NetBox returned no devices` |
| Gitea or NetBox VM lost | restore from the backup VM | backup mail if a nightly pull fails |
| Central auth server down (if the switches use one) | no login: runs red | local fallback and break-glass are for people, never the pipeline |

## Choices, and the alternatives they beat

- **Gitea Actions with host runners**, not containers: the deploy runner needs a stable home for keys and the
  vault file, and a fixed source address for switch ACLs. One job at a time, so drift and deploy never touch a
  switch together.
- **NetBox for inventory, Git for intent**: device lifecycle (add, retire, readdress) is a NetBox edit, and a
  config change is always a reviewed commit.
- **Owned lines instead of full-config replace**: adoptable on brownfield switches without first modelling
  everything, and a bug in a template can only affect the owned domain.
- **Pull backups**: a compromised Gitea or NetBox cannot reach or delete the backups.
