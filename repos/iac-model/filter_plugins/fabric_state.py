"""Operational checks for the BGP unnumbered fabric. Parses read-only show output; never talks to a device."""
import ipaddress
import json
import re

LOSS = re.compile(r"(\d+(?:\.\d+)?)% packet loss")


def _load(text, what):
    if not str(text).strip():
        raise ValueError("no output for " + what)
    return json.loads(text)


def _rows(table, *keys):
    """NX-OS JSON: one row is a dict, several rows are a list, none leaves the key out."""
    node = table
    for key in keys:
        if not isinstance(node, dict) or key not in node:
            return []
        node = node[key]
    return node if isinstance(node, list) else [node]


def _long(name):
    return re.sub(r"^Et(\d)", r"Ethernet\1", name)


def fabric_expectations(peers):
    """What one switch should see, from the fabric models of all the other switches."""
    prefixes, targets = [], []
    for peer in peers:
        loopback = ipaddress.ip_interface(peer["loopback"])
        network = ipaddress.ip_interface(peer["svi"]["address"]).network
        prefixes += [str(loopback.network), str(network)]
        targets.append(str(loopback.ip))
    return {"prefixes": prefixes, "targets": targets}


def fabric_commands(platform, loopback, prefixes, targets):
    """The read-only commands for one device, as a list of {'key', 'command'}."""
    if platform == "eos":
        commands = [("bgp", "show bgp summary | json")]
        commands += [("route:" + p, "show ip route %s | json" % p) for p in prefixes]
        commands += [("ping:" + t, "ping %s source Loopback0" % t) for t in targets]
    elif platform == "nxos":
        commands = [("bgp", "show bgp ipv4 unicast summary | json")]
        commands += [("route:" + p, "show ip route %s | json" % p) for p in prefixes]
        commands += [("ping:" + t, "ping %s source %s" % (t, loopback)) for t in targets]
    else:
        commands = [
            ("bgp", "nv show vrf default router bgp neighbor -o json"),
            ("rib", "nv show vrf default router rib ipv4 route -o json"),
        ]
        # No ping from Cumulus: the shell runs in the mgmt VRF, and pinging from the default VRF needs root.
        # The other two switches ping its loopback, which exercises its forwarding in both directions.
    return [{"key": key, "command": command} for key, command in commands]


def _sessions(platform, raw, ports):
    problems = []
    if platform == "eos":
        peers = _load(raw["bgp"], "bgp summary")["vrfs"]["default"]["peers"]
        by_port = {_long(key.partition("%")[2]): value for key, value in peers.items()}
        for port in ports:
            peer = by_port.get(port)
            if peer is None:
                problems.append("no BGP neighbour on " + port)
            elif peer["peerState"] != "Established":
                problems.append("%s: BGP session is %s" % (port, peer["peerState"]))
            elif peer["ipv4Unicast"]["afiSafiState"] != "negotiated":
                problems.append("%s: IPv4 unicast was not negotiated" % port)
    elif platform == "nxos":
        keys = ("TABLE_vrf", "ROW_vrf", "TABLE_af", "ROW_af", "TABLE_saf", "ROW_saf", "TABLE_neighbor", "ROW_neighbor")
        rows = _rows(_load(raw["bgp"], "bgp summary"), *keys)
        by_port = {row["interface-parent"]: row for row in rows}
        for port in ports:
            row = by_port.get(port)
            if row is None:
                problems.append("no BGP neighbour on " + port)
            elif row["state"] != "Established":
                problems.append("%s: BGP session is %s" % (port, row["state"]))
    else:
        peers = _load(raw["bgp"], "bgp neighbours")
        for port in ports:
            peer = peers.get(port)
            if peer is None:
                problems.append("no BGP neighbour on " + port)
            elif peer["state"] != "established":
                problems.append("%s: BGP session is %s" % (port, peer["state"]))
            elif peer["capabilities"]["extended-nexthop"] != "on":
                problems.append("%s: extended next hop (RFC 8950) is not on" % port)
    return problems


def _link_local(hops):
    return bool(hops) and all(str(hop).startswith("fe80:") for hop in hops)


def _routes(platform, raw, prefixes):
    problems = []
    rib = _load(raw["rib"], "rib") if platform == "cumulus" else None
    for prefix in prefixes:
        if platform == "eos":
            routes = _load(raw["route:" + prefix], "route " + prefix)["vrfs"]["default"]["routes"]
            route = routes.get(prefix)
            hops = [via.get("nexthopAddr", "") for via in route.get("vias", [])] if route else None
        elif platform == "nxos":
            try:
                table = _load(raw["route:" + prefix], "route " + prefix)
            except ValueError:
                table = {}
            rows = [
                row
                for row in _rows(table, "TABLE_vrf", "ROW_vrf", "TABLE_addrf", "ROW_addrf", "TABLE_prefix", "ROW_prefix")
                if row.get("ipprefix") == prefix
            ]
            hops = [p.get("ipv6nexthop", "") for p in _rows(rows[0], "TABLE_path", "ROW_path")] if rows else None
        else:
            entries = rib.get(prefix, {}).get("protocol", {}).get("bgp", {}).get("entry-index", {})
            installed = [e for e in entries.values() if "installed" in e.get("flags", {}) and "selected" in e.get("flags", {})]
            if not installed:
                problems.append("no installed BGP route to " + prefix)
            continue
        if hops is None:
            problems.append("no route to " + prefix)
        elif not _link_local(hops):
            problems.append("route to %s does not use an IPv6 link-local next hop (%s)" % (prefix, ", ".join(map(str, hops)) or "none"))
    return problems


def _pings(raw, targets):
    problems = []
    for target in targets:
        match = LOSS.search(str(raw["ping:" + target]))
        if not match:
            problems.append("no ping result for " + target)
        elif float(match.group(1)) > 0:
            problems.append("ping to %s lost %s%% of its packets" % (target, match.group(1)))
    return problems


def check_fabric(platform, raw, ports, prefixes, targets):
    """Return {'problems', 'info'}. Unreadable or missing output is a problem, never a pass."""
    if platform == "cumulus":
        targets = []
    try:
        problems = _sessions(platform, raw, ports) + _routes(platform, raw, prefixes) + _pings(raw, targets)
    except (KeyError, ValueError, TypeError, IndexError, AttributeError) as error:
        problems = ["could not read %s fabric output: %r" % (platform, error)]
    info = {"sessions": len(ports), "routes": len(prefixes), "pings": len(targets)}
    return {"problems": problems, "info": info}


class FilterModule:
    def filters(self):
        return {
            "fabric_expectations": fabric_expectations,
            "fabric_commands": fabric_commands,
            "check_fabric": check_fabric,
        }
