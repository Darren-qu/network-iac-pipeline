# Network IaC: production install (EOS, NTP baseline)

Step by step, from empty VMs to a pipeline that manages **the `ntp server` lines of Arista EOS switches**.
Everything else on the switches is collected and backed up, never changed. The design behind it:
[architecture.md](architecture.md). To try it on one machine first: [try-it-on-one-machine.md](try-it-on-one-machine.md).

All commands run from the kit's root folder. You run every step yourself. The scripts never hold a password: each one asks, and nothing writes a secret
into this folder.

```
                 engineers ── pull request, review ──► Gitea  (iac-model, iac-deploy, iac-backups)
                                                        │  jobs
                     ┌──────────────────────────────────┴───────────────┐
              CI runner (label ci)                              deploy runner (label deploy)
              checks + plan; no device                          drift every 30 min, deploy on demand;
              credentials, no device access                     vault key, the only host that logs in
                     │                                                   │ SSH (pipeline account)
                  NetBox ◄──────────── inventory (tag iac-managed) ──────┤
                                                                   EOS switches
              backup VM ── pulls nightly (read-only) ──► Gitea, NetBox      mail relay ◄── red runs, failed backups
```

## What is in this folder

| Path | What |
|---|---|
| `config.env.example` | Your site values. Copy to `config.env`. No secrets. |
| `scripts/10-gitea.sh` | Gitea + PostgreSQL (Docker), Actions on, registration off, sign-in required. |
| `scripts/20-netbox.sh`, `21-netbox-objects.sh` | NetBox (netbox-docker), then the tag, manufacturer and platform. |
| `scripts/30-runner.sh ci\|deploy` | The two runners (systemd, unprivileged user, one job at a time). |
| `scripts/40-backup.sh` | Nightly backups of Gitea and NetBox, pulled by the backup VM, 14 days, mail on failure. |
| `scripts/45-host-keys.sh` | Switch SSH host keys, checked by you, for `inventory/known_hosts`. |
| `scripts/50-repos.sh` | Organization, repositories, bot, secrets, variables, deploy keys, first push, branch protection. |
| `scripts/70-device-secret.sh` | Writes the encrypted switch account password (first time, and rotation). |
| `repos/iac-model`, `repos/iac-deploy` | The starter repositories (tested offline: snapshots, unit tests, lint, workflow scenarios). |
| [`eos/pilot-prep.md`](../eos/pilot-prep.md) | Per-switch preparation: the pipeline's account (local or central auth), SSH ACL, pre-checks. |

## 0. Before you start (approvals and requests)

**Approvals.** A change request for "read-only collection from N switches" first. Changes come later, each by
pull request (section 9).

**VMs**, Ubuntu 24.04 LTS, all on a server network that is backed up and patched:

| VM | Size | Notes |
|---|---|---|
| gitea01 | 2 vCPU, 4 GB, 50 GB | Docker. TLS certificate from the company CA. |
| netbox01 | 2 vCPU, 4 GB, 40 GB | Docker. Behind your reverse proxy with TLS, if you have one. |
| runner-ci | 2 vCPU, 4 GB, 40 GB | No route to switch management needed. |
| runner-deploy | 4 vCPU, 6 GB, 40 GB | On (or routed to) the switch management network. Holds the vault key: treat as tier 0. |
| backup01 | 2 vCPU, 2 GB, disk for 14 days of dumps | Different storage / hypervisor than gitea01 and netbox01. |

Lab measurement: one deploy runner did 4 devices per drift run in a few minutes; sequential SSH scales roughly
linearly. Measure with the pilot before you add hundreds of switches.

**Firewall** (tcp unless noted):

| From | To | Port | Why |
|---|---|---|---|
| engineers | gitea01 | 3000 (https), 2222 | web, git over SSH |
| engineers | netbox01 | 8000 / 443 | web |
| both runners | gitea01 | 3000 | job polling, checkout |
| runner-deploy | gitea01 | 2222 | clone model, push backups (deploy keys) |
| both runners | netbox01 | 8000 / 443 | inventory API |
| runner-deploy | switches | 22 | SSH |
| switches | your auth servers, if you use them | 49 / 1812 / 636 | TACACS+ / RADIUS (udp) / LDAPS: already there if your switches use them |
| both runners | internet or your mirrors | 443 | github.com (actions/checkout, uv), pypi.org, dl.gitea.com (act_runner) |
| gitea01, runner-deploy, backup01 | mail relay | 25 | alerts |
| backup01 | gitea01, netbox01 | 22 | backup pull |

**Switch account:** `svc-iac-pipeline`, created the way your switches already authenticate (a local account,
or on your TACACS+/RADIUS/LDAP server): see [`eos/pilot-prep.md`](../eos/pilot-prep.md) section 2. **Mail:** a relay that accepts mail from the three hosts without auth.

**Pilot:** two EOS switches in a non-critical place.

## 1. Fill in config.env and copy the kit

```bash
cp config.env.example config.env
nano config.env
scp -r . you@gitea01:iac-kit
```

Copy the folder (with `config.env`) to every VM the same way; each step below names the VM it runs on, from
the kit folder (`cd ~/iac-kit`).

## 2. Gitea (gitea01)

```bash
sudo bash scripts/10-gitea.sh
```

It prints a one-time administrator password and Gitea's SSH host-key fingerprint (keep it for step 4).
Sign in, change the password, turn on 2FA. Create your own personal accounts; keep the admin for admin work.

## 3. NetBox (netbox01)

```bash
sudo bash scripts/20-netbox.sh
```

You type the first superuser's password. Then, in NetBox, create an API token with write rights (for the next
script only) and run:

```bash
bash scripts/21-netbox-objects.sh
```

Enter the two pilot switches (site, role, device type, platform **eos**, management interface with its
**primary IPv4**, status active). **Do not tag them `iac-managed` yet** (step 6 does). Delete the write token.

Create the pipeline's read-only NetBox user `iac-pipeline` with one permission, action **view**, on the object
types the inventory plugin reads: DCIM devices, device roles, device types, interfaces, locations,
manufacturers, platforms, racks, regions, sites, **site groups**; IPAM IP addresses, prefixes, **services**,
VLANs; extras tags and config contexts; tenancy tenants; virtualization clusters and virtual machines. Then a
token for it with write disabled. Keep it for steps 6 and 7. A missing type shows up in the runs as
`NetBox: Permission denied: <url>`; add that type to the permission.

## 4. Runners

On runner-ci and runner-deploy (registration token: Gitea, Site Administration, Actions, Runners, Create new runner):

```bash
sudo bash scripts/30-runner.sh ci
```

```bash
sudo bash scripts/30-runner.sh deploy
```

The deploy runner asks you to compare Gitea's SSH fingerprint with step 2, creates its two repository keys,
and asks for a **new vault password**: put it in the password safe. Both runners show as Idle in Gitea.

## 5. Switch preparation and host keys

Follow [`eos/pilot-prep.md`](../eos/pilot-prep.md) on both pilot switches (the pipeline's account, SSH ACL, the manual commit-timer test). Then tag
them `iac-managed` in NetBox and, on runner-deploy:

```bash
bash scripts/45-host-keys.sh
```

Compare each key with the switch console before answering y.

## 6. Repositories (runner-deploy)

Create a Gitea admin token (scopes write:admin, write:organization, write:repository, write:user), then:

```bash
sudo bash scripts/50-repos.sh
```

It asks for the admin token, the NetBox read-only token and the switch account password, and builds:

- org `netops`: teams `engineers` (reviewers) and `pipeline-read`; repos `iac-model`, `iac-deploy`, `iac-backups`;
- bot `iac-bot` with a read-only token (org secret `BACKUPS_TOKEN`), org secret `NETBOX_TOKEN`;
- org variables `GIT_SSH_HOST`, `GIT_SSH_PORT`, `NETBOX_URL`, `ALERT_SMTP`, `ALERT_FROM`, `ALERT_TO`;
- deploy keys: model read-only, backups read-write;
- the first push of both repos, with your NTP servers, account name, VRF, the reviewed host keys, and
  `secrets/eos.yml` (encrypted);
- branch protection on `main`: model needs `ci / checks` and `ci / plan` green plus one approval from
  `engineers`; deploy needs `ci / workflows` plus one approval; backups accept pushes only from the
  deploy runner's key, never a force-push.

(Tested against a throwaway Gitea 1.27.1: run twice without changes, bot can read only `iac-backups`, the
deploy key can push backups, people and force-pushes are refused, the device secret decrypts on the runner.)

Delete the admin token. Add your engineers to team `engineers`.

## 7. First collection (read-only)

Gitea, `netops/iac-deploy`, Actions, **drift**, Run workflow. Expect:

- both switches collected; a commit in `iac-backups` with their running configs;
- **GREEN**: the switches' `ntp server` lines equal the intent (that is why the intent was built from them).
  DRIFT here means the intent differs from the switches: fix `config.env`/the intent by PR, not the switches.

Then `netops/iac-model`, Actions, **ci**, re-run the latest run. The first plan was red because there was no
snapshot yet; now it shows `nothing to send` for both switches.

From now on drift runs every 30 minutes. A red run mails `ALERT_TO`; green runs are silent.

## 8. Read-only phase (1 to 2 weeks)

Leave it running. What you are proving: no false alarms, collection keeps up, the backups commit only when a
switch changes. Tests worth doing in this phase (each should mail you):

| Test | Expected |
|---|---|
| Add an `ntp server 192.0.2.9` line by hand on one switch | DRIFT mail naming the switch and the line; remove it, next run GREEN |
| Shut the deploy runner's access to one switch (ACL) for > 60 min | UNREACHABLE mail after 60 min, not before; other switch still collected |
| Change a switch's SSH host key (or point NetBox at another switch) | HOST KEY NOT TRUSTED mail, nothing sent |

## 9. First change (canary)

1. Branch in `iac-model`, change `inventory/group_vars/all/intent.yml` (e.g. add the second NTP server), push.
2. CI `plan` lists the exact lines per switch. Open a pull request; a colleague in `engineers` approves; merge.
3. `iac-deploy`, Actions, **deploy**: `limit` = one pilot switch, `allow_removals` = only if the plan removes
   lines on purpose. The switch arms the change with a 10-minute auto-revert, the pipeline re-collects,
   checks, and confirms only if everything matches.
4. Check the switch (`show ntp associations`), then deploy with `limit` = `all`.

Switches are changed one at a time, and each stays armed until the whole run confirms (10-minute timer). For
more than about 10 switches, deploy in batches with `limit` (a NetBox role, or a list of names).

## 10. Rollback test (once, on the pilot)

`deploy` with `limit` = the canary switch and `rollback_to` = `previous`: the switch goes back to its NTP lines
before the last deploy. Deploy the model again afterwards.

Also once: start a deploy and stop the deploy runner (`sudo systemctl stop act-runner-deploy`) during the
apply step. After 10 minutes the switch has reverted by itself. Start the runner again.

## 11. Backups

```bash
sudo bash scripts/40-backup.sh collector
```

On backup01 (it prints two public keys). Then on gitea01 and netbox01, pasting the matching key:

```bash
sudo bash scripts/40-backup.sh source-gitea
```

```bash
sudo bash scripts/40-backup.sh source-netbox
```

Then `collector` again on backup01: it checks the two hosts' SSH keys and pulls once. Do a restore test into
a scratch VM within the first month and write down how long it took.

## Operations

**Add a switch:** [`eos/pilot-prep.md`](../eos/pilot-prep.md), tag it in NetBox, `45-host-keys.sh`, put its new line(s) into
`inventory/known_hosts` by pull request. Until that merge it is refused (HOST KEY NOT TRUSTED), never trusted.

**Rotate the switch account password** (order matters: drift logs in every 30 minutes, and a central auth
server with a lockout policy would lock the account):

1. On runner-deploy, clone `iac-model`, `git switch -c rotate/device-password`,
   `sudo bash scripts/70-device-secret.sh <clone>` with the **new** password, commit, push, pull request.
2. Pause drift for the change window (disable the workflow in Gitea), merge, set the new password on the
   switches (local accounts) or on your auth server, enable drift, run it once by hand: GREEN.

**Change the NTP servers:** section 9. **Add another baseline** (syslog, banners, AAA): a template, an
`owned_regex` line and intent in `iac-model`; the playbooks and workflows do not change.

**Read an alert:** the subject is the most important problem of the run: `HOST KEY NOT TRUSTED`,
`COLLECTION OUTAGE` (half the switches unreachable: runner or management network), `DRIFT`,
`UNREACHABLE <switch> for N min`, `REFUSED` (deploy stopped before sending anything). The mail links the run.

## What has been tested, and what has not

Every script and every scenario of steps 2 to 10 ran end to end on one Ubuntu 24.04 host against an Arista
vEOS switch, logging in with a local account: [test report](test-report.md). Central switch authentication
(TACACS+, RADIUS, LDAP) is your switches' own configuration; [`eos/pilot-prep.md`](../eos/pilot-prep.md)
section 5 proves each switch ready either way. Separate VMs and TLS were not part
of the test; the scripts are the same.

## Open risks (decide before you scale beyond the pilot)

- **TLS everywhere.** Without `GITEA_TLS_CERT` and an https `NETBOX_URL`, tokens cross the network in clear.
- **Internet from the runners.** `ACTIONS_URL=github` and uv fetch from the internet. If that is not allowed,
  mirror `actions/checkout` into Gitea and point uv at your PyPI proxy (`UV_INDEX_URL`).
- **One deploy runner.** If it dies, drift stops (you notice: no mails is not the same as green; check the
  Actions page weekly or add a heartbeat). Rebuild = `30-runner.sh deploy` + the vault password from the safe.
  Switches never depend on it: armed changes revert by themselves.
- **Backups are not encrypted** at rest on backup01, and the Gitea dump contains `secrets/eos.yml` (encrypted
  with the vault key, which is not in the backup). Encrypt the backup disk.
- **Central auth dependency** (only if your switches use TACACS+, RADIUS or LDAP). Auth server down = the pipeline
  cannot log in (red runs). That is intended: the local fallback and break-glass account are for people, never
  put in the pipeline. The LDAP example in [`eos/pilot-prep.md`](../eos/pilot-prep.md) is untested; its section 5
  pre-checks are what prove a switch ready.
