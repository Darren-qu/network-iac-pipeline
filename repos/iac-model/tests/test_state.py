import copy
import importlib.util
import json
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "state", Path(__file__).parent.parent / "filter_plugins" / "state.py"
)
state = importlib.util.module_from_spec(spec)
spec.loader.exec_module(state)

# Trimmed from real captures of the pipeline-configured ports, 2026-10-15.
EOS_STATUS = {"interfaceStatuses": {"Ethernet3": {
    "linkStatus": "connected", "description": "host-a",
    "vlanInformation": {"interfaceForwardingModel": "bridged", "vlanId": 10, "interfaceMode": "bridged"},
    "lineProtocolStatus": "up"}}}
EOS_STP = {"interface": "Ethernet3", "spanningTreeInstances": {"MST0": {
    "role": "designated", "state": "forwarding", "isEdgePort": True, "edgePortType": "portfast",
    "detail": {"features": {"bpduGuard": {"default": False, "value": "enabled"},
                            "bpduFilter": {"default": False, "value": "disabled"}}}}}}
EOS_MAC = {"unicastTable": {"tableEntries": [
    {"vlanId": 10, "macAddress": "00:50:79:66:68:07", "entryType": "dynamic", "interface": "Ethernet3"}]},
    "multicastTable": {"tableEntries": []}}

NXOS_STATUS = {"TABLE_interface": {"ROW_interface": {
    "interface": "Ethernet1/3", "name": "host-n", "state": "connected", "vlan": "10"}}}
NXOS_STP = {"TABLE_port": {"ROW_port": {
    "if_index": "Ethernet1/3", "state": "forwarding", "port_fast": "enable", "bpdu_guard": "enable",
    "oper_portfast": "true", "oper_bpduguard": "true"}}}
NXOS_MAC = {"TABLE_mac_address": {"ROW_mac_address": {
    "disp_mac_addr": "0050.7966.6808", "disp_type": "dynamic", "disp_vlan": "10", "disp_port": "Eth1/3"}}}

CUMULUS_LINK = {"admin-status": "up", "oper-status": "up", "protodown": "disabled", "state": {"up": {}}}
CUMULUS_STP = {"admin-edge": "on", "auto-edge": "on", "bpdu-filter": "off", "bpdu-guard": "on", "state": "forwarding"}
CUMULUS_MAC = {
    "1": {"age": 164, "interface": "swp3", "mac": "00:50:79:66:68:09", "vlan": 10},
    "2": {"entry-type": "permanent", "interface": "swp3", "mac": "50:01:00:02:00:03"},
    "5": {"entry-type": "permanent", "interface": "br_default", "mac": "50:01:00:02:00:09", "vlan": 1},
}


def raw(**parts):
    return {key: json.dumps(value) if not isinstance(value, str) else value for key, value in parts.items()}


def eos(status=EOS_STATUS, stp=EOS_STP, mac=EOS_MAC):
    return state.check_port("eos", raw(status=status, stp=stp, mac=mac), "Ethernet3", 10)


def nxos(status=NXOS_STATUS, stp=NXOS_STP, mac=NXOS_MAC):
    return state.check_port("nxos", raw(status=status, stp=stp, mac=mac), "Ethernet1/3", 10)


def cumulus(link=CUMULUS_LINK, stp=CUMULUS_STP, mac=CUMULUS_MAC):
    return state.check_port("cumulus", raw(link=link, stp=stp, mac=mac), "swp3", 10)


def changed(base, *path, value):
    data = copy.deepcopy(base)
    node = data
    for key in path[:-1]:
        node = node[key]
    node[path[-1]] = value
    return data


class Eos(unittest.TestCase):
    def test_the_real_capture_is_clean(self):
        result = eos()
        self.assertEqual(result["problems"], [])
        self.assertEqual(result["info"], {"link": "connected", "macs": ["00:50:79:66:68:07"]})

    def test_bpdu_guard_off_is_a_problem(self):
        stp = changed(EOS_STP, "spanningTreeInstances", "MST0", "detail", "features", "bpduGuard", "value", value="disabled")
        self.assertIn("BPDU guard is not enabled on Ethernet3", eos(stp=stp)["problems"])

    def test_auto_edge_is_not_portfast(self):
        stp = changed(EOS_STP, "spanningTreeInstances", "MST0", "edgePortType", value="auto")
        self.assertTrue(eos(stp=stp)["problems"])

    def test_errdisabled_is_a_problem(self):
        status = changed(EOS_STATUS, "interfaceStatuses", "Ethernet3", "linkStatus", value="errdisabled")
        self.assertIn("Ethernet3 is err-disabled", eos(status=status)["problems"])

    def test_wrong_vlan_is_a_problem(self):
        status = changed(EOS_STATUS, "interfaceStatuses", "Ethernet3", "vlanInformation", "vlanId", value=20)
        self.assertIn("Ethernet3 is not in VLAN 10", eos(status=status)["problems"])

    def test_link_down_skips_stp_and_is_not_a_failure(self):
        status = changed(EOS_STATUS, "interfaceStatuses", "Ethernet3", "linkStatus", value="notconnect")
        result = eos(status=status, stp="")
        self.assertEqual(result["problems"], [])
        self.assertEqual(result["info"]["stp"], "not checked (link notconnect)")

    def test_no_host_mac_is_reported_not_failed(self):
        result = eos(mac={"unicastTable": {"tableEntries": []}})
        self.assertEqual((result["problems"], result["info"]["macs"]), ([], []))


class Nxos(unittest.TestCase):
    def test_the_real_capture_is_clean(self):
        result = nxos()
        self.assertEqual(result["problems"], [])
        self.assertEqual(result["info"], {"link": "connected", "macs": ["0050.7966.6808"]})

    def test_portfast_not_operational_is_a_problem(self):
        stp = changed(NXOS_STP, "TABLE_port", "ROW_port", "oper_portfast", value="false")
        self.assertIn("Ethernet1/3 is not operating as an edge port", nxos(stp=stp)["problems"])

    def test_bpduguard_not_armed_is_a_problem(self):
        stp = changed(NXOS_STP, "TABLE_port", "ROW_port", "oper_bpduguard", value="false")
        self.assertIn("BPDU guard is not armed on Ethernet1/3", nxos(stp=stp)["problems"])

    def test_errdisabled_is_a_problem(self):
        status = changed(NXOS_STATUS, "TABLE_interface", "ROW_interface", "state", value="err-disabled")
        self.assertTrue([p for p in nxos(status=status, stp="")["problems"] if "err-disabled" in p])

    def test_empty_mac_output_means_no_host_seen(self):
        self.assertEqual(nxos(mac="")["info"]["macs"], [])


class Cumulus(unittest.TestCase):
    def test_the_real_capture_is_clean(self):
        result = cumulus()
        self.assertEqual(result["problems"], [])
        self.assertEqual(result["info"], {"link": "up", "macs": ["00:50:79:66:68:09"]})

    def test_protodown_is_a_problem(self):
        link = changed(CUMULUS_LINK, "protodown", value="enabled")
        self.assertTrue(cumulus(link=link)["problems"])

    def test_bpdu_guard_off_is_a_problem(self):
        stp = changed(CUMULUS_STP, "bpdu-guard", value="off")
        self.assertIn("BPDU guard is not on for swp3", cumulus(stp=stp)["problems"])

    def test_a_port_that_is_not_in_the_bridge_is_a_problem_not_a_pass(self):
        self.assertTrue(cumulus(stp="")["problems"])


class Unreadable(unittest.TestCase):
    def test_garbage_is_a_problem_never_a_pass(self):
        result = state.check_port("eos", {"status": "not json", "stp": "", "mac": ""}, "Ethernet3", 10)
        self.assertEqual(len(result["problems"]), 1)
        self.assertIn("could not read eos output", result["problems"][0])


if __name__ == "__main__":
    unittest.main()
