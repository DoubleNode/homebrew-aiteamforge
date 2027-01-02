#!/usr/bin/env python3
"""
team_series.py -- the ONE place a board's `series` (item-id prefix) is derived (XACA-1987).

Stdlib only, py3.9-safe. Ships to the tap as share/kanban-hooks/team_series.py via sync-tap.sh's
kanban-hooks/*.py glob, next to aiteamforge_paths.py, which it imports.

WHY THIS EXISTS
  board.json `series` is "X" + the registry team_code (XACA-1163 invariant). Three tap installer
  sites built it as "X" + the first 3 letters of the TEAM ID instead, so spacedock got XSPA while
  the registry says SDK (XSDK), and command/richmond/legal-coparenting drifted the same way. The
  ids minted under the wrong prefix cannot be routed by kb-* (_kb_get_team_from_code knows XSDK,
  not XSPA). Every installer now asks this module, and this module asks only the registry.

THE RULE
  expected_series(ids) tries each id in order through aiteamforge_paths.get_team_code() over the
  NON-mutating read_config_view(). The first non-empty, well-formed code wins. No code => ""
  and the caller writes NO `series` key (readers fall back correctly on a missing key; an empty
  string is unsafe: import_issue.py would mint "-0001"). It never derives anything from a team id.

CLI
  team_series.py prefix <team-id> [<fallback-id> ...]
      stdout: X<CODE>, rc 0.  No registry code: stdout empty, reason on stderr, rc 3.
      rc 2: usage error, or aiteamforge_paths could not be imported.
  team_series.py check [--team <team-id>]
      Doctor check (read-only). One tab-separated line per board: STATUS<TAB>team<TAB>message,
      STATUS in PASS | INFO | WARN | FAIL.
        PASS  series == X<team_code>
        INFO  no `series` key, or the team has no registry code (nothing to compare)
        FAIL  series disagrees with the registry and the board has ZERO minted items
              (safe to repair: kb-series-guard --backfill)
        WARN  series disagrees and ids are already minted (needs a human decision; ids are
              never rewritten by tooling), or the board could not be read
      rc 0 = no FAIL and no WARN, 3 = WARN only, 1 = at least one FAIL, 2 = usage/registry error.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

_HERE = Path(__file__).resolve().parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

# A code is interpolated into sed expressions and JSON by the shell installers; anything outside
# this shape is treated as "no code" (fail loud), never passed through.
_CODE_RE = re.compile(r"^[A-Z0-9]{2,6}$")
_ID_RE = re.compile(r"^([A-Za-z0-9]+)-\d+")

RC_OK = 0
RC_FAIL = 1
RC_USAGE = 2
RC_NO_CODE = 3  # `prefix`: no registry code.  `check`: WARN only.


def _paths():
    import aiteamforge_paths  # noqa: WPS433 (deliberate late import: rc 2 on failure)
    return aiteamforge_paths


def expected_series(team_ids, *, config=None, paths_mod=None) -> str:
    """Return "X" + the registry team_code for the first id that has one, else ""."""
    paths_mod = paths_mod or _paths()
    if config is None:
        config = paths_mod.read_config_view()
    for team_id in team_ids:
        if not team_id:
            continue
        try:
            code = paths_mod.get_team_code(team_id, config=config) or ""
        except Exception:  # an unreadable entry is "no code", never a guess
            code = ""
        if _CODE_RE.match(code):
            return "X" + code
    return ""


def minted_prefixes(board: dict):
    """Distinct prefixes in backlog[].id, or None when backlog is not a list (cannot tell)."""
    backlog = board.get("backlog", [])
    if backlog is None:
        backlog = []
    if not isinstance(backlog, list):
        return None
    found = set()
    for item in backlog:
        item_id = item.get("id", "") if isinstance(item, dict) else ""
        m = _ID_RE.match(item_id) if isinstance(item_id, str) else None
        if m:
            found.add(m.group(1))
    return sorted(found)


def classify_board(board: dict, expected: str):
    """Return (STATUS, message) for one board against its expected series."""
    if not expected:
        return "INFO", "no team_code in the registry, so there is no expected series to check"
    if "series" not in board:
        return "INFO", f"no series key (readers fall back to {expected}); nothing to fix"
    series = board.get("series")
    if series == expected:
        return "PASS", f"series {series} matches the registry"
    minted = minted_prefixes(board)
    if minted is None:
        return "WARN", (f"series {series!r} != registry {expected}, and backlog is not a list, "
                        "so minted ids could not be counted; inspect the board by hand")
    if not minted:
        return "FAIL", (f"series {series!r} != registry {expected} on a board with no items; "
                        "repair: kb-series-guard --backfill")
    return "WARN", (f"series {series!r} != registry {expected}, and ids are already minted under "
                    f"{', '.join(minted)}; needs a human decision (tooling never rewrites an id)")


def _board_file(paths_mod, team_id: str, config: dict):
    entry = (config.get("teams") or {}).get(team_id)
    if isinstance(entry, dict) and (paths_mod.team_is_board_less(entry)
                                    or entry.get("kanban_dir") in paths_mod._ABSENT_SENTINELS):
        return None
    return paths_mod.get_team_kanban_dir(team_id, config=config) / f"{team_id}-board.json"


def check(team=None, *, out=sys.stdout, paths_mod=None) -> int:
    paths_mod = paths_mod or _paths()
    config = paths_mod.read_config_view()
    teams = sorted(paths_mod.list_teams(config=config))
    if team is not None:
        if team not in teams:
            print(f"team_series: unknown team id {team!r}", file=sys.stderr)
            return RC_USAGE
        teams = [team]
    worst = RC_OK
    for team_id in teams:
        try:
            board_file = _board_file(paths_mod, team_id, config)
        except Exception as exc:
            out.write(f"WARN\t{team_id}\tkanban_dir could not be resolved ({exc}); not checked\n")
            worst = worst or RC_NO_CODE
            continue
        if board_file is None or not board_file.is_file():
            continue  # board-less alias, or not provisioned on this machine
        try:
            board = json.loads(board_file.read_text(encoding="utf-8"))
            if not isinstance(board, dict):
                raise ValueError(f"board is a JSON {type(board).__name__}, not an object")
        except (OSError, ValueError) as exc:
            out.write(f"WARN\t{team_id}\tboard {board_file} could not be read ({exc}); not checked\n")
            worst = worst or RC_NO_CODE
            continue
        status, msg = classify_board(board, expected_series([team_id], config=config,
                                                            paths_mod=paths_mod))
        out.write(f"{status}\t{team_id}\t{msg}\n")
        if status == "FAIL":
            worst = RC_FAIL
        elif status == "WARN" and worst == RC_OK:
            worst = RC_NO_CODE
    return worst


def main(argv) -> int:
    if not argv or argv[0] not in ("prefix", "check"):
        print((__doc__ or "").split("CLI", 1)[-1].rstrip(), file=sys.stderr)
        return RC_USAGE
    try:
        paths_mod = _paths()
    except Exception as exc:
        print(f"team_series: cannot import aiteamforge_paths from {_HERE}: {exc}", file=sys.stderr)
        return RC_USAGE
    if argv[0] == "prefix":
        ids = argv[1:]
        if not ids:
            print("usage: team_series.py prefix <team-id> [<fallback-id> ...]", file=sys.stderr)
            return RC_USAGE
        series = expected_series(ids, paths_mod=paths_mod)
        if not series:
            print(f"team_series: no registry team_code for {' / '.join(ids)}; writing no series "
                  "rather than guessing one from the team id (XACA-1987)", file=sys.stderr)
            return RC_NO_CODE
        print(series)
        return RC_OK
    rest = argv[1:]
    team = None
    if rest[:1] == ["--team"] and len(rest) == 2:
        team = rest[1]
    elif rest:
        print("usage: team_series.py check [--team <team-id>]", file=sys.stderr)
        return RC_USAGE
    return check(team, paths_mod=paths_mod)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
