#!/usr/bin/env python3
"""
test_aiteamforge_paths.py — Unit tests for aiteamforge_paths.py helpers.

XACA-0463 (subitem 003): Tests for compute_instance_port allocator.

Run:
    python3 -m unittest kanban-hooks/test_aiteamforge_paths.py -v
    # or from inside kanban-hooks/:
    python3 -m unittest test_aiteamforge_paths -v
"""

import copy
import importlib
import importlib.util
import json
import os
import shutil
import stat
import sys
import tempfile
import unittest
from pathlib import Path

# ---------------------------------------------------------------------------
# All 16 live canonical teams with their expected 3-letter codes.
# XACA-0542-015: This table is the parity fixture for the MERGED team-code map
# (build_team_code_map / get_team_code / get_team_from_code).
# XACA-0628: per-client/project freelance slugs live OUTSIDE DEFAULT_TEAMS and
# resolve via the per-machine overlay (~/.aiteamforge/team-paths.json), so the
# parity tests below validate the merged (DEFAULT_TEAMS + overlay) result, not
# DEFAULT_TEAMS alone. XACA-1337: the 9 per-client rows use SYNTHETIC slugs
# (_SYNTHETIC_FREELANCE_OVERLAY below) and TestTeamCodeParity injects them as
# the overlay, so the suite never depends on a real machine's registry (and
# ships no client names). The table stays complete.
# ---------------------------------------------------------------------------
_EXPECTED_TEAM_CODES: dict[str, str] = {
    "academy":                             "ACA",
    "command":                             "CMD",
    "dns":                                 "DNS",
    "freelance-acme-alpha":                "FAA",
    "freelance-acme-beta":                 "FAB",
    "freelance-acme-gamma":                "FAG",
    "freelance-acme-delta":                "FAD",
    "freelance-acme-epsilon":              "FAE",
    "freelance-acme-zeta":                 "FAZ",
    "freelance-widgets-app":               "FWA",
    "freelance-widgets-ios":               "FWI",
    "freelance-acme-android":              "FAN",
    "legal-coparenting":                   "LCP",
    "medical-general":                     "MED",
    "finance-personal":                    "FIN",
    "freelance":                           "FRE",
}

# XACA-2015 (XACA-1802 P3): the ios / android / firebase / mainevent team
# definitions are RETIRED. Their ids, codes and port bands are RESERVED in
# aiteamforge_paths.RETIRED_TEAMS. They are NOT live teams (get_team_code()
# returns "" for them) but their item-prefix codes still route history.
_RETIRED_TEAM_CODES: dict[str, str] = {
    "ios":                                 "IOS",
    "android":                             "AND",
    "firebase":                            "FIR",
    "mainevent":                           "MEV",
}

# The overlay a machine would carry for the freelance rows above (synthetic;
# plain "freelance" is overlay-only too, not a DEFAULT_TEAMS entry).
_SYNTHETIC_FREELANCE_OVERLAY: dict[str, dict] = {
    team: {"team_code": code}
    for team, code in _EXPECTED_TEAM_CODES.items()
    if team == "freelance" or team.startswith("freelance-")
}

# ---------------------------------------------------------------------------
# Ensure kanban-hooks/ is on the path regardless of invocation directory.
# ---------------------------------------------------------------------------
_HERE = Path(__file__).parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

import aiteamforge_paths  # noqa: E402
from aiteamforge_paths import (  # noqa: E402
    build_team_code_map,
    compute_instance_port,
    config_is_structurally_valid,
    get_team_code,
    get_team_from_code,
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _team_paths(port_map: dict) -> dict:
    """Build a minimal existing_team_paths dict from {instance: port | None}."""
    teams = {}
    for instance, port in port_map.items():
        teams[instance] = {"lcars_port": port}
    return {"teams": teams}


# Finance band: base=8360, range=10  → [8360, 8370)
FINANCE_BASE = 8360
FINANCE_RANGE = 10

# Freelance band: base=8500, range=100 → [8500, 8600)
FREELANCE_BASE = 8500
FREELANCE_RANGE = 100


# ---------------------------------------------------------------------------
# Test class
# ---------------------------------------------------------------------------

class TestComputeInstancePort(unittest.TestCase):
    """Unit tests for compute_instance_port per XACA-0463 / §4.1."""

    # ── 1. Empty state ──────────────────────────────────────────────────────

    def test_compute_port_empty_state(self):
        """Empty team-paths → returns band base (8360 for finance)."""
        result = compute_instance_port("finance", _team_paths({}))
        self.assertEqual(result, FINANCE_BASE)

    # ── 2. Partial fill ────────────────────────────────────────────────────

    def test_compute_port_partial_fill(self):
        """Two ports taken at base and base+1 → returns base+2."""
        existing = _team_paths({
            "finance-personal": FINANCE_BASE,
            "finance-business": FINANCE_BASE + 1,
        })
        result = compute_instance_port("finance", existing)
        self.assertEqual(result, FINANCE_BASE + 2)

    # ── 3. Mid-band skip ───────────────────────────────────────────────────

    def test_compute_port_skips_taken_port_mid_band(self):
        """Only base+1 is taken; lowest free is still base."""
        existing = _team_paths({"x": FINANCE_BASE + 1})
        result = compute_instance_port("finance", existing)
        self.assertEqual(result, FINANCE_BASE)

    # ── 4. Band exhausted ──────────────────────────────────────────────────

    def test_compute_port_band_exhausted(self):
        """All 10 finance ports taken → raises ValueError with 'exhausted'."""
        port_map = {f"finance-instance{i}": FINANCE_BASE + i for i in range(FINANCE_RANGE)}
        existing = _team_paths(port_map)
        with self.assertRaises(ValueError) as ctx:
            compute_instance_port("finance", existing)
        self.assertIn("exhausted", str(ctx.exception).lower())

    # ── 5. Unknown template ────────────────────────────────────────────────

    def test_compute_port_unknown_template(self):
        """Unknown template 'bogus' → raises ValueError."""
        with self.assertRaises(ValueError) as ctx:
            compute_instance_port("bogus", _team_paths({}))
        msg = str(ctx.exception).lower()
        self.assertTrue(
            "lcars_port_base" in msg or "not found" in msg or "unknown" in msg,
            f"Unexpected error message: {ctx.exception}",
        )

    # ── 6. Tolerant input (instance id passed as template id) ─────────────

    def test_compute_port_tolerates_instance_id_input(self):
        """'finance-personal' (instance id) resolves same band as 'finance'."""
        empty = _team_paths({})
        result_template = compute_instance_port("finance", empty)
        result_instance = compute_instance_port("finance-personal", empty)
        self.assertEqual(result_template, result_instance)

    # ── 7. Cross-template collision ────────────────────────────────────────

    def test_compute_port_honors_cross_template_collision(self):
        """Port 8360 taken by an unrelated team → returns 8361 for finance."""
        existing = _team_paths({"unrelated-team": FINANCE_BASE})
        result = compute_instance_port("finance", existing)
        self.assertEqual(result, FINANCE_BASE + 1)

    # ── 8. Null port entries ignored ───────────────────────────────────────

    def test_compute_port_ignores_null_port_entries(self):
        """Entries with lcars_port=None do not count as used."""
        existing = _team_paths({
            "a": None,
            "b": FINANCE_BASE,
        })
        result = compute_instance_port("finance", existing)
        self.assertEqual(result, FINANCE_BASE + 1)

    # ── 9. Freelance band size ─────────────────────────────────────────────

    def test_compute_port_freelance_band_size(self):
        """Empty state for freelance → returns 8500 (band base)."""
        result = compute_instance_port("freelance", _team_paths({}))
        self.assertEqual(result, FREELANCE_BASE)

    def test_compute_port_freelance_band_size_fills_10(self):
        """Fill freelance ports 8500..8509 → next is 8510 (band is 100, not 10)."""
        port_map = {f"freelance-client-p{i}": FREELANCE_BASE + i for i in range(10)}
        existing = _team_paths(port_map)
        result = compute_instance_port("freelance", existing)
        self.assertEqual(result, FREELANCE_BASE + 10)

    # ── 10. Input dict not mutated ─────────────────────────────────────────

    def test_compute_port_does_not_mutate_input(self):
        """Purity contract: existing_team_paths dict is unchanged after call."""
        existing = _team_paths({"finance-personal": FINANCE_BASE})
        original = copy.deepcopy(existing)
        compute_instance_port("finance", existing)
        self.assertEqual(existing, original)


# ---------------------------------------------------------------------------
# XACA-0542-015: Team-code registry parity tests
# ---------------------------------------------------------------------------
# These tests lock the parity between build_team_code_map() / get_team_code()
# / get_team_from_code() and the expected codes for all 16 live canonical teams.
# Any future drift (new team added to DEFAULT_TEAMS without an entry here, or
# a code changed without updating the other side) will fail these tests.
# ---------------------------------------------------------------------------

class TestTeamCodeParity(unittest.TestCase):
    """XACA-0542-015: Parity regression for team_code registry coverage."""

    def setUp(self):
        # XACA-1337: inject the synthetic per-client overlay so these tests are
        # machine-independent (no live ~/.aiteamforge registry, no client names).
        patcher = mock.patch.object(
            aiteamforge_paths, "load_config",
            return_value={"schema_version": 1, "teams": _SYNTHETIC_FREELANCE_OVERLAY},
        )
        patcher.start()
        self.addCleanup(patcher.stop)

    # ── build_team_code_map coverage ──────────────────────────────────────

    def test_build_team_code_map_all_20_teams_present(self):
        """build_team_code_map() must contain an entry for all 16 live canonical teams."""
        code_map = build_team_code_map()  # {code -> team_id}
        # Invert for easy lookup: {team_id -> code}
        team_to_code = {team_id: code for code, team_id in code_map.items()}
        missing = [t for t in _EXPECTED_TEAM_CODES if t not in team_to_code]
        self.assertEqual(
            missing, [],
            f"build_team_code_map() is missing teams: {missing}",
        )

    def test_build_team_code_map_correct_codes(self):
        """build_team_code_map() must map every team to its canonical 3-letter code."""
        code_map = build_team_code_map()  # {code -> team_id}
        team_to_code = {team_id: code for code, team_id in code_map.items()}
        mismatches = []
        for team, expected_code in _EXPECTED_TEAM_CODES.items():
            actual_code = team_to_code.get(team, "")
            if actual_code.upper() != expected_code.upper():
                mismatches.append(f"{team}: expected {expected_code}, got {actual_code}")
        self.assertEqual(mismatches, [], "\n".join(mismatches))

    def test_build_team_code_map_xfre_present(self):
        """XFRE (freelance) must appear in build_team_code_map() — was absent in pre-XACA-0542 hardcoded dict."""
        code_map = build_team_code_map()
        self.assertIn(
            "FRE", code_map,
            "build_team_code_map() missing FRE (freelance); XFRE→freelance routing broken",
        )
        self.assertEqual(code_map["FRE"], "freelance")

    def test_build_team_code_map_xmed_present(self):
        """XMED (medical-general) must appear in build_team_code_map() — was absent in pre-XACA-0542 hardcoded dict."""
        code_map = build_team_code_map()
        self.assertIn(
            "MED", code_map,
            "build_team_code_map() missing MED (medical-general); XMED→medical-general routing broken",
        )
        self.assertEqual(code_map["MED"], "medical-general")

    # ── get_team_code forward lookup ──────────────────────────────────────

    def test_get_team_code_all_20_teams(self):
        """get_team_code() must return the correct 3-letter code for each of the 16 live canonical teams."""
        mismatches = []
        for team, expected_code in _EXPECTED_TEAM_CODES.items():
            actual = get_team_code(team)
            if actual.upper() != expected_code.upper():
                mismatches.append(f"get_team_code({team!r}) -> {actual!r}, want {expected_code!r}")
        self.assertEqual(mismatches, [], "\n".join(mismatches))

    def test_get_team_code_unknown_returns_empty(self):
        """get_team_code() returns '' for an unregistered team."""
        result = get_team_code("nonexistent-team-xyz")
        self.assertEqual(result, "")

    # ── get_team_from_code reverse lookup ────────────────────────────────

    def test_get_team_from_code_all_20_codes(self):
        """get_team_from_code() must return the correct team_id for each of the 16 live canonical codes."""
        mismatches = []
        for team, code in _EXPECTED_TEAM_CODES.items():
            actual = get_team_from_code(code)
            if actual != team:
                mismatches.append(f"get_team_from_code({code!r}) -> {actual!r}, want {team!r}")
        self.assertEqual(mismatches, [], "\n".join(mismatches))

    def test_get_team_from_code_case_insensitive(self):
        """get_team_from_code() must work with lowercase code input."""
        result = get_team_from_code("aca")
        self.assertEqual(result, "academy")

    def test_get_team_from_code_unknown_returns_empty(self):
        """get_team_from_code() returns '' for an unknown code."""
        result = get_team_from_code("ZZZ")
        self.assertEqual(result, "")

    # ── bidirectional roundtrip ───────────────────────────────────────────

    def test_roundtrip_team_code_to_team(self):
        """get_team_code(team) → code → get_team_from_code(code) must round-trip for all 16 live teams."""
        mismatches = []
        for team in _EXPECTED_TEAM_CODES:
            code = get_team_code(team)
            round_tripped = get_team_from_code(code)
            if round_tripped != team:
                mismatches.append(
                    f"Roundtrip failed: {team!r} -> code={code!r} -> {round_tripped!r}"
                )
        self.assertEqual(mismatches, [], "\n".join(mismatches))

    # ── XACA-2015: retired teams are reserved, not live ───────────────────

    def test_retired_team_codes_are_not_live_but_still_route(self):
        """Retired ids are absent from DEFAULT_TEAMS and get_team_code() (no live
        code), but their codes still resolve to the retired id for history."""
        for team, code in _RETIRED_TEAM_CODES.items():
            with self.subTest(team=team):
                self.assertNotIn(team, DEFAULT_TEAMS)
                self.assertEqual(get_team_code(team), "")
                self.assertIn(team, aiteamforge_paths.RETIRED_TEAMS)
                self.assertEqual(
                    aiteamforge_paths.RETIRED_TEAMS[team]["team_code"], code
                )
                self.assertEqual(get_team_from_code(code), team)
                self.assertEqual(build_team_code_map().get(code), team)

    # ── _ITEM_PREFIX_TO_TEAM parity ───────────────────────────────────────

    def test_item_prefix_to_team_includes_xfre_and_xmed(self):
        """_ITEM_PREFIX_TO_TEAM must include XFRE and XMED added by XACA-0542 registry derivation."""
        # We derive the map the same way server.py does — via build_team_code_map.
        code_map = build_team_code_map()
        item_prefix_map = {f"X{code}": team_id for code, team_id in code_map.items()}
        self.assertIn(
            "XFRE", item_prefix_map,
            "XFRE missing from _ITEM_PREFIX_TO_TEAM equivalent; freelance items won't route",
        )
        self.assertEqual(item_prefix_map["XFRE"], "freelance")
        self.assertIn(
            "XMED", item_prefix_map,
            "XMED missing from _ITEM_PREFIX_TO_TEAM equivalent; medical-general items won't route",
        )
        self.assertEqual(item_prefix_map["XMED"], "medical-general")

    def test_item_prefix_to_team_all_20_entries(self):
        """_ITEM_PREFIX_TO_TEAM must include X<code> prefixes for all 16 live canonical teams."""
        code_map = build_team_code_map()
        item_prefix_map = {f"X{code}": team_id for code, team_id in code_map.items()}
        missing = []
        for team, code in _EXPECTED_TEAM_CODES.items():
            prefix = f"X{code}"
            if prefix not in item_prefix_map:
                missing.append(f"{prefix} ({team})")
            elif item_prefix_map[prefix] != team:
                missing.append(
                    f"{prefix}: expected {team!r}, got {item_prefix_map[prefix]!r}"
                )
        self.assertEqual(missing, [], f"_ITEM_PREFIX_TO_TEAM parity failures: {missing}")


# ---------------------------------------------------------------------------
# XACA-0628: build_team_code_map() MERGE semantics.
#
# Locks the behavioural contract that the map = DEFAULT_TEAMS team_codes with
# live-config (team-paths.json) team_codes overlaid ON TOP:
#   - no overlay codes  → identical to the DEFAULT_TEAMS-derived map (regression)
#   - overlay-only slug  → additive (per-project freelance code with no
#                          DEFAULT_TEAMS entry, e.g. ACD → ...acme-dashboard)
#   - overlay collision  → live wins
#   - non-freelance teams unaffected
# ---------------------------------------------------------------------------

import unittest.mock as mock  # noqa: E402

from aiteamforge_paths import DEFAULT_TEAMS  # noqa: E402


def _default_teams_code_map() -> dict:
    """The map build_team_code_map() must produce from DEFAULT_TEAMS alone.

    XACA-2015: the reserved retired codes (RETIRED_TEAMS) are the
    lowest-priority base, so they are part of the no-overlay map; a live
    team wins over a retired code on conflict.
    """
    result = {
        entry["team_code"].upper(): team_id
        for team_id, entry in aiteamforge_paths.RETIRED_TEAMS.items()
        if entry.get("team_code")
    }
    result.update({
        entry["team_code"].upper(): team_id
        for team_id, entry in DEFAULT_TEAMS.items()
        if entry.get("team_code")
    })
    return result


class TestBuildTeamCodeMapMerge(unittest.TestCase):
    """XACA-0628: build_team_code_map() merges overlay on top of DEFAULT_TEAMS.

    The overlay is injected by patching load_config() to return a synthetic
    team-paths.json dict. We patch rather than write a fixture file so the
    loader's schema-integrity self-heal (academy + any other team guard,
    XACA-0457/0647) can't silently bootstrap DEFAULT_TEAMS over our overlay — the
    test target is the merge logic in build_team_code_map(), not the loader.
    """

    def _patch_overlay(self, teams: dict):
        """Patch load_config() to return {schema_version, teams} for the test
        body. Returns the patcher context manager (use with `with`)."""
        cfg = {"schema_version": 1, "teams": teams}
        return mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg)

    def test_no_overlay_codes_identical_to_default_teams(self):
        """Overlay carrying NO team_codes → map identical to DEFAULT_TEAMS map.

        Mirrors TODAY's live overlay (all 21 teams present, zero team_code
        fields). Proves the merge change is regression-identical to the
        previous exclusive-or behaviour in the current production state.
        """
        # Build an overlay that mentions every team but supplies no team_code.
        codeless = {team_id: {"kanban_dir": "/x"} for team_id in DEFAULT_TEAMS}
        with self._patch_overlay(codeless):
            result = build_team_code_map()
        self.assertEqual(
            result, _default_teams_code_map(),
            "With no overlay team_codes the map must equal the DEFAULT_TEAMS-derived map "
            "plus the reserved retired codes",
        )

    def test_overlay_only_slug_routes_with_no_default_teams_entry(self):
        """An overlay-only slug (no DEFAULT_TEAMS entry) with a team_code is
        additive — XACD acceptance criterion."""
        self.assertNotIn(
            "freelance-acme-dashboard", DEFAULT_TEAMS,
            "Fixture invalid: dashboard slug must NOT exist in DEFAULT_TEAMS",
        )
        self.assertNotIn(
            "ACD", _default_teams_code_map(),
            "Fixture invalid: ACD must not already be a DEFAULT_TEAMS code",
        )
        with self._patch_overlay({
            "freelance-acme-dashboard": {"team_code": "ACD"},
        }):
            result = build_team_code_map()
        self.assertIn("ACD", result, "Overlay-only code ACD must be in the map")
        self.assertEqual(result["ACD"], "freelance-acme-dashboard")
        # And every DEFAULT_TEAMS code is still present (merge, not replace).
        for code in _default_teams_code_map():
            self.assertIn(
                code, result,
                f"DEFAULT_TEAMS code {code} dropped — merge regressed to exclusive-or",
            )

    def test_overlay_freelance_code_absent_from_default_teams_routes(self):
        """A freelance code present in overlay but absent from DEFAULT_TEAMS
        (the 006 scenario) still routes via the overlay."""
        # Simulate post-006: DEFAULT_TEAMS no longer has this slug, overlay does.
        self.assertNotIn("freelance-newclient-portal", DEFAULT_TEAMS)
        with self._patch_overlay({
            "freelance-newclient-portal": {"team_code": "FNP"},
        }):
            result = build_team_code_map()
        self.assertEqual(result.get("FNP"), "freelance-newclient-portal")

    def test_overlay_wins_on_conflict(self):
        """When overlay supplies a team_code that collides with a DEFAULT_TEAMS
        code, the overlay value wins (live config is authoritative)."""
        with self._patch_overlay({
            "academy-reassigned": {"team_code": "ACA"},
        }):
            result = build_team_code_map()
        self.assertEqual(
            result["ACA"], "academy-reassigned",
            "Overlay must win on team_code conflict",
        )

    def test_non_freelance_teams_unaffected(self):
        """Adding an overlay-only freelance slug must not perturb the
        non-freelance team routing."""
        with self._patch_overlay({
            "freelance-acme-dashboard": {"team_code": "ACD"},
        }):
            result = build_team_code_map()
        for team in (
            "academy", "dns", "command", "legal-coparenting",
            "finance-personal", "spacedock", "richmond",
        ):
            code = DEFAULT_TEAMS[team]["team_code"].upper()
            self.assertEqual(
                result.get(code), team,
                f"Non-freelance team {team} ({code}) routing changed unexpectedly",
            )

    def test_loader_unavailable_falls_back_to_default_teams(self):
        """If load_config raises, the DEFAULT_TEAMS base is preserved."""
        with mock.patch.object(
            aiteamforge_paths, "load_config", side_effect=RuntimeError("boom")
        ):
            result = build_team_code_map()
        self.assertEqual(
            result, _default_teams_code_map(),
            "Loader failure must still yield the DEFAULT_TEAMS-derived map",
        )


# ---------------------------------------------------------------------------
# XACA-0647: Canonical-guard regression tests for load_config() corruption check.
#
# Before XACA-0647 the guard required at least one platform team
# (ios/android/firebase/dns) beyond academy. That wrongly re-seeded
# personal-only machines (e.g. academy + finance-personal) with the full
# Main Event roster. The fix: a config is corrupt ONLY if it lacks
# schema_version, OR is missing academy, OR has NO team beyond academy
# (academy-alone / empty). Any non-academy team — platform OR personal —
# is sufficient.
# ---------------------------------------------------------------------------

def _reset_module_cache():
    """Reset all module-level caches in aiteamforge_paths so load_config()
    performs a fresh read on the next call."""
    aiteamforge_paths._CONFIG_CACHE = None
    aiteamforge_paths._CONFIG_PATH_AT_LOAD = None
    aiteamforge_paths._LEGACY_CREDENTIAL_LIFT_ATTEMPTED = False  # XACA-1184-004 (replaced _A1_BACKFILL_ATTEMPTED)
    aiteamforge_paths._CONTRACT_SCRUB_ATTEMPTED = False
    aiteamforge_paths._BOARD_LESS_BACKFILL_ATTEMPTED = False  # XACA-0794


def _minimal_team_entry(slug: str) -> dict:
    """Return a minimal valid team entry dict sufficient for load_config()."""
    return {
        "kanban_dir": f"/tmp/{slug}/kanban",
        "working_dir": f"/tmp/{slug}",
        "lcars_port": 9000,
    }


# ---------------------------------------------------------------------------
# XACA-2015 (XACA-1802 P3): DEFAULT_TEAMS no longer seeds ANY board-less alias
# (the only one, "mainevent", is retired and reserved in RETIRED_TEAMS). The
# board-less MACHINERY is deliberately kept -- a stale per-machine overlay may
# still carry board_less/alias_of markers -- so the contract tests below run
# against a SYNTHETIC board-less default injected into DEFAULT_TEAMS for the
# duration of each test (never a real team id, never written to disk).
# ---------------------------------------------------------------------------
_BL = "synthetic-alias"
_BL_CODE = "SYA"


def _synthetic_board_less_default() -> dict:
    """A DEFAULT_TEAMS-shaped board-less alias row: NO kanban_dir/working_dir
    keys, explicit board_less/alias_of markers, its own port band."""
    return {
        "team_code": _BL_CODE,
        "lcars_port": 9990,
        "lcars_port_base": 9990,
        "lcars_port_range": 1,
        "board_less": True,
        "alias_of": "command",
    }


def _seed_synthetic_board_less(testcase: unittest.TestCase) -> None:
    """Inject the synthetic board-less default into DEFAULT_TEAMS for one test."""
    patcher = mock.patch.dict(
        DEFAULT_TEAMS, {_BL: _synthetic_board_less_default()},
    )
    patcher.start()
    testcase.addCleanup(patcher.stop)


class TestLoadConfigCanonicalGuardXACA0647(unittest.TestCase):
    """XACA-0647: Regression tests for the load_config() corruption guard.

    Each test writes a synthetic config to a temp file, points
    AITEAMFORGE_CONFIG at it, and verifies whether load_config() preserves
    the config as-is (valid) or re-seeds it with DEFAULT_TEAMS (corrupt).
    """

    def setUp(self):
        """Create a temp dir and reset module caches before each test."""
        self._tmp = tempfile.mkdtemp(prefix="xaca0647_test_")
        self._config_path = os.path.join(self._tmp, "team-paths.json")
        _reset_module_cache()
        # Stash any existing AITEAMFORGE_CONFIG so we can restore it.
        self._orig_env = os.environ.get("AITEAMFORGE_CONFIG")
        os.environ["AITEAMFORGE_CONFIG"] = self._config_path
        # XACA-1029 REVIEW ROUND 2: the corrupt-config retry backoff schedule
        # is real time.sleep() (0.1s/0.25s/0.5s, ~0.85s worst case) — several
        # tests in this class deliberately write B2 (structurally-invalid)
        # fixtures that exercise it. Drop it to near-zero for test speed;
        # restored in tearDown.
        self._orig_retry_backoff = aiteamforge_paths._CORRUPT_READ_RETRY_BACKOFF_SECONDS
        aiteamforge_paths._CORRUPT_READ_RETRY_BACKOFF_SECONDS = (0.01, 0.01, 0.01)

    def tearDown(self):
        """Reset module caches and restore env after each test."""
        _reset_module_cache()
        if self._orig_env is None:
            os.environ.pop("AITEAMFORGE_CONFIG", None)
        else:
            os.environ["AITEAMFORGE_CONFIG"] = self._orig_env
        aiteamforge_paths._CORRUPT_READ_RETRY_BACKOFF_SECONDS = self._orig_retry_backoff
        # Clean up temp files (non-fatal on Windows).
        import shutil
        try:
            shutil.rmtree(self._tmp)
        except OSError:
            pass

    def _write_config(self, teams: dict, schema_version: int = 3) -> None:
        """Write a synthetic config JSON to the temp file."""
        cfg = {"schema_version": schema_version, "teams": teams}
        with open(self._config_path, "w", encoding="utf-8") as fh:
            json.dump(cfg, fh, indent=2)

    # ── VALID personal-only configs (must NOT be re-seeded) ─────────────────

    def test_valid_academy_plus_finance_personal_not_reseeded(self):
        """academy + finance-personal is a valid personal-only config.

        The guard must accept it as-is — load_config() must return exactly
        {academy, finance-personal} and must NOT expand it to the Main Event
        roster (e.g. must not inject 'ios').
        """
        self._write_config({
            "academy": _minimal_team_entry("academy"),
            "finance-personal": _minimal_team_entry("finance-personal"),
        })

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn(
            "finance-personal", teams,
            "finance-personal must be preserved in a valid personal-only config",
        )
        self.assertNotIn(
            "ios", teams,
            "ios must NOT be injected into a valid personal-only config (re-seed guard)",
        )
        self.assertFalse(
            [t for t in teams if aiteamforge_paths.is_retired_team_id(t)],
            "no retired team id may be seeded into a personal-only config (XACA-2015)",
        )
        # Ensure the team set is exactly what we wrote — no silent expansion.
        self.assertEqual(
            set(teams.keys()), {"academy", "finance-personal"},
            "load_config() must not add or remove teams from a valid personal-only config",
        )

    def test_valid_academy_plus_medical_general_not_reseeded(self):
        """academy + medical-general is a valid personal-only config (no platform team)."""
        self._write_config({
            "academy": _minimal_team_entry("academy"),
            "medical-general": _minimal_team_entry("medical-general"),
        })

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn("medical-general", teams)
        self.assertNotIn(
            "ios", teams,
            "ios must NOT be injected into a valid academy+medical-general config",
        )
        self.assertEqual(set(teams.keys()), {"academy", "medical-general"})

    def test_valid_academy_plus_legal_coparenting_not_reseeded(self):
        """academy + legal-coparenting is a valid personal-only config."""
        self._write_config({
            "academy": _minimal_team_entry("academy"),
            "legal-coparenting": _minimal_team_entry("legal-coparenting"),
        })

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn("legal-coparenting", teams)
        self.assertNotIn(
            "android", teams,
            "android must NOT be injected into a valid academy+legal-coparenting config",
        )
        self.assertEqual(set(teams.keys()), {"academy", "legal-coparenting"})

    # ── CORRUPT configs (must trigger bootstrap → DEFAULT_TEAMS) ─────────────
    #
    # XACA-1029: these B2 (structurally-invalid-but-parseable) fixtures all
    # share one property — every team they contain (here: none, or academy
    # alone) is already a SUBSET of DEFAULT_TEAMS. XACA-1029-004(c)'s refuse
    # guard is `teams_keys - set(DEFAULT_TEAMS) != {}` (a strict SET
    # difference — see aiteamforge_paths.py module docstring), which is
    # empty for every fixture below, so the reseed proceeds exactly as
    # before. The direct regression test for the REFUSE path (a config
    # holding a team NOT in DEFAULT_TEAMS, e.g. freelance-*) lives in
    # tests/test_xaca1029_corrupt_selfheal_repro.py, not here — these tests
    # additionally now assert the NEW quarantine-via-move mechanics (part b)
    # that replaced the old read+write_bytes backup copy.

    def test_corrupt_academy_alone_is_reseeded(self):
        """academy as the ONLY team is the partial-write corruption signature.

        load_config() must detect this and bootstrap → DEFAULT_TEAMS which
        includes 'dns' (and all other live canonical teams) but NONE of the
        retired ids (XACA-2015 reserves them). XACA-1029: also
        verifies the corrupt original was quarantined (moved aside, never
        deleted) rather than left in place or destructively overwritten.
        """
        self._write_config({"academy": _minimal_team_entry("academy")})

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn(
            "dns", teams,
            "academy-alone config must be re-seeded with DEFAULT_TEAMS (dns expected)",
        )
        self.assertFalse(
            [t for t in teams if aiteamforge_paths.is_retired_team_id(t)],
            "a re-seed must never resurrect a retired (reserved) team id",
        )
        # DEFAULT_TEAMS has many more teams than just academy.
        self.assertGreater(
            len(teams), 1,
            "Re-seeded config must contain more than one team (full DEFAULT_TEAMS)",
        )

        # XACA-1029-004(b): the original academy-alone content must survive,
        # verbatim, under a quarantine name — never silently discarded.
        quarantine_files = sorted(Path(self._tmp).glob("team-paths.json.bak-*"))
        self.assertEqual(
            len(quarantine_files), 1,
            f"expected exactly one quarantine file, found {quarantine_files}",
        )
        quarantined = json.loads(quarantine_files[0].read_text(encoding="utf-8"))
        self.assertEqual(
            set(quarantined.get("teams", {}).keys()), {"academy"},
            "the quarantine file must preserve the exact pre-reseed content",
        )

    def test_corrupt_empty_teams_is_reseeded(self):
        """Empty teams dict is corrupt — load_config() must bootstrap DEFAULT_TEAMS.

        XACA-1029: an empty teams dict carries no team-id information to
        protect, so the part (c) refuse-guard is a no-op here (the set
        difference against DEFAULT_TEAMS is trivially empty) — the reseed
        proceeds. Also verifies the empty original was quarantined (moved),
        not silently discarded, per part (b).
        """
        self._write_config({})

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn(
            "dns", teams,
            "Empty-teams config must be re-seeded with DEFAULT_TEAMS (dns expected)",
        )
        self.assertFalse(
            [t for t in teams if aiteamforge_paths.is_retired_team_id(t)],
            "a re-seed must never resurrect a retired (reserved) team id",
        )
        self.assertGreater(len(teams), 1)

        quarantine_files = sorted(Path(self._tmp).glob("team-paths.json.bak-*"))
        self.assertEqual(
            len(quarantine_files), 1,
            f"expected exactly one quarantine file, found {quarantine_files}",
        )
        quarantined = json.loads(quarantine_files[0].read_text(encoding="utf-8"))
        self.assertEqual(quarantined.get("teams", {}), {})

    def test_custom_team_only_no_academy_is_preserved(self):
        """XACA-0705 regression: a config with a custom non-academy team but NO
        academy must be treated as VALID and preserved as-is, NOT overwritten with
        DEFAULT_TEAMS.

        This is the consumer-install bug: a fresh consumer box whose team-paths.json
        contains only a custom entry (e.g. freelance-myproject) had its config
        clobbered by DEFAULT_TEAMS because the prior guard required academy to be
        present. The fix: drop the academy-required constraint from the validity
        test; academy-alone / empty is still the corruption signal.

        Pre-fix behaviour (BUG): load_config() treated missing_required={academy}
        as corrupt → bootstrapped DEFAULT_TEAMS → custom entry discarded.
        Post-fix behaviour (EXPECTED): config is valid → preserved exactly as-is.
        """
        self._write_config({"freelance-myproject-portal": _minimal_team_entry("freelance-myproject-portal")})

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        # The custom team must survive — the file was NOT overwritten.
        self.assertIn(
            "freelance-myproject-portal", teams,
            "XACA-0705: custom-only config (no academy) must be preserved — not re-seeded",
        )
        # DEFAULT_TEAMS must NOT have been merged in — ios is a reliable canary.
        self.assertNotIn(
            "ios", teams,
            "XACA-0705: DEFAULT_TEAMS (ios) must NOT be injected into a custom-only config",
        )
        # Exactly the team we wrote — no silent expansion.
        self.assertEqual(
            set(teams.keys()), {"freelance-myproject-portal"},
            "XACA-0705: load_config() must preserve the exact team set from a custom-only config",
        )

        # Verify the file on disk was also NOT overwritten.
        import json as _json
        with open(self._config_path, encoding="utf-8") as fh:
            on_disk = _json.load(fh)
        self.assertIn(
            "freelance-myproject-portal", on_disk.get("teams", {}),
            "XACA-0705: team-paths.json must not have been overwritten on disk",
        )
        self.assertNotIn(
            "ios", on_disk.get("teams", {}),
            "XACA-0705: DEFAULT_TEAMS must not appear in the on-disk file",
        )

    def test_corrupt_missing_academy_FORMERLY_reseeded_now_valid(self):
        """XACA-0705: a config with finance-personal but NO academy is now VALID.

        PRIOR BEHAVIOUR (pre-XACA-0705 — this encoded the BUG):
            load_config() treated "missing academy" as corrupt and bootstrapped
            DEFAULT_TEAMS, discarding the custom entry. The old test was:
                test_corrupt_missing_academy_is_reseeded
            It expected ios to appear and was intentionally testing the bug.

        NEW BEHAVIOUR (XACA-0705 fix):
            A config with ANY non-academy team is valid. Academy absence is a
            diagnostic hint only; it is NOT a corruption signal. load_config()
            must preserve the config exactly as written.
        """
        self._write_config({"finance-personal": _minimal_team_entry("finance-personal")})

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        # finance-personal must be preserved — NOT replaced by DEFAULT_TEAMS.
        self.assertIn(
            "finance-personal", teams,
            "XACA-0705: finance-personal-only config must be preserved (no academy required)",
        )
        # DEFAULT_TEAMS must NOT have been injected.
        self.assertNotIn(
            "ios", teams,
            "XACA-0705: ios must NOT appear — this config is now valid, not corrupt",
        )
        self.assertEqual(
            set(teams.keys()), {"finance-personal"},
            "XACA-0705: load_config() must not add or remove teams from a finance-personal-only config",
        )

    def test_corrupt_missing_schema_version_is_reseeded(self):
        """A config without schema_version (partial-write) is corrupt and re-seeded.

        XACA-1029: this is the SAME defect shape as the original incident
        (R10) — a parseable file missing schema_version — but this fixture's
        teams ({academy, ios}) are both already in DEFAULT_TEAMS, so the
        part (c) refuse-guard's set difference is empty and the reseed is
        non-destructive. For the fixture that DOES hold an overlay-only team
        (e.g. freelance-*) and must trigger a REFUSAL instead, see
        tests/test_xaca1029_corrupt_selfheal_repro.py::test_missing_schema_version_with_overlay_only_teams_refuses_to_reseed.
        """
        # Write raw JSON without schema_version — bypass _write_config's wrapper.
        cfg = {
            "teams": {
                "academy": _minimal_team_entry("academy"),
                "ios": _minimal_team_entry("ios"),
            }
        }
        with open(self._config_path, "w", encoding="utf-8") as fh:
            json.dump(cfg, fh, indent=2)

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        # After bootstrap the result must be DEFAULT_TEAMS (schema_version restored).
        self.assertEqual(
            result.get("schema_version"), aiteamforge_paths.SUPPORTED_SCHEMA_VERSION,
            "Bootstrapped config must carry SUPPORTED_SCHEMA_VERSION",
        )
        self.assertIn("ios", teams)

        # XACA-1029-004(b): the pre-reseed content (academy+ios, no
        # schema_version) must have been quarantined, not discarded.
        quarantine_files = sorted(Path(self._tmp).glob("team-paths.json.bak-*"))
        self.assertEqual(
            len(quarantine_files), 1,
            f"expected exactly one quarantine file, found {quarantine_files}",
        )
        quarantined = json.loads(quarantine_files[0].read_text(encoding="utf-8"))
        self.assertNotIn("schema_version", quarantined)
        self.assertEqual(set(quarantined.get("teams", {}).keys()), {"academy", "ios"})

    # ── VALID single non-personal team configs (XACA-0647 Task 005) ─────────

    def test_valid_academy_plus_command_not_reseeded(self):
        """academy + command (single non-personal team) is a valid config.

        The guard must accept it as-is — ios must NOT be injected and the
        team set must be exactly {academy, command}.
        """
        self._write_config({
            "academy": _minimal_team_entry("academy"),
            "command": _minimal_team_entry("command"),
        })

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn(
            "command", teams,
            "command must be preserved in a valid academy+command config",
        )
        self.assertNotIn(
            "ios", teams,
            "ios must NOT be injected into a valid academy+command config",
        )
        self.assertEqual(
            set(teams.keys()), {"academy", "command"},
            "load_config() must not add or remove teams from a valid academy+command config",
        )

    def test_valid_academy_plus_mainevent_not_reseeded(self):
        """academy + mainevent (single-instance alias team) is a valid config.

        The guard must accept it as-is — ios must NOT be injected and the
        team set must be exactly {academy, mainevent}.
        """
        self._write_config({
            "academy": _minimal_team_entry("academy"),
            "mainevent": _minimal_team_entry("mainevent"),
        })

        result = aiteamforge_paths.load_config()
        teams = result["teams"]

        self.assertIn(
            "mainevent", teams,
            "mainevent must be preserved in a valid academy+mainevent config",
        )
        self.assertNotIn(
            "ios", teams,
            "ios must NOT be injected into a valid academy+mainevent config",
        )
        self.assertEqual(
            set(teams.keys()), {"academy", "mainevent"},
            "load_config() must not add or remove teams from a valid academy+mainevent config",
        )


# ---------------------------------------------------------------------------
# Direct unit tests for teams_satisfy_canonical_guard (XACA-0647 Task 005)
# ---------------------------------------------------------------------------

class TestTeamsSatisfyCanonicalGuard(unittest.TestCase):
    """Unit tests for the teams_satisfy_canonical_guard() helper.

    Verifies the four boundary cases: valid (academy + other), academy-alone,
    empty set, and missing-academy-but-has-other.
    """

    def setUp(self):
        from aiteamforge_paths import teams_satisfy_canonical_guard
        self._guard = teams_satisfy_canonical_guard

    def test_academy_plus_finance_personal_is_valid(self):
        """academy + finance-personal: no missing required, has non-required."""
        missing, has_other = self._guard({"academy", "finance-personal"})
        self.assertEqual(missing, frozenset(), "No required teams should be missing")
        self.assertTrue(has_other, "finance-personal should count as a non-required team")

    def test_academy_alone_has_no_non_required(self):
        """academy alone: no missing required but has_non_required is False."""
        missing, has_other = self._guard({"academy"})
        self.assertEqual(missing, frozenset(), "academy is present — nothing missing")
        self.assertFalse(has_other, "academy-alone should yield has_non_required=False")

    def test_empty_set_missing_required_and_no_non_required(self):
        """Empty set: academy is missing AND has_non_required is False."""
        missing, has_other = self._guard(set())
        self.assertEqual(missing, frozenset({"academy"}), "academy must be flagged as missing")
        self.assertFalse(has_other, "Empty set yields has_non_required=False")

    def test_finance_personal_only_missing_academy(self):
        """finance-personal only: academy is missing but has_non_required is True.

        Note (XACA-0705): teams_satisfy_canonical_guard() still returns
        missing_required={academy} for this case — the raw guard hasn't changed.
        What changed is that config_is_structurally_valid() no longer treats
        missing_required as a corruption signal. The guard's return values remain
        available for diagnostic logging.
        """
        missing, has_other = self._guard({"finance-personal"})
        self.assertEqual(missing, frozenset({"academy"}), "academy must be flagged as missing")
        self.assertTrue(has_other, "finance-personal counts as a non-required team")


# ---------------------------------------------------------------------------
# XACA-0705: config_is_structurally_valid() unit tests
#
# Locks the truth table for the shared predicate that encodes the validity rule
# used by BOTH load_config() and server.py _build_team_kanban_dirs().
#
# Truth table (per XACA-0705 spec):
#   {custom-instance-team}          has_schema=True  → VALID
#   {academy}                       has_schema=True  → corrupt
#   {}                              has_schema=True  → corrupt
#   {academy, ios, ...}             has_schema=True  → VALID
#   missing schema_version          has_schema=False → corrupt
# ---------------------------------------------------------------------------

class TestConfigIsStructurallyValid(unittest.TestCase):
    """XACA-0705: Unit tests for config_is_structurally_valid() truth table."""

    def test_custom_only_no_academy_with_schema_is_valid(self):
        """A custom-only config (no academy) with schema_version is VALID.

        This is the core consumer-install fix: a config with only a custom
        non-default team must NOT be treated as corrupt.
        """
        self.assertTrue(
            config_is_structurally_valid({"freelance-myproject-portal"}, has_schema=True),
            "Custom-only config (no academy) must be VALID",
        )

    def test_academy_alone_is_corrupt(self):
        """academy as the only team → corrupt (academy-alone corruption signature)."""
        self.assertFalse(
            config_is_structurally_valid({"academy"}, has_schema=True),
            "academy-alone must be corrupt",
        )

    def test_empty_teams_is_corrupt(self):
        """Empty teams → corrupt."""
        self.assertFalse(
            config_is_structurally_valid(set(), has_schema=True),
            "Empty teams must be corrupt",
        )

    def test_academy_plus_other_is_valid(self):
        """Normal dev box (academy + ios + ...) is VALID — unchanged from pre-XACA-0705."""
        self.assertTrue(
            config_is_structurally_valid({"academy", "ios", "firebase"}, has_schema=True),
            "Normal dev config (academy + ios + firebase) must be VALID",
        )

    def test_missing_schema_version_is_corrupt(self):
        """Missing schema_version (has_schema=False) → corrupt even with teams present."""
        self.assertFalse(
            config_is_structurally_valid({"academy", "ios"}, has_schema=False),
            "Missing schema_version must be corrupt",
        )

    def test_finance_personal_only_is_valid(self):
        """finance-personal only (no academy) with schema_version is VALID (XACA-0705)."""
        self.assertTrue(
            config_is_structurally_valid({"finance-personal"}, has_schema=True),
            "finance-personal-only config must be VALID after XACA-0705",
        )


# ---------------------------------------------------------------------------
# XACA-0794-005: Regression tests LOCKING the board-less alias contract.
#
# _BL is a DELIBERATE board-less alias (XACA-0727): it owns no kanban
# board of its own — 'command' is the operative kanban identity for Main Event
# cross-platform coordination. Its absent kanban_dir/working_dir is CORRECT BY
# DESIGN, not corruption. This premise has already been misread THREE times
# (the XACA-0724 gate spec, XACA-0794 itself which was filed to delete this
# entry, and would-be "cleanup" #4 if these tests didn't exist). These tests
# make a fourth misread structurally impossible to land silently.
#
# All tests here use tmp dirs / mock.patch.object(aiteamforge_paths,
# "load_config", ...) — never the real ~/.aiteamforge/team-paths.json. Reading
# (let alone writing) the real overlay from a unit test risks tripping the
# board-less-marker self-heal write path inside load_config() on a live
# developer machine.
# ---------------------------------------------------------------------------


def _board_less_overlay_config(mainevent_entry: dict | None = None) -> dict:
    """Build a minimal synthetic {schema_version, teams} config containing
    academy + command + a mainevent entry (defaults to the real DEFAULT_TEAMS
    shape, deep-copied so callers can't mutate the module-level constant)."""
    return {
        "schema_version": 3,
        "teams": {
            "academy": _minimal_team_entry("academy"),
            "command": _minimal_team_entry("command"),
            _BL: (
                copy.deepcopy(mainevent_entry)
                if mainevent_entry is not None
                else copy.deepcopy(DEFAULT_TEAMS[_BL])
            ),
        },
    }


class TestBoardLessAliasContract(unittest.TestCase):
    """Items 1-3, 5: the DEFAULT_TEAMS shape and accessor-raise contract."""

    def setUp(self):
        _seed_synthetic_board_less(self)

    # ── 1. Key ABSENCE (not just falsy value) ───────────────────────────────

    def test_board_less_alias_exists_in_default_teams(self):
        self.assertIn(_BL, DEFAULT_TEAMS)

    def test_board_less_alias_default_teams_no_kanban_dir_key(self):
        """The key itself must be absent — a bare `None` value is a DIFFERENT
        (legacy, pre-XACA-0794) shape covered separately below."""
        entry = DEFAULT_TEAMS[_BL]
        self.assertNotIn(
            "kanban_dir", entry,
            "board-less DEFAULT_TEAMS entry must have NO kanban_dir key at all",
        )

    def test_board_less_alias_default_teams_no_working_dir_key(self):
        entry = DEFAULT_TEAMS[_BL]
        self.assertNotIn(
            "working_dir", entry,
            "board-less DEFAULT_TEAMS entry must have NO working_dir key at all",
        )

    # ── 2. Explicit markers ──────────────────────────────────────────────────

    def test_board_less_alias_board_less_marker_is_true(self):
        entry = DEFAULT_TEAMS[_BL]
        self.assertIs(
            entry.get("board_less"), True,
            "board_less must be the Python bool True, not a truthy stand-in",
        )

    def test_board_less_alias_alias_of_is_command(self):
        entry = DEFAULT_TEAMS[_BL]
        self.assertEqual(entry.get("alias_of"), "command")

    # ── 3. Accessor raise contract ───────────────────────────────────────────

    def test_get_team_kanban_dir_board_less_alias_raises_keyerror_mentions_alias(self):
        cfg = _board_less_overlay_config()
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            with self.assertRaises(KeyError) as ctx:
                aiteamforge_paths.get_team_kanban_dir(_BL)
        msg = str(ctx.exception)
        self.assertIn(_BL, msg)
        self.assertIn("command", msg, "error message must name the alias target")

    def test_get_team_working_dir_board_less_alias_raises_keyerror_mentions_alias(self):
        cfg = _board_less_overlay_config()
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            with self.assertRaises(KeyError) as ctx:
                aiteamforge_paths.get_team_working_dir(_BL)
        msg = str(ctx.exception)
        self.assertIn(_BL, msg)
        self.assertIn("command", msg, "error message must name the alias target")

    # ── 5. Identity preserved (team_code / lcars_port) ──────────────────────

    def test_board_less_alias_team_code_is_mev(self):
        self.assertEqual(DEFAULT_TEAMS[_BL]["team_code"], _BL_CODE)

    def test_board_less_alias_lcars_port_is_in_its_own_single_port_band(self):
        """A board-less alias binds exactly ONE port (range 1) inside its own
        declared band, and that band must not overlap another team's band
        (the XACA-0463 / XACA-0806 collision class; the real alias, mainevent,
        was [8400,8401) until XACA-2015 retired it)."""
        entry = DEFAULT_TEAMS[_BL]
        self.assertEqual(entry["lcars_port"], 9990)
        self.assertEqual(entry["lcars_port_base"], 9990)
        self.assertEqual(entry["lcars_port_range"], 1)
        self.assertTrue(
            entry["lcars_port_base"] <= entry["lcars_port"] < entry["lcars_port_base"] + entry["lcars_port_range"],
            "lcars_port must fall inside the alias's own declared band",
        )
        for other_id, other in DEFAULT_TEAMS.items():
            if other_id == _BL:
                continue
            self.assertFalse(
                other["lcars_port_base"] <= entry["lcars_port"] < other["lcars_port_base"] + other["lcars_port_range"],
                f"the alias's port must not fall inside {other_id}'s band",
            )

    def test_get_team_lcars_port_board_less_alias_returns_its_own_port(self):
        """get_team_lcars_port() is NOT board-less-gated — a board-less alias
        still resolves its own port (it has an identity; it just has no board)."""
        cfg = _board_less_overlay_config()
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            self.assertEqual(aiteamforge_paths.get_team_lcars_port(_BL), 9990)


# ---------------------------------------------------------------------------
# Item 4: legacy (pre-XACA-0794) un-migrated overlay shapes must still raise
# the same clear KeyError. Guards tap-seeded consumer boxes that haven't run
# the board-less-marker backfill yet.
#
# All three shapes below carry NO board_less/alias_of markers — they simulate
# an overlay written before XACA-0794 existed. load_config() is mocked
# directly (rather than routed through a real config file + the self-heal
# backfill) specifically so these tests isolate the SENTINEL FALLBACK branch
# in get_team_kanban_dir()/get_team_working_dir(), independent of whether the
# auto-migration already ran.
# ---------------------------------------------------------------------------

# Mirrors aiteamforge_paths._ABSENT_SENTINELS exactly (module constant is not
# imported here so a future accidental edit to the sentinel tuple is visible
# as a NEW test failure rather than silently tracking the change).
_LEGACY_ABSENT_SHAPES = (None, "", "null")


class TestBoardLessLegacyFallback(unittest.TestCase):
    """Item 4: un-migrated (pre-XACA-0794) overlay shapes still raise cleanly."""

    def setUp(self):
        _seed_synthetic_board_less(self)

    def _legacy_entry(self, shape):
        """A pre-XACA-0794 mainevent entry: no board_less/alias_of markers,
        kanban_dir/working_dir set to one of the three legacy 'absent' shapes."""
        return {
            "team_code": _BL_CODE,
            "kanban_dir": shape,
            "working_dir": shape,
            "lcars_port": 9990,
            # Deliberately NO board_less / alias_of keys.
        }

    def test_legacy_kanban_dir_shapes_all_raise_keyerror(self):
        for shape in _LEGACY_ABSENT_SHAPES:
            with self.subTest(kanban_dir=repr(shape)):
                cfg = _board_less_overlay_config(self._legacy_entry(shape))
                with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
                    with self.assertRaises(KeyError) as ctx:
                        aiteamforge_paths.get_team_kanban_dir(_BL)
                self.assertIn("command", str(ctx.exception))

    def test_legacy_working_dir_shapes_all_raise_keyerror(self):
        for shape in _LEGACY_ABSENT_SHAPES:
            with self.subTest(working_dir=repr(shape)):
                cfg = _board_less_overlay_config(self._legacy_entry(shape))
                with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
                    with self.assertRaises(KeyError) as ctx:
                        aiteamforge_paths.get_team_working_dir(_BL)
                self.assertIn("command", str(ctx.exception))

    def test_legacy_entry_is_not_board_less_by_marker(self):
        """Sanity check on the fixture itself: the legacy entry has no marker,
        so team_is_board_less() is False and the KeyError above MUST be coming
        from the sentinel-normalization fallback, not the marker-first branch."""
        entry = self._legacy_entry(None)
        self.assertFalse(aiteamforge_paths.team_is_board_less(entry))


# ---------------------------------------------------------------------------
# Item 8: the board_less invariant itself — board_less=True must win even if
# a kanban_dir value is (erroneously) re-added to the entry. This is the
# guard against a future "cleanup" that re-populates kanban_dir on mainevent
# without also clearing board_less: the marker must be authoritative, not the
# value, so a stale/phantom path can never silently resolve.
# ---------------------------------------------------------------------------

class TestBoardLessInvariantWinsOverStaleValue(unittest.TestCase):
    """Item 8: board_less=True must override a re-added kanban_dir/working_dir."""

    def setUp(self):
        _seed_synthetic_board_less(self)

    def test_board_less_true_with_kanban_dir_value_still_raises(self):
        entry = {
            "team_code": _BL_CODE,
            "board_less": True,
            "alias_of": "command",
            # Erroneously re-added a real-looking path alongside the marker.
            "kanban_dir": "/tmp/synthetic-alias/dev-team/kanban",
            "lcars_port": 9990,
        }
        cfg = _board_less_overlay_config(entry)
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            with self.assertRaises(KeyError) as ctx:
                aiteamforge_paths.get_team_kanban_dir(_BL)
        self.assertIn("command", str(ctx.exception))

    def test_board_less_true_with_working_dir_value_still_raises(self):
        entry = {
            "team_code": _BL_CODE,
            "board_less": True,
            "alias_of": "command",
            "working_dir": "/tmp/synthetic-alias/dev-team",
            "lcars_port": 9990,
        }
        cfg = _board_less_overlay_config(entry)
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            with self.assertRaises(KeyError) as ctx:
                aiteamforge_paths.get_team_working_dir(_BL)
        self.assertIn("command", str(ctx.exception))


# ---------------------------------------------------------------------------
# Item 6: team-iterating consumers must skip the board-less alias cleanly
# rather than crashing (or, worse, silently collapsing their ENTIRE dynamic
# map to a hardcoded fallback because one KeyError escaped a bare comprehension
# — the exact bug XACA-0727 fixed in lcars-ui/server.py).
#
# build_team_code_map() never touches kanban_dir so it can't crash on
# mainevent by construction; it's exercised here only as a fast smoke check.
# The real coverage is server.py:_build_team_kanban_dirs() and
# kanban-backup.py:_get_team_kanban_dirs(), both loaded from their actual
# source files (hyphenated kanban-backup.py via importlib.util, mirroring the
# existing test_timepad_track_0620.py pattern) and exercised with their
# imported accessor names monkeypatched directly on the loaded module — never
# touching the real aiteamforge_paths.load_config() / real overlay file.
# ---------------------------------------------------------------------------

_REPO_ROOT = _HERE.parent


def _fake_iteration_fixture():
    """A minimal {list_teams, get_team_kanban_dir} pair simulating a config
    with academy + command + mainevent (board-less), for monkeypatching onto
    server.py / kanban-backup.py."""
    def fake_list_teams():
        return ["academy", "command", _BL]

    def fake_get_team_kanban_dir(team):
        if team == _BL:
            raise aiteamforge_paths._board_less_error(
                _BL, DEFAULT_TEAMS[_BL], "kanban_dir"
            )
        return Path(f"/tmp/xaca0794-fixture/{team}/kanban")

    return fake_list_teams, fake_get_team_kanban_dir


class TestBuildTeamCodeMapSurvivesBoardLess(unittest.TestCase):
    """Fast smoke check: build_team_code_map() never raises on mainevent and
    still routes it (board-less teams keep their identity/code — only the
    board-path accessors are gated)."""

    def setUp(self):
        _seed_synthetic_board_less(self)

    def test_build_team_code_map_does_not_raise_and_includes_board_less_alias(self):
        cfg = _board_less_overlay_config()
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            result = build_team_code_map()  # must not raise
        self.assertEqual(result.get(_BL_CODE), _BL)


class TestServerBuildTeamKanbanDirsSkipsBoardLess(unittest.TestCase):
    """Item 6: lcars-ui/server.py:_build_team_kanban_dirs() must skip
    mainevent without raising and without collapsing the whole map."""

    _server_mod = None
    _import_error = None

    @classmethod
    def setUpClass(cls):
        server_path = _REPO_ROOT / "lcars-ui" / "server.py"
        try:
            spec = importlib.util.spec_from_file_location(
                "xaca0794_server_under_test", str(server_path)
            )
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            cls._server_mod = mod
        except Exception as exc:  # pragma: no cover - environment-dependent
            cls._import_error = exc

    def setUp(self):
        _seed_synthetic_board_less(self)
        if self._server_mod is None:
            self.skipTest(f"lcars-ui/server.py could not be imported: {self._import_error!r}")

    def test_build_team_kanban_dirs_skips_board_less_alias_no_raise(self):
        fake_list_teams, fake_get_team_kanban_dir = _fake_iteration_fixture()
        fake_cfg = {
            "schema_version": 3,
            "teams": {"academy": {}, "command": {}, _BL: {}},
        }
        mod = self._server_mod
        with mock.patch.object(mod, "list_teams", fake_list_teams), \
             mock.patch.object(mod, "get_team_kanban_dir", fake_get_team_kanban_dir), \
             mock.patch.object(mod, "_aiteamforge_load_config", lambda: fake_cfg):
            result = mod._build_team_kanban_dirs()  # must not raise
        self.assertNotIn(_BL, result, "board-less alias must be skipped, not crash the map")
        self.assertIn("academy", result)
        self.assertIn("command", result)


class TestKanbanBackupSkipsBoardLess(unittest.TestCase):
    """Item 6: kanban-backup.py:_get_team_kanban_dirs() must skip mainevent
    without raising. kanban-backup.py has a hyphenated filename, so it is
    loaded via importlib.util.spec_from_file_location (same pattern as
    test_timepad_track_0620.py's _load_dispatcher())."""

    _backup_mod = None
    _import_error = None

    @classmethod
    def setUpClass(cls):
        backup_path = _REPO_ROOT / "kanban-backup.py"
        try:
            spec = importlib.util.spec_from_file_location(
                "xaca0794_kanban_backup_under_test", str(backup_path)
            )
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            cls._backup_mod = mod
        except Exception as exc:  # pragma: no cover - environment-dependent
            cls._import_error = exc

    def setUp(self):
        _seed_synthetic_board_less(self)
        if self._backup_mod is None:
            self.skipTest(f"kanban-backup.py could not be imported: {self._import_error!r}")

    def test_get_team_kanban_dirs_skips_board_less_alias_no_raise(self):
        fake_list_teams, fake_get_team_kanban_dir = _fake_iteration_fixture()
        mod = self._backup_mod
        with mock.patch.object(mod, "list_teams", fake_list_teams), \
             mock.patch.object(mod, "get_team_kanban_dir", fake_get_team_kanban_dir):
            result = mod._get_team_kanban_dirs()  # must not raise
        self.assertNotIn(_BL, result, "board-less alias must be skipped, not crash the map")
        self.assertIn("academy", result)
        self.assertIn("command", result)


# ---------------------------------------------------------------------------
# Item 7: _backfill_board_less_markers_on_disk() / apply_board_less_markers()
# must be STRICTLY ADDITIVE and IDEMPOTENT:
#   - a customized board-less team's other fields survive byte-for-byte
#   - other teams are untouched
#   - a second run is a byte-identical no-op
# ---------------------------------------------------------------------------

def _customized_board_less_entry() -> dict:
    """A mainevent entry with several fields customized away from
    DEFAULT_TEAMS, simulating a real per-machine overlay a user has hand-tuned
    (custom port, custom routed AI credential, custom copyright-style extra
    fields the backfill has never heard of).

    XACA-1184: the customized account was three flat anthropic_* keys until the
    trio was retired; it is now the nested ai.credential block that replaced
    them. Keeping a customized credential here is the point of the fixture —
    and the nesting strengthens it, since a structured block is the shape a
    naive "copy the scalars across" backfill would flatten or drop."""
    return {
        "team_code": _BL_CODE,
        "kanban_dir": None,
        "working_dir": None,
        "lcars_port": 9999,  # customized away from the 9990 default
        "ai": {
            "credential": {
                "engine_slug": "anthropic",
                "account_id": "custom-acct-id-123",
                "nickname": "Custom Alias Account",
                "env_var_name": "TEAM_SYNTHETIC_API_KEY",
            },
        },
        "copyright_holder": "Custom Holder LLC",  # arbitrary unknown-to-backfill field
        "copyright_year_start": 2024,
        # Deliberately NO board_less / alias_of — pre-XACA-0794 shape.
    }


class TestApplyBoardLessMarkersPure(unittest.TestCase):
    """Item 7 (pure-function half): apply_board_less_markers() in isolation,
    no disk I/O involved."""

    def setUp(self):
        _seed_synthetic_board_less(self)

    def test_apply_board_less_markers_is_additive(self):
        original = {
            "schema_version": 3,
            "teams": {
                "academy": _minimal_team_entry("academy"),
                _BL: _customized_board_less_entry(),
            },
        }
        upgraded = aiteamforge_paths.apply_board_less_markers(original)
        me = upgraded["teams"][_BL]

        self.assertIs(me["board_less"], True)
        self.assertEqual(me["alias_of"], "command")

        # Every customized field must survive byte-for-byte.
        original_me = original["teams"][_BL]
        for key in original_me:
            self.assertEqual(
                me[key], original_me[key],
                f"Field {key!r} must be preserved unchanged by the backfill",
            )

        # academy (a non-board-less team) must be completely untouched.
        self.assertEqual(upgraded["teams"]["academy"], original["teams"]["academy"])

    def test_apply_board_less_markers_does_not_mutate_input(self):
        original = {
            "schema_version": 3,
            "teams": {_BL: _customized_board_less_entry()},
        }
        snapshot = copy.deepcopy(original)
        aiteamforge_paths.apply_board_less_markers(original)
        self.assertEqual(original, snapshot, "Input config must not be mutated (pure function contract)")

    def test_apply_board_less_markers_second_run_is_idempotent(self):
        original = {
            "schema_version": 3,
            "teams": {
                "academy": _minimal_team_entry("academy"),
                _BL: _customized_board_less_entry(),
            },
        }
        once = aiteamforge_paths.apply_board_less_markers(original)
        twice = aiteamforge_paths.apply_board_less_markers(once)
        self.assertEqual(once, twice, "Second run over an already-migrated config must be a no-op")


class TestBoardLessBackfillOnDiskAdditiveIdempotent(unittest.TestCase):
    """Item 7 (disk half): _backfill_board_less_markers_on_disk(), driven
    through the real load_config() self-heal path against a temp config file
    — never the real ~/.aiteamforge/team-paths.json."""

    def setUp(self):
        _seed_synthetic_board_less(self)
        self._tmp = tempfile.mkdtemp(prefix="xaca0794_backfill_test_")
        self._config_path = os.path.join(self._tmp, "team-paths.json")
        _reset_module_cache()
        self._orig_env = os.environ.get("AITEAMFORGE_CONFIG")
        os.environ["AITEAMFORGE_CONFIG"] = self._config_path

    def tearDown(self):
        _reset_module_cache()
        if self._orig_env is None:
            os.environ.pop("AITEAMFORGE_CONFIG", None)
        else:
            os.environ["AITEAMFORGE_CONFIG"] = self._orig_env
        try:
            shutil.rmtree(self._tmp)
        except OSError:
            pass

    def _write_legacy_config(self) -> dict:
        cfg = {
            "schema_version": 3,
            "teams": {
                "academy": _minimal_team_entry("academy"),
                "command": _minimal_team_entry("command"),
                _BL: _customized_board_less_entry(),
            },
        }
        with open(self._config_path, "w", encoding="utf-8") as fh:
            json.dump(cfg, fh, indent=2)
        return cfg

    def test_backfill_on_disk_preserves_customized_fields(self):
        original = self._write_legacy_config()

        result = aiteamforge_paths.load_config()  # triggers the on-disk backfill
        me = result["teams"][_BL]

        self.assertIs(me.get("board_less"), True)
        self.assertEqual(me.get("alias_of"), "command")
        for key in original["teams"][_BL]:
            self.assertEqual(
                me[key], original["teams"][_BL][key],
                f"Field {key!r} must survive the on-disk backfill unchanged",
            )
        # academy / command untouched.
        self.assertEqual(result["teams"]["academy"], original["teams"]["academy"])
        self.assertEqual(result["teams"]["command"], original["teams"]["command"])

    def test_backfill_on_disk_second_run_is_byte_identical_noop(self):
        self._write_legacy_config()

        aiteamforge_paths.load_config()  # first pass: performs the on-disk backfill
        with open(self._config_path, encoding="utf-8") as fh:
            after_first = fh.read()

        _reset_module_cache()  # force a fresh read + backfill-check cycle
        aiteamforge_paths.load_config()  # second pass: must be a no-op
        with open(self._config_path, encoding="utf-8") as fh:
            after_second = fh.read()

        self.assertEqual(
            after_first, after_second,
            "A second backfill pass over an already-migrated config must not touch the file again",
        )


# ---------------------------------------------------------------------------
# Small direct-unit coverage of the board-less predicate helpers themselves,
# so a future edit to their matching semantics (e.g. accepting a truthy
# non-True value, or dropping the DEFAULT_TEAMS alias_of fallback) shows up
# as a failing test here rather than only downstream.
# ---------------------------------------------------------------------------

class TestBoardLessHelperPredicates(unittest.TestCase):

    def setUp(self):
        _seed_synthetic_board_less(self)

    def test_team_is_board_less_true_for_explicit_marker(self):
        self.assertTrue(aiteamforge_paths.team_is_board_less({"board_less": True}))

    def test_team_is_board_less_false_when_key_absent(self):
        self.assertFalse(aiteamforge_paths.team_is_board_less({}))

    def test_team_is_board_less_false_for_truthy_non_true_value(self):
        """Guards against a stringly-typed 'true' (e.g. JSON round-tripped
        through a shell layer) being silently accepted as the marker."""
        self.assertFalse(aiteamforge_paths.team_is_board_less({"board_less": "true"}))
        self.assertFalse(aiteamforge_paths.team_is_board_less({"board_less": 1}))

    def test_board_less_alias_of_uses_explicit_value_when_present(self):
        self.assertEqual(
            aiteamforge_paths.board_less_alias_of(_BL, {"alias_of": "command"}),
            "command",
        )

    def test_board_less_alias_of_falls_back_to_default_teams(self):
        """An entry with no explicit alias_of still resolves via DEFAULT_TEAMS
        — this is what keeps the legacy (un-migrated) fallback's error message
        helpful even before the marker backfill has run."""
        self.assertEqual(
            aiteamforge_paths.board_less_alias_of(_BL, {}),
            "command",
        )

    def test_board_less_alias_of_none_for_non_alias_team(self):
        self.assertIsNone(aiteamforge_paths.board_less_alias_of("academy", {}))


# ---------------------------------------------------------------------------
# XACA-0794-008 / -009 / -012: the SHARED on-disk rewrite helper.
#
# All three self-heal passes (A.1 backfill, contract scrub, board-less markers)
# now route through _rewrite_config_on_disk / _atomic_write_json. These tests pin
# the three properties that were broken in all three cloned copies, and they drive
# the real load_config() self-heal path against a temp config — never the real
# ~/.aiteamforge/team-paths.json.
#
# Each property is asserted against MORE THAN ONE pass where practical, because the
# whole point of the refactor is that the passes no longer have independent write
# paths that could regress separately.
# ---------------------------------------------------------------------------

class TestSharedOnDiskRewriteContract(unittest.TestCase):

    def setUp(self):
        _seed_synthetic_board_less(self)
        self._tmp = tempfile.mkdtemp(prefix="xaca0794_rewrite_test_")
        self._config_path = os.path.join(self._tmp, "team-paths.json")
        _reset_module_cache()
        self._orig_env = os.environ.get("AITEAMFORGE_CONFIG")
        os.environ["AITEAMFORGE_CONFIG"] = self._config_path

    def tearDown(self):
        _reset_module_cache()
        if self._orig_env is None:
            os.environ.pop("AITEAMFORGE_CONFIG", None)
        else:
            os.environ["AITEAMFORGE_CONFIG"] = self._orig_env
        try:
            shutil.rmtree(self._tmp)
        except OSError:
            pass

    def _write_config(self, path=None, *, with_scrub_violation=False) -> dict:
        """A config that still needs the board-less backfill (mainevent lacks markers).

        with_scrub_violation additionally seeds a bare "freelance" key, which makes
        the CONTRACT SCRUB pass fire too — letting a test prove the property holds
        for a pre-existing pass, not just the new one.
        """
        teams = {
            "academy": _minimal_team_entry("academy"),
            "command": _minimal_team_entry("command"),
            _BL: _customized_board_less_entry(),
        }
        if with_scrub_violation:
            teams["freelance"] = _minimal_team_entry("freelance")
        cfg = {"schema_version": 3, "teams": teams}
        with open(path or self._config_path, "w", encoding="utf-8") as fh:
            json.dump(cfg, fh, indent=2)
        return cfg

    def _assert_rewrite_happened(self, path=None):
        with open(path or self._config_path, encoding="utf-8") as fh:
            on_disk = json.load(fh)
        self.assertIs(
            on_disk["teams"][_BL].get("board_less"), True,
            "precondition: the self-heal pass must actually have rewritten the file",
        )

    # -- XACA-0794-008: file mode ------------------------------------------

    def test_rewrite_preserves_0600_mode(self):
        """A 0600 config must not silently widen to 0644 on self-heal.

        The tmp file was created under the process umask and os.replace() carried
        that mode onto the config. team-paths.json holds per-team Anthropic account
        ids and API-key env-var names, so this was a real permission regression.
        """
        self._write_config()
        os.chmod(self._config_path, 0o600)

        aiteamforge_paths.load_config()  # triggers the on-disk backfill

        self._assert_rewrite_happened()
        mode = stat.S_IMODE(os.stat(self._config_path).st_mode)
        self.assertEqual(
            mode, 0o600,
            f"config mode must survive the rewrite; got {oct(mode)} (expected 0o600)",
        )

    def test_rewrite_preserves_0640_mode_through_contract_scrub(self):
        """Same property, exercised through a PRE-EXISTING pass (the contract scrub),
        proving the fix is central rather than local to the new board-less pass."""
        self._write_config(with_scrub_violation=True)
        os.chmod(self._config_path, 0o640)

        result = aiteamforge_paths.load_config()

        self.assertNotIn(
            "freelance", result["teams"],
            "precondition: the contract scrub must actually have fired",
        )
        mode = stat.S_IMODE(os.stat(self._config_path).st_mode)
        self.assertEqual(mode, 0o640, f"got {oct(mode)} (expected 0o640)")

    # -- XACA-0794-009: symlinked config ------------------------------------

    def test_rewrite_through_symlink_keeps_symlink_and_updates_target(self):
        """os.replace(tmp, link) would replace the LINK with a regular file and
        orphan the real target. The write must follow the link."""
        real_path = os.path.join(self._tmp, "real-team-paths.json")
        self._write_config(path=real_path)
        os.symlink(real_path, self._config_path)

        aiteamforge_paths.load_config()  # triggers the on-disk backfill

        # The config path must STILL be a symlink...
        self.assertTrue(
            os.path.islink(self._config_path),
            "the symlink was replaced by a regular file — the real target is orphaned",
        )
        self.assertEqual(os.path.realpath(self._config_path), os.path.realpath(real_path))

        # ...and the REAL file behind it must carry the update.
        with open(real_path, encoding="utf-8") as fh:
            on_disk = json.load(fh)
        self.assertIs(
            on_disk["teams"][_BL].get("board_less"), True,
            "the symlink target did not receive the rewrite",
        )

    def test_rewrite_through_symlink_preserves_target_mode(self):
        """008 and 009 must hold TOGETHER: the mode preserved is the real file's."""
        real_path = os.path.join(self._tmp, "real-team-paths.json")
        self._write_config(path=real_path)
        os.chmod(real_path, 0o600)
        os.symlink(real_path, self._config_path)

        aiteamforge_paths.load_config()

        self.assertTrue(os.path.islink(self._config_path))
        mode = stat.S_IMODE(os.stat(real_path).st_mode)
        self.assertEqual(mode, 0o600, f"got {oct(mode)} (expected 0o600)")

    def test_no_tmp_files_left_behind(self):
        """The atomic write must not litter .tmp.<pid> files next to the config."""
        self._write_config()
        aiteamforge_paths.load_config()

        leftovers = [n for n in os.listdir(self._tmp) if ".tmp." in n]
        self.assertEqual(leftovers, [], f"tmp files left behind: {leftovers}")

    # -- XACA-0794-012: lock file identity ----------------------------------

    def test_lock_file_is_not_unlinked_under_the_held_lock(self):
        """The passes used to unlink the lock file while STILL holding the flock, so a
        racing process could create a fresh lock inode and both would 'hold' the lock.
        The lock must survive the rewrite — a lock's job is to have a stable identity.
        """
        self._write_config()
        aiteamforge_paths.load_config()  # triggers the on-disk backfill

        self._assert_rewrite_happened()
        lock_path = os.path.join(self._tmp, "team-paths.json.lock")
        self.assertTrue(
            os.path.exists(lock_path),
            "lock file was unlinked — mutual exclusion is not guaranteed against a racing process",
        )

    def test_lock_is_taken_on_the_resolved_path_not_the_symlink(self):
        """Two processes reaching the same config, one via a symlink and one via the
        real path, must contend for the SAME lock inode."""
        real_path = os.path.join(self._tmp, "real-team-paths.json")
        self._write_config(path=real_path)
        os.symlink(real_path, self._config_path)

        aiteamforge_paths.load_config()

        self.assertTrue(
            os.path.exists(os.path.join(self._tmp, "real-team-paths.json.lock")),
            "lock must be taken on the resolved target, not on the symlink name",
        )

    # -- the self-heal itself still works ------------------------------------

    def test_rewrite_is_still_idempotent_after_refactor(self):
        """Guard against the refactor breaking the skip-fast no-op property."""
        self._write_config()
        aiteamforge_paths.load_config()
        with open(self._config_path, encoding="utf-8") as fh:
            after_first = fh.read()

        _reset_module_cache()
        aiteamforge_paths.load_config()
        with open(self._config_path, encoding="utf-8") as fh:
            after_second = fh.read()

        self.assertEqual(after_first, after_second)


# ---------------------------------------------------------------------------
# XACA-0794-011: shell/Python parity for the board-less alias fallback.
#
# _kb_board_less_alias_of() returned 0 with EMPTY output when an overlay carried
# board_less=true but no alias_of, so the caller's error message lost its "use
# 'command' instead" guidance. Python's board_less_alias_of() falls back to
# DEFAULT_TEAMS in exactly that case. These tests pin the two halves together by
# actually SOURCING kanban-helpers.sh under zsh and calling the function.
# ---------------------------------------------------------------------------

class TestShellBoardLessAliasFallbackParity(unittest.TestCase):

    HELPERS = Path(__file__).resolve().parent.parent / "kanban-helpers.sh"

    def setUp(self):
        _seed_synthetic_board_less(self)
        if shutil.which("zsh") is None:
            self.skipTest("zsh not available")
        if not self.HELPERS.is_file():
            self.skipTest(f"kanban-helpers.sh not found at {self.HELPERS}")
        self._tmp = tempfile.mkdtemp(prefix="xaca0794_shellparity_")

    def tearDown(self):
        try:
            shutil.rmtree(self._tmp)
        except OSError:
            pass

    def _run_alias_of(self, overlay: dict, team: str = _BL):
        """Source kanban-helpers.sh under zsh against a temp overlay and echo
        _kb_board_less_alias_of's stdout + exit status."""
        import subprocess

        cfg_path = os.path.join(self._tmp, "team-paths.json")
        with open(cfg_path, "w", encoding="utf-8") as fh:
            json.dump(overlay, fh, indent=2)

        script = (
            f'export AITEAMFORGE_CONFIG="{cfg_path}"\n'
            'export KB_TEAM=academy KB_TERMINAL=agent\n'
            f'source "{self.HELPERS}" >/dev/null 2>&1\n'
            f'_out=$(_kb_board_less_alias_of "{team}"); _rc=$?\n'
            'printf "%s|%s" "$_out" "$_rc"\n'
        )
        proc = subprocess.run(
            ["zsh", "-c", script], capture_output=True, text=True, timeout=120,
        )
        out, _, rc = proc.stdout.rpartition("|")
        return out.strip(), rc.strip()

    def _overlay(self, mainevent_entry: dict) -> dict:
        return {
            "schema_version": 3,
            "teams": {
                "academy": _minimal_team_entry("academy"),
                "command": _minimal_team_entry("command"),
                _BL: mainevent_entry,
            },
        }

    def test_alias_falls_back_to_builtin_when_overlay_omits_alias_of(self):
        """board_less=true with NO alias_of: both halves fall back to the built-in
        table. XACA-2015: the shell's built-in table is now EMPTY (mainevent, its
        only row, is retired), while the synthetic id is a Python-only default
        injected for this test -- so the shell reports board-less with NO target,
        and Python agrees once the id is not a built-in default."""
        entry = {"team_code": _BL_CODE, "board_less": True}  # no alias_of
        out, rc = self._run_alias_of(self._overlay(entry))

        self.assertEqual(rc, "0", "board-less team must still be reported as board-less")
        self.assertEqual(out, "", "no built-in shell alias exists for the synthetic id")
        # Parity: with the id NOT a built-in default, Python also yields no target.
        with mock.patch.dict(DEFAULT_TEAMS, clear=False):
            DEFAULT_TEAMS.pop(_BL, None)
            self.assertIsNone(aiteamforge_paths.board_less_alias_of(_BL, entry))
        # And with the synthetic Python default present, the Python fallback resolves it.
        self.assertEqual(aiteamforge_paths.board_less_alias_of(_BL, entry), "command")

    def test_alias_falls_back_when_overlay_alias_of_is_null(self):
        """A JSON null alias_of is one of the _ABSENT_SENTINELS — same fallback."""
        entry = {"team_code": _BL_CODE, "board_less": True, "alias_of": None}
        out, rc = self._run_alias_of(self._overlay(entry))

        self.assertEqual(rc, "0")
        self.assertEqual(out, "", "no built-in shell alias exists for the synthetic id")
        with mock.patch.dict(DEFAULT_TEAMS, clear=False):
            DEFAULT_TEAMS.pop(_BL, None)
            self.assertIsNone(aiteamforge_paths.board_less_alias_of(_BL, entry))
        self.assertEqual(aiteamforge_paths.board_less_alias_of(_BL, entry), "command")

    def test_explicit_overlay_alias_of_still_wins(self):
        """The marker remains authoritative when it DOES carry a target."""
        entry = {"team_code": _BL_CODE, "board_less": True, "alias_of": "command"}
        out, rc = self._run_alias_of(self._overlay(entry))

        self.assertEqual(rc, "0")
        self.assertEqual(out, "command")

    def test_non_board_less_team_returns_nonzero(self):
        """A normal team must NOT be reported as a board-less alias."""
        out, rc = self._run_alias_of(
            self._overlay(_customized_board_less_entry()), team="academy",
        )
        self.assertEqual(rc, "1")
        self.assertEqual(out, "")


# ---------------------------------------------------------------------------
# XACA-0806: mainevent per-project port registration + the explicit-band-
# beats-heuristic ordering fix in _resolve_template_band().
#
# Ticket recap: mainevent-startup.sh's shell fallback previously allocated
# per-project LCARS ports from [8510, 8599] — squatting inside freelance's
# canonical band [8500, 8600). Subitem 2 registered 5 seeded mainevent-<project>
# instances and declared _TEMPLATE_PORT_BANDS["mainevent"] = (8401, 19).
# Subitem 3 fixed a shadowing bug: _resolve_template_band() used to run its
# strip-dash tolerant lookup BEFORE consulting _TEMPLATE_PORT_BANDS, so an
# UNSEEDED "mainevent-<project>" would resolve to the bare "mainevent" alias's
# OWN band (8400, 1) instead of the per-project band (8401, 19) — silently
# donating the board-less alias's port to an arbitrary per-project child.
# ---------------------------------------------------------------------------

class TestResolveTemplateBandExplicitBeatsHeuristic(unittest.TestCase):
    """XACA-0806 subitem 3 ordering regression, re-pointed at a SYNTHETIC template.

    The original subject was "mainevent" (a bare board-less DEFAULT_TEAMS row AND
    a separate _TEMPLATE_PORT_BANDS per-project band). XACA-2015 retired it, so
    the ordering rule it guards -- an explicit _TEMPLATE_PORT_BANDS declaration is
    authoritative and must beat the strip-dash heuristic -- is kept alive with a
    synthetic template that has the same shape.
    """

    def test_explicit_band_beats_bare_entry_for_unseeded_instance(self):
        """_resolve_template_band('synthtpl-<unseeded>') MUST return the explicit
        per-project band, NOT the bare 'synthtpl' row's own band via strip-dash.

        DO NOT "simplify" _resolve_template_band()'s step ordering back to
        strip-dash-before-explicit-band: that ordering IS the bug this guards.
        """
        bare = {"team_code": "STP", "lcars_port": 9900, "lcars_port_base": 9900,
                "lcars_port_range": 1}
        with mock.patch.dict(DEFAULT_TEAMS, {"synthtpl": bare}), \
             mock.patch.dict(aiteamforge_paths._TEMPLATE_PORT_BANDS, {"synthtpl": (9901, 19)}):
            self.assertNotIn("synthtpl-somefutureproject", DEFAULT_TEAMS)
            self.assertEqual(
                aiteamforge_paths._resolve_template_band("synthtpl-somefutureproject"),
                (9901, 19),
                "an unseeded instance must resolve via the explicit "
                "_TEMPLATE_PORT_BANDS declaration, not the bare row's own band",
            )
            # The bare id itself still resolves by direct key (step 1).
            self.assertEqual(
                aiteamforge_paths._resolve_template_band("synthtpl"), (9900, 1),
            )

    def test_finance_legal_medical_absent_from_template_port_bands(self):
        """finance/legal/medical are DELIBERATELY absent from
        _TEMPLATE_PORT_BANDS (XACA-0643) -- they resolve via their seeded
        *-instance entries in DEFAULT_TEAMS instead."""
        for base_template in ("finance", "legal", "medical"):
            self.assertNotIn(
                base_template, aiteamforge_paths._TEMPLATE_PORT_BANDS,
                f"'{base_template}' must stay OUT of _TEMPLATE_PORT_BANDS -- "
                "it resolves via its seeded *-instance entry, not a declared band",
            )

    def test_finance_legal_medical_bands_unaffected_by_reordering(self):
        """The explicit-band-before-strip-dash reordering must be a no-op for
        templates with NO _TEMPLATE_PORT_BANDS entry."""
        self.assertEqual(
            aiteamforge_paths._resolve_template_band("finance-personal"), (8360, 10),
        )
        self.assertEqual(
            aiteamforge_paths._resolve_template_band("legal-coparenting"), (8320, 10),
        )
        self.assertEqual(
            aiteamforge_paths._resolve_template_band("medical-general"), (8340, 10),
        )

    def test_freelance_band_unaffected_by_reordering(self):
        """freelance IS in _TEMPLATE_PORT_BANDS (8500, 100) and has NO bare
        DEFAULT_TEAMS entry -- the reordering must not change its resolution."""
        self.assertEqual(
            aiteamforge_paths._resolve_template_band("freelance"), (8500, 100),
        )
        self.assertEqual(
            aiteamforge_paths._resolve_template_band("freelance-someclient-someproject"),
            (8500, 100),
        )


class TestMainEventRetiredReservation(unittest.TestCase):
    """XACA-2015: the NEW truth for what used to be the mainevent contract.

    The board-less "mainevent" alias and its five mainevent-<project> rows are no
    longer DEFAULT_TEAMS rows. Their ids, codes and port bands are RESERVED in
    RETIRED_TEAMS, item-prefix routing for history is kept, and the board-less
    machinery still honours a stale overlay that carries the markers.
    """

    _RETIRED_INSTANCES = (
        "mainevent-dev-team",
        "mainevent-maineventapp-ios",
        "mainevent-maineventapp-android",
        "mainevent-maineventapp-functions",
        "mainevent-maineventwrapper-ios",
    )

    def test_bare_mainevent_is_retired_not_live(self):
        self.assertNotIn("mainevent", DEFAULT_TEAMS)
        retired = aiteamforge_paths.RETIRED_TEAMS["mainevent"]
        # Same identity and band the removed row carried.
        self.assertEqual(retired["team_code"], "MEV")
        self.assertEqual(retired["lcars_port_base"], 8400)
        self.assertEqual(retired["lcars_port_range"], 1)
        self.assertTrue(aiteamforge_paths.is_retired_team_id("mainevent"))
        self.assertEqual(get_team_from_code("MEV", config={"teams": {}}), "mainevent")

    def test_five_per_project_instances_are_retired_not_live(self):
        for instance in self._RETIRED_INSTANCES:
            with self.subTest(instance=instance):
                self.assertNotIn(instance, DEFAULT_TEAMS)
                self.assertIn(instance, aiteamforge_paths.RETIRED_TEAMS)
                self.assertTrue(aiteamforge_paths.is_retired_team_id(instance))

    def test_per_project_instances_share_the_reserved_8401_band_with_unique_codes(self):
        """Each retired per-project row reserves the XACA-0806 band [8401, 8420),
        and no two share a team code (item-prefix routing stays unambiguous)."""
        codes = []
        for instance in self._RETIRED_INSTANCES:
            entry = aiteamforge_paths.RETIRED_TEAMS[instance]
            self.assertEqual((entry["lcars_port_base"], entry["lcars_port_range"]), (8401, 19))
            codes.append(entry["team_code"])
        self.assertEqual(len(codes), len(set(codes)), f"duplicate retired team codes: {codes}")
        self.assertIn((8401, 19), aiteamforge_paths.retired_port_bands())
        self.assertIn((8400, 1), aiteamforge_paths.retired_port_bands())

    def test_retired_ids_resolve_no_template_band(self):
        """They are not live: no band resolves (so no new instance can be allocated
        inside a reserved band), including an unseeded mainevent-<project>."""
        self.assertNotIn("mainevent", aiteamforge_paths._TEMPLATE_PORT_BANDS)
        for template_id in ("mainevent", "mainevent-somefutureproject", *self._RETIRED_INSTANCES):
            with self.subTest(template_id=template_id):
                with self.assertRaises(ValueError):
                    aiteamforge_paths._resolve_template_band(template_id)

    def test_item_prefix_routing_for_history_is_kept(self):
        code_map = build_team_code_map(config={"teams": {}})
        self.assertEqual(code_map["MEV"], "mainevent")
        for instance in self._RETIRED_INSTANCES:
            code = aiteamforge_paths.RETIRED_TEAMS[instance]["team_code"]
            self.assertEqual(code_map[code], instance)

    def test_stale_overlay_mainevent_row_still_resolves_as_board_less(self):
        """An old per-machine overlay may still carry the mainevent row with its
        explicit markers: the board-less machinery is deliberately kept, so the
        accessors still raise the clear alias KeyError (not a corruption error)."""
        cfg = {
            "schema_version": 3,
            "teams": {
                "academy": _minimal_team_entry("academy"),
                "command": _minimal_team_entry("command"),
                "mainevent": {"team_code": "MEV", "lcars_port": 8400,
                              "board_less": True, "alias_of": "command"},
            },
        }
        with mock.patch.object(aiteamforge_paths, "load_config", return_value=cfg):
            with self.assertRaises(KeyError) as ctx:
                aiteamforge_paths.get_team_kanban_dir("mainevent")
            self.assertIn("command", str(ctx.exception))
            self.assertEqual(aiteamforge_paths.get_team_lcars_port("mainevent"), 8400)


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

if __name__ == "__main__":
    unittest.main(verbosity=2)
