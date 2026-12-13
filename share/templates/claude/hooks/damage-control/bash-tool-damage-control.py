#!/usr/bin/env python3
# /// script
# requires-python = ">=3.8"
# dependencies = ["pyyaml"]
# ///
"""
Claude Code Security Firewall - Python/UV Implementation
=========================================================

Blocks dangerous commands before execution via PreToolUse hook.
Loads patterns from patterns.yaml for easy customization.

Exit codes:
  0 = Allow command (or JSON output with permissionDecision)
  2 = Block command (stderr fed back to Claude)

JSON output for ask patterns:
  {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "ask", "permissionDecisionReason": "..."}}
"""

import json
import sys
import re
import os
import fnmatch
from pathlib import Path
from typing import Tuple, List, Dict, Any, Optional

try:
    import yaml
except ImportError:
    # XACA-0417: settings.json runs this guard with plain python3, because
    # `uv run` cost 1-4s per call and the 5s hook timeout fired under load,
    # letting the command run unchecked. Where python3 lacks pyyaml, re-run
    # under uv (it installs pyyaml from the inline metadata); otherwise fail
    # closed rather than let every command through.
    if os.environ.get("DAMAGE_CONTROL_UV_REEXEC") != "1":
        import subprocess
        # Run uv as a CHILD, never exec: uv's own failures (offline with a cold
        # cache, a broken install) exit 1, which Claude Code treats as
        # non-blocking. Only a real verdict from the guard (0 allow, 2 block)
        # is passed through; stdin/stdout are inherited, so JSON "ask" output
        # still reaches Claude Code.
        try:
            rc = subprocess.run(
                ["uv", "run", "--quiet", os.path.abspath(__file__)],
                env=dict(os.environ, DAMAGE_CONTROL_UV_REEXEC="1"),
            ).returncode
        except OSError:
            rc = None
        if rc in (0, 2):
            sys.exit(rc)
    print("BLOCKED: damage-control cannot load pyyaml (python3 lacks it and the uv "
          "fallback is unavailable or failed). Install pyyaml or fix uv to restore "
          "the guard.", file=sys.stderr)
    sys.exit(2)


def is_glob_pattern(pattern: str) -> bool:
    """Check if pattern contains glob wildcards."""
    return '*' in pattern or '?' in pattern or '[' in pattern


def glob_to_regex(glob_pattern: str) -> str:
    """Convert a glob pattern to a regex pattern for matching in commands."""
    # Escape special regex chars except * and ?
    result = ""
    for char in glob_pattern:
        if char == '*':
            result += r'[^\s/]*'  # Match any chars except whitespace and path sep
        elif char == '?':
            result += r'[^\s/]'   # Match single char except whitespace and path sep
        elif char in r'\.^$+{}[]|()':
            result += '\\' + char
        else:
            result += char
    return result

# ============================================================================
# OPERATION PATTERNS - Edit these to customize what operations are blocked
# ============================================================================
# {path} will be replaced with the escaped path at runtime

# Operations blocked for READ-ONLY paths (all modifications)
WRITE_PATTERNS = [
    (r'>\s*{path}', "write"),
    (r'\btee\s+(?!.*-a).*{path}', "write"),
]

APPEND_PATTERNS = [
    (r'>>\s*{path}', "append"),
    (r'\btee\s+-a\s+.*{path}', "append"),
    (r'\btee\s+.*-a.*{path}', "append"),
]

EDIT_PATTERNS = [
    (r'\bsed\s+-i.*{path}', "edit"),
    (r'\bperl\s+-[^\s]*i.*{path}', "edit"),
    (r'\bawk\s+-i\s+inplace.*{path}', "edit"),
]

MOVE_COPY_PATTERNS = [
    (r'\bmv\s+.*\s+{path}', "move"),
    (r'\bcp\s+.*\s+{path}', "copy"),
]

DELETE_PATTERNS = [
    (r'\brm\s+.*{path}', "delete"),
    (r'\bunlink\s+.*{path}', "delete"),
    (r'\brmdir\s+.*{path}', "delete"),
    (r'\bshred\s+.*{path}', "delete"),
]

PERMISSION_PATTERNS = [
    (r'\bchmod\s+.*{path}', "chmod"),
    (r'\bchown\s+.*{path}', "chown"),
    (r'\bchgrp\s+.*{path}', "chgrp"),
]

TRUNCATE_PATTERNS = [
    (r'\btruncate\s+.*{path}', "truncate"),
    (r':\s*>\s*{path}', "truncate"),
]

# Combined patterns for read-only paths (block ALL modifications)
READ_ONLY_BLOCKED = (
    WRITE_PATTERNS +
    APPEND_PATTERNS +
    EDIT_PATTERNS +
    MOVE_COPY_PATTERNS +
    DELETE_PATTERNS +
    PERMISSION_PATTERNS +
    TRUNCATE_PATTERNS
)

# Patterns for no-delete paths (block ONLY delete operations)
NO_DELETE_BLOCKED = DELETE_PATTERNS

# ============================================================================
# CONFIGURATION LOADING
# ============================================================================

def get_config_path() -> Path:
    """Get path to patterns.yaml, checking multiple locations."""
    # 1. Check project hooks directory (installed location)
    project_dir = os.environ.get("CLAUDE_PROJECT_DIR")
    if project_dir:
        project_config = Path(project_dir) / ".claude" / "hooks" / "damage-control" / "patterns.yaml"
        if project_config.exists():
            return project_config

    # 2. Check script's own directory (installed location)
    script_dir = Path(__file__).parent
    local_config = script_dir / "patterns.yaml"
    if local_config.exists():
        return local_config

    # 3. Check skill root directory (development location)
    skill_root = script_dir.parent.parent / "patterns.yaml"
    if skill_root.exists():
        return skill_root

    return local_config  # Default, even if it doesn't exist


def load_config() -> Dict[str, Any]:
    """Load patterns from YAML config file."""
    config_path = get_config_path()

    if not config_path.exists():
        print(f"Warning: Config not found at {config_path}", file=sys.stderr)
        return {"bashToolPatterns": [], "zeroAccessPaths": [], "readOnlyPaths": [], "noDeletePaths": []}

    with open(config_path, "r") as f:
        return yaml.safe_load(f) or {}


# ============================================================================
# PATH CHECKING
# ============================================================================

def check_path_patterns(command: str, path: str, patterns: List[Tuple[str, str]], path_type: str) -> Tuple[bool, str]:
    """Check command against a list of patterns for a specific path.

    Supports both:
    - Literal paths: ~/.bashrc, /etc/hosts (prefix matching)
    - Glob patterns: *.lock, *.md, src/* (glob matching)
    """
    if is_glob_pattern(path):
        # Glob pattern - convert to regex for command matching
        glob_regex = glob_to_regex(path)
        for pattern_template, operation in patterns:
            # For glob patterns, we check if the operation + glob appears in command
            # e.g., "rm *.lock" should match DELETE_PATTERNS with *.lock
            try:
                # Build a regex that matches: operation ... glob_pattern
                # Extract the command prefix from pattern_template (e.g., '\brm\s+.*' from '\brm\s+.*{path}')
                cmd_prefix = pattern_template.replace("{path}", "")
                if cmd_prefix and re.search(cmd_prefix + glob_regex, command, re.IGNORECASE):
                    return True, f"Blocked: {operation} operation on {path_type} {path}"
            except re.error:
                continue
    else:
        # Original literal path matching (prefix-based)
        expanded = os.path.expanduser(path)
        escaped_expanded = re.escape(expanded)
        escaped_original = re.escape(path)

        # Absolute paths must match at a path-component boundary, not embedded
        # inside a longer path. Without this, readOnly '/bin/' matches
        # 'rm /opt/homebrew/bin/claude' and '/usr/' matches '/opt/.../usr/...'.
        # The lookbehind rejects a match preceded by a path char (\w . / -), so
        # 'rm /bin/ls' (space before) still matches but '/opt/homebrew/bin/'
        # does not. Strictly reduces false positives; real system-path ops
        # remain blocked.
        boundary = r'(?<![\w./-])'
        if expanded.startswith('/'):
            escaped_expanded = boundary + escaped_expanded
        if path.startswith('/'):
            escaped_original = boundary + escaped_original

        for pattern_template, operation in patterns:
            # Check both expanded path (/Users/x/.ssh/) and original tilde form (~/.ssh/)
            pattern_expanded = pattern_template.replace("{path}", escaped_expanded)
            pattern_original = pattern_template.replace("{path}", escaped_original)
            try:
                if re.search(pattern_expanded, command) or re.search(pattern_original, command):
                    return True, f"Blocked: {operation} operation on {path_type} {path}"
            except re.error:
                continue

    return False, ""


# ============================================================================
# OWN-WORKTREE DOWNGRADE (XACA-1880 S12)
# ============================================================================
# An "ask" freezes an unattended kb-run worker lane until a human presses 1.
# A bashToolPatterns rule tagged `worktreeDowngrade: paths|stash` in
# patterns.yaml is downgraded from ask to allow-and-log ONLY when every check
# below passes. Any doubt, unparsed shape or exception -> keep the ask
# (fail closed). Rules that BLOCK are never consulted here.
#
#   1. The command is ONE simple command: no ; & | ` $ < > ( ) \ newline,
#      no env-var prefix, no `git -C`/`-c` globals; it tokenises with shlex.
#   2. GIT_DIR / GIT_WORK_TREE are not set in the hook's environment.
#   3. cwd is a linked worktree: --git-common-dir != --git-dir, and the
#      worktree top-level path contains "/worktrees/".
#   4. The checked-out branch is <prefix>/<id>, prefix in KB_BRANCH_RE
#      (feature/bugfix/refactor/hotfix/chore) and id ticket-like (xaca-1880).
#   5a. paths (`git checkout -- <p>...`, `git restore [-W|-S|-q] [--] <p>...`):
#      every path is non-empty, has no ~ / glob / ":" pathspec magic, and its
#      realpath (symlinks resolved, ".." collapsed) is inside the worktree's
#      realpath top-level.
#   5b. stash (`git stash drop [-q] stash@{n}`): exactly one stash@{n} ref
#      (git refuses a bare SHA for drop, so none is accepted). The entry's
#      reflog subject must be "On <current-branch>: <msg>", i.e. created by
#      `git stash push -m` on THIS worktree's branch, and <msg> must contain
#      the branch name, the item id (xaca-1880) or the id without its hyphen
#      (xaca1880). Untagged "WIP on ..." entries, foreign-tagged entries and a
#      bare `git stash drop` keep asking.
#      Residual risk (documented, accepted): stash@{n} is resolved at hook
#      time; a concurrent `stash push` from another session between the hook
#      and execution would shift indices. Workers should prefer WIP commits.
#
# Each downgrade appends one JSON line to WORKTREE_ALLOW_LOG (override with
# $DAMAGE_CONTROL_WORKTREE_ALLOW_LOG). A log failure never blocks or crashes.
# Kill switch: DAMAGE_CONTROL_WORKTREE_DOWNGRADE=0 restores the plain ask.

#   6. (PR #1416 review, XACA-1880-014) The SESSION is the worktree's own worker:
#      $CC_SESSION_NAME (exported by kb-run before it launches claude) starts with
#      exactly "<ITEM>: " and <ITEM> is this branch's item. Gate sessions share the
#      implementer's worktree but are named "[Review] ...", "[Test] ...", "[UX] ...",
#      "[Debug] ...", and a coordinator "<REL>: ... (coordinator)"; none of them, and
#      no unnamed session, is downgraded. An allowlist, so a new role fails closed.
#   (XACA-1880-015/016) `{` and `}` keep the ask for path rules: bash brace
#      expansion turns `{.,/etc/x}` into two paths the realpath check never sees.
#      `#` keeps the ask everywhere (a comment token would be read as a path).
#      `stash@{n}` is exempt only because the stash rule accepts exactly one
#      token matching _STASH_REF_RE (no comma, no `..`, so bash never expands it).

WORKTREE_ALLOW_LOG = "~/.claude/logs/damage-control-worktree-allow.jsonl"
KB_BRANCH_RE = re.compile(r'^(feature|bugfix|refactor|hotfix|chore)/([a-z][a-z0-9]{1,15}-[0-9]{1,6})$')
_WORKER_SESSION_RE = re.compile(r'^([A-Z][A-Z0-9]{1,15}-[0-9]{1,6}): ')
_UNSAFE_SHELL_CHARS = set(';&|`$<>()\\\n\r#')
_UNSAFE_PATH_RULE_CHARS = set('{}')
_STASH_REF_RE = re.compile(r'^stash@\{([0-9]{1,4})\}$')
_GIT_TIMEOUT = 2


def _git(args: List[str], cwd: str) -> str:
    """Run a read-only git query in cwd; raise on any failure."""
    import subprocess
    result = subprocess.run(
        ["git", *args], cwd=cwd, capture_output=True, text=True,
        timeout=_GIT_TIMEOUT, stdin=subprocess.DEVNULL,
    )
    if result.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def _worktree_context(cwd: str) -> Dict[str, str]:
    """Return {top, branch, item} for a kb-run worktree, else raise."""
    if os.environ.get("GIT_DIR") or os.environ.get("GIT_WORK_TREE"):
        raise RuntimeError("GIT_DIR/GIT_WORK_TREE set")
    out = _git(["rev-parse", "--path-format=absolute", "--git-common-dir",
                "--git-dir", "--show-toplevel"], cwd).splitlines()
    if len(out) != 3:
        raise RuntimeError("unexpected rev-parse output")
    common, gitdir, top = (os.path.realpath(p) for p in out)
    if common == gitdir:
        raise RuntimeError("not a linked worktree")
    if "/worktrees/" not in top + "/":
        raise RuntimeError("worktree path lacks /worktrees/")
    branch = _git(["symbolic-ref", "--quiet", "--short", "HEAD"], cwd).strip()
    m = KB_BRANCH_RE.match(branch)
    if not m:
        raise RuntimeError(f"branch {branch!r} is not a kb item branch")
    return {"top": top, "branch": branch, "item": m.group(2)}


def _paths_inside(paths: List[str], cwd: str, top: str) -> bool:
    if not paths:
        return False
    for p in paths:
        if not p or p.startswith(("~", ":")) or any(c in p for c in "*?["):
            return False
        candidate = p if os.path.isabs(p) else os.path.join(cwd, p)
        real = os.path.realpath(candidate)
        if real != top and not real.startswith(top + os.sep):
            return False
    return True


def _paths_from(tokens: List[str]) -> Optional[List[str]]:
    """Extract path args for checkout/restore; None if the shape is not covered."""
    sub = tokens[1]
    rest = tokens[2:]
    if sub == "checkout":
        # Only `git checkout -- <paths...>` (no tree-ish, no flags).
        if not rest or rest[0] != "--":
            return None
        return rest[1:]
    if sub == "restore":
        allowed_opts = {"--worktree", "-W", "--staged", "-S", "--quiet", "-q"}
        paths: List[str] = []
        seen_dd = False
        for tok in rest:
            if not seen_dd and tok == "--":
                seen_dd = True
            elif not seen_dd and tok.startswith("-"):
                if tok not in allowed_opts:
                    return None
            else:
                paths.append(tok)
        return paths
    return None


def _stash_owned(tokens: List[str], cwd: str, ctx: Dict[str, str]) -> bool:
    if tokens[1:3] != ["stash", "drop"]:
        return False
    args = [t for t in tokens[3:] if t not in ("-q", "--quiet")]
    if len(args) != 1:
        return False  # bare drop (implicit stash@{0}) or extra args -> ask
    m = _STASH_REF_RE.match(args[0])
    if not m:
        return False
    index = int(m.group(1))
    subjects = _git(["stash", "list", "--format=%gs"], cwd).splitlines()
    if index >= len(subjects):
        return False
    prefix = f"On {ctx['branch']}: "
    subject = subjects[index]
    if not subject.startswith(prefix):
        return False  # untagged "WIP on ..." or created on another branch
    msg = subject[len(prefix):].lower()
    tags = {ctx["branch"].lower(), ctx["item"], ctx["item"].replace("-", "")}
    return any(t in msg for t in tags)


def worktree_downgrade(command: str, kind: str, cwd: str) -> Optional[Dict[str, Any]]:
    """Return a log record if this ask may be downgraded, else None. Never raises."""
    try:
        if os.environ.get("DAMAGE_CONTROL_WORKTREE_DOWNGRADE", "1") == "0":
            return None
        if kind not in ("paths", "stash") or not cwd or not os.path.isabs(cwd):
            return None
        if any(c in _UNSAFE_SHELL_CHARS for c in command):
            return None
        if kind == "paths" and any(c in _UNSAFE_PATH_RULE_CHARS for c in command):
            return None
        import shlex
        tokens = shlex.split(command, posix=True)
        if len(tokens) < 3 or tokens[0] != "git":
            return None
        ctx = _worktree_context(cwd)
        sm = _WORKER_SESSION_RE.match(os.environ.get("CC_SESSION_NAME", ""))
        if not sm or sm.group(1).lower() != ctx["item"]:
            return None  # not this worktree's own worker session (gate, coordinator, unnamed)
        if kind == "paths":
            paths = _paths_from(tokens)
            if paths is None or not _paths_inside(paths, cwd, ctx["top"]):
                return None
        elif not _stash_owned(tokens, cwd, ctx):
            return None
        return {"cwd": cwd, "branch": ctx["branch"], "worktree": ctx["top"],
                "kind": kind, "command": command}
    except Exception:
        return None


def log_worktree_allow(record: Dict[str, Any]) -> None:
    """Append one JSON line; swallow every error (must not block or crash)."""
    try:
        import datetime
        path = Path(os.path.expanduser(
            os.environ.get("DAMAGE_CONTROL_WORKTREE_ALLOW_LOG") or WORKTREE_ALLOW_LOG))
        path.parent.mkdir(parents=True, exist_ok=True)
        line = dict(record)
        line["ts"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        with open(path, "a") as f:
            f.write(json.dumps(line, sort_keys=True) + "\n")
    except Exception:
        pass


def check_command(command: str, config: Dict[str, Any], cwd: Optional[str] = None) -> Tuple[bool, bool, str]:
    """3-tuple view of evaluate_command (kept for existing callers/tests)."""
    blocked, ask, reason, _ = evaluate_command(command, config, cwd)
    return blocked, ask, reason


def evaluate_command(command: str, config: Dict[str, Any], cwd: Optional[str] = None) -> Tuple[bool, bool, str, Optional[Dict[str, Any]]]:
    """Check if command should be blocked or requires confirmation.

    Returns: (blocked, ask, reason, downgrade_record)
      - blocked=True, ask=False: Block the command
      - blocked=False, ask=True: Show confirmation dialog
      - blocked=False, ask=False: Allow the command; downgrade_record is a
        dict when an ask was downgraded by the own-worktree rule (log it).
    With cwd=None the own-worktree downgrade is never applied.
    """
    patterns = config.get("bashToolPatterns", [])
    zero_access_paths = config.get("zeroAccessPaths", [])
    read_only_paths = config.get("readOnlyPaths", [])
    no_delete_paths = config.get("noDeletePaths", [])
    allow_patterns = config.get("allowPatterns", [])

    # 0. Allowlist: explicit, tightly-scoped exceptions checked FIRST. A command
    #    matching any allowPattern is permitted outright (bypasses the block/ask
    #    rules below). Allow patterns MUST be anchored to a single command
    #    (^...$) so dangerous operations cannot be smuggled via chaining
    #    (&&, ;, |) — see allowPatterns in patterns.yaml.
    for item in allow_patterns:
        pattern = item.get("pattern", "")
        try:
            if pattern and re.search(pattern, command, re.IGNORECASE):
                return False, False, "", None  # explicitly allowed
        except re.error:
            continue

    # 1. Check against patterns from YAML (may block or ask)
    downgrade = None
    for item in patterns:
        pattern = item.get("pattern", "")
        reason = item.get("reason", "Blocked by pattern")
        should_ask = item.get("ask", False)

        try:
            if re.search(pattern, command, re.IGNORECASE):
                if should_ask:
                    # XACA-1880 S12: a rule tagged worktreeDowngrade may be
                    # downgraded to allow-and-log in the session's own kb-run
                    # worktree. Keep scanning so any later block/ask (or a
                    # path guard below) still wins; otherwise ask as before.
                    kind = item.get("worktreeDowngrade")
                    if kind and cwd:
                        if downgrade is None:
                            downgrade = worktree_downgrade(command, kind, cwd)
                        if downgrade is not None and downgrade.get("kind") == kind:
                            downgrade.setdefault("reasons", []).append(reason)
                            continue
                    return False, True, reason, None  # Ask for confirmation
                else:
                    return True, False, f"Blocked: {reason}", None  # Block
        except re.error:
            continue

    # 2. Check for ANY access to zero-access paths (including reads)
    for zero_path in zero_access_paths:
        if is_glob_pattern(zero_path):
            # Convert glob to regex for command matching
            glob_regex = glob_to_regex(zero_path)
            try:
                if re.search(glob_regex, command, re.IGNORECASE):
                    return True, False, f"Blocked: zero-access pattern {zero_path} (no operations allowed)", None
            except re.error:
                continue
        else:
            # Original literal path matching
            expanded = os.path.expanduser(zero_path)
            escaped_expanded = re.escape(expanded)
            escaped_original = re.escape(zero_path)

            # Check both expanded path (/Users/x/.ssh/) and original tilde form (~/.ssh/)
            if re.search(escaped_expanded, command) or re.search(escaped_original, command):
                return True, False, f"Blocked: zero-access path {zero_path} (no operations allowed)", None

    # 3. Check for modifications to read-only paths (reads allowed)
    for readonly in read_only_paths:
        blocked, reason = check_path_patterns(command, readonly, READ_ONLY_BLOCKED, "read-only path")
        if blocked:
            return True, False, reason, None

    # 4. Check for deletions on no-delete paths (read/write/edit allowed)
    for no_delete in no_delete_paths:
        blocked, reason = check_path_patterns(command, no_delete, NO_DELETE_BLOCKED, "no-delete path")
        if blocked:
            return True, False, reason, None

    return False, False, "", downgrade


# ============================================================================
# MAIN
# ============================================================================

def main() -> None:
    config = load_config()

    # Read hook input from stdin
    try:
        input_data = json.load(sys.stdin)
    except json.JSONDecodeError as e:
        print(f"Error: Invalid JSON input: {e}", file=sys.stderr)
        sys.exit(1)
    except Exception as e:
        print(f"Error reading input: {e}", file=sys.stderr)
        sys.exit(1)

    tool_name = input_data.get("tool_name", "")
    tool_input = input_data.get("tool_input", {})

    # Only check Bash commands
    if tool_name != "Bash":
        sys.exit(0)

    command = tool_input.get("command", "")
    if not command:
        sys.exit(0)

    # Claude Code passes the session cwd in the hook input; fall back to ours.
    cwd = input_data.get("cwd") or os.getcwd()
    # XACA-1880-018: a tool call made inside a subagent carries `agent_id` in the
    # hook input (Claude Code hooks docs, "common input fields"). A subagent
    # inherits its parent's environment, CC_SESSION_NAME included, so the
    # session-identity check alone cannot tell a worker from a fallback gate
    # Agent it spawned. Subagents never get the own-worktree downgrade: with
    # cwd=None evaluate_command() keeps the original ask. Fails closed.
    if input_data.get("agent_id"):
        cwd = None

    # Check the command
    is_blocked, should_ask, reason, downgrade = evaluate_command(command, config, cwd)
    if downgrade is not None and not is_blocked and not should_ask:
        log_worktree_allow(downgrade)

    if is_blocked:
        print(f"SECURITY: {reason}", file=sys.stderr)
        print(f"Command: {command[:100]}{'...' if len(command) > 100 else ''}", file=sys.stderr)
        sys.exit(2)
    elif should_ask:
        # Output JSON to trigger confirmation dialog
        output = {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "ask",
                "permissionDecisionReason": reason
            }
        }
        print(json.dumps(output))
        sys.exit(0)
    else:
        sys.exit(0)


if __name__ == "__main__":
    main()
