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
  * orphaned manifests (stored team ''/None/unregistered) save under
    LCARS_TEAM (XACA-1809-012/014); a requested unregistered team still raises

Mutation sentinels: each behavioural test was run against the pre-change
server.py (develop 57f27526f) and fails there: the ME keys are present,
unknown teams resolve to academy, mainevent-* resolves to a Main Event dir,
and REL-IOS maps to 'ios'.

Run with:
    python3 -m pytest lcars-ui/tests/test_xaca1809_no_main_event_fallbacks.py -q
"""

import json
import os
import re
import sys
import tempfile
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


class OrphanedManifestSavesUnderServingTeam(unittest.TestCase):
    """XACA-1809-012/014: a manifest whose stored team is ''/None/unregistered
    (the orphaned legacy academy manifests) saves under LCARS_TEAM, not raise."""

    RID = "REL-ORPHAN-001"

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        self.dirs = {"academy": base / "academy" / "kanban",
                     "dns": base / "dns" / "kanban"}
        for p in (patch.object(server, "TEAM_KANBAN_DIRS", self.dirs),
                  patch.object(server, "LCARS_TEAM", "academy"),
                  patch.dict(os.environ, {}, clear=False)):
            p.start()
            self.addCleanup(p.stop)
        for var in ("FREELANCE_PROJECT_DIR", "LEGAL_PROJECT_DIR"):
            os.environ.pop(var, None)
        self.h = _handler()
        self.h._get_timestamp = lambda: "2026-12-01T00:00:00Z"

    def _written(self, team):
        return self.dirs[team] / "releases" / self.RID / "manifest.json"

    def test_orphan_team_values_save_under_serving_team(self):
        # XACA-1809-016: non-string values (123, list, dict) are orphans too.
        for orphan in ("", None, "freelance", "ios", "mainevent-x", 123, ["x"], {"t": 1}):
            with self.subTest(team=orphan):
                manifest = {"releaseId": self.RID, "team": orphan, "items": []}
                self.h._save_release_manifest(self.RID, manifest)
                written = self._written("academy")
                self.assertTrue(written.exists())
                self.assertEqual(json.loads(written.read_text())["team"], "academy")
                written.unlink()

    def test_missing_team_key_saves_under_serving_team(self):
        self.h._save_release_manifest(self.RID, {"releaseId": self.RID, "items": []})
        self.assertTrue(self._written("academy").exists())

    def test_registered_other_team_is_kept(self):
        manifest = {"releaseId": self.RID, "team": "dns", "items": []}
        self.h._save_release_manifest(self.RID, manifest)
        self.assertTrue(self._written("dns").exists())
        self.assertFalse(self._written("academy").exists())
        self.assertEqual(manifest["team"], "dns")

    def test_orphan_on_disk_manifest_path_resolves_to_serving_team(self):
        path = self._written("academy")
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"releaseId": self.RID, "team": "freelance"}))
        self.assertEqual(self.h._get_release_manifest_path(self.RID), path)

    def test_read_path_does_not_warn_save_path_warns_once(self):
        # XACA-1809-015: resolving the path of an orphan is silent; only the save warns.
        import contextlib
        import io
        path = self._written("academy")
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"releaseId": self.RID, "team": "freelance"}))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            for _ in range(3):
                self.h._get_release_manifest_path(self.RID)
        self.assertNotIn("does not resolve", out.getvalue())
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.h._save_release_manifest(self.RID, {"releaseId": self.RID, "team": "freelance"})
        self.assertEqual(out.getvalue().count("does not resolve"), 1)

    def test_requested_unregistered_team_still_fails_clearly(self):
        with self.assertRaises(server.UnknownTeamKanbanDirError):
            self.h._get_release_manifest_path(self.RID, "freelance")


def _get_handler(path):
    """A socket-free handler for do_GET; records the response code."""
    import io
    with patch.object(server.LCARSHandler, "__init__", lambda self, *a, **kw: None):
        h = server.LCARSHandler.__new__(server.LCARSHandler)
    h.path = path
    h.command = "GET"
    h.rfile = io.BytesIO(b"")
    h.wfile = io.BytesIO()
    h.server = MagicMock()
    h.headers = {}
    h.directory = str(server.UI_DIR)
    h.requestline = f"GET {path} HTTP/1.1"
    h.client_address = ("127.0.0.1", 9999)
    h._response_code = None
    h.send_response = lambda code, message=None: setattr(h, "_response_code", code)
    h.send_header = lambda *a, **kw: None
    h.end_headers = lambda: None
    h.send_error = MagicMock(side_effect=lambda code, msg=None: setattr(h, "_response_code", code))
    h.log_message = MagicMock()
    h.log_error = MagicMock()
    return h


class MainEventBrandRefsRetired(unittest.TestCase):
    """XACA-1809-013 (coordinator option b): the mainevent brand short-name and
    the /mainevent funnel prefix are gone; the XMEV item prefix and MEV team
    code are KEPT as reserved retired ids so they agree with XACA-2015."""

    def test_mainevent_prefix_removed(self):
        self.assertNotIn("/mainevent", server.LCARSHandler.PATH_PREFIXES)

    def test_mainevent_request_fails_clearly(self):
        # Control: a live prefix strips and serves the icon.
        with patch.object(server, "LCARS_TEAM", "academy"):
            ok = _get_handler("/academy/appicons/icon-192.png")
            ok.do_GET()
            gone = _get_handler("/mainevent/appicons/icon-192.png")
            gone.do_GET()
        self.assertEqual(ok._response_code, 200)
        self.assertEqual(gone._response_code, 404)

    def test_mainevent_request_mutation_sentinel(self):
        # With '/mainevent' put back, the same request strips and serves (200):
        # proves test_mainevent_request_fails_clearly is not vacuous.
        restored = tuple(server.LCARSHandler.PATH_PREFIXES) + ("/mainevent",)
        with patch.object(server, "LCARS_TEAM", "academy"), \
                patch.object(server.LCARSHandler, "PATH_PREFIXES", restored):
            h = _get_handler("/mainevent/appicons/icon-192.png")
            h.do_GET()
        self.assertEqual(h._response_code, 200)

    def test_brand_short_name_removed(self):
        self.assertNotIn("mainevent", server._BASE_BRAND_SHORT_NAMES)

    def test_reserved_rows_kept_and_marked(self):
        h = _handler()
        self.assertEqual(h.TEAM_CODES.get("mainevent"), "MEV")
        text = SERVER_PY.read_text(encoding="utf-8")
        for needle in ("'XMEV': 'mainevent',", '"mainevent": "MEV",'):
            with self.subTest(row=needle):
                line = next(ln for ln in text.splitlines() if needle in ln)
                self.assertIn("RESERVED retired id (XACA-2015)", line)


if __name__ == "__main__":
    unittest.main()
