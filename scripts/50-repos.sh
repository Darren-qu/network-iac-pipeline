#!/usr/bin/env bash
# Step 6. Organization, repositories, bot, secrets, variables, deploy keys, first push, branch protection.
# Run on the deploy runner VM (it has the vault key, uv and the repo keys):   sudo bash scripts/50-repos.sh
# Asks for: a Gitea admin token (create it for this run, delete it afterwards), a read-only NetBox token for the
# pipeline, the switch account's password (via 70-device-secret.sh). Safe to run again: existing objects stay.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need_root
command -v jq >/dev/null || die "jq missing - run scripts/30-runner.sh deploy on this VM first"
[ -f /var/lib/act-deploy/.ssh/model_ro.pub ] || die "repo keys missing - run scripts/30-runner.sh deploy on this VM first"

say "Gitea admin token"
echo "   Gitea -> your avatar -> Settings -> Applications -> Generate token: scopes write:admin, write:organization,"
echo "   write:repository, write:user. Delete it when this script is done."
read -rsp "   admin token (not echoed): " GT; echo
API=$GITEA_URL/api/v1
# g METHOD PATH [JSON]: Gitea API call; prints the body, fails on HTTP >= 400 except where the caller allows it
g() {
  local out code
  out=$(curl -sS -w '\n%{http_code}' -X "$1" -H "Authorization: token $GT" -H 'Content-Type: application/json' "$API$2" ${3:+-d "$3"})
  code=${out##*$'\n'}; out=${out%$'\n'*}
  if [ "$code" -ge 400 ]; then printf '%s\n' "$out" >&2; return 1; fi
  printf '%s\n' "$out"
}
exists() { curl -s -o /dev/null -w '%{http_code}' -H "Authorization: token $GT" "$API$1" | grep -q '^200$'; }
me=$(g GET /user | jq -r .login) || die "token rejected by $GITEA_URL (403 = the admin has not changed the first password yet: sign in once, docs/install.md step 2)"
ok "signed in as $me"

say "Organization $ORG, team engineers (reviewers), team pipeline-read"
exists "/orgs/$ORG" || g POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"private\"}" >/dev/null
ok "org $ORG"
team_id() { g GET "/orgs/$ORG/teams/search?q=$1" | jq -r --arg n "$1" '.data[] | select(.name==$n) | .id'; }
[ -n "$(team_id engineers)" ] || g POST "/orgs/$ORG/teams" '{"name":"engineers","description":"Write and review the IaC repositories","permission":"write","includes_all_repositories":true,"units":["repo.code","repo.pulls","repo.actions","repo.issues"],"units_map":{"repo.code":"write","repo.pulls":"write","repo.actions":"write","repo.issues":"write"}}' >/dev/null
[ -n "$(team_id pipeline-read)" ] || g POST "/orgs/$ORG/teams" '{"name":"pipeline-read","description":"iac-bot: read the backups for CI plan","permission":"read","includes_all_repositories":false,"units":["repo.code"],"units_map":{"repo.code":"read"}}' >/dev/null
ENG=$(team_id engineers); PRT=$(team_id pipeline-read)
ok "teams engineers=$ENG pipeline-read=$PRT  (add your engineers in the web UI: Organization -> Teams -> engineers)"

say "Repositories"
for r in iac-model iac-deploy iac-backups; do
  init=false; [ "$r" = iac-backups ] && init=true
  exists "/repos/$ORG/$r" || g POST "/orgs/$ORG/repos" "{\"name\":\"$r\",\"private\":true,\"auto_init\":$init,\"default_branch\":\"main\"}" >/dev/null
  ok "$ORG/$r"
done
g PUT "/teams/$PRT/repos/$ORG/iac-backups" >/dev/null

say "Bot account iac-bot (read-only token for CI plan; it never signs in)"
if ! exists /users/iac-bot; then
  BP=$(gen 24)
  g POST /admin/users "{\"username\":\"iac-bot\",\"email\":\"iac-bot@${ALERT_FROM#*@}\",\"password\":\"$BP\",\"must_change_password\":false,\"visibility\":\"private\"}" >/dev/null
  BT=$(curl -fsS -u "iac-bot:$BP" -H 'Content-Type: application/json' -X POST "$API/users/iac-bot/tokens" \
         -d '{"name":"backups-read","scopes":["read:repository"]}' | jq -r .sha1)
  unset BP   # the bot's password is not kept anywhere: nobody signs in as iac-bot
  [ -n "$BT" ] && [ "$BT" != null ] || die "could not create the iac-bot token"
  g PUT "/orgs/$ORG/actions/secrets/BACKUPS_TOKEN" "{\"data\":\"$BT\"}" >/dev/null || g POST "/orgs/$ORG/actions/secrets/BACKUPS_TOKEN" "{\"data\":\"$BT\"}" >/dev/null
  unset BT
  ok "iac-bot created, token stored as org secret BACKUPS_TOKEN"
else
  ok "iac-bot exists - BACKUPS_TOKEN left as it is"
fi
g PUT "/teams/$PRT/members/iac-bot" >/dev/null
ok "iac-bot in pipeline-read"

say "Org secret NETBOX_TOKEN (read-only)"
echo "   NetBox: create a user iac-pipeline with a view permission on the object types in docs/install.md step 3; then a token for it"
echo "   (write disabled). Admin -> Authentication -> Users / API Tokens."
if confirm "   Set or replace NETBOX_TOKEN now?"; then
  read -rsp "   NetBox read-only token (not echoed): " NT; echo
  code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $NT" "$NETBOX_URL/api/dcim/devices/?limit=1")
  [ "$code" = 200 ] || die "NetBox answered $code for that token at $NETBOX_URL"
  g PUT "/orgs/$ORG/actions/secrets/NETBOX_TOKEN" "{\"data\":\"$NT\"}" >/dev/null || g POST "/orgs/$ORG/actions/secrets/NETBOX_TOKEN" "{\"data\":\"$NT\"}" >/dev/null
  unset NT
  ok "NETBOX_TOKEN stored"
fi

say "Org variables (site values the workflows read)"
setvar() {
  if exists "/orgs/$ORG/actions/variables/$1"; then g PUT "/orgs/$ORG/actions/variables/$1" "$(jq -nc --arg v "$2" --arg n "$1" '{name:$n,value:$v}')" >/dev/null
  else g POST "/orgs/$ORG/actions/variables/$1" "$(jq -nc --arg v "$2" '{value:$v}')" >/dev/null; fi
  ok "$1=$2"
}
setvar GIT_SSH_HOST "$GITEA_HOST"
setvar GIT_SSH_PORT "$GITEA_SSH_PORT"
setvar NETBOX_URL "$NETBOX_URL"
setvar ALERT_SMTP "smtp://$SMTP_HOST:$SMTP_PORT"
setvar ALERT_FROM "$ALERT_FROM"
setvar ALERT_TO "$ALERT_TO"

say "Deploy keys (the deploy runner: model read-only, backups read-write)"
addkey() {  # repo key-file read_only
  local k; k=$(cat "$2")
  if g GET "/repos/$ORG/$1/keys" | jq -e --arg k "${k% *}" '.[] | select(.key | startswith($k))' >/dev/null; then ok "$1: key present"
  else g POST "/repos/$ORG/$1/keys" "$(jq -nc --arg k "$k" --arg t "$(basename "$2" .pub) $(hostname -s)" --argjson ro "$3" '{title:$t,key:$k,read_only:$ro}')" >/dev/null; ok "$1: key added (read_only=$3)"; fi
}
addkey iac-model /var/lib/act-deploy/.ssh/model_ro.pub true
addkey iac-backups /var/lib/act-deploy/.ssh/backups_rw.pub false

say "Starter repositories, filled in from config.env"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
has_commits() { [ "$(g GET "/repos/$ORG/$1/commits?sha=main&limit=1" 2>/dev/null | jq 'length' 2>/dev/null || echo 0)" -gt 0 ] 2>/dev/null; }
pushrepo() {  # name: push $W/name to main
  (cd "$W/$1" && git init -q -b main && git add -A && git -c user.name="$me" -c user.email="$ALERT_FROM" commit -q -m "Starter: EOS, NTP only (production kit)" \
     && git -c http.extraHeader="Authorization: token $GT" push -q "$GITEA_URL/$ORG/$1.git" main)
  ok "$ORG/$1 pushed"
}
if has_commits iac-model; then
  ok "$ORG/iac-model has commits already - not pushed (change it by pull request)"
else
  # Not cp -a: the kit may come from a filesystem with loose modes, and ansible ignores a world-writable ansible.cfg.
  cp -r "$KIT/repos/iac-model" "$W/"; chmod -R go-w "$W/iac-model"
  servers=""; for s in $NTP_SERVERS; do servers+="  - $s"$'\n'; done
  [ -n "$servers" ] || die "NTP_SERVERS is empty in config.env"
  python3 - "$W/iac-model" "$servers" "$NTP_SERVER_OPTIONS" "$DEVICE_USER" "$EOS_MGMT_VRF" <<'PY'
import pathlib, sys
root, servers, opts, user, vrf = sys.argv[1:]
subs = {"__NTP_SERVERS_YAML__\n": servers, "__NTP_SERVER_OPTIONS__": opts, "__DEVICE_USER__": user, "__EOS_MGMT_VRF__": vrf}
for rel in ["inventory/group_vars/all/intent.yml", "inventory/group_vars/all/vars.yml", "inventory/group_vars/eos/vars.yml"]:
    p = pathlib.Path(root, rel); t = p.read_text()
    for k, v in subs.items(): t = t.replace(k, v)
    assert not any(k.strip() in t for k in subs), f"placeholder left in {rel}"
    p.write_text(t)
PY
  grep -A3 '^ntp_servers:' "$W/iac-model/inventory/group_vars/all/intent.yml" | sed 's/^/   /'
  if [ -s "$KIT/known_hosts.reviewed" ]; then
    cat "$KIT/known_hosts.reviewed" >> "$W/iac-model/inventory/known_hosts"
    ok "inventory/known_hosts: $(cut -d' ' -f1 "$KIT/known_hosts.reviewed" | sort -u | wc -l) switches from scripts/45-host-keys.sh"
  else
    echo "   WARNING: no known_hosts.reviewed - every switch will be refused until its key is added by pull request"
  fi
  bash "$KIT/scripts/70-device-secret.sh" "$W/iac-model"
  rm -rf "$W/iac-model/.venv"
  pushrepo iac-model
fi
if has_commits iac-deploy; then
  ok "$ORG/iac-deploy has commits already - not pushed (change it by pull request)"
else
  cp -r "$KIT/repos/iac-deploy" "$W/"; chmod -R go-w "$W/iac-deploy"
  pushrepo iac-deploy
fi

say "Branch protection on main"
protect() {  # repo json
  if g GET "/repos/$ORG/$1/branch_protections/main" >/dev/null 2>&1; then g PATCH "/repos/$ORG/$1/branch_protections/main" "$2" >/dev/null
  else g POST "/repos/$ORG/$1/branch_protections" "$(jq -c '. + {rule_name:"main"}' <<< "$2")" >/dev/null; fi
  ok "$1"
}
review='"enable_push":false,"required_approvals":1,"enable_approvals_whitelist":true,"approvals_whitelist_teams":["engineers"],"dismiss_stale_approvals":true,"block_on_rejected_reviews":true,"block_on_outdated_branch":true'
protect iac-model "{$review,\"enable_status_check\":true,\"status_check_contexts\":[\"ci / checks (push)\",\"ci / plan (push)\"]}"
protect iac-deploy "{$review,\"enable_status_check\":true,\"status_check_contexts\":[\"ci / workflows (push)\"]}"
# Backups: written only by the pipeline's deploy key (not by people), and history is never rewritten.
protect iac-backups '{"enable_push":true,"enable_push_whitelist":true,"push_whitelist_usernames":[],"push_whitelist_deploy_keys":true,"enable_force_push":false}'

unset GT
say "Done"
echo "   1. Delete the admin token you created for this run (Settings -> Applications)."
echo "   2. Add your engineers to team engineers. The first CI plan stays red until drift has collected once:"
echo "      docs/install.md step 7 runs drift by hand, then re-runs CI."
