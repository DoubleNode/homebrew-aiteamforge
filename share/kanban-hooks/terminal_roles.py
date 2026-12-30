#!/usr/bin/env python3
"""
terminal_roles.py -- default routing roles + coordinator for board.terminals (XACA-1865).

Stdlib only, py3.9-safe. The release orchestrator (XACA-1542/1543) only routes work to a terminal whose
board.terminals.<name>.roles is a non-empty list, and coordinator mode needs a terminal that is never routed to
(coordinatorOnly:true, or empty roles). A board created by kb-init-team, kb-freelance or the tap installer had
no roles at all, so the orchestrator had no worker seats on any consumer team (fleet audit 2026-11-17).

DEFAULTS live in the team templates, share/teams/<team>.conf (shell-sourceable, parsed here as text):

    AGENT_ROLES_<terminal>="code,test"     roles for one terminal (subset of code|test|docs|ui)
    AGENT_COORDINATOR="<terminal>"         the terminal seeded coordinatorOnly:true, roles:[]

A template with neither key ships role-less (XACA-1865-001 decision A): nothing is seeded and the doctor row
WARNs. A malformed template (unknown role, a key for a terminal not in TEAM_AGENTS, roles on the coordinator)
raises ConfError: a typo must never silently seed the wrong seats.

MATCHING a board to a template (match_defaults):
  1. Family: the template whose TEAM_ID equals the board's team id, or is its prefix before a "-"
     ("freelance" for "freelance-acme-ios", "medical" for "medical-general"), provided the board shares at least
     one terminal with the template. Only the shared terminals are seeded.
  2. Otherwise a template whose TEAM_AGENTS set EQUALS the board's terminal set (a board built from a series
     theme pack, e.g. kb-init-team --series LD for a new team gets the dns map). Ambiguity -> no match.

THE NO-OVERWRITE CONTRACT (plan_backfill), the reason this module exists as one place:
  - A board where ANY terminal already carries a "roles" or "coordinatorOnly" key is CONFIGURED: it is never
    touched, not even its other terminals (someone has set routing on purpose; a partial map is theirs).
  - Per terminal, a key is only ever ADDED, never replaced (second, independent guard).
  - The write is one flocked read-modify-write per board on <board>.lock (the lock every kb-* writer takes),
    re-reading the board under the lock, tmp + fsync + os.replace. A board that does not parse is an error and
    is left byte-for-byte alone.

DOCTOR ROWS (team_warnings), names only:
  no-dispatchable   no terminal has a non-empty valid roles list with coordinatorOnly absent/false
  no-coordinator    no terminal is coordinatorOnly:true or role-less (kb-run --orchestrate refuses to run the
                    coordinator from a dispatchable pane, kanban-helpers.sh _kb_release_orch_precondition)

CLI (rc 0 ok, 1 a board or template error, 2 usage):
  terminal_roles.py seed     --board FILE --teams-dir DIR [--team ID] [--dry-run] [--json]
  terminal_roles.py backfill --teams-dir DIR (--board FILE ... | --team-paths FILE) [--dry-run] [--json]
  terminal_roles.py check    (--board FILE ... | --team-paths FILE) [--json]
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import sys
import tempfile
from pathlib import Path

KINDS = ("code", "test", "docs", "ui")  # must match orchestrator_routing.KINDS (pinned by the pytest)

_ROLES_RE = re.compile(r"""^\s*AGENT_ROLES_([A-Za-z0-9_]+)=(["']?)([^"'#]*?)\2\s*(?:#.*)?$""")
_COORD_RE = re.compile(r"""^\s*AGENT_COORDINATOR=(["']?)([^"'#]*?)\1\s*(?:#.*)?$""")
_TEAM_ID_RE = re.compile(r"""^\s*TEAM_ID=(["']?)([^"'#\s]*)\1""")
_AGENTS_OPEN_RE = re.compile(r"^\s*TEAM_AGENTS=\(")
_TOKEN_RE = re.compile(r"""["']([^"']+)["']|([A-Za-z0-9_.-]+)""")
# Any non-comment line that names a routing key. A line matching this but not _ROLES_RE / _COORD_RE
# (export/declare prefix, mismatched quotes, spaces around "=") is malformed and must fail loudly,
# never be skipped silently (XACA-1865 review advisory).
_ROUTING_KEY_RE = re.compile(r"""^\s*[^#]*\bAGENT_(?:ROLES_[A-Za-z0-9_]*|COORDINATOR)\b""")


class ConfError(ValueError):
    """A team template's role keys are malformed."""


def parse_conf(path):
    """Parse one team template. Returns {"team_id", "agents", "roles", "coordinator", "path"}."""
    path = Path(path)
    text = path.read_text(encoding="utf-8")
    team_id, agents, roles, coordinator = None, [], {}, None
    seen_coordinator = False
    in_agents = False
    for raw in text.splitlines():
        line = raw.split("#", 1)[0] if in_agents else raw
        if in_agents:
            body, close, _rest = line.partition(")")
            for m in _TOKEN_RE.finditer(body):
                agents.append(m.group(1) or m.group(2))
            if close:
                in_agents = False
            continue
        if _AGENTS_OPEN_RE.match(raw):
            after = raw.split("(", 1)[1].split("#", 1)[0]
            body, close, _rest = after.partition(")")
            for m in _TOKEN_RE.finditer(body):
                agents.append(m.group(1) or m.group(2))
            in_agents = not close
            continue
        m = _TEAM_ID_RE.match(raw)
        if m and team_id is None:
            team_id = m.group(2)
            continue
        m = _ROLES_RE.match(raw)
        if m:
            term, value = m.group(1), m.group(3).strip()
            vals = [v.strip() for v in value.split(",") if v.strip()] if value else []
            bad = [v for v in vals if v not in KINDS]
            if bad or not vals:
                raise ConfError("%s: AGENT_ROLES_%s=%r: roles must be a non-empty subset of %s"
                                % (path.name, term, value, ",".join(KINDS)))
            if term in roles:
                raise ConfError("%s: duplicate AGENT_ROLES_%s line (one roles line per terminal; "
                                "last-wins would hide a typo)" % (path.name, term))
            dedup = []
            for v in vals:
                if v not in dedup:
                    dedup.append(v)
            roles[term] = dedup
            continue
        m = _COORD_RE.match(raw)
        if m:
            if seen_coordinator:
                raise ConfError("%s: duplicate AGENT_COORDINATOR line %r (one coordinator per template; "
                                "last-wins would hide a typo)" % (path.name, raw.strip()))
            seen_coordinator = True
            coordinator = m.group(2).strip() or None
            continue
        if _ROUTING_KEY_RE.match(raw):
            raise ConfError("%s: malformed routing key line %r (expected AGENT_ROLES_<terminal>=\"a,b\" or "
                            "AGENT_COORDINATOR=\"<terminal>\", no export/declare, matching quotes)"
                            % (path.name, raw.strip()))
    if not team_id:
        raise ConfError("%s: no TEAM_ID" % path.name)
    for term in roles:
        if term not in agents:
            raise ConfError("%s: AGENT_ROLES_%s names a terminal not in TEAM_AGENTS" % (path.name, term))
    if coordinator is not None:
        if coordinator not in agents:
            raise ConfError("%s: AGENT_COORDINATOR=%s is not in TEAM_AGENTS" % (path.name, coordinator))
        if coordinator in roles:
            raise ConfError("%s: AGENT_COORDINATOR=%s also has AGENT_ROLES_%s (a coordinator is never routed to)"
                            % (path.name, coordinator, coordinator))
    return {"team_id": team_id, "agents": agents, "roles": roles, "coordinator": coordinator, "path": str(path)}


def load_defaults(teams_dir):
    """Every *.conf in teams_dir, sorted by team id. ConfError on a malformed template."""
    out = [parse_conf(p) for p in sorted(Path(teams_dir).glob("*.conf"))]
    return sorted(out, key=lambda d: d["team_id"])


def _has_defaults(d):
    return bool(d and (d["roles"] or d["coordinator"]))


def match_defaults(defaults, team_id, terminal_names):
    """The template for a board (see module doc), or None."""
    names = set(n for n in (terminal_names or []) if isinstance(n, str))
    if not names:
        return None
    team_id = team_id if isinstance(team_id, str) else ""
    family = [d for d in defaults
              if team_id and (team_id == d["team_id"] or team_id.startswith(d["team_id"] + "-"))
              and names & set(d["agents"])]
    if family:
        # Longest id wins ("medical-general" template over "medical" if both ever exist).
        return max(family, key=lambda d: len(d["team_id"]))
    exact = [d for d in defaults if set(d["agents"]) == names]
    return exact[0] if len(exact) == 1 else None


def board_configured(board):
    """True when any terminal already carries routing keys: the whole board is then left alone."""
    terms = board.get("terminals") if isinstance(board, dict) else None
    if not isinstance(terms, dict):
        return False
    return any(isinstance(t, dict) and ("roles" in t or "coordinatorOnly" in t) for t in terms.values())


def _terminal_patch(entry, roles, is_coordinator):
    """Keys to ADD to one terminal entry; never a key it already has."""
    if not isinstance(entry, dict):
        return {}
    patch = {}
    if is_coordinator:
        if "coordinatorOnly" not in entry:
            patch["coordinatorOnly"] = True
        if "roles" not in entry:
            patch["roles"] = []
    elif roles and "roles" not in entry:
        patch["roles"] = list(roles)
    return patch


def plan_backfill(board, defaults):
    """(changes, reason). changes = {terminal: {key: value}} to ADD; reason is set when nothing is planned."""
    if not isinstance(board, dict):
        return {}, "not-a-board"
    terms = board.get("terminals")
    if not isinstance(terms, dict) or not terms:
        return {}, "no-terminals"
    if board_configured(board):
        return {}, "already-configured"
    if not _has_defaults(defaults):
        return {}, "no-template-defaults"
    changes = {}
    for name in sorted(terms):
        is_coord = name == defaults["coordinator"]
        patch = _terminal_patch(terms[name], defaults["roles"].get(name), is_coord)
        if patch:
            changes[name] = patch
    return changes, (None if changes else "no-matching-terminals")


def apply_changes(board, changes):
    """Return a copy of board with changes ADDED (setdefault: never replaces an existing key)."""
    out = json.loads(json.dumps(board))
    for name, patch in changes.items():
        entry = out["terminals"].get(name)
        if isinstance(entry, dict):
            for k, v in patch.items():
                entry.setdefault(k, v)
    return out


def _dispatchable(entry):
    if not isinstance(entry, dict):
        return False
    roles = entry.get("roles")
    co = entry.get("coordinatorOnly")
    return (isinstance(roles, list) and any(isinstance(r, str) and r in KINDS for r in roles)
            and (co is None or co is False))


def _coordinator_capable(entry):
    if not isinstance(entry, dict):
        return False
    co = entry.get("coordinatorOnly")
    if not (co is None or co is False):
        return True
    roles = entry.get("roles")
    return not (isinstance(roles, list) and len(roles) > 0)


def board_summary(board):
    terms = board.get("terminals") if isinstance(board, dict) else None
    terms = terms if isinstance(terms, dict) else {}
    dispatchable = sorted(n for n, t in terms.items() if _dispatchable(t))
    coordinators = sorted(n for n, t in terms.items() if _coordinator_capable(t))
    return {"terminals": len(terms), "dispatchable": dispatchable, "coordinators": coordinators}


# The doctor wording for each team_warnings code. ONE copy: the CLI `check` rows and LCARS GET/POST
# /api/terminal-routing (XACA-1868) both read it, so the panel and the doctor can never disagree.
WARNING_MESSAGES = {
    "no-dispatchable": "no dispatchable terminal (no terminal has routing roles)",
    "no-coordinator": "no coordinator-capable terminal (none is coordinatorOnly or role-less)",
}


def team_warnings(board):
    """Warning codes for a board: "no-dispatchable", "no-coordinator" (in that order)."""
    s = board_summary(board)
    out = []
    if not s["dispatchable"]:
        out.append("no-dispatchable")
    if not s["coordinators"]:
        out.append("no-coordinator")
    return out


# ---------------------------------------------------------------------------------------------- I/O
def _atomic_write_json(path, data):
    # Resolve symlinks first (XACA-1865-023): os.replace on a link path would swap the LINK for a regular
    # file and leave the real board untouched. The temp file goes next to the TARGET so the rename stays
    # on one filesystem. Callers keep locking "<given path>.lock", the same lock other writers take.
    path = Path(os.path.realpath(str(path)))
    fd, tmp = tempfile.mkstemp(prefix=".%s." % path.name, suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, ensure_ascii=False)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        try:
            os.chmod(tmp, os.stat(path).st_mode & 0o777)
        except OSError:
            pass
        os.replace(tmp, str(path))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def backfill_file(board_path, defaults_list, team_id=None, dry_run=False):
    """One flocked read-modify-write. Returns a result dict; never raises for a bad board."""
    board_path = Path(board_path)
    res = {"board": str(board_path), "team": team_id, "status": "skipped", "reason": None,
           "seeded": [], "coordinator": None}
    if not board_path.is_file():
        res.update(status="skipped", reason="no-board-file")
        return res
    lock_path = Path(str(board_path) + ".lock")
    try:
        lock_fh = open(lock_path, "a")
    except OSError as exc:
        res.update(status="error", reason="lock-open: %s" % exc.strerror)
        return res
    with lock_fh:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
        try:
            try:
                board = json.loads(board_path.read_text(encoding="utf-8"))
            except (OSError, ValueError) as exc:
                res.update(status="error", reason="unreadable board: %s" % exc.__class__.__name__)
                return res
            team = team_id or (board.get("team") if isinstance(board, dict) else None)
            res["team"] = team
            terms = board.get("terminals") if isinstance(board, dict) else None
            names = list(terms) if isinstance(terms, dict) else []
            defaults = match_defaults(defaults_list, team, names)
            changes, reason = plan_backfill(board, defaults)
            if not changes:
                res["reason"] = reason
                return res
            res["seeded"] = sorted(n for n, p in changes.items() if "roles" in p and p["roles"])
            res["coordinator"] = next((n for n, p in changes.items() if p.get("coordinatorOnly") is True), None)
            res["template"] = defaults["team_id"]
            if dry_run:
                res["status"] = "would-seed"
                return res
            _atomic_write_json(board_path, apply_changes(board, changes))
            res["status"] = "seeded"
            return res
        finally:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)


def boards_from_team_paths(team_paths_file):
    """[(team_id, board_path)] for every team in team-paths.json whose board file exists (board-less teams skip)."""
    data = json.loads(Path(team_paths_file).read_text(encoding="utf-8"))
    teams = data.get("teams") if isinstance(data, dict) else None
    teams = teams if isinstance(teams, dict) else {}
    out = []
    for tid in sorted(teams):
        ent = teams[tid]
        kd = ent.get("kanban_dir") if isinstance(ent, dict) else None
        if not isinstance(kd, str) or not kd:
            continue
        p = Path(os.path.expanduser(kd)) / ("%s-board.json" % tid)
        if p.is_file():
            out.append((tid, p))
    return out


def _targets(args):
    if args.team_paths:
        return boards_from_team_paths(args.team_paths)
    return [(getattr(args, "team", None), Path(b)) for b in (args.board or [])]


def _fmt_backfill(r):
    team = r.get("team") or Path(r["board"]).name
    if r["status"] in ("seeded", "would-seed"):
        verb = "seeded" if r["status"] == "seeded" else "would seed"
        return "%s %s: roles on %d terminal(s) [%s], coordinator=%s (template %s)" % (
            verb, team, len(r["seeded"]), ",".join(r["seeded"]) or "-", r["coordinator"] or "none",
            r.get("template", "?"))
    return "%s %s: %s" % (r["status"], team, r["reason"])


def main(argv=None):
    p = argparse.ArgumentParser(prog="terminal_roles.py", description="XACA-1865 terminal role defaults")
    sub = p.add_subparsers(dest="cmd")
    for name in ("seed", "backfill", "check"):
        sp = sub.add_parser(name)
        if name != "check":
            sp.add_argument("--teams-dir", required=True)
            sp.add_argument("--dry-run", action="store_true")
        sp.add_argument("--board", action="append")
        if name == "seed":
            sp.add_argument("--team")
        else:
            sp.add_argument("--team-paths")
        sp.add_argument("--json", action="store_true")
    try:
        args = p.parse_args(argv)
    except SystemExit as exc:
        return 2 if exc.code else 0
    if not args.cmd:
        p.print_usage(sys.stderr)
        return 2
    if args.cmd == "seed":
        if not args.board or len(args.board) != 1:
            print("terminal_roles: seed takes exactly one --board", file=sys.stderr)
            return 2
        args.team_paths = None
    elif bool(args.board) == bool(args.team_paths):
        print("terminal_roles: give --board FILE ... or --team-paths FILE (not both)", file=sys.stderr)
        return 2
    try:
        targets = _targets(args)
    except (OSError, ValueError) as exc:
        print("terminal_roles: cannot read team paths: %s" % exc.__class__.__name__, file=sys.stderr)
        return 1

    if args.cmd == "check":
        rows, rc = [], 0
        for tid, bp in targets:
            try:
                board = json.loads(Path(bp).read_text(encoding="utf-8"))
            except (OSError, ValueError) as exc:
                rows.append({"team": tid, "board": str(bp), "error": exc.__class__.__name__})
                rc = 1
                continue
            s = board_summary(board)
            s.update(team=tid or (board.get("team") if isinstance(board, dict) else None) or Path(bp).name,
                     board=str(bp),
                     warnings=team_warnings(board))
            rows.append(s)
        if args.json:
            print(json.dumps({"boards": rows}, indent=2))
        else:
            for r in rows:
                if "error" in r:
                    print("ERROR %s: unreadable board (%s)" % (r["team"] or r["board"], r["error"]))
                    continue
                for w in r["warnings"]:
                    print("WARN %s: %s" % (r["team"], WARNING_MESSAGES.get(w, w)))
                if not r["warnings"]:
                    print("OK %s: dispatchable=%s coordinator-capable=%s" % (
                        r["team"], ",".join(r["dispatchable"]), ",".join(r["coordinators"])))
        return rc

    try:
        defaults = load_defaults(args.teams_dir)
    except (OSError, ConfError) as exc:
        print("terminal_roles: %s" % exc, file=sys.stderr)
        return 1
    results = [backfill_file(bp, defaults, team_id=tid, dry_run=args.dry_run) for tid, bp in targets]
    if args.json:
        print(json.dumps({"results": results}, indent=2))
    else:
        for r in results:
            print(_fmt_backfill(r))
    return 1 if any(r["status"] == "error" for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
