#!/usr/bin/env bash
# Writes MODEL_DIR/secrets/eos.yml: the pipeline's switch account password, encrypted with /etc/iac/vault_pass.
# Run on the deploy runner VM (the only place with the vault key):
#   first time:  called by scripts/50-repos.sh
#   rotation:    git clone the model, git switch -c rotate/device-password, then
#                sudo bash scripts/70-device-secret.sh /path/to/iac-model   -> commit, push, pull request.
#                Change the password on the switches (or your auth server) only after that pull request is merged
#                (see docs/install.md, Operations).
# The password is typed by you, goes to ansible-vault on stdin, and is never written in clear text.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need_root
M=${1:-}
[ -n "$M" ] && [ -f "$M/inventory/netbox.yml" ] || die "usage: $0 <iac-model checkout>"
[ -r /etc/iac/vault_pass ] || die "/etc/iac/vault_pass missing - run on the deploy runner VM after scripts/30-runner.sh deploy"
M=$(cd "$M" && pwd)
mkdir -p "$M/logs"   # ansible.cfg logs there (git-ignored)

say "Toolchain of the model (uv, locked)"
(cd "$M" && /usr/local/bin/uv sync --locked -q)
ok "$(cd "$M" && /usr/local/bin/uv run --locked ansible-vault --version | head -1)"

say "Password of $DEVICE_USER (the pipeline's switch account)"
ask_secret PW "   password"
# YAML single-quoted string: the only escape is '' for '.
q=${PW//\'/\'\'}
install -d -m 0755 "$M/secrets"
# ansible_become_password: EOS asks for "enable" after login unless the account lands at privilege 15 directly;
# the same password is then the enable password (see eos/pilot-prep.md).
printf "# %s on EOS. Encrypted with the vault key on the deploy runner.\nansible_password: '%s'\nansible_become_password: '%s'\n" "$DEVICE_USER" "$q" "$q" |
  (cd "$M" && /usr/local/bin/uv run --locked ansible-vault encrypt --vault-password-file /etc/iac/vault_pass \
      --encrypt-vault-id default --output "$M/secrets/eos.yml.new" -)
unset PW q
head -c 14 "$M/secrets/eos.yml.new" | grep -q '^\$ANSIBLE_VAULT' || die "encryption failed"
mv "$M/secrets/eos.yml.new" "$M/secrets/eos.yml"
# The checkout may belong to another user (rotation from a personal clone).
chown --reference="$M" "$M/secrets" "$M/secrets/eos.yml"
ok "$M/secrets/eos.yml written ($(head -1 "$M/secrets/eos.yml"))"

say "Check: it decrypts with the vault key, and has the two keys"
keys=$(cd "$M" && /usr/local/bin/uv run --locked ansible-vault view --vault-password-file /etc/iac/vault_pass secrets/eos.yml | awk -F: '/^[a-z_]+:/{print $1}' | sort | tr '\n' ' ')
[ "$keys" = "ansible_become_password ansible_password " ] || die "unexpected keys in secrets/eos.yml: $keys"
ok "keys: $keys"
