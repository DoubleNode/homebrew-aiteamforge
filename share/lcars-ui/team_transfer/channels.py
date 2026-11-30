"""Transfer-channel resolution.

Every cataloged file is tagged with exactly one channel. A file with no channel rule is
"untagged" and counts as a CRITICAL gap reported at generation time.

Stdlib-only (the verifier imports this).
"""
from __future__ import annotations

import fnmatch
from glob import escape as _glob_escape  # default_rules() has a local named "glob"
import json
import os
import warnings
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable

# Channel identifiers. Order is for display.
GIT = "git"
EXPORT_KANBAN = "export_kanban"
EXPORT_DATABASE = "export_database"
# SECRETS_EXPORT — real, load-bearing channel even when nearly empty.
# Transport is operator-driven (e.g. scp) directly to the source secrets/ directory;
# it is intentionally NOT bundled inside the git-tracked export to keep sensitive
# material off shared channels. Operators drop files here before running the export.
# The file secrets/test-secrets.txt exists on purpose: it exercises the full
# pack/unpack path end-to-end without requiring real credentials in the repo.
# See docs/team-transfer/RUNBOOK.md § "Secrets Channel (secrets_export)".
SECRETS_EXPORT = "secrets_export"
AITEAMFORGE_PRODUCT = "aiteamforge_product"
USER_STATE = "user_state"
ICLOUD_EXCLUDED = "icloud_excluded"
UNTAGGED = "untagged"  # sentinel — never appears in a final manifest

ALL_CHANNELS = (GIT, EXPORT_KANBAN, EXPORT_DATABASE, SECRETS_EXPORT,
                AITEAMFORGE_PRODUCT, USER_STATE, ICLOUD_EXCLUDED)

# Deprecated aliases — kept for one release cycle; removed next sprint.
# Code that references these constants still resolves to the new channel value,
# but a DeprecationWarning is emitted the first time each alias is read.
#
# `_deprecated_alias_warned` is intentionally process-lifetime state — exactly
# one warning per interpreter run per alias is the design goal (avoids spamming
# scripts that loop over manifest entries). Do NOT clear this set per-call to
# "fix" missing warnings in tests; tests that assert on the warning must either
# run before any other code path accesses the alias, or reset the set explicitly
# in a fixture.
_deprecated_alias_warned: set[str] = set()


def _deprecated(old_name: str, new_name: str, value: str) -> str:
    """Emit a DeprecationWarning once per alias name and return the channel value."""
    if old_name not in _deprecated_alias_warned:
        _deprecated_alias_warned.add(old_name)
        warnings.warn(
            f"Channel constant '{old_name}' is deprecated. "
            f"Use '{new_name}' instead. "
            f"The alias will be removed in the next sprint.",
            DeprecationWarning,
            stacklevel=3,
        )
    return value


# Module-level __getattr__ fires for names not found in the module dict,
# so we must NOT define AITEAMFORGE or EXPORT as plain module vars here.
def __getattr__(name: str) -> str:
    if name == "AITEAMFORGE":
        return _deprecated("AITEAMFORGE", "AITEAMFORGE_PRODUCT", AITEAMFORGE_PRODUCT)
    if name == "EXPORT":
        return _deprecated("EXPORT", "EXPORT_KANBAN", EXPORT_KANBAN)
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")

# Packaged default config directory (relative to this file).
_PACKAGE_CONFIG_DIR = Path(__file__).parent / "config"

# XACA-1337-016: per-machine OVERLAY config directory. Client-specific team
# configs (freelance-<client>-<project>) must not ship in the package, so a
# machine that hosts such a team keeps its YAML here instead. Searched BEFORE the
# packaged dir, so an overlay file wins on a name collision. An absent dir is the
# normal consumer case. The variable override exists for tests and unusual
# layouts; an empty value means "unset" (default location).
OVERLAY_CONFIG_DIR_VAR = "AITEAMFORGE_TEAM_TRANSFER_CONFIG_DIR"


class TeamConfigError(ValueError):
    """A team config exists but is unusable (malformed overlay, overlay path that
    is not a directory). Raised instead of silently falling back to a packaged
    config or reporting 'no config' -- a broken overlay must be loud."""


def overlay_config_dir() -> Path:
    """Return the per-machine overlay dir (may not exist)."""
    override = os.environ.get(OVERLAY_CONFIG_DIR_VAR, "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".aiteamforge" / "team_transfer" / "config"


def _overlay_candidate(team: str) -> Path | None:
    """The overlay candidate for <team>, or None when no overlay dir exists.
    Raises TeamConfigError when the overlay path exists but is not a directory."""
    d = overlay_config_dir()
    if not d.exists():
        return None
    if not d.is_dir():
        raise TeamConfigError(
            f"team_transfer overlay path {d} exists but is not a directory "
            f"(fix it, or point ${OVERLAY_CONFIG_DIR_VAR} elsewhere)"
        )
    return d / f"{team}.yaml"


def _validate_overlay_config(team: str, path: Path, cfg: dict) -> None:
    """Structural check for overlay-sourced configs. Packaged configs are covered
    by test_migration_config_contract; overlays are hand-copied per machine and
    get no CI, so they are checked at load time and fail loudly."""
    problems = []
    declared = cfg.get("team")
    if not isinstance(declared, str) or not declared.strip():
        problems.append("missing 'team' key")
    elif declared != team and not path.is_symlink():
        problems.append(f"'team: {declared}' does not match file name {team!r}")
    pd = cfg.get("product_dir")
    if not isinstance(pd, str) or not pd.strip():
        problems.append("missing/empty 'product_dir'")
    if not isinstance(cfg.get("personas"), list):
        problems.append("missing 'personas' list")
    # "" is legitimate (Option B: absolute-path teams outside $HOME); absent is not.
    if not isinstance(cfg.get("home_relative_root"), str):
        problems.append("missing 'home_relative_root'")
    if problems:
        raise TeamConfigError(
            f"malformed team_transfer overlay config {path}: " + "; ".join(problems)
        )


@dataclass
class ChannelRule:
    """One mapping rule. The first matching rule wins."""
    pattern: str  # glob, matched against the absolute path
    channel: str

    def matches(self, abs_path: str) -> bool:
        return fnmatch.fnmatchcase(abs_path, self.pattern)


@dataclass
class ChannelConfig:
    """Resolved channel configuration. Later overrides win.

    Defaults are baked into the per-team YAML config (lcars-ui/team_transfer/config/<team>.yaml);
    an optional external YAML override file can be layered on top for per-path corrections
    without code changes (see build_config's yaml_overrides parameter).
    """
    rules: list[ChannelRule] = field(default_factory=list)

    def resolve(self, abs_path: str) -> str:
        """Return one of ALL_CHANNELS, or UNTAGGED if no rule matches."""
        # Walk in reverse so later rules (loaded last) take precedence.
        for rule in reversed(self.rules):
            if rule.matches(abs_path):
                return rule.channel
        return UNTAGGED


def load_team_config(team: str, *, config_dir: Path | None = None) -> dict:
    """Load and return the raw team YAML config as a dict.

    Resolution order:
      1. Explicit config_dir/<team>.yaml (if config_dir provided)
      2. Per-machine overlay: $AITEAMFORGE_TEAM_TRANSFER_CONFIG_DIR/<team>.yaml,
         default ~/.aiteamforge/team_transfer/config/<team>.yaml (XACA-1337-016)
      3. Packaged default: team_transfer/config/<team>.yaml
      4. FileNotFoundError

    An overlay file that exists but is malformed raises TeamConfigError; it never
    falls through to the packaged config.

    Tokens in the returned config are NOT yet resolved — call resolve_tokens() or
    default_rules() which handles token substitution.
    """
    candidates = _team_config_candidates(team, config_dir)

    overlay = _overlay_candidate(team)
    for path in candidates:
        if path.exists():
            if not path.is_file():
                raise TeamConfigError(f"team config {path} exists but is not a regular file")
            try:
                text = path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError) as e:
                raise TeamConfigError(f"cannot read team config {path}: {e}") from e
            cfg = _parse_team_yaml(text)
            if overlay is not None and path == overlay:
                _validate_overlay_config(team, path, cfg)
            return cfg

    searched = ", ".join(str(c) for c in candidates)
    raise FileNotFoundError(f"No team config found for {team!r}. Searched: {searched}")


def _team_config_candidates(team: str, config_dir: Path | None) -> list[Path]:
    """Candidate config paths, in resolution order. Single source of truth for
    load_team_config() and resolve_team_config_path() so the two cannot drift."""
    candidates: list[Path] = []
    if config_dir is not None:
        candidates.append(Path(config_dir) / f"{team}.yaml")
    overlay = _overlay_candidate(team)
    if overlay is not None:
        candidates.append(overlay)
    candidates.append(_PACKAGE_CONFIG_DIR / f"{team}.yaml")
    return candidates


def resolve_team_config_path(team: str, *, config_dir: Path | None = None) -> Path | None:
    """Return the path load_team_config() would actually read, or None if absent.

    XACA-0954-013: the missing-root remediation text names the config file to edit
    rather than making the operator know the packaged-config path convention.
    """
    for path in _team_config_candidates(team, config_dir):
        if path.exists():
            return path
    return None


REPO_ROOT_TOKEN = "{repo_root}"


def resolve_repo_root_token(team_config: dict, home_str: str, repo_root: Path | str | None) -> str | None:
    """The value of {repo_root} (XACA-2014), or None when it is unknown.

    An explicit repo_root (the generator's --repo-root) always wins. Without one,
    a team whose repo lives under $HOME (non-empty home_relative_root) uses
    {home}/{root}. A team with an EMPTY home_relative_root (Option B: its repo is
    outside $HOME, at a per-machine path) has no safe default: defaulting to
    $HOME would let a "{repo_root}/**" rule claim the whole home directory. So
    the value is None and every rule that needs it is skipped.
    """
    if repo_root:
        return str(Path(repo_root))
    root = team_config.get("home_relative_root", "")
    if root:
        return str(Path(home_str) / root)
    return None


def config_needs_repo_root(team_config: dict) -> bool:
    """True when a default rule or icloud_excluded glob uses {repo_root}."""
    d = team_config.get("defaults", {}) or {}
    pats = [e.get("pattern", "") for e in d.get("rules", []) or [] if isinstance(e, dict)]
    pats += [g for g in d.get("icloud_excluded", []) or [] if isinstance(g, str)]
    return any(REPO_ROOT_TOKEN in p for p in pats)


def default_rules(team_config: dict, home: Path | None = None,
                  repo_root: Path | str | None = None) -> list[ChannelRule]:
    """Build the baseline channel mapping from a team config dict.

    Reads the 'defaults.rules' list from team_config. Each rule entry has 'pattern'
    and 'channel' keys. Token substitution is applied to the pattern:
      {home}                  — str(home or Path.home())
      {root}                  — team_config['home_relative_root']
      {team}                  — team_config['team']
      {claude_project_dir_name} — team_config.get('claude_project_dir_name', '')
      {repo_root}             — see resolve_repo_root_token(); a rule that uses
                                it is SKIPPED when the value is unknown.

    Order: more-specific patterns AFTER more-general ones (later rules win).
    """
    h = str(home or Path.home())
    tokens = build_tokens(team_config, h)
    rr = resolve_repo_root_token(team_config, h, repo_root)

    def _sub(raw: str) -> str | None:
        if REPO_ROOT_TOKEN in raw:
            if rr is None:
                return None
            # glob.escape: a working_dir containing [ ] * ? (e.g. /tmp/re[po]) would
            # otherwise be read as glob syntax and match nothing (XACA-2014-019).
            raw = raw.replace(REPO_ROOT_TOKEN, _glob_escape(rr))
        return substitute_tokens(raw, tokens)

    rules: list[ChannelRule] = []
    for entry in team_config.get("defaults", {}).get("rules", []):
        raw_pattern = entry.get("pattern", "")
        channel = entry.get("channel", "")
        if not raw_pattern or not channel:
            continue
        pattern = _sub(raw_pattern)
        if pattern is None:
            continue
        rules.append(ChannelRule(pattern, channel))

    # icloud_excluded shorthand list
    for glob in team_config.get("defaults", {}).get("icloud_excluded", []):
        pattern = _sub(glob)
        if pattern is None:
            continue
        rules.append(ChannelRule(pattern, ICLOUD_EXCLUDED))

    return rules


def build_tokens(team_config: dict, home_str: str) -> dict[str, str]:
    """Build the substitution token dict for a team config."""
    root = team_config.get("home_relative_root", "")
    team = team_config.get("team", "")
    claude_dir = team_config.get("claude_project_dir_name", "")
    return {
        "{home}": home_str,
        "{root}": root,
        "{team}": team,
        "{claude_project_dir_name}": claude_dir,
    }


def substitute_tokens(s: str, tokens: dict[str, str]) -> str:
    for tok, val in tokens.items():
        s = s.replace(tok, val)
    return s


def load_overrides_yaml(yaml_path: Path) -> list[ChannelRule]:
    """Parse the YAML override file. Tolerates absent file (returns empty list).

    Format:
        overrides:
          - pattern: "<glob>"
            channel: "<channel-name>"
        icloud_excluded:
          - "<glob>"
          - "<glob>"

    No PyYAML dependency — we parse the trivial subset we need by hand to keep the
    verifier stdlib-only.
    """
    if not yaml_path.exists():
        return []
    text = yaml_path.read_text(encoding="utf-8")
    return _parse_minimal_yaml_overrides(text)


def _parse_minimal_yaml_overrides(text: str) -> list[ChannelRule]:
    """Parse the limited YAML subset used by the overrides file passed to load_overrides_yaml.

    Two top-level keys: `overrides` (list of {pattern, channel} maps) and
    `icloud_excluded` (list of glob strings). Supports `#` comments and quoted strings.
    No nesting beyond what's documented above.
    """
    rules: list[ChannelRule] = []
    section: str | None = None
    pending_pattern: str | None = None
    pending_channel: str | None = None

    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        # Top-level key
        if line and not line.startswith((" ", "\t")) and line.endswith(":"):
            # Flush any pending override pair before changing sections.
            if pending_pattern and pending_channel:
                rules.append(ChannelRule(pending_pattern, pending_channel))
                pending_pattern = pending_channel = None
            section = line[:-1].strip()
            continue

        stripped = line.strip()
        if section == "overrides":
            # Lines look like:  - pattern: "..."   then  channel: "..."
            if stripped.startswith("- pattern:"):
                # A previous unfinished pair? flush.
                if pending_pattern and pending_channel:
                    rules.append(ChannelRule(pending_pattern, pending_channel))
                    pending_pattern = pending_channel = None
                pending_pattern = _yaml_value(stripped[len("- pattern:"):])
            elif stripped.startswith("pattern:"):
                if pending_pattern and pending_channel:
                    rules.append(ChannelRule(pending_pattern, pending_channel))
                    pending_pattern = pending_channel = None
                pending_pattern = _yaml_value(stripped[len("pattern:"):])
            elif stripped.startswith("channel:"):
                pending_channel = _yaml_value(stripped[len("channel:"):])
                if pending_pattern and pending_channel:
                    rules.append(ChannelRule(pending_pattern, pending_channel))
                    pending_pattern = pending_channel = None
        elif section == "icloud_excluded":
            if stripped.startswith("-"):
                pat = _yaml_value(stripped[1:])
                rules.append(ChannelRule(pat, ICLOUD_EXCLUDED))

    # Flush trailing pair.
    if pending_pattern and pending_channel:
        rules.append(ChannelRule(pending_pattern, pending_channel))
    return rules


def _yaml_value(s: str) -> str:
    s = s.strip()
    if (s.startswith('"') and s.endswith('"')) or (s.startswith("'") and s.endswith("'")):
        return s[1:-1]
    return s


def _parse_team_yaml(text: str) -> dict:
    """Parse the team YAML config file into a plain dict.

    Handles the schema used by team_transfer/config/<team>.yaml:
      - Scalar top-level keys (team, home_relative_root, board_filename, etc.)
      - defaults.rules: list of {pattern, channel} maps
      - defaults.icloud_excluded: list of glob strings
      - databases: list of {path, cls} maps
      - overrides: list of {pattern, channel} maps (user-editable slot for per-path corrections)
      - personas / persona_dirs (XACA-0954-003/004): plain top-level lists of strings.
        A "key:" header with no items (or an inline "key: []") produces an
        explicit empty list — distinct from the key being absent entirely,
        which callers (domain_knowledge) treat as a hard gap.

    No PyYAML dependency — stdlib-only hand parser for the subset we need.
    """
    result: dict = {
        "defaults": {"rules": [], "icloud_excluded": []},
        "databases": [],
        "overrides": [],
    }
    # Top-level keys that are plain lists-of-strings (not lists-of-dicts like
    # databases/overrides, and not nested under defaults like icloud_excluded).
    _GENERIC_LIST_KEYS = ("personas", "persona_dirs")

    # Stack-based section tracking: section path as list of strings.
    # e.g. ["defaults"] or ["defaults", "rules"] or ["databases"]
    section_path: list[str] = []
    # Whether we're inside a list-item block (collecting key:value pairs into a pending dict).
    pending_item: dict | None = None

    def _flush_item():
        nonlocal pending_item
        if pending_item is None:
            return
        item = pending_item
        pending_item = None
        if section_path == ["defaults", "rules"] and item:
            result["defaults"]["rules"].append(item)
        elif section_path == ["databases"] and item:
            result["databases"].append(item)
        elif section_path == ["overrides"] and item:
            result["overrides"].append(item)

    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue

        # Measure indentation.
        indent = len(line) - len(line.lstrip())
        stripped = line.strip()

        # Top-level scalar or section key (indent == 0, ends with colon or has value).
        if indent == 0:
            _flush_item()
            section_path = []
            if ":" in stripped:
                key, _, val = stripped.partition(":")
                key = key.strip()
                val = val.strip()
                if val:
                    if key in _GENERIC_LIST_KEYS and val == "[]":
                        # Explicit empty list, e.g. "personas: []" — a real
                        # empty list, not the literal string "[]".
                        result[key] = []
                    else:
                        # Scalar value
                        result[key] = _yaml_value(val) if val else val
                else:
                    # Section start
                    section_path = [key]
                    if key in _GENERIC_LIST_KEYS:
                        # Initialize now so "key:" with zero following items still
                        # yields an explicit [] (key present) rather than the key
                        # being absent from result entirely.
                        result[key] = []
            continue

        # Indent == 2: section member or nested section.
        if indent == 2:
            if stripped.startswith("- "):
                # List item under a top-level section.
                _flush_item()
                item_val = stripped[2:].strip()
                if ":" in item_val:
                    # Inline dict start: "- pattern: ..."
                    k, _, v = item_val.partition(":")
                    pending_item = {k.strip(): _yaml_value(v.strip())}
                else:
                    # Plain string list item.
                    if section_path == ["defaults"]:
                        pass  # shouldn't happen
                    elif section_path == ["defaults", "icloud_excluded"]:
                        result["defaults"]["icloud_excluded"].append(_yaml_value(item_val))
                    elif len(section_path) == 1 and section_path[0] in _GENERIC_LIST_KEYS:
                        result[section_path[0]].append(_yaml_value(item_val))
            elif ":" in stripped:
                key, _, val = stripped.partition(":")
                key = key.strip()
                val = val.strip()
                if val:
                    # Scalar in current section, e.g. "rules:" with no value would not land here
                    # but "icloud_excluded: []" or similar might.
                    if section_path:
                        # Could be a sub-section scalar (e.g. board_filename: ...) — treat as top-level
                        result[key] = _yaml_value(val)
                else:
                    # Sub-section key e.g. "rules:" under "defaults:"
                    if section_path:
                        section_path = [section_path[0], key]
            continue

        # Indent == 4: key inside a list-item dict, OR plain list item under a level-2 section.
        if indent == 4:
            if stripped.startswith("- "):
                _flush_item()
                item_val = stripped[2:].strip()
                if ":" in item_val:
                    k, _, v = item_val.partition(":")
                    pending_item = {k.strip(): _yaml_value(v.strip())}
                else:
                    # Plain string under defaults.icloud_excluded or similar.
                    if section_path[-1:] == ["icloud_excluded"]:
                        result["defaults"]["icloud_excluded"].append(_yaml_value(item_val))
            elif ":" in stripped and pending_item is not None:
                k, _, v = stripped.partition(":")
                pending_item[k.strip()] = _yaml_value(v.strip())
            elif ":" in stripped:
                # Scalar key at indent 4 inside a known list section — add to pending
                pass
            continue

        # Indent == 6: continuation keys inside a list-item dict.
        if indent == 6 and pending_item is not None and ":" in stripped:
            k, _, v = stripped.partition(":")
            pending_item[k.strip()] = _yaml_value(v.strip())

    _flush_item()
    return result


def build_config(
    home: Path | None = None,
    yaml_overrides: Path | None = None,
    team: str | None = None,
    team_config: dict | None = None,
    team_config_dir: Path | None = None,
    repo_root: Path | str | None = None,
) -> ChannelConfig:
    """Compose the full rule list: team defaults first, then YAML overrides (which win).

    Args:
        home: Override for Path.home(). Defaults to current user's home.
        yaml_overrides: Path to an optional user-facing YAML override file (overrides: section).
        team: Team name to load packaged defaults for (e.g. 'finance'). If None and
              team_config is None, no defaults are loaded.
        team_config: Pre-loaded team config dict (from load_team_config). Takes precedence
                     over the `team` argument.
        team_config_dir: Optional directory to search for team YAML before package defaults.
        repo_root: The team repo's root (the generator's --repo-root), used for the
                   {repo_root} token (XACA-2014).
    """
    rules: list[ChannelRule] = []

    # Load team config if requested.
    cfg: dict | None = team_config
    if cfg is None and team is not None:
        cfg = load_team_config(team, config_dir=team_config_dir)

    if cfg is not None:
        rules.extend(default_rules(cfg, home=home, repo_root=repo_root))

    if yaml_overrides:
        rules.extend(load_overrides_yaml(yaml_overrides))

    return ChannelConfig(rules=rules)
