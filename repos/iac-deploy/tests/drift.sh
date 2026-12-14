#!/usr/bin/env bash
# drift.yml: per-device collection, STATUS in the backups, alerting on patterns, no stale comparisons,
# and the alert mail (red runs only, subject = the most important problem).
source "$(dirname "$0")/lib.sh"

down; CONFIG_REV=r1 run drift.yml "all reachable: STATUS created"
ok "job green" green
ok "GREEN on all devices" seen '^GREEN: owned lines match model [0-9a-f]{7} on all devices$'
ok "every device new->ok in the commit" seen 'status: Arista01 new->ok; NXOS new->ok; Cumulus01 new->ok; SW01 new->ok'
for h in Arista01 NXOS Cumulus01 SW01; do ok "STATUS $h ok" status_is "$h" ok; done
ok "CONVERGED written" test -n "$(converged)"
ok "green run: no alert mail" no_mail
n=$(commits)

down; CONFIG_REV=r1 run drift.yml "nothing changed: no commit"
ok "job green" green
ok "says nothing changed" seen 'no collected device changed since the last collection'
ok "no new commit" test "$(commits)" = "$n"

down Cumulus01; CONFIG_REV=r2 run drift.yml "Cumulus01 first miss: reported, not an alert"
ok "job green" green
ok "not alerting yet" seen '^not alerting yet: Cumulus01 unreachable for 0 min'
ok "green only on collected devices" seen '^GREEN ON COLLECTED DEVICES ONLY'
ok "Cumulus01 not compared" seen 'NOT COMPARED \(not collected, old snapshot\): Cumulus01'
ok "port state check left Cumulus01 out" called 'verify_state.yml --limit all:!Cumulus01'
ok "STATUS Cumulus01 unreachable" status_is Cumulus01 unreachable
ok "others committed, Cumulus01 named" last_commit 'changed on Arista01 NXOS SW01 \(not collected: Cumulus01\) status: Cumulus01 ok->unreachable'
ok "Cumulus01 keeps its old backup" backup_is Cumulus01 "config of Cumulus01 r1"
ok "a blip sends no mail" no_mail
c=$(converged)

backdate Cumulus01 65
down Cumulus01; CONFIG_REV=r2 run drift.yml "Cumulus01 down for 65 min: red"
ok "job red" red
ok "UNREACHABLE with its age" seen '^UNREACHABLE: Cumulus01 for 6[5-9] min$'
ok "never called DRIFT" unseen '^DRIFT:'
ok "CONVERGED not moved" test "$(converged)" = "$c"
ok "alert mail: subject names the device and its age" mail_subject 'drift RED: UNREACHABLE: Cumulus01 for 6[5-9] min'
ok "mail goes to the on-call address" mail_has '^To: netops@lab.invalid$'
ok "mail links the run" mail_has '^Run: .*/actions/runs/4242$'

down; CONFIG_REV=r2 run drift.yml "Cumulus01 back"
ok "job green" green
ok "STATUS back to ok" status_is Cumulus01 ok
ok "recovery in the commit" seen 'Cumulus01 unreachable->ok'
ok "recovery sends no mail" no_mail

down Cumulus01; CONFIG_REV="r3 DRIFTED" FAIL_HOSTS=NXOS run drift.yml "NXOS task fails, Cumulus01 blip, drift"
ok "job red" red
ok "DRIFT reported" seen '^DRIFT: devices differ'
ok "COLLECTION FAILED: NXOS, at once" seen '^COLLECTION FAILED: NXOS \(a task failed'
ok "Cumulus01 blip not an alert" seen '^not alerting yet: Cumulus01'
ok "no outage for 1 unreachable" unseen 'COLLECTION OUTAGE'
ok "mail subject: DRIFT comes first" mail_subject 'drift RED: DRIFT: devices differ'
ok "mail body also has the failed collection" mail_has '^COLLECTION FAILED: NXOS \(a task'

down Arista01 NXOS Cumulus01; CONFIG_REV=r4 run drift.yml "3 of 4 unreachable: outage"
ok "job red" red
ok "COLLECTION OUTAGE 3/4" seen '^COLLECTION OUTAGE: 3/4 devices not collected'
ok "nothing classified" seen '^NOT CLASSIFIED: no device in the drift check was collected'
ok "no GREEN" unseen '^GREEN'
ok "mail subject: the outage" mail_subject 'drift RED: COLLECTION OUTAGE: 3/4'

down SW01; CONFIG_REV=r5 run drift.yml "SW01 blip"
ok "job green" green
ok "not alerting yet: SW01" seen '^not alerting yet: SW01 unreachable'
ok "a blip sends no mail" no_mail

down; CONFIG_REV=r5 BADKEY_HOSTS=SW01 run drift.yml "SW01 presents an untrusted host key"
ok "job red at once" red
ok "COLLECTION FAILED: SW01" seen '^COLLECTION FAILED: SW01 \(a task failed'
ok "the reason is in the report" seen '^HOST KEY NOT TRUSTED: SW01'
ok "mail subject leads with the host key" mail_subject 'drift RED: HOST KEY NOT TRUSTED: SW01'

echo 'this: is: not: yaml: [' > "$M/playbooks/backup.yml"
git -C "$M" -c user.name=t -c user.email=t@t commit -qam "broken backup playbook"
down; CONFIG_REV=r6 run drift.yml "backup playbook broken: nothing reads as green"
ok "job red" red
for h in Arista01 NXOS Cumulus01 SW01; do ok "COLLECTION FAILED: $h" seen "^COLLECTION FAILED: $h \\(a task failed"; done
ok "no GREEN" unseen '^GREEN'
ok "mail even when nothing could be collected" mail_subject 'drift RED: COLLECTION FAILED: '

finish drift
