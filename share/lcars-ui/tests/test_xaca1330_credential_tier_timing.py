"""
XACA-1330-004: a killed credential resolve names the tier it stalled in.

_cc_resolve_credential_for_team (scripts/cc-account-routing.sh) prints
"⏱ tier=<name> start|done ..." lines on stderr. When the 2.0s cap fires,
_invoke_credential_resolver now keeps the stderr the reap drains and turns
the last unmatched `start` into the fault text and a server log line, so a
future timeout says WHICH tier was slow instead of only "timed out".

Run with:
    python3 -m pytest lcars-ui/tests/test_xaca1330_credential_tier_timing.py
"""

import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import server  # noqa: E402
from server import LCARSHandler  # noqa: E402


class StalledTierParserTests(unittest.TestCase):
    def test_vault_start_without_done_names_vault(self):
        tier, lines = server._cc_stalled_tier(
            "noise\n⏱ tier=chain start\n⏱ tier=vault start candidates=1 budget_ms=800\n")
        self.assertEqual(tier, "vault")
        self.assertEqual(len(lines), 2)

    def test_vault_done_then_stall_names_chain(self):
        tier, _ = server._cc_stalled_tier(
            "⏱ tier=chain start\n⏱ tier=vault start\n⏱ tier=vault done elapsed_ms=812 exit=4\n")
        self.assertEqual(tier, "chain")

    def test_everything_done_is_none(self):
        tier, _ = server._cc_stalled_tier(
            "⏱ tier=chain start\n⏱ tier=vault start\n⏱ tier=vault done\n⏱ tier=chain done rc=0\n")
        self.assertIsNone(tier)

    def test_no_timing_lines_is_none(self):
        tier, lines = server._cc_stalled_tier("⚠ something\n✗ a fault line\n")
        self.assertIsNone(tier)
        self.assertEqual(lines, [])

    def test_empty_and_none_input(self):
        self.assertEqual(server._cc_stalled_tier(""), (None, []))
        self.assertEqual(server._cc_stalled_tier(None), (None, []))

    def test_only_timing_lines_are_returned_for_logging(self):
        _, lines = server._cc_stalled_tier("🔐 Account: X\n⏱ tier=chain start\nsecret-looking-line\n")
        self.assertEqual(lines, ["⏱ tier=chain start"])


class TimeoutNamesStalledTierTests(unittest.TestCase):
    """End to end through _invoke_credential_resolver with an isolated fake
    resolver: it prints the real timing-line shapes, then hangs."""

    def setUp(self):
        with patch.object(LCARSHandler, "__init__", lambda self, *a, **kw: None):
            self.handler = LCARSHandler.__new__(LCARSHandler)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        original_timeout = server._CC_CREDENTIAL_RESOLVE_TIMEOUT
        server._CC_CREDENTIAL_RESOLVE_TIMEOUT = 0.5
        self.addCleanup(lambda: setattr(server, "_CC_CREDENTIAL_RESOLVE_TIMEOUT", original_timeout))
        self.original_script = server._CC_RESOLVER_SCRIPT_CANDIDATES
        self.addCleanup(lambda: setattr(server, "_CC_RESOLVER_SCRIPT_CANDIDATES", self.original_script))

    def _fake(self, body: str) -> None:
        path = os.path.join(self.tmp.name, "fake_cc_aliases.sh")
        with open(path, "w") as f:
            f.write("_cc_routing_core_complete() { return 0; }\n_cc_resolve_credential_for_team() {\n" + body + "\n}\n")
        server._CC_RESOLVER_SCRIPT_CANDIDATES = (Path(path),)

    def _run(self):
        start = time.monotonic()
        result = self.handler._invoke_credential_resolver("academy", want_value=False, env_var_name="")
        return result, time.monotonic() - start

    def test_stall_in_vault_tier_is_named(self):
        self._fake("  print -u2 '⏱ tier=chain start'\n"
                   "  print -u2 '⏱ tier=vault start candidates=1 budget_ms=800'\n"
                   "  sleep 20")
        result, elapsed = self._run()
        self.assertFalse(result["available"])
        self.assertEqual(result["fault"], "credential resolution timed out (stalled in the vault tier)")
        self.assertLess(elapsed, 3.0)

    def test_stall_after_vault_tier_says_outside_vault(self):
        self._fake("  print -u2 '⏱ tier=chain start'\n"
                   "  print -u2 '⏱ tier=vault start'\n"
                   "  print -u2 '⏱ tier=vault done elapsed_ms=40 exit=7'\n"
                   "  sleep 20")
        result, _ = self._run()
        self.assertEqual(result["fault"], "credential resolution timed out (stalled outside the vault tier)")

    def test_no_timing_lines_keeps_the_plain_fault(self):
        self._fake("  sleep 20")
        result, _ = self._run()
        self.assertEqual(result["fault"], "credential resolution timed out")

    def test_timeout_log_line_never_carries_stdout(self):
        """stdout may hold a token in value mode; only ⏱ stderr lines are logged."""
        self._fake("  print -r -- 'SENTINEL-NOT-A-REAL-TOKEN'\n"
                   "  print -u2 '⏱ tier=chain start'\n"
                   "  print -u2 'SENTINEL-STDERR-NOISE'\n"
                   "  sleep 20")
        with patch("builtins.print") as fake_print:
            self._run()
        logged = " ".join(str(a) for c in fake_print.call_args_list for a in c.args)
        self.assertIn("stalled in: chain", logged)
        self.assertNotIn("SENTINEL-NOT-A-REAL-TOKEN", logged)
        self.assertNotIn("SENTINEL-STDERR-NOISE", logged)


if __name__ == "__main__":
    unittest.main()
