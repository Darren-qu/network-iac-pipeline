import copy
import importlib.util
import json
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "fabric_state", Path(__file__).parent.parent / "filter_plugins" / "fabric_state.py"
)
fs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fs)

# Trimmed from real captures of the working fabric, 2026-10-16.
EOS_BGP = {"vrfs": {"default": {"vrf": "default", "peers": {
    "fe80::5201:ff:fe02:1%Et2": {"peerState": "Established", "peerAsn": "65013",
                                 "ipv4Unicast": {"afiSafiState": "negotiated"},
                                 "ipv6Unicast": {"afiSafiState": "advertised"}},
    "fe80::5206:ff:fe00:1b08%Et1": {"peerState": "Established", "peerAsn": "65012",
                                    "ipv4Unicast": {"afiSafiState": "negotiated"},
                                    "ipv6Unicast": {"afiSafiState": "negotiated"}}}}}}
EOS_ROUTE = {"vrfs": {"default": {"routes": {"10.255.0.13/32": {
    "routeType": "eBGP", "vias": [{"nexthopAddr": "fe80::5201:ff:fe02:1", "interface": "Ethernet2"}]}}}}}

NXOS_BGP = {"TABLE_vrf": {"ROW_vrf": {"TABLE_af": {"ROW_af": {"TABLE_saf": {"ROW_saf": {"TABLE_neighbor": {"ROW_neighbor": [
    {"neighborid": "fe80::5201:ff:fe02:2", "neighboras": "65013", "state": "Established", "interface-parent": "Ethernet1/2"},
    {"neighborid": "fe80::5201:ff:feca:7a8d", "neighboras": "65011", "state": "Established", "interface-parent": "Ethernet1/1"}]}}}}}}}}
NXOS_ROUTE = {"TABLE_vrf": {"ROW_vrf": {"TABLE_addrf": {"ROW_addrf": {"TABLE_prefix": {"ROW_prefix": {
    "ipprefix": "10.255.0.13/32", "TABLE_path": {"ROW_path": {
        "ipv6nexthop": "fe80::5201:ff:fe02:2", "ifname": "Eth1/2", "clientname": "bgp-65012", "type": "external"}}}}}}}}}

CUMULUS_BGP = {
    "swp1": {"state": "established", "remote-as": 65011, "capabilities": {"extended-nexthop": "on"}},
    "swp2": {"state": "established", "remote-as": 65012, "capabilities": {"extended-nexthop": "on"}},
}
BGP_ENTRY = {"1": {"distance": 20, "flags": {"fib-selected": {}, "installed": {}, "selected": {}}}}
CUMULUS_RIB = {
    "10.255.0.11/32": {"protocol": {"bgp": {"entry-index": BGP_ENTRY}}},
    "10.10.13.0/24": {"protocol": {"connected": {"entry-index": BGP_ENTRY}}},
}

PING_EOS = "5 packets transmitted, 5 received, 0% packet loss, time 21ms"
PING_NXOS = "5 packets transmitted, 5 packets received, 0.00% packet loss"


def dumps(value):
    return value if isinstance(value, str) else json.dumps(value)


def changed(base, *path, value):
    data = copy.deepcopy(base)
    node = data
    for key in path[:-1]:
        node = node[key]
    node[path[-1]] = value
    return data


def eos(bgp=EOS_BGP, route=EOS_ROUTE, ping=PING_EOS):
    raw = {"bgp": dumps(bgp), "route:10.255.0.13/32": dumps(route), "ping:10.255.0.13": ping}
    return fs.check_fabric("eos", raw, ["Ethernet1", "Ethernet2"], ["10.255.0.13/32"], ["10.255.0.13"])


def nxos(bgp=NXOS_BGP, route=NXOS_ROUTE, ping=PING_NXOS):
    raw = {"bgp": dumps(bgp), "route:10.255.0.13/32": dumps(route), "ping:10.255.0.13": ping}
    return fs.check_fabric("nxos", raw, ["Ethernet1/1", "Ethernet1/2"], ["10.255.0.13/32"], ["10.255.0.13"])


def cumulus(bgp=CUMULUS_BGP, rib=CUMULUS_RIB):
    raw = {"bgp": dumps(bgp), "rib": dumps(rib)}
    return fs.check_fabric("cumulus", raw, ["swp1", "swp2"], ["10.255.0.11/32"], ["10.255.0.11"])


class Eos(unittest.TestCase):
    def test_the_real_capture_is_clean(self):
        self.assertEqual(eos()["problems"], [])

    def test_a_session_that_is_not_established_is_a_problem(self):
        bgp = changed(EOS_BGP, "vrfs", "default", "peers", "fe80::5201:ff:fe02:1%Et2", "peerState", value="Active")
        self.assertIn("Ethernet2: BGP session is Active", eos(bgp=bgp)["problems"])

    def test_a_missing_neighbour_is_a_problem(self):
        bgp = copy.deepcopy(EOS_BGP)
        del bgp["vrfs"]["default"]["peers"]["fe80::5206:ff:fe00:1b08%Et1"]
        self.assertIn("no BGP neighbour on Ethernet1", eos(bgp=bgp)["problems"])

    def test_an_ipv4_next_hop_is_not_the_rfc_8950_design(self):
        route = changed(EOS_ROUTE, "vrfs", "default", "routes", "10.255.0.13/32", "vias", value=[{"nexthopAddr": "10.0.0.2"}])
        self.assertTrue([p for p in eos(route=route)["problems"] if "link-local" in p])

    def test_a_missing_route_is_a_problem(self):
        route = {"vrfs": {"default": {"routes": {}}}}
        self.assertIn("no route to 10.255.0.13/32", eos(route=route)["problems"])

    def test_the_route_is_there_and_the_ping_is_not(self):
        out = eos(ping="5 packets transmitted, 0 received, 100% packet loss, time 4ms")
        self.assertEqual(out["problems"], ["ping to 10.255.0.13 lost 100% of its packets"])


class Nxos(unittest.TestCase):
    def test_the_real_capture_is_clean(self):
        self.assertEqual(nxos()["problems"], [])

    def test_a_session_that_is_not_established_is_a_problem(self):
        bgp = copy.deepcopy(NXOS_BGP)
        rows = bgp["TABLE_vrf"]["ROW_vrf"]["TABLE_af"]["ROW_af"]["TABLE_saf"]["ROW_saf"]["TABLE_neighbor"]["ROW_neighbor"]
        rows[0]["state"] = "Idle"
        self.assertIn("Ethernet1/2: BGP session is Idle", nxos(bgp=bgp)["problems"])

    def test_a_route_with_an_ipv4_next_hop_is_a_problem(self):
        route = copy.deepcopy(NXOS_ROUTE)
        path = route["TABLE_vrf"]["ROW_vrf"]["TABLE_addrf"]["ROW_addrf"]["TABLE_prefix"]["ROW_prefix"]["TABLE_path"]["ROW_path"]
        del path["ipv6nexthop"]
        path["ipnexthop"] = "10.0.0.2"
        self.assertTrue([p for p in nxos(route=route)["problems"] if "link-local" in p])

    def test_output_that_is_not_json_means_no_route(self):
        self.assertIn("no route to 10.255.0.13/32", nxos(route="% Route not found")["problems"])

    def test_the_route_is_there_and_the_ping_is_not(self):
        out = nxos(ping="5 packets transmitted, 0 packets received, 100.00% packet loss")
        self.assertEqual(out["problems"], ["ping to 10.255.0.13 lost 100.00% of its packets"])


class Cumulus(unittest.TestCase):
    def test_the_real_capture_is_clean(self):
        self.assertEqual(cumulus()["problems"], [])

    def test_extended_next_hop_off_is_a_problem(self):
        bgp = changed(CUMULUS_BGP, "swp1", "capabilities", "extended-nexthop", value="off")
        self.assertTrue([p for p in cumulus(bgp=bgp)["problems"] if "RFC 8950" in p])

    def test_a_connected_route_does_not_count_as_a_learned_one(self):
        rib = {"10.255.0.11/32": {"protocol": {"connected": {"entry-index": BGP_ENTRY}}}}
        self.assertIn("no installed BGP route to 10.255.0.11/32", cumulus(rib=rib)["problems"])

    def test_cumulus_is_not_asked_to_ping(self):
        raw = {"bgp": dumps(CUMULUS_BGP), "rib": dumps(CUMULUS_RIB)}
        out = fs.check_fabric("cumulus", raw, ["swp1", "swp2"], ["10.255.0.11/32"], ["10.255.0.11"])
        self.assertEqual(out["problems"], [])


class Everything(unittest.TestCase):
    def test_unreadable_output_is_a_problem_never_a_pass(self):
        raw = {"bgp": "not json", "ping:10.255.0.13": ""}
        out = fs.check_fabric("eos", raw, ["Ethernet1"], [], ["10.255.0.13"])
        self.assertEqual(len(out["problems"]), 1)
        self.assertIn("could not read eos fabric output", out["problems"][0])

    def test_expectations_come_from_the_other_switches(self):
        peers = [{"loopback": "10.255.0.12/32", "svi": {"address": "10.10.12.1/24"}},
                 {"loopback": "10.255.0.13/32", "svi": {"address": "10.10.13.1/24"}}]
        self.assertEqual(
            fs.fabric_expectations(peers),
            {"prefixes": ["10.255.0.12/32", "10.10.12.0/24", "10.255.0.13/32", "10.10.13.0/24"],
             "targets": ["10.255.0.12", "10.255.0.13"]},
        )

    def test_the_commands_are_read_only_and_per_platform(self):
        eos_cmds = fs.fabric_commands("eos", "10.255.0.11", ["10.255.0.12/32"], ["10.255.0.12"])
        self.assertEqual([c["key"] for c in eos_cmds], ["bgp", "route:10.255.0.12/32", "ping:10.255.0.12"])
        self.assertEqual(eos_cmds[2]["command"], "ping 10.255.0.12 source Loopback0")
        nx = fs.fabric_commands("nxos", "10.255.0.12", [], ["10.255.0.11"])
        self.assertEqual(nx[-1]["command"], "ping 10.255.0.11 source 10.255.0.12")
        cu = fs.fabric_commands("cumulus", "10.255.0.13", [], ["10.255.0.11"])
        self.assertEqual([c["key"] for c in cu], ["bgp", "rib"])
        for command in (c["command"] for c in eos_cmds + nx + cu):
            self.assertFalse(command.startswith(("configure", "nv set", "nv unset", "no ")))


if __name__ == "__main__":
    unittest.main()
