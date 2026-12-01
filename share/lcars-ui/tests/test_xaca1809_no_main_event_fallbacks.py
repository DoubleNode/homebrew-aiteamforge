#!/usr/bin/env python3

#
#  test_xaca1809_no_main_event_fallbacks.py
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
#  Copyright (c) 2026 - 2025 DoubleNode.com. All rights reserved.
#

"""
XACA-1809: lcars-ui/server.py carries no Main Event paths, and an
unresolvable team fails clearly instead of falling back.

Covers:
  * guard: no Main Event path strings left in server.py
  * _hardcoded_team_kanban_dirs(): retired/client teams absent, fleet teams kept
  * _get_team_kanban_subdir(): registered team (PRIORITY 1), env overrides
    (PRIORITY 2), and unknown / retired / mainevent-* teams raise
    UnknownTeamKanbanDirError (no academy or Main Event fallback)
  * _extract_team_from_release_id(): legacy REL-IOS/AND/FB ids are unmapped

Mutation sentinels: each behavioural test was run against the pre-change
server.py (develop 57f27526f) and fails there: the ME keys are present,
unknown teams resolve to academy, mainevent-* resolves to a Main Event dir,
and REL-IOS maps to 'ios'.

Run with:
    python3 -m pytest lcars-ui/tests/test_xaca1809_no_main_event_fallbacks.py -q
"""

import os
import re
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

LCARS_UI_DIR = Path(__file__).parent.parent
REPO_ROOT = LCARS_UI_DIR.parent
SERVER_PY = LCARS_UI_DIR / "server.py"
sys.path.insert(0, str(LCARS_UI_DIR))
sys.path.insert(0, str(REPO_ROOT))

_stub_modules = {
    "kanban_utils": MagicMock(
        log_activity=MagicMock(),
        read_activity_log=MagicMock(return_value={"entries": [], "itemId": ""}),
        get_lcars_tmp_dir=MagicMock(return_value="/tmp/"),
    ),
    "integrations": MagicMock(),
    "calendar": MagicMock(),
    "calendar.sync_service": MagicMock(),
    "calendar.apple_provider": MagicMock(),
    "calendar.provider": MagicMock(),
}
# XACA-1812 reference shape: stubs exist only while `server` imports, then are
# removed at import time so later modules' lazy imports get the real modules.
_inserted = [n for n in _stub_modules if n not in sys.modules]
_lcars_team_env_was_set = 'LCARS_TEAM' in os.environ
try:
    for _mod_name in _inserted:
        sys.modules[_mod_name] = _stub_modules[_mod_name]
    os.environ.setdefault('LCARS_TEAM', 'academy')
    import server  # noqa: E402
finally:
    for _mod_name in _inserted:
        sys.modules.pop(_mod_name, None)
    if not _lcars_team_env_was_set:
        os.environ.pop('LCARS_TEAM', None)


RETIRED_TEAMS = ("ios", "android", "firebase", "mainevent")


def _handler():
    return server.LCARSHandler.__new__(server.LCARSHandler)


class NoMainEventStringsGuard(unittest.TestCase):
    """The source must not reintroduce a Main Event path or env override."""

    FORBIDDEN = (
        "Main Event",
        "MainEventApp",
        "main_event_base",
        "MAINEVENT_PROJECT_DIR",
    )

    def test_server_py_has_no_main_event_paths(self):
        text = SERVER_PY.read_text(encoding="utf-8")
        hits = [
            f"{n}: {line.strip()}"
            for n, line in enumerate(text.splitlines(), 1)
            for needle in self.FORBIDDEN
            if needle in line
        ]
        self.assertEqual(hits, [], "Main Event path refs crept back into server.py")

    def test_guard_needles_would_match(self):
        # Sentinel: the guard really detects a planted ref (not vacuous).
        planted = 'x = Path("/Users/Shared/Development/Main Event/dev-team/kanban")'
        self.assertTrue(any(n in planted for n in self.FORBIDDEN))

    def test_no_platform_coded_release_id_parsing(self):
        text = SERVER_PY.read_text(encoding="utf-8")
        self.assertIsNone(
            re.search(r"in \('IOS', 'AND', 'FB'\)", text),
            "REL-IOS/AND/FB -> retired team mapping is back",
        )


class HardcodedTeamKanbanDirs(unittest.TestCase):
    def setUp(self):
        self.dirs = server._hardcoded_team_kanban_dirs()

    def test_retired_and_client_teams_absent(self):
        for team in RETIRED_TEAMS + ("command",):
            with self.subTest(team=team):
                self.assertNotIn(team, self.dirs)

    def test_fleet_teams_kept(self):
        for team in ("academy", "dns", "spacedock", "richmond",
                     "legal-coparenting", "medical-general", "finance-personal"):
            with self.subTest(team=team):
                self.assertIn(team, self.dirs)

    def test_no_value_points_into_main_event(self):
        for team, path in self.dirs.items():
            with self.subTest(team=team):
                self.assertNotIn("Main Event", str(path))


class GetTeamKanbanSubdir(unittest.TestCase):
    def setUp(self):
        self.h = _handler()
        self.dirs = {"academy": Path("/tmp/x1809/academy/kanban"),
                     "dns": Path("/tmp/x1809/dns/kanban")}
        p = patch.object(server, "TEAM_KANBAN_DIRS", self.dirs)
        p.start()
        self.addCleanup(p.stop)
        env = patch.dict(os.environ, {}, clear=False)
        env.start()
        self.addCleanup(env.stop)
        for var in ("FREELANCE_PROJECT_DIR", "LEGAL_PROJECT_DIR", "MAINEVENT_PROJECT_DIR"):
            os.environ.pop(var, None)

    def test_registered_team_resolves_priority1(self):
        for team, base in self.dirs.items():
            with self.subTest(team=team):
                self.assertEqual(self.h._get_team_kanban_subdir(team, "releases"),
                                 base / "releases")
                self.assertEqual(self.h._get_releases_dir_for_team(team),
                                 base / "releases")
                self.assertEqual(self.h._get_epics_dir_for_team(team),
                                 base / "epics")

    def test_env_overrides_priority2(self):
        cases = (("freelance-acme-app", "FREELANCE_PROJECT_DIR"),
                 ("legal-coparenting", "LEGAL_PROJECT_DIR"))
        for team, var in cases:
            with self.subTest(team=team), patch.dict(os.environ, {var: "/tmp/x1809/proj"}):
                self.assertEqual(self.h._get_team_kanban_subdir(team, "releases"),
                                 Path("/tmp/x1809/proj/kanban/releases"))

    def test_env_override_is_prefix_scoped(self):
        # LEGAL_PROJECT_DIR must not rescue a freelance team (and vice versa).
        with patch.dict(os.environ, {"LEGAL_PROJECT_DIR": "/tmp/x1809/proj"}):
            with self.assertRaises(server.UnknownTeamKanbanDirError):
                self.h._get_team_kanban_subdir("freelance-acme-app", "releases")

    def test_unknown_teams_raise_not_fall_back(self):
        unknown = RETIRED_TEAMS + (
            "command",              # not in this patched registry
            "mainevent-maineventwrapper-ios",
            "freelance-acme-app",   # no FREELANCE_PROJECT_DIR
            "legal-coparenting",    # no LEGAL_PROJECT_DIR
            "no-such-team",
            None,
        )
        for team in unknown:
            with self.subTest(team=team):
                with self.assertRaises(server.UnknownTeamKanbanDirError) as cm:
                    self.h._get_team_kanban_subdir(team, "releases")
                self.assertEqual(cm.exception.team, team)
                self.assertIn("releases", str(cm.exception))

    def test_mainevent_env_override_is_gone(self):
        with patch.dict(os.environ, {"MAINEVENT_PROJECT_DIR": "/tmp/x1809/me"}):
            with self.assertRaises(server.UnknownTeamKanbanDirError):
                self.h._get_team_kanban_subdir("mainevent-maineventwrapper-ios", "releases")

    def test_error_is_a_keyerror_with_readable_message(self):
        err = server.UnknownTeamKanbanDirError("ios", "releases")
        self.assertIsInstance(err, KeyError)
        self.assertIn("'ios'", str(err))
        self.assertIn("TEAM_KANBAN_DIRS", str(err))


class ExtractTeamFromReleaseId(unittest.TestCase):
    def test_all_ids_unmapped(self):
        h = _handler()
        for rid in ("REL-IOS-2026-Q1-001", "REL-AND-2026-Q1-001",
                    "REL-FB-2026-Q1-001", "REL-2026-Q4-073", "garbage"):
            with self.subTest(release_id=rid):
                self.assertIsNone(h._extract_team_from_release_id(rid))

    def test_legacy_id_manifest_path_uses_lcars_team(self):
        # A REL-IOS id now resolves through LCARS_TEAM, never a retired team.
        h = _handler()
        dirs = {"academy": Path("/tmp/x1809/academy/kanban")}
        with patch.object(server, "TEAM_KANBAN_DIRS", dirs), \
                patch.object(server, "LCARS_TEAM", "academy"):
            path = h._get_release_manifest_path("REL-IOS-2026-Q2-001")
        self.assertEqual(path, dirs["academy"] / "releases" / "REL-IOS-2026-Q2-001" / "manifest.json")


if __name__ == "__main__":
    unittest.main()
