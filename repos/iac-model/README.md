# iac-model

Intent, templates and playbooks for the EOS switches. Scope today: the `ntp server` lines, nothing else.
Every other line on a switch is collected into `iac-backups` and never changed.

- `inventory/group_vars/all/intent.yml`: what must be true (the NTP servers). Change it by pull request.
- `inventory/group_vars/eos/vars.yml`: what the model owns on EOS (`owned_regex`), and the management VRF.
- `templates/eos/`: how intent becomes EOS lines. `inventory/known_hosts`: the reviewed switch SSH keys.
- Devices come from NetBox: status active and tag `iac-managed`.

Rules:

- Changes reach `main` only through a pull request with one approval from `engineers` and green CI.
- CI (`checks`, `plan`) runs on every branch push. `plan` shows the exact commands a change would send, and
  never has device credentials.
- Device credentials live encrypted in `secrets/eos.yml` (the pipeline's switch account) and are loaded only by
  playbooks that log in; only the deploy runner has the key. Rotation: `docs/install.md` in the kit.
- Every push undoes itself on the switch unless the run confirms it after its checks: [docs/auto-revert.md](docs/auto-revert.md).

Deployment and drift detection run from `iac-deploy`.
