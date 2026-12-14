#!/usr/bin/env bash
# Step 4. A Gitea Actions runner on its own VM.   sudo bash scripts/30-runner.sh ci      (the CI runner)
#                                                sudo bash scripts/30-runner.sh deploy  (the device runner)
# ci:     runs checks and plan. No device credentials, no route to the devices needed.
# deploy: runs drift and deploy. Holds the vault key and the two repo keys; the only host that logs in to devices.
# Jobs run directly on the host ("host" label), as an unprivileged user, one job at a time.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need_root; need_ubuntu
KIND=${1:-}
case $KIND in ci) U=act-runner ;; deploy) U=act-deploy ;; *) die "usage: $0 ci|deploy" ;; esac
H=/var/lib/$U

say "Packages (git, python, node for actions/checkout)"
install_packages git python3 nodejs openssh-client curl jq ca-certificates
ok "node $(node --version), python $(python3 --version | cut -d' ' -f2)"

say "Runner user $U (no password, no sudo)"
id "$U" >/dev/null 2>&1 || useradd --system --create-home --home-dir "$H" --shell /bin/bash "$U"
install -d -m 0700 -o "$U" -g "$U" "$H/.ssh"
ok "$U home $H"

say "uv $UV_VERSION and act_runner $ACT_RUNNER_VERSION (checksums verified)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if ! /usr/local/bin/uv --version 2>/dev/null | grep -qF "$UV_VERSION"; then
  f=uv-x86_64-unknown-linux-gnu.tar.gz
  fetch_checked "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$f" \
                "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$f.sha256" "$T/$f"
  tar -xzf "$T/$f" -C "$T"
  install -m 0755 "$T"/uv-x86_64-unknown-linux-gnu/uv "$T"/uv-x86_64-unknown-linux-gnu/uvx /usr/local/bin/
fi
ok "$(/usr/local/bin/uv --version)"
if ! /usr/local/bin/act_runner --version 2>/dev/null | grep -qF "$ACT_RUNNER_VERSION"; then
  f=act_runner-$ACT_RUNNER_VERSION-linux-amd64
  # dl.gitea.com publishes a .sha256 next to each binary; the gitea.com release page has none.
  fetch_checked "https://dl.gitea.com/act_runner/$ACT_RUNNER_VERSION/$f" \
                "https://dl.gitea.com/act_runner/$ACT_RUNNER_VERSION/$f.sha256" "$T/$f"
  install -m 0755 "$T/$f" /usr/local/bin/act_runner
fi
ok "$(/usr/local/bin/act_runner --version)"

say "Runner configuration"
C=/etc/act_runner/$KIND
install -d -m 0755 /etc/act_runner; install -d -m 0750 -o "$U" -g "$U" "$C"
if [ ! -f "$C/config.yaml" ]; then
  /usr/local/bin/act_runner generate-config > "$C/config.yaml"
  # One job at a time: the deploy runner must never run drift and deploy against the same devices together.
  sed -i "s/^  capacity: .*/  capacity: 1/; s|^  file: .runner|  file: $C/.runner|; s/^  timeout: .*/  timeout: 2h/" "$C/config.yaml"
  sed -i "/^  labels:/,/^  [a-z]/{/^    - /d}" "$C/config.yaml"
  sed -i "s/^  labels:.*/  labels:\n    - \"$KIND:host\"/" "$C/config.yaml"
  chown "$U:$U" "$C/config.yaml"
fi
grep -A2 '^  labels:' "$C/config.yaml" | sed 's/^/   /'

if [ ! -f "$C/.runner" ]; then
  echo "   Registration token: Gitea -> Site Administration -> Actions -> Runners -> Create new runner"
  echo "   (or the organization's Settings -> Actions -> Runners, to limit this runner to $ORG)."
  read -rsp "   registration token (not echoed): " RT; echo
  sudo -u "$U" -H /usr/local/bin/act_runner register --no-interactive --config "$C/config.yaml" \
    --instance "$GITEA_URL" --token "$RT" --name "$(hostname -s)-$KIND" --labels "$KIND:host"
  unset RT
fi
ok "registered: $(jq -r '.name + " labels=" + (.labels|join(","))' "$C/.runner")"

if [ "$KIND" = deploy ]; then
  say "Gitea's SSH host key (the deploy runner clones over SSH)"
  scan=$(ssh-keyscan -p "$GITEA_SSH_PORT" -t ed25519 "$GITEA_HOST" 2>/dev/null) || die "no SSH answer from $GITEA_HOST:$GITEA_SSH_PORT"
  ssh-keygen -lf - <<< "$scan" | sed 's/^/   /'
  echo "   Compare with the fingerprint scripts/10-gitea.sh printed on the Gitea VM."
  confirm "   Same fingerprint?" || die "not trusted - stopping"
  printf '%s\n' "$scan" > "$H/.ssh/known_hosts"; chown "$U:$U" "$H/.ssh/known_hosts"; chmod 0644 "$H/.ssh/known_hosts"

  say "Repository keys (public halves go to Gitea as deploy keys in scripts/50-repos.sh)"
  for k in model_ro backups_rw; do
    [ -f "$H/.ssh/$k" ] || sudo -u "$U" ssh-keygen -q -t ed25519 -N '' -C "$U@$(hostname -s) $k" -f "$H/.ssh/$k"
    echo "   $k: $(cat "$H/.ssh/$k.pub")"
  done

  say "Device SSH: known_hosts for devices comes from the model (inventory/known_hosts), not from this host"
  say "Vault key /etc/iac/vault_pass (decrypts secrets/eos.yml; only root and $U can read it)"
  install -d -m 0750 -o root -g "$U" /etc/iac
  if [ ! -s /etc/iac/vault_pass ]; then
    echo "   Type a NEW vault password, and store it in your password safe: without it nobody can rebuild this runner."
    ask_secret VP "   vault password"
    umask 077; printf '%s\n' "$VP" > /etc/iac/vault_pass; umask 022; unset VP
  fi
  chown root:"$U" /etc/iac/vault_pass; chmod 0440 /etc/iac/vault_pass
  ok "/etc/iac/vault_pass $(stat -c '%a %U:%G' /etc/iac/vault_pass)"
fi

say "systemd service act-runner-$KIND"
cat > "/etc/systemd/system/act-runner-$KIND.service" <<EOF
[Unit]
Description=Gitea Actions runner ($KIND)
After=network-online.target
Wants=network-online.target

[Service]
User=$U
Group=$U
WorkingDirectory=$H
Environment=HOME=$H
Environment=PATH=/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/local/bin/act_runner daemon --config $C/config.yaml
Restart=always
RestartSec=10
NoNewPrivileges=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now "act-runner-$KIND" >/dev/null
sleep 3
systemctl is-active --quiet "act-runner-$KIND" || { journalctl -u "act-runner-$KIND" -n 20 --no-pager; die "runner did not start"; }
ok "act-runner-$KIND running - it shows as Idle under Gitea's runners"

say "Done"
if [ "$KIND" = deploy ]; then
  echo "   Check from this VM: SSH to one pilot switch must work (port 22 open on the management network)."
fi
