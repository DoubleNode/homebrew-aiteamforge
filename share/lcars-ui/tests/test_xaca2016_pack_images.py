#!/usr/bin/env python3

#
#  test_xaca2016_pack_images.py
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
#  Copyright (c) 2026 DoubleNode.com. All rights reserved.
#

"""
XACA-2016 (XACA-1802 P4a): LCARS reads crew art and header text from the
team's bound theme pack (scripts/theme_packs.py), with today's layout as the
fallback.

Coverage:
  1. serve_image: pack hit beats the legacy dir; legacy names ('pike',
     'stellar_cartography') map onto pack codenames/terminals; a pack that
     lacks the file (or holds a non-PNG) falls through to the legacy dir.
  2. Re-themed team (board theme.series names another pack) serves the NEW
     series' file, from the pack or through the shim over the new series'
     legacy prefix, never the old crew's.
  3. Security: URL traversal 404s; a manifest codename that climbs out of the
     pack and a symlink that escapes the pack are both refused (legacy bytes
     or 404, never the escaped file).
  4. theme_packs missing or raising -> exact legacy behaviour (never a 500).
  5. Caching: N image requests parse the packs and the board once.
  6. serve_kanban_data fills subtitle/location/ship from pack.json only when
     the board has `theme` and lacks the field.
  7. /api/team-config includes `theme` (object or null).

Every root is a tmp dir; packs come from $AITEAMFORGE_THEMES_DIR (first in
theme_packs.pack_roots()). Synthetic series ZQA/ZQB and team prefixes
zzqa/zzqb collide with no real pack. No server process is started.

Run with:
    python3 -m pytest lcars-ui/tests/test_xaca2016_pack_images.py -q
"""

import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

LCARS_UI_DIR = Path(__file__).parent.parent
REPO_ROOT = LCARS_UI_DIR.parent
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
# XACA-1812 shape: stubs live only while `server` imports, then come out again so
# later-collected modules never lazily import a MagicMock (import-time restore).
_inserted_stubs = []
_lcars_team_env_was_set = 'LCARS_TEAM' in os.environ
try:
    for _mod_name, _stub in _stub_modules.items():
        if _mod_name not in sys.modules:
            sys.modules[_mod_name] = _stub
            _inserted_stubs.append(_mod_name)
    os.environ.setdefault('LCARS_TEAM', 'academy')
    import server  # noqa: E402
finally:
    for _mod_name in _inserted_stubs:
        sys.modules.pop(_mod_name, None)
    if not _lcars_team_env_was_set:
        os.environ.pop('LCARS_TEAM', None)


def _make_handler(path="/", method="GET"):
    response_buf = io.BytesIO()
    with patch.object(server.LCARSHandler, "__init__", lambda self, *a, **kw: None):
        handler = server.LCARSHandler.__new__(server.LCARSHandler)
    handler.path = path
    handler.command = method
    handler.rfile = io.BytesIO(b"")
    handler.wfile = response_buf
    handler.server = MagicMock()
    handler.headers = {}
    handler.directory = str(server.UI_DIR)
    handler.requestline = f"{method} {path} HTTP/1.1"
    handler.client_address = ("127.0.0.1", 9999)
    handler._response_code = None
    handler._headers_sent = []
    handler.send_response = lambda code, message=None: setattr(handler, "_response_code", code)
    handler.send_header = lambda name, value: handler._headers_sent.append((name, value))
    handler.end_headers = lambda: None
    handler.send_error = MagicMock(
        side_effect=lambda code, msg=None: setattr(handler, "_response_code", code))
    handler.log_message = MagicMock()
    handler.log_error = MagicMock()
    return handler, response_buf


PNG_MAGIC = b'\x89PNG\r\n\x1a\n'


def _png(payload: bytes) -> bytes:
    return PNG_MAGIC + payload


def _write(path: Path, data: bytes) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def _manifest(series, prefix, terminals, **top):
    data = {
        "schema": 1, "series": series, "status": "active",
        "title": f"SERIES {series}", "terminals": terminals,
        "legacy": {"team_prefix": prefix, "tap_dir": f"personas/{prefix}"},
    }
    data.update(top)
    return data


ZQA_TERMINALS = [
    {"terminal": "bridge", "codename": "kirk", "developer": "Captain Kirk", "role": "Lead"},
    {"terminal": "helm", "codename": "pike-zq", "legacy_codename": "pike",
     "developer": "Captain Pike", "role": "Helm"},
    {"terminal": "stellar", "legacy_logo": "stellar_cartography", "codename": "spock",
     "developer": "Mr Spock", "role": "Science"},
    {"terminal": "brig", "codename": "../../escape", "legacy_codename": "evil",
     "developer": "Mudd", "role": "Prisoner"},
]
ZQB_TERMINALS = [
    {"terminal": "ops", "codename": "sisko", "developer": "Captain Sisko", "role": "Lead"},
]


class _PackImagesBase(unittest.TestCase):
    TEAM = "zzqa"   # bound to ZQA by legacy.team_prefix

    def setUp(self):
        ctx = tempfile.TemporaryDirectory()
        self.addCleanup(ctx.cleanup)
        self.tmp = Path(ctx.name)

        self.ui_dir = self.tmp / "install" / "lcars-ui"
        (self.ui_dir / "images").mkdir(parents=True)
        self.root1 = self.ui_dir.parent
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.themes = self.tmp / "themes"
        self.zqa = self.themes / "zqa"
        self.zqb = self.themes / "zqb"
        _write(self.zqa / "pack.json",
               json.dumps(_manifest("ZQA", "zzqa", ZQA_TERMINALS,
                                    subtitle="ZQA SUBTITLE",
                                    location="U.S.S. Zq NCC-0001")).encode())
        _write(self.zqb / "pack.json",
               json.dumps(_manifest("ZQB", "zzqb", ZQB_TERMINALS,
                                    subtitle="ZQB SUBTITLE",
                                    location="Station Zq")).encode())
        self.boards = self.tmp / "boards"
        self.boards.mkdir()

        self._p(patch.object(server, "UI_DIR", self.ui_dir))
        self._p(patch.object(server.Path, "home", return_value=self.home))
        self._p(patch.dict(os.environ, {"AITEAMFORGE_THEMES_DIR": str(self.themes)}))
        os.environ.pop("AITEAMFORGE_DIR", None)
        self._p(patch.object(server, "get_board_file",
                             lambda t: self.boards / f"{t}-board.json"))
        server._board_cache_clear()
        self.addCleanup(server._board_cache_clear)
        self._p(patch.dict(server._THEME_PACKS_CACHE, {"sig": None, "packs": None}))

    def _p(self, p):
        p.start()
        self.addCleanup(p.stop)
        return p

    def _board(self, team, **fields):
        path = self.boards / f"{team}-board.json"
        path.write_text(json.dumps(fields))
        return path

    def _legacy_avatar(self, prefix, codename, payload, root=None):
        root = root or self.root1
        return _write(root / prefix / "personas" / "avatars" / f"{prefix}_{codename}_avatar.png",
                      _png(payload))

    def _get(self, filename):
        handler, buf = _make_handler(f"/images/{filename}")
        handler.serve_image(f"/images/{filename}")
        return handler._response_code, buf.getvalue()


class TestModuleLoads(_PackImagesBase):
    def test_theme_packs_module_is_found_beside_lcars_ui(self):
        """Sanity for every "missing module" control below: in this repo the
        module IS found, even with UI_DIR patched to a tmp dir."""
        mod = server._load_theme_packs_module()
        self.assertIsNotNone(mod)
        self.assertTrue(hasattr(mod, "resolve_asset"))


class TestPackFirst(_PackImagesBase):
    def test_pack_hit_beats_legacy_dir(self):
        _write(self.zqa / "avatars" / "kirk_avatar.png", _png(b"PACK"))
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"PACK")))

    def test_avatar_thumb_kind(self):
        _write(self.zqa / "avatars" / "kirk_avatar_thumb.png", _png(b"PACK-THUMB"))
        self.assertEqual(self._get("zzqa_kirk_avatar_thumb.png"), (200, _png(b"PACK-THUMB")))

    def test_legacy_codename_maps_to_pack_codename(self):
        """The regex admits no '-' in the name: LCARS asks for 'pike', the pack
        file is 'pike-zq' (plan D3)."""
        _write(self.zqa / "avatars" / "pike-zq_avatar.png", _png(b"PACK-PIKE"))
        self.assertEqual(self._get("zzqa_pike_avatar.png"), (200, _png(b"PACK-PIKE")))

    def test_legacy_logo_name_maps_to_pack_terminal(self):
        _write(self.zqa / "logos" / "stellar_logo.png", _png(b"PACK-LOGO"))
        _write(self.root1 / "zzqa" / "terminals" / "logos" / "zzqa_stellar_cartography_logo.png",
               _png(b"LEGACY-LOGO"))
        self.assertEqual(self._get("zzqa_stellar_cartography_logo.png"),
                         (200, _png(b"PACK-LOGO")))

    def test_legacy_hit_when_pack_lacks_file(self):
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"LEGACY")))

    def test_own_crew_never_uses_the_shim(self):
        """D2: for a team wearing its own crew the shim is off, so the 256px
        dev logo the loop serves is not replaced by a shim-order 1024px one."""
        _write(self.tmp / "personas" / "zzqa" / "avatars" / "zzqa_bridge_logo.png",
               _png(b"TAP-1024"))
        os.environ["AITEAMFORGE_PERSONAS_DIR"] = str(self.tmp / "personas")
        _write(self.root1 / "zzqa" / "terminals" / "logos" / "zzqa_bridge_logo.png",
               _png(b"DEV-256"))
        self.assertEqual(self._get("zzqa_bridge_logo.png"), (200, _png(b"DEV-256")))

    def test_invalid_magic_in_pack_falls_through(self):
        _write(self.zqa / "avatars" / "kirk_avatar.png", b"GIF89a-not-png")
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"LEGACY")))

    def test_unbound_team_is_unchanged(self):
        """A team no pack claims never touches the pack path."""
        _write(self.root1 / "zzqc" / "personas" / "avatars" / "zzqc_kirk_avatar.png",
               _png(b"LEGACY-C"))
        _write(self.zqa / "avatars" / "kirk_avatar.png", _png(b"PACK"))
        self.assertEqual(self._get("zzqc_kirk_avatar.png"), (200, _png(b"LEGACY-C")))


class TestRethemed(_PackImagesBase):
    def test_board_series_serves_new_pack(self):
        self._board("zzqa", theme={"series": "zqb"})   # lower case: upper()ed like conf
        _write(self.zqb / "avatars" / "sisko_avatar.png", _png(b"ZQB-PACK"))
        self._legacy_avatar("zzqa", "sisko", b"OLD-CREW")
        self.assertEqual(self._get("zzqa_sisko_avatar.png"), (200, _png(b"ZQB-PACK")))

    def test_board_series_reads_only_the_bound_pack(self):
        self._board("zzqa", theme={"series": "ZQB"})
        _write(self.zqa / "avatars" / "kirk_avatar.png", _png(b"OLD-PACK"))
        self._legacy_avatar("zzqa", "kirk", b"OLD-LEGACY")
        # ZQB has no kirk: the old pack is NOT consulted; the loop's legacy
        # file is the last-resort fallback (never an empty panel).
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"OLD-LEGACY")))

    def test_rethemed_shim_uses_new_series_legacy_prefix(self):
        self._board("zzqa", theme={"series": "ZQB"})
        self._legacy_avatar("zzqb", "sisko", b"ZQB-LEGACY")
        self._legacy_avatar("zzqa", "sisko", b"OLD-CREW")
        self.assertEqual(self._get("zzqa_sisko_avatar.png"), (200, _png(b"ZQB-LEGACY")))

    def test_unknown_board_series_falls_back_to_legacy_map(self):
        self._board("zzqa", theme={"series": "NOPE"})
        _write(self.zqa / "avatars" / "kirk_avatar.png", _png(b"PACK"))
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"PACK")))


class TestSecurity(_PackImagesBase):
    def test_url_traversal_404s(self):
        for bad in ("../../../etc/passwd", "zzqa_..%2f_avatar.png",
                    "zzqa_kirk/../x_avatar.png", "zzqa_Kirk_avatar.png"):
            code, body = self._get(bad)
            self.assertEqual(code, 404, bad)
            self.assertEqual(body, b"", bad)

    def test_manifest_codename_escape_refused(self):
        # avatars/../../escape_avatar.png leaves the pack dir (stays in the tmp root):
        target = (self.zqa / "avatars" / "../../escape_avatar.png").resolve()
        _write(target, _png(b"ESCAPED"))
        code, body = self._get("zzqa_evil_avatar.png")
        self.assertNotEqual(body, _png(b"ESCAPED"))
        self.assertEqual(code, 404)

    def test_symlink_escape_refused_falls_to_legacy(self):
        outside = _write(self.tmp / "outside" / "secret.png", _png(b"SECRET"))
        (self.zqa / "avatars").mkdir(parents=True)
        (self.zqa / "avatars" / "kirk_avatar.png").symlink_to(outside)
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"LEGACY")))

    def test_symlink_escape_refused_404_without_legacy(self):
        outside = _write(self.tmp / "outside" / "secret.png", _png(b"SECRET"))
        (self.zqa / "avatars").mkdir(parents=True)
        (self.zqa / "avatars" / "kirk_avatar.png").symlink_to(outside)
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (404, b""))

    def test_server_containment_check_is_live(self):
        """The server's own re-check (not only theme_packs._contained) refuses
        a resolver hit outside every pack root."""
        outside = _write(self.tmp / "outside" / "x.png", _png(b"OUT"))
        tp = server._load_theme_packs_module()
        with patch.object(tp, "resolve_asset", return_value=outside):
            self.assertEqual(self._get("zzqa_kirk_avatar.png"), (404, b""))
        inside = _write(self.zqa / "avatars" / "other.png", _png(b"IN"))
        with patch.object(tp, "resolve_asset", return_value=inside):
            self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"IN")))


class TestDegraded(_PackImagesBase):
    def test_module_missing_is_legacy_behaviour(self):
        _write(self.zqa / "avatars" / "kirk_avatar.png", _png(b"PACK"))
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        with patch.object(server, "_THEME_PACKS_MOD", None):
            self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"LEGACY")))
        # control: same fixtures, module present -> pack
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"PACK")))

    def test_module_not_found_anywhere_caches_none(self):
        with patch.object(server, "_THEME_PACKS_MOD", server._THEME_PACKS_UNLOADED), \
                patch.object(server, "__file__", str(self.tmp / "nowhere" / "lcars-ui" / "server.py")):
            self.assertIsNone(server._load_theme_packs_module())
            self.assertIsNone(server._THEME_PACKS_MOD)

    def test_resolver_raising_is_legacy_behaviour(self):
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        tp = server._load_theme_packs_module()
        with patch.object(tp, "resolve_asset", side_effect=RuntimeError("boom")):
            self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"LEGACY")))

    def test_corrupt_board_is_legacy_map(self):
        (self.boards / "zzqa-board.json").write_text("{not json")
        _write(self.zqa / "avatars" / "kirk_avatar.png", _png(b"PACK"))
        # the board is skipped, not the pack: zzqa still binds to ZQA by prefix
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"PACK")))

    def test_no_packs_at_all_is_legacy(self):
        os.environ["AITEAMFORGE_THEMES_DIR"] = str(self.tmp / "empty")
        self._legacy_avatar("zzqa", "kirk", b"LEGACY")
        self.assertEqual(self._get("zzqa_kirk_avatar.png"), (200, _png(b"LEGACY")))


class TestCaching(_PackImagesBase):
    def test_packs_and_board_parsed_once_for_many_images(self):
        self._board("zzqa", theme={"series": "ZQB"})
        _write(self.zqb / "avatars" / "sisko_avatar.png", _png(b"ZQB"))
        tp = server._load_theme_packs_module()
        real_load = tp.load_packs
        with patch.object(tp, "load_packs", side_effect=real_load) as lp:
            for _ in range(5):
                self.assertEqual(self._get("zzqa_sisko_avatar.png"), (200, _png(b"ZQB")))
        self.assertEqual(lp.call_count, 1)
        self.assertEqual(server._BOARD_CACHE_STATS["misses"], 1)

    def test_pack_edit_invalidates_cache(self):
        self.assertEqual(self._get("zzqa_kirk_avatar.png")[0], 404)
        manifest = json.loads((self.zqa / "pack.json").read_text())
        manifest["terminals"][0]["codename"] = "kirkb"
        (self.zqa / "pack.json").write_text(json.dumps(manifest, indent=4))
        _write(self.zqa / "avatars" / "kirkb_avatar.png", _png(b"KB"))
        self.assertEqual(self._get("zzqa_kirkb_avatar.png"), (200, _png(b"KB")))


class TestHeaderAndTeamConfig(_PackImagesBase):
    def setUp(self):
        super().setUp()
        absent = MagicMock()
        absent.exists.return_value = False
        self._p(patch.object(server.LCARSHandler, "_REGISTRY_PATH", absent))
        self._p(patch.object(server, "_get_cached_reconciled_inprogress",
                             lambda *a, **k: ([], 0, False)))
        self._p(patch.object(server, "_get_reconcile_failure_info", lambda *a, **k: (None, 0)))
        self._p(patch.dict(server.TEAM_KANBAN_DIRS, {"zzqa": self.boards}))
        self._p(patch.object(server.LCARSHandler, "_read_copyright_config",
                             lambda self, team: None))

    def _kanban(self, team="zzqa"):
        handler, buf = _make_handler(f"/api/kanban/{team}")
        handler.serve_kanban_data(team)
        self.assertEqual(handler._response_code, 200)
        return json.loads(buf.getvalue())

    def _team_config(self, team="zzqa"):
        handler, buf = _make_handler("/api/team-config")
        handler.serve_team_config(f"team={team}")
        return json.loads(buf.getvalue())

    def test_themed_board_gets_pack_subtitle_location_ship(self):
        self._board("zzqa", theme={"series": "ZQB"}, organization="O", teamName="T")
        data = self._kanban()
        self.assertEqual(data["subtitle"], "ZQB SUBTITLE")
        self.assertEqual(data["location"], "Station Zq")
        self.assertEqual(data["ship"], "Station Zq")

    def test_empty_pack_location_ship_falls_back_to_subtitle(self):
        # XACA-2016-026: a pack with no location (BSG, RES) must not leave the
        # vessel line on 'Unknown Vessel'; ship takes the pack subtitle and
        # location stays unset.
        manifest = json.loads((self.zqb / "pack.json").read_text())
        manifest["location"] = ""
        (self.zqb / "pack.json").write_text(json.dumps(manifest, indent=4))
        self._board("zzqa", theme={"series": "ZQB"})
        data = self._kanban()
        self.assertEqual(data["ship"], "ZQB SUBTITLE")
        self.assertNotIn("location", data)

    def test_board_fields_stay_overrides(self):
        self._board("zzqa", theme={"series": "ZQB"}, subtitle="MINE", ship="USS Mine")
        data = self._kanban()
        self.assertEqual(data["subtitle"], "MINE")
        self.assertEqual(data["ship"], "USS Mine")
        self.assertEqual(data["location"], "Station Zq")

    def test_unthemed_board_not_filled(self):
        self._board("zzqa", organization="O", teamName="T")
        data = self._kanban()
        self.assertNotIn("location", data)
        self.assertNotIn("ship", data)
        self.assertNotIn("subtitle", data)

    def test_header_fill_does_not_mutate_cached_board(self):
        board = self._board("zzqa", theme={"series": "ZQB"})
        self._kanban()
        self.assertNotIn("subtitle", server._cached_board(board))

    def test_header_fill_without_module_serves_board(self):
        self._board("zzqa", theme={"series": "ZQB"})
        with patch.object(server, "_THEME_PACKS_MOD", None):
            data = self._kanban()
        self.assertNotIn("location", data)

    def test_team_config_includes_theme(self):
        self._board("zzqa", theme={"series": "ZQB", "appliedAt": "x"})
        body = self._team_config()
        self.assertEqual(body["theme"], {"series": "ZQB", "appliedAt": "x"})
        self.assertIn("teamConfig", body)

    def test_team_config_theme_null_when_absent(self):
        self._board("zzqa")
        self.assertIsNone(self._team_config()["theme"])
        self._board("zzqa", theme="ZQB")   # malformed: not an object
        self.assertIsNone(self._team_config()["theme"])


if __name__ == "__main__":
    unittest.main()
