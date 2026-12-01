"""XACA-2015 (XACA-1802 P3): retired team ids / codes / port bands are RESERVED.

Pins three things:

1. RETIRED_TEAMS in aiteamforge_paths.py holds exactly the values the removed
   DEFAULT_TEAMS rows had, and none of them is a live team any more
   (DEFAULT_TEAMS, the default config, _TEMPLATE_PORT_BANDS, port allocation).
2. Item-prefix routing for history is unchanged: IOS/AND/FIR/MEV (and the
   mainevent-<project> instance codes) still map to the retired team ids, and a
   live team still wins over a retired code on conflict.
3. PARITY: scripts/kb-init-team carries a static shell copy (_KB_RETIRED_TEAMS /
   _KB_RETIRED_TEAM_ID_PREFIXES) because it also runs in LOCAL-ONLY mode where
   this module is absent. The two must be identical.

Pure in-process: every config is passed explicitly, so nothing reads or writes
~/.aiteamforge.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

HOOKS = Path(__file__).resolve().parent
sys.path.insert(0, str(HOOKS))

import aiteamforge_paths as atp  # noqa: E402

KB_INIT_TEAM = HOOKS.parent / "scripts" / "kb-init-team"

# The exact values the DEFAULT_TEAMS rows carried before XACA-2015 removed them.
EXPECTED = {
    "ios": ("IOS", 8260, 10),
    "android": ("AND", 8280, 10),
    "firebase": ("FIR", 8240, 10),
    "mainevent": ("MEV", 8400, 1),
    "mainevent-dev-team": ("MDT", 8401, 19),
    "mainevent-maineventapp-ios": ("MAI", 8401, 19),
    "mainevent-maineventapp-android": ("MAA", 8401, 19),
    "mainevent-maineventapp-functions": ("MAF", 8401, 19),
    "mainevent-maineventwrapper-ios": ("MWI", 8401, 19),
}


# ---------------------------------------------------------------------------
# 1. Values + "not a live team"
# ---------------------------------------------------------------------------

def test_retired_teams_hold_the_removed_rows_values():
    got = {k: (v["team_code"], v["lcars_port_base"], v["lcars_port_range"])
           for k, v in atp.RETIRED_TEAMS.items()}
    assert got == EXPECTED
    assert {v["retired_by"] for v in atp.RETIRED_TEAMS.values()} == {"XACA-2015"}


def test_retired_ids_are_not_live_teams():
    assert not set(atp.RETIRED_TEAMS) & set(atp.DEFAULT_TEAMS)
    assert not any(k.startswith("mainevent") for k in atp.DEFAULT_TEAMS)
    assert not set(atp.RETIRED_TEAMS) & set(atp._make_default_config()["teams"])
    assert "mainevent" not in atp._TEMPLATE_PORT_BANDS
    live_codes = {e.get("team_code") for e in atp.DEFAULT_TEAMS.values()}
    assert not live_codes & atp.retired_team_codes()


def test_list_teams_does_not_add_retired_ids():
    cfg = {"schema_version": atp.SUPPORTED_SCHEMA_VERSION,
           "teams": {"academy": dict(atp.DEFAULT_TEAMS["academy"])}}
    assert not set(atp.list_teams(config=cfg)) & set(atp.RETIRED_TEAMS)


@pytest.mark.parametrize("team_id,expected", [
    ("ios", True), ("android", True), ("firebase", True), ("mainevent", True),
    ("mainevent-dev-team", True), ("mainevent-some-new-project", True),
    ("academy", False), ("freelance-acme-ios", False), ("iosx", False),
    ("mainevents", False), ("", False), (None, False),
])
def test_is_retired_team_id(team_id, expected):
    assert atp.is_retired_team_id(team_id) is expected


def test_retired_port_bands():
    assert atp.retired_port_bands() == [(8240, 10), (8260, 10), (8280, 10), (8400, 1), (8401, 19)]


def test_live_bands_do_not_overlap_retired_bands():
    bands = atp.retired_port_bands()
    for team_id, e in atp.DEFAULT_TEAMS.items():
        lo, hi = e["lcars_port_base"], e["lcars_port_base"] + e["lcars_port_range"]
        for rb, rr in bands:
            assert not (lo < rb + rr and rb < hi), f"{team_id} overlaps retired [{rb},{rb + rr})"


@pytest.mark.parametrize("template", ["ios", "mainevent", "mainevent-newproject"])
def test_compute_instance_port_refuses_retired_templates(template):
    with pytest.raises(ValueError):
        atp.compute_instance_port(template, {"teams": {}})


# ---------------------------------------------------------------------------
# 2. Item-prefix routing for history is unchanged
# ---------------------------------------------------------------------------

def test_code_map_routes_retired_codes():
    cmap = atp.build_team_code_map(config={"teams": {}})
    for team_id, (code, _b, _r) in EXPECTED.items():
        assert cmap[code] == team_id
        assert atp.get_team_from_code(code, config={"teams": {}}) == team_id
        assert atp.get_team_from_code(code.lower(), config={"teams": {}}) == team_id
    assert cmap["ACA"] == "academy"


def test_live_team_wins_over_retired_code():
    cfg = {"teams": {"some-live-team": {"team_code": "IOS"}}}
    assert atp.build_team_code_map(config=cfg)["IOS"] == "some-live-team"
    assert atp.get_team_from_code("IOS", config=cfg) == "some-live-team"


# ---------------------------------------------------------------------------
# 3. Shell parity (scripts/kb-init-team)
# ---------------------------------------------------------------------------

def _shell_array(name: str) -> list[str]:
    text = KB_INIT_TEAM.read_text(encoding="utf-8")
    m = re.search(r"^" + re.escape(name) + r"=\((.*?)\)$", text, re.MULTILINE | re.DOTALL)
    assert m, f"{name}=( ... ) not found in {KB_INIT_TEAM}"
    return re.findall(r'"([^"]*)"', m.group(1))


def test_kb_init_team_shell_table_matches_retired_teams():
    rows = _shell_array("_KB_RETIRED_TEAMS")
    shell = {}
    for row in rows:
        team_id, code, base, rng = row.split(":")
        assert team_id not in shell, f"duplicate shell row {team_id}"
        shell[team_id] = (code, int(base), int(rng))
    py = {k: (v["team_code"], v["lcars_port_base"], v["lcars_port_range"])
          for k, v in atp.RETIRED_TEAMS.items()}
    assert shell == py


def test_kb_init_team_shell_prefixes_match():
    assert tuple(_shell_array("_KB_RETIRED_TEAM_ID_PREFIXES")) == atp.RETIRED_TEAM_ID_PREFIXES
