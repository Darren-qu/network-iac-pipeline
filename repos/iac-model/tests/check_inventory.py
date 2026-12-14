#!/usr/bin/env python3
"""Fail on inventory keys nothing reads, on credentials outside secrets/, and on a bad access-port model."""
import ipaddress
import json
import re
import subprocess
import sys
from pathlib import Path

import yaml

ANSIBLE_KEYS = {
    "ansible_host", "ansible_user", "ansible_connection",
    "ansible_network_os", "ansible_network_cli_ssh_type", "ansible_become",
    "ansible_become_method", "ansible_python_interpreter", "ansible_ssh_common_args",
}
MODEL_KEYS = {
    "platform", "mgmt_vrf", "owned_regex", "owned_contexts", "singleton_regex",
    "negate_regex", "negate_with", "remediation_footer",
    "ntp_servers", "ntp_server_options", "vlans", "access_ports", "fabric", "block_regex",
}
PLATFORMS = {"eos"}
VRF_NAME = re.compile(r"[A-Za-z0-9_.-]{1,32}")
PORT_NAME = {"eos": r"Ethernet\d+(/\d+)*"}
# Fabric (Part 5) and BPDU-loop test ports are not part of the access-port deployment.
RESERVED = {"eos": set()}
# Words only: no ';', no newline, nothing that could carry a second command.
TEXT = re.compile(r"[A-Za-z0-9][A-Za-z0-9 ._-]{0,62}")

inv = Path("inventory")
errors = []


def check_keys(where, data):
    for key in data:
        if key == "ansible_password" or key.startswith("vault_"):
            errors.append(f"{where}: '{key}' is a credential - it belongs in secrets/<platform>.yml")
        elif key not in ANSIBLE_KEYS | MODEL_KEYS:
            errors.append(f"{where}: unknown key '{key}'")


for f in sorted(inv.glob("group_vars/*/*.yml")):
    if f.name == "vault.yml":
        errors.append(f"{f}: no vault files in group_vars - every playbook would need the key")
        continue
    data = yaml.safe_load(f.read_text()) or {}
    check_keys(str(f), data)
    group = f.parent.name
    if "mgmt_vrf" in data and not VRF_NAME.fullmatch(str(data["mgmt_vrf"])):
        errors.append(f"{f}: mgmt_vrf '{data['mgmt_vrf']}' is not a valid VRF name")

for p in sorted(PLATFORMS):
    s = Path("secrets") / f"{p}.yml"
    if not s.exists():
        errors.append(f"{s}: missing - devices of platform {p} could not log in")
    elif not s.read_text().startswith("$ANSIBLE_VAULT"):
        errors.append(f"{s}: not encrypted")

# Devices come from NetBox. An empty answer is an error, never "nothing to check".
# The NetBox plugin prints its own errors (e.g. "Permission denied: ...") on stdout before the JSON.
out = subprocess.run(["ansible-inventory", "-i", str(inv / "netbox.yml"), "--list"], capture_output=True, text=True)
start = out.stdout.find("{")
try:
    nb = json.loads(out.stdout[start:]) if out.returncode == 0 and start >= 0 else {}
except json.JSONDecodeError:
    nb = {}
hostvars = nb.get("_meta", {}).get("hostvars", {})
if not hostvars:
    reason = out.stdout[:start].strip() if start > 0 else ""
    errors.append(f"netbox.yml: NetBox returned no devices (NETBOX_TOKEN missing or wrong, or NetBox unreachable) {reason}".strip())
group_of = {}
for group in PLATFORMS:
    for host in nb.get(group, {}).get("hosts", []):
        group_of[host] = group
for host, hv in sorted(hostvars.items()):
    if host not in group_of:
        errors.append(f"NetBox device {host}: platform {hv.get('platforms')} is not one of {sorted(PLATFORMS)}")
    if not hv.get("ansible_host"):
        errors.append(f"NetBox device {host}: no primary IPv4")

# Host keys: every device has a reviewed key in inventory/known_hosts, and no key is left for a device that is gone.
# (host_key_checking is on and auto-add is off: a device without an entry cannot be reached at all.)
pinned = {}
for line in (inv / "known_hosts").read_text().splitlines():
    if line.strip() and not line.startswith("#"):
        host, keytype = line.split()[:2]
        if host.startswith("|1|"):
            errors.append("inventory/known_hosts: hashed entry - write the plain address so it can be reviewed")
        pinned.setdefault(host, set()).add(keytype)
def plain(value):
    """ansible-inventory --list wraps NetBox strings as {"__ansible_unsafe": "..."}."""
    return value.get("__ansible_unsafe", value) if isinstance(value, dict) else value


addresses = {str(plain(hv["ansible_host"])): host for host, hv in hostvars.items() if hv.get("ansible_host")}
for address, host in sorted(addresses.items()):
    if address not in pinned:
        errors.append(f"NetBox device {host} ({address}): no host key in inventory/known_hosts - add it after checking it on the console")
for address in sorted(set(pinned) - set(addresses)):
    errors.append(f"inventory/known_hosts: {address} is not a managed device in NetBox - remove its key")

# VLANs: 2..4094, simple names
intent = yaml.safe_load((inv / "group_vars/all/intent.yml").read_text()) or {}
vlans = intent.get("vlans") or {}
for vid, name in vlans.items():
    if isinstance(vid, bool) or not isinstance(vid, int) or not 2 <= vid <= 4094:
        errors.append(f"intent.yml: VLAN id '{vid}' must be an integer from 2 to 4094")
    if not isinstance(name, str) or not TEXT.fullmatch(name):
        errors.append(f"intent.yml: VLAN {vid} name {name!r} must be simple words")

# Access ports, per host
for f in sorted(inv.glob("host_vars/*/*.yml")):
    host = f.parent.name
    data = yaml.safe_load(f.read_text()) or {}
    check_keys(str(f), data)
    if host not in group_of:
        errors.append(f"{f}: '{host}' is not a device in NetBox")
        continue
    group = group_of[host]
    for port, setting in (data.get("access_ports") or {}).items():
        where = f"{f} {port}"
        setting = setting or {}
        if not re.fullmatch(PORT_NAME[group], str(port)):
            errors.append(f"{where}: not a valid {group} port name")
        elif port in RESERVED[group]:
            errors.append(f"{where}: fabric or BPDU-test port, not part of the access-port deployment")
        for key in set(setting) - {"vlan", "description"}:
            errors.append(f"{where}: unknown setting '{key}'")
        if setting.get("vlan") not in vlans:
            errors.append(f"{where}: VLAN {setting.get('vlan')!r} is not in vlans")
        description = setting.get("description")
        if not isinstance(description, str) or not TEXT.fullmatch(description):
            errors.append(f"{where}: description {description!r} must be simple words (no ';' or newline)")

# Fabric, per host
seen_asn, seen_loopback = {}, {}
for f in sorted(inv.glob("host_vars/*/fabric.yml")):
    host = f.parent.name
    fabric = (yaml.safe_load(f.read_text()) or {}).get("fabric") or {}
    group = group_of.get(host)
    where = f"{f}"
    if group is None:
        continue  # already reported above
    asn = fabric.get("asn")
    if isinstance(asn, bool) or not isinstance(asn, int) or not 64512 <= asn <= 65534:
        errors.append(f"{where}: asn {asn!r} must be an integer in the private range 64512-65534")
    elif asn in seen_asn:
        errors.append(f"{where}: asn {asn} is already used by {seen_asn[asn]}")
    else:
        seen_asn[asn] = host
    for key in ("router_id", "loopback"):
        try:
            value = str(fabric.get(key, ""))
            ipaddress.ip_interface(value)
        except ValueError:
            errors.append(f"{where}: {key} {fabric.get(key)!r} is not an IP address")
    loopback = str(fabric.get("loopback", ""))
    if loopback in seen_loopback:
        errors.append(f"{where}: loopback {loopback} is already used by {seen_loopback[loopback]}")
    seen_loopback[loopback] = host
    svi = fabric.get("svi") or {}
    if svi.get("vlan") not in vlans:
        errors.append(f"{where}: svi vlan {svi.get('vlan')!r} is not in vlans")
    try:
        ipaddress.ip_interface(str(svi.get("address", "")))
    except ValueError:
        errors.append(f"{where}: svi address {svi.get('address')!r} is not an IP address")
    if "ip_forward" in fabric and not isinstance(fabric["ip_forward"], bool):
        errors.append(f"{where}: ip_forward must be true or false")
    ports = fabric.get("ports") or {}
    if not ports:
        errors.append(f"{where}: a fabric needs at least one port")
    for port, remote in ports.items():
        if not re.fullmatch(PORT_NAME[group], str(port)):
            errors.append(f"{where} {port}: not a valid {group} port name")
        if isinstance(remote, bool) or not isinstance(remote, int) or not 64512 <= remote <= 65534:
            errors.append(f"{where} {port}: remote asn {remote!r} must be an integer in the private range")
    access = (yaml.safe_load((f.parent / "ports.yml").read_text()) or {}).get("access_ports") if (f.parent / "ports.yml").exists() else {}
    for port in set(ports) & set(access or {}):
        errors.append(f"{where} {port}: a port cannot be both a fabric port and an access port")

for e in errors:
    print("FAIL", e)
print(f"{len(errors)} problem(s)")
sys.exit(1 if errors else 0)
