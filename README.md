# Network IaC pipeline: GitOps for switch configuration, built to be safe on day one

[![test](https://github.com/Darren-qu/network-iac-pipeline/actions/workflows/test.yml/badge.svg)](https://github.com/Darren-qu/network-iac-pipeline/actions/workflows/test.yml)

A complete, tested pipeline that manages part of a switch configuration from Git, with the guardrails a
production network needs: review before change, a plan you can read, changes that undo themselves if anything
goes wrong, drift detection, and backups that an attacker on the main servers cannot delete.

The starter scope is deliberately small: **the `ntp server` lines of Arista EOS switches**. Everything else on
the switches is collected and versioned, never changed. More domains are added one at a time (syslog, banners,
AAA, ...) without changing the pipeline itself.

```mermaid
flowchart LR
  eng[Engineer] -- "pull request" --> gitea[(Gitea)]
  gitea -- "checks, plan" --> ci[CI runner]
  gitea -- "drift, deploy" --> dep[Deploy runner]
  ci & dep -- "inventory" --> nb[(NetBox)]
  dep -- "SSH: collect, armed apply, confirm" --> sw[EOS switches]
  dep -- "running configs" --> gitea
  bk[Backup VM] -. "pull nightly" .-> gitea & nb
```

## What it does

- **Every change is a pull request.** CI renders it, checks it, and prints the exact lines each switch would
  receive, computed against the last collected configs. One approval, then merge.
- **Deploys are armed.** The switch gets the change in an EOS `configure session` with a `commit timer`. The
  pipeline re-collects, verifies, and confirms only when everything matches. If the pipeline dies, loses the
  switch, or a check fails, the switch reverts by itself.
- **It refuses to guess.** No plan against a stale snapshot, no removals without an explicit flag (checked
  again on the plan the switch actually receives), no login to a switch whose SSH host key is not the reviewed
  one, no empty intent that would wipe a domain, no green run when the save did not take.
- **Drift every 30 minutes.** Hand edits to managed lines are reported by mail. An unreachable switch is reported
  after an hour, never confused with "no drift", and never stops the other switches from being checked.
- **Least privilege throughout.** CI never holds device credentials. Only the deploy runner can decrypt them.
  The backup VM pulls read-only, so a compromised Gitea or NetBox cannot reach the backups.

Details and the reasoning behind each choice: [docs/architecture.md](docs/architecture.md). The story of how
it was built, including what went wrong on the way:
[Building Network IaC Step by Step](https://darrenqu.net/automation/network-iac-from-lab-to-production/).

## Try it in two minutes (no switch needed)

The real playbooks run against a fake Arista switch (`repos/iac-model/tests/fake_eos.py`, an SSH server that
speaks enough EOS for Ansible's own `arista.eos` plugin). You need Linux or WSL with
[uv](https://docs.astral.sh/uv/) and an OpenSSH client:

```bash
git clone https://github.com/Darren-qu/network-iac-pipeline.git
cd network-iac-pipeline/repos/iac-model
uv sync --locked
uv run --locked tests/check_eos_e2e.sh
```

It collects the switch, plans, and then deploys for real: an armed `configure session` with a `commit timer`,
re-collected, verified, committed and saved. Then it shows the refusals and failures: a removal without
`allow_removals`, a line the switch rejects, a change that fails its check and is rolled back, a save that
does not take, and a switch whose SSH host key changed. Every scenario checks the fake switch's state
afterwards, not just the exit code.

The deploy workflows have their own offline suite: `cd repos/iac-deploy && uv sync --locked && uv run --locked
tests/run_all.sh` (drift, deploy and rollback scenarios). Both run on every push:
[.github/workflows/test.yml](.github/workflows/test.yml).

## Repository layout

| Path | What |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Components, the owned-lines model, the change flow, credentials, failure modes, design choices |
| [docs/install.md](docs/install.md) | Production runbook, from empty VMs to the first change, operations, open risks |
| [docs/try-it-on-one-machine.md](docs/try-it-on-one-machine.md) | The whole stack on one Ubuntu host or WSL distro |
| [eos/pilot-prep.md](eos/pilot-prep.md) | Per-switch preparation: the pipeline's account (local, TACACS+, RADIUS or LDAP), SSH ACL, pre-checks |
| `config.env.example` | Site values (no secrets) |
| `scripts/` | Install scripts: Gitea, NetBox, runners, backups, host keys, repositories, device secret |
| `repos/iac-model` | Intent, templates, playbooks (the starter `iac-model` repository) |
| `repos/iac-deploy` | Drift and deploy workflows, with an offline test suite (the starter `iac-deploy` repository) |

Stack: Gitea 1.27 with Actions (act_runner 0.2.11), NetBox 4.7, Ansible core 2.21 (`arista.eos`,
`ansible.netcommon`), uv, PostgreSQL, Docker, Ubuntu 24.04.

## How it was tested

| What | How | Result |
|---|---|---|
| Workflow logic | Offline suite in `repos/iac-deploy/tests`: real Ansible against fake devices, a local backups repo, Gitea's expression syntax | 135 checks pass (drift 58, deploy 49, rollback 28) |
| Model logic | `repos/iac-model/tests`: filter unit tests, offline snapshot scenarios, ansible-lint, syntax checks | pass |
| Playbooks end to end, offline | `repos/iac-model/tests/check_eos_e2e.sh`: the real playbooks against a fake EOS switch over SSH | 22 checks pass |
| Install scripts | All scripts run on a clean Ubuntu 24.04 host (WSL), see [try-it-on-one-machine.md](docs/try-it-on-one-machine.md) | 12 bugs found and fixed: [test report](docs/test-report.md) |
| End to end on a real switch | Arista vEOS, behind two SSH jump hosts | see below |

End to end on vEOS, with the kit's own scripts and starter repositories:

| Scenario | Outcome |
|---|---|
| First collection | GREEN: intent built from the switch's current lines, no false alarm |
| Canary pull request | CI `plan` showed `ntp server 192.0.2.1` for the switch |
| Deploy to one switch | armed, re-collected, verified, confirmed, verified again |
| `rollback_to=previous` | switch back to its config before that deploy |
| Removal without `allow_removals` | REFUSED, nothing sent |
| Removal with `allow_removals` | removed, verified |
| Full deploy with nothing to change | nothing sent, model stamped as converged |
| Deploy runner stopped while a change was armed | the workflow aborted the change at once and mailed |
| Deploy runner SIGKILLed while a change was armed | nothing left to clean up; the switch reverted **by itself** when its commit timer ran out |

Earlier lab work (multi-vendor: EOS, NX-OS, Cumulus, IOS) proved collection, drift, unreachable and host-key
handling, and auto-revert on all four platforms; the starter here keeps only EOS.

## Not covered (yet)

- **Switch authentication** is the site's own configuration: the pipeline only needs an SSH login at privilege
  15. Tested with a local account; TACACS+, RADIUS or LDAP work the same from the pipeline's side, with the
  lockout caveat in `eos/pilot-prep.md` (an LDAP example there is untested).
- **Scale**: measured on a handful of switches. Collection is sequential SSH; measure your pilot before adding
  hundreds of switches.
- **HA**: one deploy runner. If it is lost, drift stops (switches are never left armed); rebuild it from
  `scripts/30-runner.sh` and the vault password.

- **The fake switch** checks the pipeline's logic, not EOS itself: its commit timer never runs out by itself,
  and it only knows the commands the playbooks send. The timer's own revert, after the runner was killed, was
  proven on vEOS (table above).

The full list, with what to decide before going beyond a pilot: [docs/install.md, Open risks](docs/install.md#open-risks-decide-before-you-scale-beyond-the-pilot).

## How it was built

I designed the pipeline, ran every test and decided every change that reached a device. Much of the code was
written with an AI pair (Claude). The write-up linked at the top explains how the work was split, and where each
of us got it wrong.

## License

[MIT](LICENSE)
