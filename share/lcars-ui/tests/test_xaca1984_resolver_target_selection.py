"""XACA-1984: LCARS resolver target selection.

Before XACA-1984, _invoke_credential_resolver looked ONLY for the dev-only
claude_code_cc_aliases.sh. That file never exists on a tap consumer, so every
consumer fell back to env-direct (a read of the server's frozen startup
environment), although the shipped routing core scripts/cc-account-routing.sh
sat right next to it.

These tests build fake install layouts in a tmpdir with stub resolver
scripts. No real vault, no real token: stubs answer in presence mode only,
and each stub reports a DIFFERENT mode so a test can tell which file ran.
"""
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import server  # noqa: E402
from server import LCARSHandler  # noqa: E402

_SENTINEL_OK = "_cc_routing_core_complete() { return 0; }\n"


def _stub(mode: str, *, sentinel: bool = True) -> str:
    body = (
        "_cc_resolve_credential_for_team() {\n"
        f"  print '{{\"available\": true, \"mode\": \"{mode}\", \"fault\": null, \"chain_rc\": 0}}'\n"
        "}\n"
    )
    return (_SENTINEL_OK if sentinel else "") + body


class ResolverTargetSelectionTests(unittest.TestCase):
    def setUp(self):
        with patch.object(LCARSHandler, "__init__", lambda self, *a, **kw: None):
            self.handler = LCARSHandler.__new__(LCARSHandler)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        (root / "scripts").mkdir()
        self.core = root / "scripts" / "cc-account-routing.sh"
        self.legacy = root / "claude_code_cc_aliases.sh"
        original = server._CC_RESOLVER_SCRIPT_CANDIDATES
        self.default_candidates = original
        server._CC_RESOLVER_SCRIPT_CANDIDATES = (self.core, self.legacy)
        self.addCleanup(lambda: setattr(server, "_CC_RESOLVER_SCRIPT_CANDIDATES", original))
        self.var = "X1984_TEST_VAR"
        os.environ.pop(self.var, None)
        self.addCleanup(lambda: os.environ.pop(self.var, None))

    def _resolve(self):
        return self.handler._invoke_credential_resolver("academy", want_value=False, env_var_name=self.var)

    def test_default_candidates_put_the_shipped_core_first(self):
        """The real default order: the core at UI_DIR.parent/scripts first,
        then the legacy wrapper (lead decision D1b: core first everywhere)."""
        cands = self.default_candidates
        self.assertEqual(len(cands), 2)
        self.assertEqual(cands[0], server.UI_DIR.parent / "scripts" / "cc-account-routing.sh")
        self.assertEqual(cands[1], server.UI_DIR.parent / "claude_code_cc_aliases.sh")
        # The core exists in this repo layout too, so dev runs the consumer path.
        self.assertTrue(cands[0].exists())

    def test_consumer_layout_core_only_runs_the_chain(self):
        """The consumer shape (~/aiteamforge, libexec/share): core present,
        wrapper absent. This is the XSPA-0001 incident case."""
        self.core.write_text(_stub("cache"))
        self.assertEqual(server._select_cc_resolver_script(), self.core)
        result = self._resolve()
        self.assertEqual(result["resolver"], "chain")
        self.assertTrue(result["available"])
        self.assertEqual(result["mode"], "cache")
        self.assertIsNone(result["fault"])

    def test_both_present_core_wins(self):
        self.core.write_text(_stub("cache"))
        self.legacy.write_text(_stub("env-legacy"))
        self.assertEqual(server._select_cc_resolver_script(), self.core)
        self.assertEqual(self._resolve()["mode"], "cache")

    def test_legacy_only_still_runs_the_chain(self):
        self.legacy.write_text(_stub("env-legacy"))
        self.assertEqual(server._select_cc_resolver_script(), self.legacy)
        result = self._resolve()
        self.assertEqual(result["resolver"], "chain")
        self.assertEqual(result["mode"], "env-legacy")

    def test_neither_present_is_env_direct_even_when_unresolved(self):
        """D3: the mechanism is reported independently of availability.
        mode stays null when nothing resolved (unchanged), but resolver
        still says env-direct so the UI can give restart advice."""
        self.assertIsNone(server._select_cc_resolver_script())
        self.assertEqual(server._cc_resolver_mechanism(), "env-direct")
        result = self._resolve()
        self.assertEqual(result["resolver"], "env-direct")
        self.assertFalse(result["available"])
        self.assertIsNone(result["mode"])
        self.assertIsNone(result["fault"])

    def test_neither_present_env_set_is_env_direct_resolved(self):
        os.environ[self.var] = "x1984-fake-not-a-token"
        result = self._resolve()
        self.assertEqual(result["resolver"], "env-direct")
        self.assertTrue(result["available"])
        self.assertEqual(result["mode"], "env-direct")
        self.assertIsNone(result["token"])  # presence mode never carries a value

    def test_incomplete_core_is_a_fault_not_env_direct(self):
        """D2: a truncated core (no completeness sentinel) must surface, not
        silently downgrade to env-direct."""
        self.core.write_text(_stub("cache", sentinel=False))
        result = self._resolve()
        self.assertEqual(result["resolver"], "chain")
        self.assertFalse(result["available"])
        self.assertIn("chain incomplete", result["fault"])
        self.assertIn("cc-account-routing.sh", result["fault"])

    def test_core_that_fails_to_source_is_a_named_fault(self):
        self.core.write_text("return 1\n")
        result = self._resolve()
        self.assertEqual(result["resolver"], "chain")
        self.assertFalse(result["available"])
        self.assertIn("could not be loaded", result["fault"])

    def test_resolver_survives_the_outcome_cache(self):
        """_resolve_team_credential caches the record minus the token; the
        mechanism must come back on a cache hit too."""
        self.core.write_text(_stub("cache"))
        team_paths = {"teams": {"academy": {"ai": {"credential": {"env_var_name": self.var}}}}}
        LCARSHandler._CREDENTIAL_RESOLVE_CACHE.clear()
        self.addCleanup(LCARSHandler._CREDENTIAL_RESOLVE_CACHE.clear)
        with patch.object(LCARSHandler, "_read_team_paths_raw", return_value=(team_paths, None)):
            first = self.handler._resolve_team_credential("academy")
            second = self.handler._resolve_team_credential("academy")
        self.assertEqual(first["resolver"], "chain")
        self.assertEqual(second["resolver"], "chain")

    def test_undeclared_credential_still_reports_the_mechanism(self):
        team_paths = {"teams": {"academy": {}}}
        with patch.object(LCARSHandler, "_read_team_paths_raw", return_value=(team_paths, None)):
            result = self.handler._resolve_team_credential("academy")
        self.assertEqual(result["resolver"], "env-direct")
        self.core.write_text(_stub("cache"))
        with patch.object(LCARSHandler, "_read_team_paths_raw", return_value=(team_paths, None)):
            result = self.handler._resolve_team_credential("academy")
        self.assertEqual(result["resolver"], "chain")


class RealCoreSmokeTest(unittest.TestCase):
    """The REAL shipped core, sourced exactly the way the server sources it,
    must load and pass its completeness sentinel. Resolution itself is not
    asserted (it depends on this machine's vault/env), only that the chain
    ran and answered with the JSON contract instead of a load fault."""

    def test_real_core_loads_and_answers(self):
        core = server.UI_DIR.parent / "scripts" / "cc-account-routing.sh"
        if not core.exists():
            self.skipTest("routing core not present in this layout")
        with patch.object(LCARSHandler, "__init__", lambda self, *a, **kw: None):
            handler = LCARSHandler.__new__(LCARSHandler)
        original = server._CC_RESOLVER_SCRIPT_CANDIDATES
        server._CC_RESOLVER_SCRIPT_CANDIDATES = (core,)
        self.addCleanup(lambda: setattr(server, "_CC_RESOLVER_SCRIPT_CANDIDATES", original))
        result = handler._invoke_credential_resolver(
            "x1984-no-such-team", want_value=False, env_var_name="")
        self.assertEqual(result["resolver"], "chain")
        fault = result["fault"] or ""
        self.assertNotIn("could not be loaded", fault)
        self.assertNotIn("chain incomplete", fault)
        self.assertNotIn("unparsable", fault)


if __name__ == "__main__":
    unittest.main()
