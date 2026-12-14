#!/usr/bin/env bash
# Step 3b. The NetBox objects the pipeline relies on: tag iac-managed, manufacturer Arista, platform eos.
# Run anywhere that reaches NetBox:   bash scripts/21-netbox-objects.sh
# Needs a NetBox API token with write rights for this one run (create it in NetBox, delete it afterwards).
# Devices are entered by you (UI or CSV import): see docs/install.md step 3.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
command -v jq >/dev/null || die "jq is needed (apt install jq)"

read -rsp "NetBox API token with write rights (not echoed): " NB; echo
api() { curl -fsS -H "Authorization: Bearer $NB" -H 'Content-Type: application/json' -H 'Accept: application/json' "$NETBOX_URL/api/$1" "${@:2}"; }

# ensure ENDPOINT SLUG JSON: create the object unless one with that slug exists
ensure() {
  if [ "$(api "$1/?slug=$2" | jq '.count')" -gt 0 ]; then ok "$1 $2 exists"
  else api "$1/" -X POST -d "$3" >/dev/null && ok "$1 $2 created"; fi
}

say "Objects"
ensure extras/tags iac-managed '{"name":"iac-managed","slug":"iac-managed","color":"2196f3","description":"Managed by the IaC pipeline. Remove to take a device out."}'
ensure dcim/manufacturers arista '{"name":"Arista","slug":"arista"}'
mid=$(api "dcim/manufacturers/?slug=arista" | jq '.results[0].id')
ensure dcim/platforms eos "{\"name\":\"Arista EOS\",\"slug\":\"eos\",\"manufacturer\":$mid}"

say "Managed devices today (tag iac-managed, status active)"
api "dcim/devices/?tag=iac-managed&status=active&limit=1000" | jq -r '.results[] | "   \(.name)  platform=\(.platform.slug // "NONE")  role=\(.role.slug // "-")  ip=\(.primary_ip4.address // "NONE")"'
echo "   (each needs platform eos and a primary IPv4, or the pipeline cannot reach it)"
unset NB
