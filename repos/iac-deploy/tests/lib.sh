# Shared setup for the workflow tests: a fake model, a local backups repo, a uv stub, and assertions.
# Real ansible runs against fake devices: ansible_connection=local for a reachable one,
# 127.0.0.1 port 1 for an unreachable one. Nothing here can reach a real device.
# shellcheck shell=bash
set -eu
TESTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORKFLOWS=$TESTS/../.gitea/workflows
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PY=$(command -v python3)
export PATH="$T/bin:$PATH" ANSIBLE_NOCOLOR=1 ANSIBLE_PYTHON_INTERPRETER=$PY ANSIBLE_HOST_KEY_CHECKING=False
export UVLOG=$T/uv.log TEST_VAULT=$T/vault_pass TEST_ALERT_SMTP=file://$T/mail.eml
MAIL=$T/mail.eml
# Site variables (vars.*) as the tests see them; production sets them in Gitea.
export TEST_VAR_ALERT_FROM=iac-pipeline@lab.invalid TEST_VAR_ALERT_TO=netops@lab.invalid
mkdir -p "$T/bin" "$T/fakemodel/playbooks" "$T/fakemodel/remediation" "$T/fakemodel/logs"
echo dummy > "$TEST_VAULT"
: > "$UVLOG"

# uv stub: logs every call; "uv run [--locked] [--no-group g] [--group g] cmd..." runs cmd
cat > "$T/bin/uv" <<'EOF'
#!/bin/bash
echo "uv $*" >> "$UVLOG"
[ "$1" = run ] || exit 0; shift
while [[ ${1:-} == --* ]]; do case $1 in --locked) shift ;; *) shift 2 ;; esac; done
exec "$@"
EOF
chmod +x "$T/bin/uv"

# Fake model. A device's running config is the file $DEVICES/<host>, one line: "config of <host> <rev>".
# run() sets every device to CONFIG_REV first. backup copies the device file; apply writes it (push) and
# the backup (its re-collect). diff: drift = the word DRIFTED, or (rollback) backup != rollback target.
# FAIL_HOSTS fails collection on those hosts, BADKEY_HOSTS fails it as an untrusted host key would,
# FAIL_APPLY fails their push.
M=$T/fakemodel
export DEVICES=$T/devices
mkdir -p "$DEVICES"
printf '[defaults]\ninventory = inv.ini\nhost_key_checking = False\n' > "$M/ansible.cfg"
cat > "$M/playbooks/backup.yml" <<'EOF'
- hosts: eos,nxos,cumulus,ios
  gather_facts: false
  tasks:
    - ansible.builtin.fail:
        msg: "HOST KEY NOT TRUSTED: {{ inventory_hostname }} (fake) presented a key that is not in inventory/known_hosts. Nothing was sent."
      when: inventory_hostname in lookup('env', 'BADKEY_HOSTS').split()
    - ansible.builtin.command: "{{ 'false' if inventory_hostname in lookup('env', 'FAIL_HOSTS').split() else 'true' }}"
      changed_when: false
    - ansible.builtin.copy:
        content: "{{ lookup('file', lookup('env', 'DEVICES') ~ '/' ~ inventory_hostname) }}\n"
        dest: "{{ lookup('env', 'IAC_BACKUP_DIR') }}/{{ inventory_hostname }}"
      delegate_to: localhost
EOF
cat > "$M/playbooks/diff.yml" <<'EOF'
- hosts: eos,nxos,cumulus,ios
  gather_facts: false
  vars:
    bdir: "{{ lookup('env', 'IAC_BACKUP_DIR') }}"
  tasks:
    - ansible.builtin.set_fact:
        cur: "{{ lookup('file', bdir ~ '/' ~ inventory_hostname) }}"
    - ansible.builtin.set_fact:
        m: "{{ (1 if cur != lookup('file', rollback_dir ~ '/' ~ inventory_hostname) else 0) if rollback_dir is defined else (1 if 'DRIFTED' in cur else 0) }}"
    - ansible.builtin.copy:
        content: "{{ {'missing': m | int, 'extra': 0} | to_json }}\n"
        dest: "{{ playbook_dir }}/../remediation/{{ inventory_hostname }}.json"
      delegate_to: localhost
    - ansible.builtin.copy:
        content: "{{ 'ntp server 192.0.2.1\n' if m | int else '' }}"
        dest: "{{ playbook_dir }}/../remediation/{{ inventory_hostname }}.cfg"
      delegate_to: localhost
EOF
cat > "$M/playbooks/apply.yml" <<'EOF'
- hosts: eos,nxos,cumulus,ios
  gather_facts: false
  tasks:
    - ansible.builtin.command: "{{ 'false' if inventory_hostname in lookup('env', 'FAIL_APPLY').split() else 'true' }}"
      changed_when: false
    - ansible.builtin.copy:
        content: "{{ lookup('file', rollback_dir ~ '/' ~ inventory_hostname) ~ '\n' if rollback_dir is defined else 'config of ' ~ inventory_hostname ~ ' ' ~ lookup('env', 'APPLY_REV') ~ '\n' }}"
        dest: "{{ item }}/{{ inventory_hostname }}"
      delegate_to: localhost
      loop: ["{{ lookup('env', 'DEVICES') }}", "{{ lookup('env', 'IAC_BACKUP_DIR') }}"]
      when: rollback_dir is defined or lookup('env', 'APPLY_REV') != ''
EOF
cat > "$M/playbooks/revert.yml" <<'EOF'
- hosts: eos,nxos,cumulus,ios
  gather_facts: false
  tasks:
    - ansible.builtin.assert:
        that: change_id is defined
EOF
cat > "$M/playbooks/verify_state.yml" <<'EOF'
- hosts: eos,nxos,cumulus
  gather_facts: false
  tasks:
    - ansible.builtin.command: "true"
      changed_when: false
EOF
git -C "$M" init -q && git -C "$M" add -A && git -C "$M" -c user.name=t -c user.email=t@t commit -qm model

# Backups origin, seeded with a first collection of the four devices
O=$T/backups.git
git init -q --bare -b main "$O"
git clone -q "$O" "$T/seed" 2>/dev/null
for h in Arista01 NXOS Cumulus01 SW01; do echo "config of $h r0" > "$T/seed/$h"; done
git -C "$T/seed" add -A && git -C "$T/seed" -c user.name=t -c user.email=t@t commit -qm seed
git -C "$T/seed" push -q origin HEAD:main

down() {  # $@ = devices that are unreachable from now on (none = all reachable)
  local g grp h
  for g in "eos Arista01" "nxos NXOS" "cumulus Cumulus01" "ios SW01"; do
    read -r grp h <<< "$g"
    echo "[$grp]"
    if [[ " $* " == *" $h "* ]]; then echo "$h ansible_host=127.0.0.1 ansible_port=1 ansible_user=nobody"
    else echo "$h ansible_connection=local"; fi
  done > "$M/inv.ini"
}
down

OUT=$T/out.log TITLE=
run() {  # $1 = workflow file, $2 = title, rest = workflow inputs. Output in $OUT.
  local wf=$1 W=$T/ws h; TITLE=$2; shift 2
  for h in Arista01 NXOS Cumulus01 SW01; do echo "config of $h ${CONFIG_REV:-r0}" > "$DEVICES/$h"; done
  rm -rf "$W" && mkdir -p "$W"
  cp -r "$M" "$W/model" && rm -f "$W/model/remediation/"*
  git clone -q "$O" "$W/backups"
  git -C "$W/backups" config user.name iac-pipeline && git -C "$W/backups" config user.email p@lab.invalid
  : > "$UVLOG"; rm -f "$MAIL"
  "$PY" "$TESTS/run_wf.py" "$WORKFLOWS/$wf" "$W" "$@" > "$OUT" 2>&1 || true
  echo "--- uv calls:" >> "$OUT"; cat "$UVLOG" >> "$OUT"
}

backdate() {  # $1 = device, $2 = minutes: pretend its STATUS line changed that long ago
  git -C "$T/seed" pull -q origin main
  sed -i "s/^$1 \(\S*\) since .*/$1 \1 since $(date -u -d "-$2 min" +%FT%TZ)/" "$T/seed/STATUS"
  git -C "$T/seed" -c user.name=t -c user.email=t@t commit -qam "test: backdate $1 by $2 min"
  git -C "$T/seed" push -q origin HEAD:main
}

# Assertions. Each failure prints the scenario and what was expected; the suite exits non-zero at the end.
PASS=0 FAILS=0 SHOWN=
ok() {  # $1 = description, rest = command that must succeed
  local what=$1; shift
  if "$@"; then PASS=$((PASS + 1)); return; fi
  FAILS=$((FAILS + 1)); echo "FAIL [$TITLE] $what"
  if [ "$SHOWN" != "$TITLE" ]; then SHOWN=$TITLE; echo "--- workflow output (last 40 lines):"; tail -40 "$OUT"; echo "---"; fi
}
seen() { grep -qE -- "$1" "$OUT"; }
unseen() { ! grep -qE -- "$1" "$OUT"; }
green() { seen '^JOB SUCCEEDED$'; }
red() { seen '^JOB FAILED$'; }
calls() { grep -cF -- "$1" "$UVLOG" || true; }  # how often a uv call containing $1 was made
called() { [ "$(calls "$1")" -gt 0 ]; }
not_called() { [ "$(calls "$1")" -eq 0 ]; }
status_is() { git -C "$O" show main:STATUS 2>/dev/null | grep -q "^$1 $2 since "; }
backup_is() { [ "$(git -C "$O" show "main:$1")" = "$2" ]; }
last_commit() { git -C "$O" log -1 --format=%s main | grep -qE -- "$1"; }
commits() { git -C "$O" rev-list --count main; }
converged() { git -C "$O" show main:CONVERGED 2>/dev/null | sed -n 's/^model //p'; }
no_mail() { [ ! -s "$MAIL" ]; }
mail_subject() { grep -qE -- "^Subject: \[iac\] $1" "$MAIL" 2>/dev/null; }  # $1 = e.g. "drift RED: UNREACHABLE"
mail_has() { grep -qE -- "$1" "$MAIL" 2>/dev/null; }

finish() {  # $1 = suite name
  echo "$1: $PASS passed, $FAILS failed"
  [ "$FAILS" -eq 0 ]
}
