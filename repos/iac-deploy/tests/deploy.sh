#!/usr/bin/env bash
# deploy.yml: input checks, targeted limits, the IOS legacy-ssh runs, refusing stale snapshots.
source "$(dirname "$0")/lib.sh"
LEGACY='--no-group modern --group legacy-ssh'

down; run deploy.yml "limit with a shell character" "limit=Arista01;reboot" allow_removals=false
ok "job red" red
ok "refused at the input check" seen "^REFUSED: limit 'Arista01;reboot'"
ok "no device touched" not_called 'ansible-playbook'
ok "mail subject: the refused input" mail_subject "deploy RED: REFUSED: limit 'Arista01;reboot'"

down; run deploy.yml "limit with a space" "limit=Arista01 SW01" allow_removals=false
ok "refused" seen '^REFUSED: limit'

down; CONFIG_REV="r1 DRIFTED" run deploy.yml "all, every device needs lines" limit=all allow_removals=false
ok "job green" green
ok "plan counts all four" seen '^plan: missing=4 extra=0$'
ok "non-IOS apply" called 'ansible-playbook playbooks/apply.yml --limit all,!ios'
ok "IOS apply under legacy-ssh" called "$LEGACY ansible-playbook playbooks/apply.yml --limit all,&ios"
ok "IOS never under the modern group" not_called 'run --locked ansible-playbook playbooks/apply.yml --limit all,&ios'
ok "green deploy: no mail" no_mail

down; CONFIG_REV="r2 DRIFTED" run deploy.yml "SW01 only" limit=SW01 allow_removals=false
ok "job green" green
ok "plan counts SW01" seen '^plan: missing=1 extra=0$'
ok "collect SW01 under legacy-ssh" called "$LEGACY ansible-playbook playbooks/backup.yml --limit SW01,&ios"
ok "apply SW01 under legacy-ssh" called "$LEGACY ansible-playbook playbooks/apply.yml --limit SW01,&ios"
ok "no non-IOS collect or push" not_called 'yml --limit SW01,!ios'

down; CONFIG_REV="r3 DRIFTED" run deploy.yml "Arista01 only" limit=Arista01 allow_removals=false
ok "job green" green
ok "apply Arista01" called 'ansible-playbook playbooks/apply.yml --limit Arista01,!ios'
ok "no legacy-ssh run" not_called 'legacy-ssh'

down; CONFIG_REV="r4 DRIFTED" run deploy.yml "list and colon forms" limit=eos:ios allow_removals=false
ok "job green" green
ok "eos run" called 'ansible-playbook playbooks/apply.yml --limit eos,ios,!ios'
ok "ios run under legacy-ssh" called "$LEGACY ansible-playbook playbooks/apply.yml --limit eos,ios,&ios"

down; CONFIG_REV="r5 DRIFTED" run deploy.yml "comma list" limit=Arista01,SW01 allow_removals=false
ok "job green" green
ok "SW01 collected (not lost to the comma)" unseen 'not collected'
ok "Arista01 run" called 'apply.yml --limit Arista01,SW01,!ios'
ok "SW01 run under legacy-ssh" called "$LEGACY ansible-playbook playbooks/apply.yml --limit Arista01,SW01,&ios"

down Cumulus01; CONFIG_REV="r6 DRIFTED" run deploy.yml "all with Cumulus01 down" limit=all allow_removals=false
ok "job red" red
ok "UNREACHABLE named" seen '^UNREACHABLE: Cumulus01$'
ok "refused" seen '^DEPLOY REFUSED: nothing was sent'
ok "nothing applied" not_called 'apply.yml'
ok "what was collected is committed" last_commit '^pre-deploy [0-9a-f]+ \(all; not collected: Cumulus01\)$'
ok "mail subject: deploy refused" mail_subject 'deploy RED: DEPLOY REFUSED: nothing was sent'
ok "mail body names the device" mail_has '^UNREACHABLE: Cumulus01$'

down Cumulus01; CONFIG_REV="r7 DRIFTED" run deploy.yml "Arista01 while Cumulus01 is down" limit=Arista01 allow_removals=false
ok "job green" green

down SW01; CONFIG_REV="r8 DRIFTED" run deploy.yml "SW01 down" limit=SW01 allow_removals=false
ok "job red" red
ok "refused" seen '^DEPLOY REFUSED'

down; CONFIG_REV=r9 run deploy.yml "nothing to send" limit=all allow_removals=false
ok "job green" green
ok "already converged" seen '^already converged - nothing to send$'
ok "no apply" not_called 'apply.yml'
ok "CONVERGED stamped for a full no-op deploy" test -n "$(converged)"

down; CONFIG_REV="r10 DRIFTED" APPLY_REV=r10-applied FAIL_APPLY=SW01 run deploy.yml "SW01 push fails" limit=all allow_removals=false
ok "job red" red
ok "apply failure noticed" seen '^apply did not succeed - reverting this run.s armed change now'
ok "re-collect includes SW01 under legacy-ssh (pre + post)" test "$(calls "$LEGACY ansible-playbook playbooks/backup.yml --limit all,&ios")" = 2
ok "recorded as a failed gate" last_commit '^post-deploy [0-9a-f]+ \(all, gate: failure\)$'
ok "mail subject: the failed apply" mail_subject 'deploy RED: apply did not succeed'
ok "apply got this run's change id" called 'apply.yml --limit all,!ios -e pipeline_confirmed=true -e change_id=4242'
ok "revert now, non-IOS, same change id" called 'ansible-playbook playbooks/revert.yml --limit all,!ios -e change_id=4242'
ok "revert now, IOS under legacy-ssh" called '--group legacy-ssh ansible-playbook playbooks/revert.yml --limit all,&ios -e change_id=4242'
ok "revert now comes before the re-collect" test "$(grep -n 'revert.yml' "$UVLOG" | head -1 | cut -d: -f1)" -lt "$(grep -n 'backup.yml' "$UVLOG" | tail -1 | cut -d: -f1)"

finish deploy
