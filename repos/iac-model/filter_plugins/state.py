"""Operational access-port checks. Parses read-only show output; never talks to a device."""
import json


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


def _eos(raw, port, vlan):
    problems, info = [], {}
    status = _load(raw["status"], "status")["interfaceStatuses"][port]
    link = status["linkStatus"]
    info["link"] = link
    if link == "errdisabled":
        problems.append(port + " is err-disabled")
    if status.get("vlanInformation", {}).get("vlanId") != vlan:
        problems.append("%s is not in VLAN %s" % (port, vlan))
    info["macs"] = [
        e["macAddress"] for e in _load(raw["mac"], "mac")["unicastTable"]["tableEntries"] if e["vlanId"] == vlan
    ]
    if link != "connected":
        info["stp"] = "not checked (link %s)" % link
        return problems, info
    instances = _load(raw["stp"], "stp")["spanningTreeInstances"]
    if not instances:
        return problems + ["no spanning-tree state for " + port], info
    stp = next(iter(instances.values()))
    if not (stp["isEdgePort"] and stp["edgePortType"] == "portfast"):
        problems.append(port + " is not operating as an edge (portfast) port")
    if stp["detail"]["features"]["bpduGuard"]["value"] != "enabled":
        problems.append("BPDU guard is not enabled on " + port)
    return problems, info


def _nxos(raw, port, vlan):
    problems, info = [], {}
    rows = _rows(_load(raw["status"], "status"), "TABLE_interface", "ROW_interface")
    if len(rows) != 1:
        raise ValueError("expected one interface row, got %d" % len(rows))
    state = rows[0]["state"]
    info["link"] = state
    if "err" in state:
        problems.append("%s is %s" % (port, state))
    if str(rows[0].get("vlan")) != str(vlan):
        problems.append("%s is not in VLAN %s" % (port, vlan))
    macs = []
    if str(raw["mac"]).strip():
        macs = [
            r["disp_mac_addr"]
            for r in _rows(json.loads(raw["mac"]), "TABLE_mac_address", "ROW_mac_address")
            if str(r["disp_vlan"]) == str(vlan)
        ]
    info["macs"] = macs
    if state != "connected":
        info["stp"] = "not checked (link %s)" % state
        return problems, info
    stp_rows = _rows(_load(raw["stp"], "stp"), "TABLE_port", "ROW_port")
    if not stp_rows:
        return problems + ["no spanning-tree state for " + port], info
    stp = stp_rows[0]
    if stp["oper_portfast"] != "true":
        problems.append(port + " is not operating as an edge port")
    if stp["oper_bpduguard"] != "true":
        problems.append("BPDU guard is not armed on " + port)
    return problems, info


def _cumulus(raw, port, vlan):
    problems, info = [], {}
    link = _load(raw["link"], "link")
    info["link"] = link.get("oper-status")
    if link.get("protodown") != "disabled":
        problems.append("%s is protodown (%s)" % (port, link.get("protodown")))
    stp = _load(raw["stp"], "stp")
    if stp.get("admin-edge") != "on":
        problems.append(port + " is not an admin-edge port")
    if stp.get("bpdu-guard") != "on":
        problems.append("BPDU guard is not on for " + port)
    table = _load(raw["mac"], "mac")
    info["macs"] = [
        e["mac"]
        for e in table.values()
        if e.get("interface") == port and e.get("vlan") == vlan and "entry-type" not in e
    ]
    return problems, info


def check_port(platform, raw, port, vlan):
    """Return {'port', 'problems', 'info'}. Unreadable or missing output is a problem, never a pass."""
    check = {"eos": _eos, "nxos": _nxos, "cumulus": _cumulus}[platform]
    try:
        problems, info = check(raw, port, vlan)
    except (KeyError, ValueError, TypeError, IndexError) as error:
        problems, info = ["could not read %s output for %s: %r" % (platform, port, error)], {}
    return {"port": port, "problems": problems, "info": info}


class FilterModule:
    def filters(self):
        return {"check_port": check_port}
