#!/usr/bin/env bash
# Offline end-to-end of the real playbooks against tests/fake_eos.py: collect, plan, an armed push confirmed and
# saved, the removal guard, a line the switch rejects, a change that fails its check and is reverted, a save that
# does not take, and a switch whose host key changed. Never touches a real device: it runs in a temporary copy
# with its own throwaway vault key, inventory and backups.
#   uv run --locked tests/check_eos_e2e.sh        (from repos/iac-model)
set -euo pipefail
repo=$PWD
tmp=$(mktemp -d)
port=${FAKE_EOS_PORT:-22311}
fake=
trap 'kill $fake 2>/dev/null || true; rm -rf "$tmp"' EXIT

# A copy of the model, without secrets or results.
tar -C "$repo" --exclude=.venv --exclude=.git --exclude=secrets --exclude=logs --exclude=rendered --exclude=remediation -cf - . | tar -C "$tmp" -xf -
cd "$tmp"
mkdir -p secrets logs backups inv/host_vars/Leaf01
head -c 32 /dev/urandom | base64 > vault_key
printf 'ansible_password: fake\n' > secrets/eos.yml
ansible-vault encrypt --vault-password-file vault_key secrets/eos.yml >/dev/null
export ANSIBLE_VAULT_PASSWORD_FILE=$tmp/vault_key IAC_BACKUP_DIR=$tmp/backups ANSIBLE_INVENTORY=$tmp/inv/hosts.yml
# Its own HOME: network_cli's paramiko may record the fake's key in ~/.ssh/known_hosts.
export HOME=$tmp

# The inventory a NetBox sync would produce, with the platform rules of the repo and test values for the site.
cp -r inventory/group_vars inv/
printf 'ansible_user: admin\n' > inv/group_vars/all/vars.yml
# The fake's NTP lines carry no VRF: pin it for this host, whatever the group value is.
printf 'mgmt_vrf: default\n' > inv/host_vars/Leaf01/vars.yml
printf 'all:\n  children:\n    eos:\n      hosts:\n        Leaf01: {ansible_host: 127.0.0.1, ansible_port: %s}\n' "$port" > inv/hosts.yml

# The fake switch, and its host key pinned in known_hosts like a real one.
ssh-keygen -q -t ecdsa -b 521 -m PEM -N '' -f fake_key
printf '[127.0.0.1]:%s %s\n' "$port" "$(cut -d' ' -f1-2 fake_key.pub)" > inv/known_hosts

state() {  # $1 = running lines, $2 = saved lines (JSON lists)
  printf '{"running": %s, "saved": %s, "pending": null, "sessions": {}, "log": []}\n' "$1" "${2:-$1}" > state.json
}
set_state() { python3 -c "import json,sys; s=json.load(open('state.json')); exec(sys.argv[1]); json.dump(s, open('state.json', 'w'))" "$1"; }
intent() {  # the NTP servers, as a YAML list
  printf 'ntp_servers: %s\nntp_server_options: ""\nvlans: {}\naccess_ports: {}\nfabric: {}\n' "$1" > inv/group_vars/all/intent.yml
}
q() { python3 -c "import json,sys; s=json.load(open('state.json')); c=s['log']; print(eval(sys.argv[1]))" "$1"; }
fails=0
check() {  # $1 = what, $2 = python expression on s (the fake's state) and c (the commands it received)
  if [ "$(q "$2")" = True ]; then echo "ok: $1"; else echo "FAIL: $1 ($2)"; fails=$((fails+1)); fi
}
said() {  # $1 = what, $2 = text the last run must have printed
  if grep -q "$2" logs/last.log; then echo "ok: $1"; else echo "FAIL: $1 (no '$2' in the output)"; fails=$((fails+1)); fi
}
run() {  # $1 = expect 0 or fail, then the playbook and its arguments
  local want=$1; shift
  if ansible-playbook "$@" > logs/last.log 2>&1; then got=0; else got=fail; fi
  [ "$got" = "$want" ] || { echo "FAIL: $* exited $got, expected $want"; tail -30 logs/last.log; fails=$((fails+1)); }
}

BASE='["ntp server 192.0.2.1", "ntp server 192.0.2.2"]'
python3 "$repo/tests/fake_eos.py" "$port" "$tmp/state.json" "$tmp/fake_key" & fake=$!
sleep 1

echo "== collect and plan: the switch as it is, the intent as it is"
state "$BASE"; intent '[192.0.2.1, 192.0.2.2]'
run 0 playbooks/backup.yml
grep -q '^ntp server 192.0.2.1$' backups/Leaf01 && echo "ok: the backup holds the NTP lines" || { echo "FAIL: backup"; fails=$((fails+1)); }
run 0 playbooks/diff.yml
grep -q '"missing": 0, "extra": 0' remediation/Leaf01.json && echo "ok: plan 0/0, nothing to send" || { echo "FAIL: plan $(cat remediation/Leaf01.json)"; fails=$((fails+1)); }
check "collecting sent nothing that changes the switch" "not any(x.startswith(('configure', 'copy')) for x in c)"

echo "== deploy: add a server, remove one (allowed)"
state "$BASE"; intent '[192.0.2.1, 192.0.2.3]'
run 0 playbooks/apply.yml -e pipeline_confirmed=true -e change_id=e2e1 -e allow_removals=true
check "the new server is running and saved" "'ntp server 192.0.2.3' in s['running'] and s['running'] == s['saved']"
check "the removed server is gone" "'ntp server 192.0.2.2' not in s['running']"
check "armed with a commit timer, then committed, saved, and the save checked" \
  "c.index('configure session iac-e2e1') < c.index('commit timer 00:10:00') < c.index('configure session iac-e2e1 commit') < c.index('copy running-config startup-config') < c.index('show running-config diffs')"
check "no commit left pending" "s['pending'] is None"

echo "== refused: a removal without allow_removals (checked in the plan apply.yml sends)"
state "$BASE"; intent '[192.0.2.1, 192.0.2.3]'
run fail playbooks/apply.yml -e pipeline_confirmed=true -e change_id=e2e2
said "the reason is the removal" 'REFUSED: the plan for Leaf01 removes 1 line'
check "nothing sent" "not any(x.startswith('configure') for x in c) and s['running'] == $BASE"

echo "== a line the switch rejects: the session is thrown away, nothing applied"
state "$BASE"; intent '[192.0.2.1, 192.0.2.2, 192.0.2.250]'
run fail playbooks/apply.yml -e pipeline_confirmed=true -e change_id=e2e3
check "the session was aborted" "'configure session iac-e2e3 abort' in c"
check "the switch is as it was, running and saved" "s['running'] == $BASE and s['saved'] == $BASE and s['pending'] is None and s['sessions'] == {}"

echo "== a change that fails its check: never confirmed, revert rolls it back"
state "$BASE"; intent '[192.0.2.1, 192.0.2.2, 192.0.2.4, 192.0.2.99]'
run fail playbooks/apply.yml -e pipeline_confirmed=true -e change_id=e2e4
said "the convergence gate failed it" 'Not converged'
check "armed but not confirmed or saved" "s['pending'] is not None and 'configure session iac-e2e4 commit' not in c and s['saved'] == $BASE"
check "the part that was applied is running, pending its timer" "'ntp server 192.0.2.4' in s['running']"
run 0 playbooks/revert.yml -e change_id=e2e4
check "revert rolled the pending commit back" "s['running'] == $BASE and s['pending'] is None"

echo "== the save does not take: red, SAVE NOT CONFIRMED"
state "$BASE"; set_state "s['save_fails'] = True"; intent '[192.0.2.1, 192.0.2.2, 192.0.2.5]'
run fail playbooks/apply.yml -e pipeline_confirmed=true -e change_id=e2e5
said "the reason is the save" 'SAVE NOT CONFIRMED on Leaf01'
check "committed and running, the startup config is the old one" "'ntp server 192.0.2.5' in s['running'] and s['pending'] is None and s['saved'] == $BASE"

echo "== the switch presents another host key: refused before any login"
state "$BASE"
ssh-keygen -q -t ecdsa -N '' -f other_key
printf '[127.0.0.1]:%s %s\n' "$port" "$(cut -d' ' -f1-2 other_key.pub)" > inv/known_hosts
run fail playbooks/backup.yml
said "the reason is the host key" 'HOST KEY NOT TRUSTED: Leaf01'
check "no command reached the switch" "c == []"

echo "$fails problem(s)"
exit $((fails > 0))
