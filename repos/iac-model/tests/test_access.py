import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "access", Path(__file__).parent.parent / "filter_plugins" / "access.py"
)
access = importlib.util.module_from_spec(spec)
spec.loader.exec_module(access)

EOS_OWNED = r"^(ntp server |logging (vrf \S+ )?host )"
SINGLETON = r"^(description|switchport access vlan|name) "
CUMULUS_OWNED = (
    r"^nv set (service (ntp|syslog) \S+ server \S+|bridge domain br_default vlan (10)|"
    r"interface (swp3) (description |type |bridge domain br_default (access |stp (admin-edge|bpdu-guard) )).*)$"
)
CUMULUS_SINGLETON = r"^nv set interface \S+ (description|type|bridge domain \S+ (access|stp \S+)) "
CONTEXTS = ["vlan 10", "interface Ethernet3"]

EOS = """\
ntp server 192.0.2.10
!
vlan 10
   name USERS
!
interface Ethernet3
   description host-a
   switchport access vlan 10
   spanning-tree portfast
   spanning-tree bpduguard enable
!
interface Ethernet4
   shutdown
!
"""

NXOS = """\
ntp server 192.0.2.10 use-vrf management

vlan 1,10
vlan 10
  name USERS

interface Ethernet1/3
  description host-n
  switchport access vlan 10

interface Ethernet1/4
  shutdown
"""

CUMULUS = """\
nv set bridge domain br_default vlan 10
nv set interface eth0 ip address 192.0.2.13/24
nv set interface swp3 description host-c
nv set interface swp3 link state down
nv set interface swp4 description other
nv set service ntp mgmt server 192.0.2.10
"""


class OwnedLines(unittest.TestCase):
    def test_eos_children_carry_their_parent(self):
        self.assertEqual(
            access.owned_lines(EOS, EOS_OWNED, CONTEXTS),
            [
                "ntp server 192.0.2.10",
                "vlan 10 :: name USERS",
                "interface Ethernet3 :: description host-a",
                "interface Ethernet3 :: switchport access vlan 10",
                "interface Ethernet3 :: spanning-tree portfast",
                "interface Ethernet3 :: spanning-tree bpduguard enable",
            ],
        )

    def test_children_of_an_unlisted_interface_are_ignored(self):
        lines = access.owned_lines(EOS, EOS_OWNED, CONTEXTS)
        self.assertFalse([line for line in lines if "shutdown" in line])

    def test_nxos_vlan_list_line_is_not_a_block_and_blank_line_ends_one(self):
        lines = access.owned_lines(
            NXOS, r"^(ntp server |logging server )", ["vlan 10", "interface Ethernet1/3"]
        )
        self.assertEqual(
            lines,
            [
                "ntp server 192.0.2.10 use-vrf management",
                "vlan 10 :: name USERS",
                "interface Ethernet1/3 :: description host-n",
                "interface Ethernet1/3 :: switchport access vlan 10",
            ],
        )

    def test_cumulus_flat_lines_only_the_named_attributes(self):
        self.assertEqual(
            access.owned_lines(CUMULUS, CUMULUS_OWNED, []),
            [
                "nv set bridge domain br_default vlan 10",
                "nv set interface swp3 description host-c",
                "nv set service ntp mgmt server 192.0.2.10",
            ],
        )

    def test_empty_text_owns_nothing(self):
        self.assertEqual(access.owned_lines("", EOS_OWNED, CONTEXTS), [])


class BuildRemediation(unittest.TestCase):
    def build(self, missing, extra):
        return access.build_remediation(missing, extra, "^", "no ", SINGLETON)

    def test_vlan_is_created_before_the_port_uses_it(self):
        self.assertEqual(
            self.build(["interface Ethernet3 :: description host-a", "vlan 10 :: name USERS"], []),
            ["vlan 10", "name USERS", "exit", "interface Ethernet3", "description host-a", "exit"],
        )

    def test_flat_lines_need_no_block(self):
        self.assertEqual(self.build(["ntp server 1.1.1.1"], []), ["ntp server 1.1.1.1"])

    def test_a_new_value_replaces_the_old_one_without_a_no(self):
        self.assertEqual(
            self.build(
                ["interface Ethernet3 :: description host-a"],
                ["interface Ethernet3 :: description wrong"],
            ),
            ["interface Ethernet3", "description host-a", "exit"],
        )

    def test_an_extra_line_is_negated_inside_its_block(self):
        self.assertEqual(
            self.build([], ["interface Ethernet3 :: shutdown"]),
            ["interface Ethernet3", "no shutdown", "exit"],
        )

    def test_two_different_spanning_tree_settings_are_not_confused(self):
        self.assertEqual(
            self.build(
                ["interface Ethernet3 :: spanning-tree portfast"],
                ["interface Ethernet3 :: spanning-tree bpduguard enable"],
            ),
            [
                "interface Ethernet3",
                "spanning-tree portfast",
                "exit",
                "interface Ethernet3",
                "no spanning-tree bpduguard enable",
                "exit",
            ],
        )

    def test_nothing_to_do_is_an_empty_list(self):
        self.assertEqual(self.build([], []), [])

    def test_cumulus_removal_uses_unset(self):
        self.assertEqual(
            access.build_remediation(
                [], ["nv set service ntp mgmt server 1.1.1.1"], "^nv set ", "nv unset ", CUMULUS_SINGLETON
            ),
            ["nv unset service ntp mgmt server 1.1.1.1"],
        )

    def test_cumulus_new_description_replaces_the_old_one(self):
        self.assertEqual(
            access.build_remediation(
                ["nv set interface swp3 description host-c"],
                ["nv set interface swp3 description old"],
                "^nv set ",
                "nv unset ",
                CUMULUS_SINGLETON,
            ),
            ["nv set interface swp3 description host-c"],
        )


if __name__ == "__main__":
    unittest.main()


EOS_BGP = """\
interface Ethernet1
   no switchport
   ipv6 enable
!
router bgp 65011
   router-id 10.255.0.11
   neighbor FABRIC peer group
   neighbor interface Et1 peer-group FABRIC remote-as 65012
   !
   address-family ipv4
      neighbor FABRIC activate
      network 10.255.0.11/32
   !
   address-family ipv6
      neighbor FABRIC activate
!
router multicast
   ipv4
      software-forwarding kernel
"""

NXOS_BGP = """\
feature bgp

router bgp 65012
  router-id 10.255.0.12
  address-family ipv4 unicast
    network 10.255.0.12/32
  neighbor Ethernet1/1
    remote-as 65011
    address-family ipv4 unicast
    address-family ipv6 unicast

vrf context management
"""

BGP_CONTEXTS = ["interface Ethernet1", "router bgp 65011"]


class NestedBlocks(unittest.TestCase):
    def test_a_nested_line_carries_all_its_parents(self):
        lines = access.owned_lines(EOS_BGP, EOS_OWNED, BGP_CONTEXTS)
        self.assertIn("router bgp 65011 :: address-family ipv4 :: network 10.255.0.11/32", lines)

    def test_the_same_line_under_two_address_families_stays_two_lines(self):
        lines = access.owned_lines(EOS_BGP, EOS_OWNED, BGP_CONTEXTS)
        self.assertIn("router bgp 65011 :: address-family ipv4 :: neighbor FABRIC activate", lines)
        self.assertIn("router bgp 65011 :: address-family ipv6 :: neighbor FABRIC activate", lines)

    def test_an_indented_bang_is_a_separator_not_the_end_of_the_block(self):
        lines = access.owned_lines(EOS_BGP, EOS_OWNED, BGP_CONTEXTS)
        self.assertIn("router bgp 65011 :: address-family ipv6 :: neighbor FABRIC activate", lines)

    def test_an_unindented_bang_ends_the_block(self):
        lines = access.owned_lines(EOS_BGP, EOS_OWNED, BGP_CONTEXTS)
        self.assertFalse([line for line in lines if "software-forwarding" in line])

    def test_a_block_with_no_children_is_still_a_line(self):
        lines = access.owned_lines(NXOS_BGP, r"^feature (bgp|interface-vlan)$", ["router bgp 65012"])
        self.assertIn("router bgp 65012 :: neighbor Ethernet1/1 :: address-family ipv6 unicast", lines)
        self.assertIn("feature bgp", lines)

    def build(self, missing, extra=()):
        return access.build_remediation(
            list(missing), list(extra), "^", "no ", r"^(description|router-id|ip address) ", r"^address-family "
        )

    def test_nested_blocks_are_opened_in_order_and_closed_with_exit(self):
        self.assertEqual(
            self.build(
                [
                    "router bgp 65011 :: router-id 10.255.0.11",
                    "router bgp 65011 :: address-family ipv4",
                    "router bgp 65011 :: address-family ipv4 :: network 10.255.0.11/32",
                ]
            ),
            [
                "router bgp 65011",
                "router-id 10.255.0.11",
                "address-family ipv4",
                "network 10.255.0.11/32",
                "exit",
                "exit",
            ],
        )

    def test_the_model_order_is_kept_inside_a_block(self):
        out = self.build(
            [
                "router bgp 65011 :: neighbor FABRIC peer group",
                "router bgp 65011 :: address-family ipv4 :: neighbor FABRIC activate",
            ]
        )
        self.assertLess(out.index("neighbor FABRIC peer group"), out.index("neighbor FABRIC activate"))

    def test_an_address_family_with_no_children_is_sent_and_closed(self):
        self.assertEqual(
            self.build(
                [
                    "router bgp 65012 :: neighbor Ethernet1/1 :: remote-as 65011",
                    "router bgp 65012 :: neighbor Ethernet1/1 :: address-family ipv4 unicast",
                    "router bgp 65012 :: neighbor Ethernet1/1 :: address-family ipv6 unicast",
                ]
            ),
            [
                "router bgp 65012",
                "neighbor Ethernet1/1",
                "remote-as 65011",
                "address-family ipv4 unicast",
                "exit",
                "address-family ipv6 unicast",
                "exit",
                "exit",
                "exit",
            ],
        )

    def test_a_changed_router_id_replaces_the_old_one_without_a_no(self):
        out = self.build(["router bgp 65011 :: router-id 10.255.0.99"], ["router bgp 65011 :: router-id 10.255.0.11"])
        self.assertEqual(out, ["router bgp 65011", "router-id 10.255.0.99", "exit"])

    def test_a_removal_inside_a_nested_block_is_negated_in_place(self):
        out = self.build([], ["router bgp 65011 :: address-family ipv4 :: network 10.1.1.0/24"])
        self.assertEqual(out, ["router bgp 65011", "address-family ipv4", "no network 10.1.1.0/24", "exit", "exit"])
