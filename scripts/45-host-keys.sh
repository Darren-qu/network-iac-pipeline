#!/usr/bin/env bash
# Step 5b. SSH host keys of the managed switches, for inventory/known_hosts in the model.
# Run on the deploy runner VM (it is the host that logs in):   bash scripts/45-host-keys.sh
# Every login is refused unless the switch presents a key in inventory/known_hosts (tasks/host_key_check.yml).
# This script only COLLECTS keys over the network; trusting them is your check against the console:
#   on each switch:  show management ssh hostkey ed25519 public   (compare with the key printed below;
#   the exact command can differ by EOS release: 'show management ssh hostkey ?' lists it)
# Output: known_hosts.reviewed in the kit folder. scripts/50-repos.sh puts it into the first push; later devices
# go into inventory/known_hosts by pull request (add the lines this script prints).
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
command -v jq >/dev/null || die "jq missing - run scripts/30-runner.sh deploy on this VM first"

read -rsp "NetBox read-only token (not echoed): " NB; echo
list=$(curl -fsS -H "Authorization: Bearer $NB" -H 'Accept: application/json' \
  "$NETBOX_URL/api/dcim/devices/?tag=iac-managed&status=active&limit=1000" |
  jq -r '.results[] | [.name, (.platform.slug // "-"), ((.primary_ip4.address // "") | sub("/.*"; ""))] | @tsv')
unset NB
[ -n "$list" ] || die "NetBox has no active device tagged iac-managed"

out=$KIT/known_hosts.reviewed
new=$(mktemp); trap 'rm -f "$new"' EXIT
# The list comes in on fd 3: stdin stays with the person answering "Matches the console?".
while IFS=$'\t' read -r -u 3 name plat ip; do
  if [ "$plat" != eos ] || [ -z "$ip" ]; then echo "SKIP $name: platform=$plat ip=${ip:-none} (needs platform eos and a primary IPv4)"; continue; fi
  if [ -f "$out" ] && grep -q "^$ip " "$out"; then ok "$name ($ip) reviewed already"; continue; fi
  keys=$(ssh-keyscan -T 10 -t ed25519,ecdsa,rsa "$ip" 2>/dev/null | sort) || true
  if [ -z "$keys" ]; then echo "NO ANSWER $name ($ip): SSH port 22 not reachable from this VM"; continue; fi
  say "$name ($ip)"
  ssh-keygen -lf - <<< "$keys" | sed 's/^/   /'
  cut -d' ' -f2- <<< "$keys" | sed 's/^/   key: /'
  if confirm "   Matches the console of $name?"; then printf '%s\n' "$keys" >> "$new"; else echo "   not added"; fi
done 3<<< "$list"

if [ -s "$new" ]; then
  cat "$new" >> "$out"
  say "Added to $out"
  cat "$new"
else
  say "Nothing new added"
fi
