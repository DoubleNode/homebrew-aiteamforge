#!/usr/bin/env python3
"""Series theme packs: resolver, compatibility shim and validator (XACA-1802).

A theme pack is a series-keyed crew (TNG, TOS, DS9, ...) that does not depend
on any team id. The contract lives in kanban-plans/XACA-1802-theme-packs-design.md
(section 3). This module is the ONE place that knows how to:

  * find packs           -> pack_roots(), load_packs()
  * bind a team to a pack -> resolve_theme(team, board=..., conf=...)
  * find a pack asset, falling back to the old team-prefixed layout (the shim)
                         -> resolve_asset(team, kind, name)
  * name a team's crew member from a terminal's developer string
                         -> codename_for(team, developer)
  * map a legacy URL name onto the pack -> pack_codename(), pack_terminal()
  * list a persona group's agent files, deployed under their legacy names
                         -> agent_files(group, team=...)
  * check a pack         -> validate_pack(), validate_all()

Nothing here writes anything. Applying a theme to a live team is XACA-1803's
job (kb-theme); wiring LCARS / fleet-monitor onto resolve_asset() is P4.

CLI (exit 0 = found / valid, 1 = not found / invalid, 2 = usage):
  theme_packs.py list
  theme_packs.py resolve-theme <team> [--board FILE] [--conf FILE]
  theme_packs.py asset <team> <kind> <name> [--board FILE] [--conf FILE]
  theme_packs.py codename <team> <developer...> [--board FILE] [--conf FILE]
  theme_packs.py agents <group> [--team TEAM] [--board FILE] [--conf FILE]
                 [--legacy-dir TEMPLATE]   (source<TAB>deploy-name per line;
                 exit 1 = no pack covers the group, use the old layout)
  theme_packs.py validate [--assets] [SERIES ...]
Every command also takes --root DIR (repeatable, or colon-separated): an extra
pack root, for callers that already know where an install keeps its packs
(<install>/share/themes, <repo>/.claude/themes-master). "No packs found" is a
plain miss (exit 1), never a crash.

Roots (searched in order; each env var is colon-separated, ~ is expanded).
<share> is the tap's share dir beside this script when installed, <tap> is the
tap checkout inside the repo, <extra> is --root / roots= (XACA-2016 D9: installed,
this script sits at <install>/scripts/ and finds no <share> on its own):
  packs:   $AITEAMFORGE_THEMES_DIR, <extra>..., <repo>/.claude/themes-master,
           <share>/themes, $HOMEBREW_TAP_ROOT/share/themes, <tap>/share/themes
  legacy:  $AITEAMFORGE_PERSONAS_DIR, then for each <extra> named 'themes' its
           sibling personas/ and terminals/, <share>/personas, <tap>/share/personas,
           $HOMEBREW_TAP_ROOT/share/personas, then the terminals trees
           ($AITEAMFORGE_TERMINALS_DIR, <share>/terminals, <tap>/share/terminals,
           $HOMEBREW_TAP_ROOT/share/terminals), then <repo> (dev tree)
"""

from __future__ import annotations

import json
import os
import re
import sys
import unicodedata
from pathlib import Path

SCHEMA_VERSION = 1
REPO_ROOT = Path(__file__).resolve().parent.parent
# Installed, this script is share/scripts/theme_packs.py (tap or Cellar libexec),
# so REPO_ROOT is share/ and the packs sit beside it: share/{themes,personas,terminals}.
SHARE_ROOT = REPO_ROOT if REPO_ROOT.name == "share" else None

AGENT_FILE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]*_persona\.md\Z")
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]*\Z")
SERIES_RE = re.compile(r"^[A-Z0-9]{2,4}\Z")
STATUSES = ("active", "planned")
TOP_LEVEL_KEYS = {"schema", "series", "status", "title", "subtitle", "location",
                  "terminals", "extra_agents", "legacy"}
TERMINAL_KEYS = {"terminal", "codename", "legacy_codename", "legacy_logo", "agent", "legacy_agent", "developer", "role",
                 "roles"}

# Asset kinds: pack-relative path template, keyed by the name the caller passes.
# {n} is a codename (avatar*/agent) or a terminal id (logo*/prompt).
PACK_ASSETS = {
    "avatar": ("avatars", "{n}_avatar.png"),
    "avatar_thumb": ("avatars", "{n}_avatar_thumb.png"),
    "avatar_panel": ("avatars", "{n}_avatar_panel.png"),
    "logo": ("logos", "{n}_logo.png"),
    "logo_panel": ("logos", "{n}_logo_panel.png"),
    "pack_logo": ("logos", "pack_logo.png"),
    "pack_logo_thumb": ("logos", "pack_logo_thumb.png"),
    "pack_logo_panel": ("logos", "pack_logo_panel.png"),
    "prompt": ("prompts", "{n}-prompt.txt"),
}


class PackError(ValueError):
    """Raised for a request the resolver refuses (bad slug, unknown kind)."""


# ── roots ──────────────────────────────────────────────────────────────────

def _env_paths(var: str) -> list[Path]:
    return [Path(p).expanduser() for p in os.environ.get(var, "").split(":") if p]


def _extra_paths(extra) -> list[Path]:
    """Normalise caller-supplied roots: a Path, a str (colon-separated) or a list
    of either. ~ is expanded; empty entries are dropped."""
    if extra is None:
        return []
    items = [extra] if isinstance(extra, (str, Path)) else list(extra)
    out: list[Path] = []
    for item in items:
        parts = str(item).split(":") if isinstance(item, str) else [item]
        out += [Path(p).expanduser() for p in parts if str(p)]
    return out


def pack_roots(extra=None) -> list[Path]:
    """Pack roots in search order. extra: roots a caller already knows (D9)."""
    roots = _env_paths("AITEAMFORGE_THEMES_DIR")
    roots += _extra_paths(extra)
    roots.append(REPO_ROOT / ".claude" / "themes-master")
    if SHARE_ROOT:
        roots.append(SHARE_ROOT / "themes")
    tap = os.environ.get("HOMEBREW_TAP_ROOT")
    if tap:
        roots.append(Path(tap).expanduser() / "share" / "themes")
    roots.append(REPO_ROOT / "homebrew-tap" / "share" / "themes")
    return roots


def legacy_roots(extra=None) -> list[Path]:
    """Roots holding the OLD layout: <root>/<team_prefix>/{agents,avatars,prompts}.

    extra: the same caller-known PACK roots given to pack_roots(); one named
    'themes' (an installed <share>/themes) contributes its sibling personas/ and
    terminals/ trees, exactly as SHARE_ROOT does for a share/-installed script.
    """
    roots = _env_paths("AITEAMFORGE_PERSONAS_DIR")
    for root in _extra_paths(extra):
        if root.name == "themes":
            roots += [root.parent / "personas", root.parent / "terminals"]
    if SHARE_ROOT:
        roots.append(SHARE_ROOT / "personas")
    roots.append(REPO_ROOT / "homebrew-tap" / "share" / "personas")
    tap = os.environ.get("HOMEBREW_TAP_ROOT")
    if tap:
        roots.append(Path(tap).expanduser() / "share" / "personas")
    # Terminal logos live in a sibling tree: share/terminals/<team>/logos.
    roots += _env_paths("AITEAMFORGE_TERMINALS_DIR")
    if SHARE_ROOT:
        roots.append(SHARE_ROOT / "terminals")
    roots.append(REPO_ROOT / "homebrew-tap" / "share" / "terminals")
    if tap:
        roots.append(Path(tap).expanduser() / "share" / "terminals")
    # dev tree: <team>/personas/{avatars,agents}, <team>/terminals/logos,
    # <team>/scripts/prompts
    roots.append(REPO_ROOT)
    return roots


# ── loading ────────────────────────────────────────────────────────────────

def load_packs(roots: list[Path] | None = None) -> dict[str, tuple[Path, dict]]:
    """Return {SERIES: (pack_dir, manifest)}. The first root that has a series wins.

    Unreadable or non-object manifests are skipped here; validate_all() reports them.
    """
    packs: dict[str, tuple[Path, dict]] = {}
    for root in roots if roots is not None else pack_roots():
        try:
            if not root.is_dir():
                continue
            manifests = sorted(root.glob("*/pack.json"))
        except OSError:
            continue
        for manifest in manifests:
            try:
                data = json.loads(manifest.read_text())
            except (OSError, ValueError):
                continue
            if not isinstance(data, dict):
                continue
            series = data.get("series")
            if isinstance(series, str) and series not in packs:
                packs[series] = (manifest.parent, data)
    return packs


def base_team(team: str) -> str:
    """Collapse a runtime team id to its base brand (same rule as lcars-ui
    server.py _split_team_id: keep the text before the first '-')."""
    return team.split("-", 1)[0]


def legacy_default_map(packs: dict[str, tuple[Path, dict]]) -> dict[str, str]:
    """{team_prefix: SERIES}, derived from each pack's legacy.team_prefix.

    Derived, not hard-coded, so there is exactly one table (the manifests).
    """
    out: dict[str, str] = {}
    for series, (_, data) in sorted(packs.items()):
        legacy = data.get("legacy")
        if isinstance(legacy, dict) and isinstance(legacy.get("team_prefix"), str):
            out.setdefault(legacy["team_prefix"], series)
    return out


# ── binding a team to a pack ───────────────────────────────────────────────

def _board_series(board: Path | None) -> str | None:
    if board is None or not board.is_file():
        return None
    try:
        data = json.loads(board.read_text())
    except (OSError, ValueError):
        return None
    theme = data.get("theme") if isinstance(data, dict) else None
    series = theme.get("series") if isinstance(theme, dict) else None
    return series.upper() if isinstance(series, str) and series else None  # as conf does


def _conf_series(conf: Path | None) -> str | None:
    if conf is None or not conf.is_file():
        return None
    try:
        text = conf.read_text()
    except OSError:
        return None
    m = re.search(r'^\s*TEAM_THEME=["\']?([A-Za-z0-9]+)["\']?\s*(?:#.*)?$', text, re.MULTILINE)
    return m.group(1).upper() if m else None


def resolve_theme(team: str, board: Path | None = None, conf: Path | None = None,
                  packs: dict | None = None) -> str | None:
    """Series a team wears: board theme.series > conf TEAM_THEME > legacy map > None.

    A board/conf value that names a pack which does not exist is ignored (falls
    through), so a typo can never blank a team's crew.
    """
    packs = load_packs() if packs is None else packs
    for candidate in (_board_series(board), _conf_series(conf)):
        if candidate and candidate in packs:
            return candidate
    return legacy_default_map(packs).get(base_team(team))


# ── assets + compatibility shim ────────────────────────────────────────────

def _contained(root: Path, *parts: str) -> Path | None:
    """root/parts resolved, or None if it escapes root (defence in depth: the
    slug check already forbids '/' and '.')."""
    try:
        candidate = root.joinpath(*parts).resolve()
        candidate.relative_to(root.resolve())
    except (OSError, ValueError):
        return None
    return candidate


def _terminal_entry(manifest: dict, key: str, value: str) -> dict | None:
    for entry in manifest.get("terminals") or []:
        if isinstance(entry, dict) and entry.get(key) == value:
            return entry
    return None


def _legacy_logo(manifest: dict, terminal: str) -> str:
    """The terminal id the OLD logo files used (TNG stellar -> stellar_cartography)."""
    entry = _terminal_entry(manifest, "terminal", terminal)
    old = entry.get("legacy_logo") if entry else None
    return old if isinstance(old, str) and SLUG_RE.match(old) else terminal


def pack_codename(manifest: dict, name: str) -> str | None:
    """The pack codename for a codename OR a legacy_codename ('pike' -> 'pike-snw').

    LCARS URLs keep the old names (serve_image's regex admits no '-' in the name),
    so a pack-first lookup must translate before building the pack path. A real
    codename wins over another entry's legacy_codename. None if neither matches.
    """
    if not isinstance(name, str) or not name:
        return None
    for key in ("codename", "legacy_codename"):
        entry = _terminal_entry(manifest, key, name)
        if entry and isinstance(entry.get("codename"), str):
            return entry["codename"]
    return None


def pack_terminal(manifest: dict, name: str) -> str | None:
    """The pack terminal id for a terminal OR a legacy_logo name
    ('stellar_cartography' -> 'stellar'). None if neither matches."""
    if not isinstance(name, str) or not name:
        return None
    for key in ("terminal", "legacy_logo"):
        entry = _terminal_entry(manifest, key, name)
        if entry and isinstance(entry.get("terminal"), str):
            return entry["terminal"]
    return None


def _norm_person(text: str) -> str:
    """Developer-string comparison key: NFKC, curly apostrophes folded, case
    folded, whitespace collapsed ("La’An  Noonien-Singh" == "la'an noonien-singh")."""
    text = unicodedata.normalize("NFKC", text).replace("\u2019", "'").replace("\u2018", "'")
    return " ".join(text.casefold().split())


def codename_for(team: str, developer: str, board: Path | None = None,
                 conf: Path | None = None, roots=None, packs: dict | None = None) -> str | None:
    """Codename of the crew member a team's terminal shows for `developer`.

    Binds the team to its pack (resolve_theme: board theme.series > conf
    TEAM_THEME > legacy prefix), then matches terminals[].developer: exact
    first, then case/whitespace/apostrophe-insensitive. roots: extra pack roots
    (see pack_roots). Never raises; a bad team id, no packs or no match is None.
    """
    if not isinstance(team, str) or not SLUG_RE.match(team):
        return None
    if not isinstance(developer, str) or not developer.strip():
        return None
    packs = load_packs(pack_roots(roots)) if packs is None else packs
    series = resolve_theme(team, board=board, conf=conf, packs=packs)
    if series is None or series not in packs:
        return None
    terminals = [e for e in packs[series][1].get("terminals") or []
                 if isinstance(e, dict) and isinstance(e.get("codename"), str)
                 and isinstance(e.get("developer"), str)]
    for entry in terminals:
        if entry["developer"] == developer:
            return entry["codename"]
    want = _norm_person(developer)
    for entry in terminals:
        if _norm_person(entry["developer"]) == want:
            return entry["codename"]
    return None


def _legacy_candidates(prefix: str, kind: str, name: str, manifest: dict):
    """(subdir, filename) pairs of the OLD team-prefixed layout for one asset."""
    if kind.startswith("avatar"):
        suffix = kind[len("avatar"):]
        entry = _terminal_entry(manifest, "codename", name)
        old = entry.get("legacy_codename") if entry else None
        old = old if isinstance(old, str) and SLUG_RE.match(old) else name
        yield "avatars", f"{prefix}_{old}_avatar{suffix}.png"
    elif kind in ("logo", "logo_panel"):
        suffix = kind[len("logo"):]
        old = _legacy_logo(manifest, name)
        yield "avatars", f"{prefix}_{old}_logo{suffix}.png"          # tap share/personas
        yield "logos", f"{prefix}_{old}_logo{suffix}.png"            # tap share/terminals
        yield "terminals/logos", f"{prefix}_{old}_logo{suffix}.png"  # dev-tree layout
    elif kind.startswith("pack_logo"):
        suffix = kind[len("pack_logo"):]
        yield "avatars", f"{prefix}_logo{suffix}.png"
    elif kind == "prompt":
        yield "prompts", f"{prefix}-{name}-prompt.txt"           # tap layout
        yield "scripts/prompts", f"{prefix}-{name}-prompt.txt"   # dev-tree layout
    elif kind == "agent":
        entry = _terminal_entry(manifest, "codename", name)
        if entry and isinstance(entry.get("legacy_agent"), str):
            yield "agents", entry["legacy_agent"]


def resolve_asset(team: str, kind: str, name: str = "", board: Path | None = None,
                  conf: Path | None = None, packs: dict | None = None,
                  legacy: list[Path] | None = None, series: str | None = None,
                  roots=None) -> Path | None:
    """Path to one asset for a team: pack layout first, then the legacy layout.

    kind: avatar | avatar_thumb | avatar_panel | logo | logo_panel | pack_logo |
          pack_logo_thumb | pack_logo_panel | prompt | agent
    name: codename (avatar*, agent) or terminal id (logo*, prompt); unused for
          pack_logo*. A legacy name is accepted too and mapped onto the pack
          (legacy_codename -> codename, legacy_logo -> terminal), so a caller
          holding an old URL (snw_pike_avatar.png) finds avatars/pike-snw_avatar.png.
    series: skip team binding and read this pack directly (validator, kb-theme preview).
    roots: extra pack roots (pack_roots(extra)); ignored when packs is given.
    The team's BOUND pack is the only one read: a team re-themed by its board
    gets the new series' file, never its old crew's.
    """
    if kind not in PACK_ASSETS and kind != "agent":
        raise PackError(f"unknown asset kind: {kind}")
    if not kind.startswith("pack_logo") and not SLUG_RE.match(name or ""):
        raise PackError(f"invalid asset name: {name!r}")
    if not SLUG_RE.match(team or ""):
        raise PackError(f"invalid team id: {team!r}")

    packs = load_packs(pack_roots(roots)) if packs is None else packs
    if legacy is None and roots is not None:
        legacy = legacy_roots(roots)
    if series is None:
        series = resolve_theme(team, board=board, conf=conf, packs=packs)
    if series is None or series not in packs:
        return None
    pack_dir, manifest = packs[series]
    if kind.startswith("avatar") or kind == "agent":
        name = pack_codename(manifest, name) or name
    elif kind in ("logo", "logo_panel"):
        name = pack_terminal(manifest, name) or name

    if kind == "agent":
        entry = _terminal_entry(manifest, "codename", name)
        rel = ("agents", entry["agent"]) if entry and isinstance(entry.get("agent"), str) else None
    else:
        sub, tmpl = PACK_ASSETS[kind]
        rel = (sub, tmpl.format(n=name))
    if rel:
        hit = _contained(pack_dir, *rel)
        if hit and hit.is_file():
            return hit

    # Shim: the pre-pack, team-prefixed layout. The prefix comes from the PACK
    # (legacy.team_prefix), not from the caller's team, so a team re-themed to
    # TNG still finds TNG's old ios_* files.
    return _shim_lookup(manifest, legacy,
                        lambda prefix: _legacy_candidates(prefix, kind, name, manifest))


def resolve_extra_agent(series: str, filename: str, packs: dict | None = None,
                        legacy: list[Path] | None = None) -> Path | None:
    """Path to one of a pack's extra_agents files: pack agents/ first, then the shim."""
    if not isinstance(filename, str) or not AGENT_FILE_RE.match(filename):
        raise PackError(f"invalid agent file name: {filename!r}")
    packs = load_packs() if packs is None else packs
    if series not in packs:
        return None
    pack_dir, manifest = packs[series]
    hit = _contained(pack_dir, "agents", filename)
    if hit and hit.is_file():
        return hit
    # Old name: the series prefix swapped for the team prefix (voy_paris_ux ->
    # mainevent_paris_ux), the same rule the terminal agent/legacy_agent pairs follow.
    head = series.lower() + "_"
    tail = filename[len(head):] if filename.startswith(head) else None
    return _shim_lookup(manifest, legacy, lambda prefix: [("agents", filename)] + (
        [("agents", f"{prefix}_{tail}")] if tail else []))


def group_series(group: str, team: str | None = None, board: Path | None = None,
                 conf: Path | None = None, packs: dict | None = None) -> str | None:
    """Series whose crew a persona GROUP deploys (a group is a legacy team prefix).

    A group follows its team's binding (board theme.series > conf TEAM_THEME)
    only when it is that team's OWN group (base_team(team) == group), so a
    re-themed team deploys its new crew while a second group on the same
    deployment (e.g. a client crew) keeps its own. Otherwise: the pack whose
    legacy.team_prefix is the group, or None (no pack covers it).
    """
    packs = load_packs() if packs is None else packs
    if team and base_team(team) == group:
        return resolve_theme(team, board=board, conf=conf, packs=packs)
    return legacy_default_map(packs).get(group)


def agent_files(group: str, team: str | None = None, board: Path | None = None,
                conf: Path | None = None, packs: dict | None = None,
                legacy_dir: str | None = None):
    """(files, missing) for one persona group, or None when no pack covers it.

    files: [(source Path, deploy filename)] in pack order. The deploy filename is
    the LEGACY name (XACA-2016 D6: agents deploy under legacy_agent until P3, so
    a deployed .claude/agents/ never holds two files with one frontmatter name).
    source: the pack's agents/<agent> first, then legacy_dir/<deploy filename>,
    where legacy_dir is a template whose {prefix} is the pack's
    legacy.team_prefix (the caller's own pre-pack layout: agents-master/{prefix}
    in a dev tree, {prefix}/personas/agents on a consumer).
    missing: deploy filenames found in neither place (the caller warns).
    A pack with no crew to deploy (status planned, or no terminal/extra agent
    listed) answers ([], []): the group IS covered by a pack, just not
    resolvably, and the CLI exits 2 so the caller fails closed instead of
    substituting another source (XACA-2016-032/033).
    When the group deploys its own default crew, files in its legacy dir that
    the pack does not list are appended, so nothing silently stops deploying.
    """
    if not SLUG_RE.match(group or ""):
        raise PackError(f"invalid group: {group!r}")
    if team is not None and not SLUG_RE.match(team):
        raise PackError(f"invalid team id: {team!r}")
    packs = load_packs() if packs is None else packs
    series = group_series(group, team=team, board=board, conf=conf, packs=packs)
    if series is None or series not in packs:
        return None
    pack_dir, manifest = packs[series]
    legacy_info = manifest.get("legacy")
    prefix = legacy_info.get("team_prefix") if isinstance(legacy_info, dict) else None
    prefix = prefix if isinstance(prefix, str) and SLUG_RE.match(prefix) else None
    # Plain substitution, not str.format: a path containing { or } must not
    # raise (XACA-2016-031); only the literal {prefix} token is replaced.
    old_dir = Path(legacy_dir.replace("{prefix}", prefix)) if legacy_dir and prefix else None

    wanted: list[tuple[str, str]] = []   # (pack filename, deploy filename)
    for entry in manifest.get("terminals") or []:
        agent = entry.get("agent") if isinstance(entry, dict) else None
        if not isinstance(agent, str):
            continue
        old = entry.get("legacy_agent")
        wanted.append((agent, old if isinstance(old, str) else agent))
    head = series.lower() + "_"
    for agent in manifest.get("extra_agents") or []:
        if not isinstance(agent, str):
            continue
        # Same rule as resolve_extra_agent: series prefix swapped for the team prefix.
        old = f"{prefix}_{agent[len(head):]}" if prefix and agent.startswith(head) else agent
        wanted.append((agent, old))
    if manifest.get("status", "active") != "active" or not wanted:
        return [], []

    files: list[tuple[Path, str]] = []
    missing: list[str] = []
    seen: set[str] = set()
    for agent, name in wanted:
        if name in seen or not AGENT_FILE_RE.match(name) or not AGENT_FILE_RE.match(agent):
            continue
        seen.add(name)
        hit = _contained(pack_dir, "agents", agent)
        if not (hit and hit.is_file()) and old_dir is not None:
            hit = _contained(old_dir, name)
        if hit and hit.is_file():
            files.append((hit, name))
        else:
            missing.append(name)
    if old_dir is not None and prefix == group and old_dir.is_dir():
        for extra in sorted(old_dir.glob("*.md")):
            if extra.name not in seen and extra.is_file():
                seen.add(extra.name)
                files.append((extra, extra.name))
    return files, missing


def _shim_lookup(manifest: dict, legacy: list[Path] | None, candidates) -> Path | None:
    """First existing legacy file. candidates(prefix) yields (subdir, filename).

    Agents: the dev-tree canonical `<root>/.claude/agents-master/<prefix>/` is
    searched FIRST, across every root, before any `<prefix>/agents` or
    `<prefix>/personas/agents` copy (XACA-2016-028). Those copies are stale
    duplicates in a dev tree (e.g. android/personas/agents differs from
    agents-master/android) or tap mirrors of agents-master, so letting them win
    served an out-of-date persona. Non-agent kinds keep the plain root order.
    """
    legacy_info = manifest.get("legacy")
    prefix = legacy_info.get("team_prefix") if isinstance(legacy_info, dict) else None
    if not isinstance(prefix, str) or not SLUG_RE.match(prefix):
        return None
    roots = legacy if legacy is not None else legacy_roots()
    wanted = list(candidates(prefix))
    for root in roots:
        for sub, fname in wanted:
            if sub == "agents":
                hit = _contained(root / ".claude" / "agents-master", prefix, fname)
                if hit and hit.is_file():
                    return hit
    for root in roots:
        bases = [root / prefix, root / prefix / "personas"]
        for sub, fname in wanted:
            for base in bases:
                hit = _contained(base, *sub.split("/"), fname)
                if hit and hit.is_file():
                    return hit
    return None


# ── validation ─────────────────────────────────────────────────────────────

def validate_pack(pack_dir: Path, data, check_assets: bool = False,
                  legacy: list[Path] | None = None) -> tuple[list[str], list[str]]:
    """Return (errors, warnings) for one pack. Errors fail validation."""
    errors: list[str] = []
    warnings: list[str] = []
    if not isinstance(data, dict):
        return [f"{pack_dir.name}: pack.json is not a JSON object"], warnings

    def err(msg):
        errors.append(f"{pack_dir.name}: {msg}")

    for key in sorted(set(data) - TOP_LEVEL_KEYS):
        warnings.append(f"{pack_dir.name}: unknown key '{key}'")
    if type(data.get("schema")) is not int or data.get("schema") != SCHEMA_VERSION:
        err(f"schema must be {SCHEMA_VERSION}")
    series = data.get("series")
    if not isinstance(series, str) or not SERIES_RE.match(series):
        err("series must be 2-4 uppercase letters/digits")
    elif pack_dir.name != series.lower():
        err(f"directory name must be '{series.lower()}'")
    status = data.get("status")
    if status not in STATUSES:
        err(f"status must be one of {STATUSES}")
    for key in ("title", "subtitle"):
        if not isinstance(data.get(key), str) or not data.get(key):
            err(f"{key} must be a non-empty string")
    if not isinstance(data.get("location"), str):
        err("location must be a string")

    terminals = data.get("terminals")
    if not isinstance(terminals, list):
        err("terminals must be a list")
        terminals = []
    if status == "active" and not terminals:
        err("an active pack needs at least one terminal")
    prefix = series.lower() + "_" if isinstance(series, str) else None
    agent_re = re.compile(rf"^{re.escape(prefix)}[a-z0-9_-]+_persona\.md\Z") if prefix else None
    seen_terms, seen_codes, seen_agents = set(), set(), set()
    for i, entry in enumerate(terminals):
        where = f"terminals[{i}]"
        if not isinstance(entry, dict):
            err(f"{where} is not an object")
            continue
        for key in sorted(set(entry) - TERMINAL_KEYS):
            warnings.append(f"{pack_dir.name}: {where} unknown key '{key}'")
        term, code = entry.get("terminal"), entry.get("codename")
        if not isinstance(term, str) or not SLUG_RE.match(term):
            err(f"{where}.terminal must be a slug")
        elif term in seen_terms:
            err(f"{where}.terminal '{term}' is duplicated")
        else:
            seen_terms.add(term)
        if not isinstance(code, str) or not SLUG_RE.match(code):
            err(f"{where}.codename must be a slug")
        elif code in seen_codes:
            err(f"{where}.codename '{code}' is duplicated")
        else:
            seen_codes.add(code)
        agent = entry.get("agent")
        if agent is not None:
            if not isinstance(agent, str) or (agent_re and not agent_re.match(agent)):
                err(f"{where}.agent must match {prefix}<codename>_<role>_persona.md")
            elif agent in seen_agents:
                err(f"{where}.agent '{agent}' is duplicated")
            else:
                seen_agents.add(agent)
        if not isinstance(entry.get("developer"), str) or not entry.get("developer"):
            err(f"{where}.developer must be a non-empty string")
        if "role" in entry and (not isinstance(entry["role"], str) or not entry["role"]):
            err(f"{where}.role, when present, must be a non-empty string")
        if "roles" in entry:
            # Team slot slugs this character can fill, beyond its own terminal.
            # XACA-1803 fills a team slot from an explicit --map first, then the
            # pack terminal == slot, then roles[]; any unfilled slot refuses (rc 2).
            # That logic lives in kb-theme; this module only validates the field.
            roles = entry["roles"]
            if not isinstance(roles, list) or not roles:
                err(f"{where}.roles, when present, must be a non-empty list of slot slugs")
            else:
                bad = [r for r in roles if not isinstance(r, str) or not SLUG_RE.match(r)]
                if bad:
                    err(f"{where}.roles entries must be slot slugs: {bad!r}")
                elif len(set(roles)) != len(roles):
                    err(f"{where}.roles has duplicates")
        if "legacy_agent" in entry and not isinstance(entry["legacy_agent"], str):
            err(f"{where}.legacy_agent must be a string")
        for key in ("legacy_codename", "legacy_logo"):
            if key in entry and (not isinstance(entry[key], str) or not SLUG_RE.match(entry[key])):
                err(f"{where}.{key}, when present, must be a slug")

    extra = data.get("extra_agents", [])
    if not isinstance(extra, list):
        err("extra_agents must be a list")
        extra = []
    for agent in extra:
        if not isinstance(agent, str) or (agent_re and not agent_re.match(agent)):
            err(f"extra_agents entry {agent!r} must match {prefix}<codename>_<role>_persona.md")
        elif agent in seen_agents:
            err(f"extra_agents entry '{agent}' is also a terminal agent")

    leg = data.get("legacy")
    if leg is not None:
        if not isinstance(leg, dict):
            err("legacy must be an object")
        elif not isinstance(leg.get("team_prefix"), str) or not SLUG_RE.match(leg["team_prefix"]):
            err("legacy.team_prefix must be a slug")

    if check_assets and not errors and status == "active":
        packs = {series: (pack_dir, data)}
        for entry in terminals:
            code = entry["codename"]
            for kind in ("avatar", "avatar_thumb"):
                if resolve_asset("probe", kind, code, packs=packs, legacy=legacy,
                                 series=series) is None:
                    warnings.append(f"{pack_dir.name}: no {kind} for '{code}' (initials will show)")
            if entry.get("agent") and resolve_asset("probe", "agent", code, packs=packs,
                                                    legacy=legacy, series=series) is None:
                err(f"agent for '{code}' not found in the pack or legacy layout")
            term = entry["terminal"]
            for kind in ("logo", "prompt"):
                if resolve_asset("probe", kind, term, packs=packs, legacy=legacy,
                                 series=series) is None:
                    warnings.append(f"{pack_dir.name}: no {kind} for terminal '{term}'")
        for agent in extra:
            if resolve_extra_agent(str(series), agent, packs=packs, legacy=legacy) is None:
                err(f"extra agent '{agent}' not found in the pack or legacy layout")
    return errors, warnings


def validate_all(roots: list[Path] | None = None, only: list[str] | None = None,
                 check_assets: bool = False,
                 legacy: list[Path] | None = None) -> tuple[list[str], list[str], int]:
    """Validate every pack under the roots. Returns (errors, warnings, packs_checked)."""
    errors: list[str] = []
    warnings: list[str] = []
    prefixes: dict[str, str] = {}
    checked = 0
    wanted = {s.upper() for s in only} if only else None
    for root in roots if roots is not None else pack_roots():
        if not root.is_dir():
            continue
        for manifest in sorted(root.glob("*/pack.json")):
            try:
                data = json.loads(manifest.read_text())
            except (OSError, ValueError) as exc:
                errors.append(f"{manifest.parent.name}: unreadable pack.json ({exc})")
                continue
            series = data.get("series") if isinstance(data, dict) else None
            if wanted is not None and series not in wanted:
                continue
            checked += 1
            e, w = validate_pack(manifest.parent, data, check_assets=check_assets, legacy=legacy)
            errors += e
            warnings += w
            leg = data.get("legacy") if isinstance(data, dict) else None
            prefix = leg.get("team_prefix") if isinstance(leg, dict) else None
            if isinstance(prefix, str) and isinstance(series, str):
                if prefix in prefixes and prefixes[prefix] != series:
                    errors.append(f"{manifest.parent.name}: legacy.team_prefix '{prefix}' "
                                  f"is also claimed by {prefixes[prefix]}")
                prefixes.setdefault(prefix, series)
    return errors, warnings, checked


# ── CLI ────────────────────────────────────────────────────────────────────

def _opt(argv: list[str], flag: str) -> Path | None:
    if flag in argv:
        i = argv.index(flag)
        if i + 1 >= len(argv):
            raise PackError(f"{flag} needs a value")
        value = argv[i + 1]
        del argv[i:i + 2]
        return Path(value)
    return None


def _opt_all(argv: list[str], flag: str) -> list[str]:
    """Every value of a repeatable flag, removed from argv."""
    values = []
    while flag in argv:
        i = argv.index(flag)
        if i + 1 >= len(argv) or not argv[i + 1]:
            raise PackError(f"{flag} needs a value")
        values.append(argv[i + 1])
        del argv[i:i + 2]
    return values


def main(argv: list[str]) -> int:
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0 if argv else 2
    cmd, args = argv[0], list(argv[1:])
    try:
        board, conf = _opt(args, "--board"), _opt(args, "--conf")
        extra = _opt_all(args, "--root") or None
        roots = pack_roots(extra)
        if cmd == "list":
            packs = load_packs(roots)
            if not packs:
                print("theme_packs: no packs found", file=sys.stderr)
                return 1
            for series, (pack_dir, data) in sorted(packs.items()):
                print(f"{series}\t{data.get('status', '?')}\t{data.get('title', '')}\t{pack_dir}")
            return 0
        if cmd == "resolve-theme" and len(args) == 1:
            series = resolve_theme(args[0], board=board, conf=conf, packs=load_packs(roots))
            if series:
                print(series)
                return 0
            return 1
        if cmd == "asset" and len(args) in (2, 3):
            team, kind = args[0], args[1]
            name = args[2] if len(args) == 3 else ""
            hit = resolve_asset(team, kind, name, board=board, conf=conf, roots=extra)
            if hit:
                print(hit)
                return 0
            return 1
        if cmd == "codename" and len(args) >= 2:
            if not SLUG_RE.match(args[0]):
                raise PackError(f"invalid team id: {args[0]!r}")
            # Unquoted shell words are joined, so `codename ios Jean-Luc Picard` works.
            code = codename_for(args[0], " ".join(args[1:]), board=board, conf=conf,
                                packs=load_packs(roots))
            if code:
                print(code)
                return 0
            return 1
        if cmd == "agents" and args:
            team = _opt(args, "--team")
            legacy_dir = _opt(args, "--legacy-dir")
            if len(args) != 1:
                raise PackError("agents takes exactly one group")
            result = agent_files(args[0], team=str(team) if team else None, board=board,
                                 conf=conf, packs=load_packs(roots),
                                 legacy_dir=str(legacy_dir) if legacy_dir else None)
            if result is None:
                return 1
            files, missing = result
            for name in missing:
                print(f"theme_packs: agent {name} for group {args[0]} not found", file=sys.stderr)
            if missing or not files:
                # Fail closed (XACA-2016-032): an empty or incomplete crew is
                # never an authoritative source, or sync --prune would delete
                # the deployed agents. Exit 2 (XACA-2016-033): the caller
                # deploys nothing for the group and skips its orphan check
                # and --prune (no fallback to any other crew).
                print(f"theme_packs: crew for group {args[0]} is incomplete "
                      f"({len(files)} found, {len(missing)} missing)", file=sys.stderr)
                return 2
            for source, name in files:
                print(f"{source}\t{name}")
            return 0
        if cmd == "validate":
            check_assets = "--assets" in args
            only = [a for a in args if a != "--assets"] or None
            errors, warnings, checked = validate_all(
                roots=roots, only=only, check_assets=check_assets,
                legacy=legacy_roots(extra) if extra else None)
            for w in warnings:
                print(f"WARN  {w}", file=sys.stderr)
            for e in errors:
                print(f"ERROR {e}", file=sys.stderr)
            if checked == 0:
                print("ERROR no packs found", file=sys.stderr)
                return 1
            print(f"{checked} pack(s) checked: {len(errors)} error(s), {len(warnings)} warning(s)")
            return 1 if errors else 0
    except PackError as exc:
        print(f"theme_packs: {exc}", file=sys.stderr)
        return 2
    print(f"theme_packs: bad usage: {' '.join(argv)} (see --help)", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
