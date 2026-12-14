#!/usr/bin/env bash
# deploy.yml rollback_to: back to a device's config before its last deploy, or to a given backup.
source "$(dirname "$0")/lib.sh"

down; run deploy.yml "rollback_to that is not previous or a commit id" limit=SW01 allow_removals=false "rollback_to=HEAD~1"
ok "job red" red
ok "refused at the input check" seen '^REFUSED: rollback_to must be empty, previous, or an iac-backups commit id$'
ok "no device touched" not_called 'ansible-playbook'

down; CONFIG_REV="r1 DRIFTED" APPLY_REV=r1-applied run deploy.yml "deploy SW01" limit=SW01 allow_removals=false
ok "job green" green
ok "SW01 changed" backup_is SW01 "config of SW01 r1-applied"
ok "recorded as post-deploy" last_commit '^post-deploy [0-9a-f]+ \(SW01, gate: success\)$'

down; CONFIG_REV=r1-applied run deploy.yml "roll SW01 back to previous" limit=SW01 allow_removals=false rollback_to=previous
ok "job green" green
ok "target named" seen '^SW01: back to the config in backups [0-9a-f]+ .*\(pre-deploy '
ok "rollback pushed under legacy-ssh" called '--group legacy-ssh ansible-playbook playbooks/apply.yml --limit SW01,&ios -e pipeline_confirmed=true -e change_id=4242 -e rollback_dir='
ok "SW01 back to its config before the deploy" backup_is SW01 "config of SW01 r1 DRIFTED"
ok "recorded as rollback" last_commit '^rollback \(SW01 to previous, gate: success\)$'
ok "rollback never stamps CONVERGED" test -z "$(converged)"
ok "green rollback: no mail" no_mail

down; CONFIG_REV="r1 DRIFTED" run deploy.yml "roll back again" limit=SW01 allow_removals=false rollback_to=previous
ok "job green" green
ok "already there" seen '^already converged - nothing to send$'
ok "nothing pushed" not_called 'apply.yml'

down; CONFIG_REV=r0 run deploy.yml "roll back a device no deploy has changed" limit=Arista01 allow_removals=false rollback_to=previous
ok "job red" red
ok "refused" seen '^ROLLBACK REFUSED: no deploy has changed Arista01 yet'
ok "mail subject: rollback refused" mail_subject 'deploy RED: ROLLBACK REFUSED: no deploy has changed Arista01'
ok "nothing pushed" not_called 'apply.yml'

seed=$(git -C "$O" log --format=%h --reverse main | head -1)
down; CONFIG_REV="r1 DRIFTED" run deploy.yml "roll SW01 back to a given commit" limit=SW01 allow_removals=false "rollback_to=$seed"
ok "job green" green
ok "SW01 is the seed config again" backup_is SW01 "config of SW01 r0"
ok "recorded with the commit" last_commit "^rollback \\(SW01 to $seed, gate: success\\)$"

down; CONFIG_REV=r0 run deploy.yml "roll back to a commit that does not exist" limit=SW01 allow_removals=false rollback_to=0123456
ok "job red" red
ok "refused" seen '^ROLLBACK REFUSED: iac-backups has no config of SW01 at 0123456$'

sed -i 's/rollback_dir/no_such_var/g' "$M/playbooks/diff.yml"
git -C "$M" -c user.name=t -c user.email=t@t commit -qam "model without rollback support"
down; CONFIG_REV=r0 run deploy.yml "model without rollback support" limit=SW01 allow_removals=false rollback_to=previous
ok "job red" red
ok "refused instead of deploying the model" seen '^ROLLBACK REFUSED: iac-model main has no rollback support in diff.yml$'
ok "nothing pushed" not_called 'apply.yml'

finish rollback
