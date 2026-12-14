import unittest
from pathlib import Path

LINES = (Path(__file__).parent.parent / "playbooks" / "apply.yml").read_text().splitlines()
APPLY = "\n".join(line for line in LINES if not line.lstrip().startswith("#"))


class Apply(unittest.TestCase):
    def test_eos_and_nxos_lines_are_not_sent_through_a_deduplicating_module(self):
        # eos_config and nxos_config drop any line that already appeared earlier in `lines`,
        # which silently loses the second interface, the second address family, a repeated no shutdown.
        self.assertNotIn("eos_config", APPLY)
        self.assertNotIn("nxos_config", APPLY)

    def test_eos_and_nxos_send_the_whole_stream_in_one_call(self):
        # One call stops at the first rejected command; a loop of one task per line keeps sending the rest,
        # and NX-OS also loses configuration mode between tasks.
        self.assertIn("arista.eos.eos_command", APPLY)
        self.assertIn("['configure session ' ~ change_tag] + fix_lines + ['commit timer", APPLY)
        self.assertIn("cisco.nxos.nxos_command", APPLY)
        self.assertIn("'checkpoint ' ~ change_tag, 'configure terminal']", APPLY)
        self.assertIn("+ fix_lines + ['end'] }}", APPLY)
        self.assertIn("['configure terminal revert timer ' ~ revert_min] + fix_lines + ['end'] }}", APPLY)

    def test_every_push_is_armed_and_confirmed_only_after_the_checks(self):
        # The device undoes the change by itself unless confirm.yml runs; it is the last import, after the
        # re-collect, the convergence gate and the port-state check. Nothing is saved before the confirm.
        imports = [line.split(":", 1)[1].strip() for line in LINES if "import_playbook:" in line]
        self.assertEqual(imports[-6:], ["backup.yml", "verify.yml", "verify_state.yml", "confirm.yml", "backup.yml", "verify.yml"])
        self.assertNotIn("copy running-config startup-config", APPLY)
        self.assertNotIn("write memory", APPLY)
        self.assertNotIn("nv config save", APPLY)
        self.assertIn("commit timer", APPLY)
        self.assertIn("rollback running-config checkpoint", APPLY)
        self.assertIn("revert timer", APPLY)

    def test_no_push_loops_over_the_lines(self):
        # Ansible does not stop a loop at its first failed item, so nv config apply (the last Cumulus line)
        # would still be sent after a failed nv set.
        self.assertNotIn("loop:", APPLY)
        self.assertNotIn("cli_command", APPLY)

    def test_cumulus_push_and_revert_discard_nvue_pending(self):
        # A reverted apply stays in NVUE's pending config; without detach the next apply sends it again.
        self.assertIn("(['nv config detach'] + fix_lines) | join(' && ')", APPLY)
        revert = (Path(__file__).parent.parent / "playbooks" / "revert.yml").read_text()
        self.assertLess(revert.index("nv config apply --confirm-no"), revert.index("nv config detach"))

    def test_cumulus_lines_are_chained_so_the_first_failure_ends_the_run(self):
        self.assertIn("+ fix_lines) | join(' && ')", APPLY)


if __name__ == "__main__":
    unittest.main()
