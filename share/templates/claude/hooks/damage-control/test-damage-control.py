# /// script
# requires-python = ">=3.8"
# dependencies = ["pyyaml"]
# ///
"""
Damage Control Test Runner - Python/UV
=======================================

Tests damage control hooks via CLI or interactive mode.

Usage:
  # Interactive mode - test Bash, Edit, Write hooks interactively
  uv run test-damage-control.py -i
  uv run test-damage-control.py --interactive

  # CLI mode - test a single command
  uv run test-damage-control.py <hook> <tool_name> <command_or_path> [--expect-blocked|--expect-allowed]

Examples:
  # Interactive mode
  uv run test-damage-control.py -i

  # Test bash hook blocks rm -rf
  uv run test-damage-control.py bash Bash "rm -rf /tmp" --expect-blocked

  # Test edit hook blocks zero-access path
  uv run test-damage-control.py edit Edit "~/.ssh/id_rsa" --expect-blocked

  # Test bash allows safe command
  uv run test-damage-control.py bash Bash "ls -la" --expect-allowed

  # Own-worktree downgrade suite (XACA-1880 S12; temp-dir git fixtures only)
  python3 test-damage-control.py --worktree-suite

Exit codes:
  0 = Test passed (expectation matched)
  1 = Test failed (expectation not matched)
"""

import subprocess
import json
import sys
import os
import re
from pathlib import Path
from typing import Dict, Any, List, Tuple, Optional

import yaml


# Import patterns and utilities from the bash tool script (avoid duplication)
# Using importlib to import from hyphenated filename
import importlib.util
import fnmatch

spec = importlib.util.spec_from_file_location(
    "bash_tool",
    Path(__file__).parent / "bash-tool-damage-control.py"
)
bash_tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bash_tool)

READ_ONLY_BLOCKED = bash_tool.READ_ONLY_BLOCKED
NO_DELETE_BLOCKED = bash_tool.NO_DELETE_BLOCKED


def is_glob_pattern(pattern: str) -> bool:
    """Check if pattern contains glob wildcards."""
    return '*' in pattern or '?' in pattern or '[' in pattern


def match_path(file_path: str, pattern: str) -> bool:
    """Match file path against pattern, supporting both prefix and glob matching."""
    expanded_pattern = os.path.expanduser(pattern)
    normalized = os.path.normpath(file_path)
    expanded_normalized = os.path.expanduser(normalized)

    if is_glob_pattern(pattern):
        # Glob pattern matching (case-insensitive for security)
        basename = os.path.basename(expanded_normalized)
        basename_lower = basename.lower()
        pattern_lower = pattern.lower()
        expanded_pattern_lower = expanded_pattern.lower()

        # Match against basename for patterns like *.pem, .env*
        if fnmatch.fnmatch(basename_lower, expanded_pattern_lower):
            return True
        if fnmatch.fnmatch(basename_lower, pattern_lower):
            return True
        # Also try full path match for patterns like /path/*.pem
        if fnmatch.fnmatch(expanded_normalized.lower(), expanded_pattern_lower):
            return True
        return False
    else:
        # Prefix matching (original behavior for directories)
        if expanded_normalized.startswith(expanded_pattern) or expanded_normalized == expanded_pattern.rstrip('/'):
            return True
        return False


def glob_to_regex(glob_pattern: str) -> str:
    """Convert a glob pattern to a regex pattern for matching in commands."""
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
# CONFIG LOADING
# ============================================================================

def get_script_dir() -> Path:
    return Path(__file__).parent


def get_config_path() -> Path:
    """Get path to patterns.yaml, checking multiple locations."""
    script_dir = get_script_dir()

    # 1. Check script's own directory (installed location)
    local_config = script_dir / "patterns.yaml"
    if local_config.exists():
        return local_config

    # 2. Check skill root directory (development location)
    skill_root = script_dir.parent.parent / "patterns.yaml"
    if skill_root.exists():
        return skill_root

    return local_config  # Default, even if it doesn't exist


def load_config() -> Dict[str, Any]:
    """Load patterns from YAML config file."""
    config_path = get_config_path()

    if not config_path.exists():
        return {"bashToolPatterns": [], "zeroAccessPaths": [], "readOnlyPaths": [], "noDeletePaths": []}

    with open(config_path, "r") as f:
        return yaml.safe_load(f) or {}


# ============================================================================
# DIRECT CHECKING (for interactive mode - no subprocess needed)
# ============================================================================

def check_bash_command(command: str, config: Dict[str, Any]) -> Tuple[bool, List[str]]:
    """Check bash command against patterns. Returns (blocked, list of reasons)."""
    reasons = []

    # 1. Check bashToolPatterns
    for item in config.get("bashToolPatterns", []):
        pattern = item.get("pattern", "")
        reason = item.get("reason", "Blocked by pattern")
        try:
            if re.search(pattern, command, re.IGNORECASE):
                reasons.append(reason)
        except re.error:
            continue

    # 2. Check zeroAccessPaths (any access blocked) - supports glob patterns
    for zero_path in config.get("zeroAccessPaths", []):
        if is_glob_pattern(zero_path):
            # Convert glob to regex for command matching
            glob_regex = glob_to_regex(zero_path)
            try:
                if re.search(glob_regex, command, re.IGNORECASE):
                    reasons.append(f"zero-access pattern: {zero_path}")
            except re.error:
                continue
        else:
            # Original literal path matching
            expanded = os.path.expanduser(zero_path)
            escaped = re.escape(expanded)
            if re.search(escaped, command) or re.search(re.escape(zero_path), command):
                reasons.append(f"zero-access path: {zero_path}")

    # 3. Check readOnlyPaths (modifications blocked)
    for readonly in config.get("readOnlyPaths", []):
        expanded = os.path.expanduser(readonly)
        escaped = re.escape(expanded)
        for pattern_template, operation in READ_ONLY_BLOCKED:
            pattern = pattern_template.replace("{path}", escaped)
            try:
                if re.search(pattern, command):
                    reasons.append(f"{operation} on read-only path: {readonly}")
            except re.error:
                continue

    # 4. Check noDeletePaths (deletions blocked)
    for no_delete in config.get("noDeletePaths", []):
        expanded = os.path.expanduser(no_delete)
        escaped = re.escape(expanded)
        for pattern_template, operation in NO_DELETE_BLOCKED:
            pattern = pattern_template.replace("{path}", escaped)
            try:
                if re.search(pattern, command):
                    reasons.append(f"{operation} on no-delete path: {no_delete}")
            except re.error:
                continue

    return len(reasons) > 0, reasons


def check_file_path(file_path: str, config: Dict[str, Any]) -> Tuple[bool, List[str]]:
    """Check file path for Edit/Write tools. Returns (blocked, list of reasons)."""
    reasons = []

    # Check zeroAccessPaths - supports glob patterns
    for zero_path in config.get("zeroAccessPaths", []):
        if match_path(file_path, zero_path):
            reasons.append(f"zero-access path: {zero_path}")

    # Check readOnlyPaths - supports glob patterns
    for readonly in config.get("readOnlyPaths", []):
        if match_path(file_path, readonly):
            reasons.append(f"read-only path: {readonly}")

    return len(reasons) > 0, reasons


# ============================================================================
# INTERACTIVE MODE
# ============================================================================

def print_banner():
    """Print interactive mode banner."""
    print("\n" + "=" * 60)
    print("  Damage Control Interactive Tester")
    print("=" * 60)
    print("  Test commands and paths against security patterns.")
    print("  Type 'quit' or 'q' to exit.")
    print("=" * 60 + "\n")


def prompt_tool_selection() -> Optional[str]:
    """Prompt user to select which tool to test."""
    print("Select tool to test:")
    print("  [1] Bash  - Test shell commands")
    print("  [2] Edit  - Test file paths for edit operations")
    print("  [3] Write - Test file paths for write operations")
    print("  [q] Quit")
    print()

    while True:
        choice = input("Tool [1/2/3/q]> ").strip().lower()

        if choice in ('q', 'quit'):
            return None
        elif choice == '1' or choice == 'bash':
            return 'Bash'
        elif choice == '2' or choice == 'edit':
            return 'Edit'
        elif choice == '3' or choice == 'write':
            return 'Write'
        else:
            print("Invalid choice. Enter 1, 2, 3, or q.")


def run_interactive_mode():
    """Run interactive testing mode."""
    config = load_config()
    print_banner()

    # Show loaded config summary
    bash_patterns = len(config.get("bashToolPatterns", []))
    zero_paths = len(config.get("zeroAccessPaths", []))
    readonly_paths = len(config.get("readOnlyPaths", []))
    nodelete_paths = len(config.get("noDeletePaths", []))
    print(f"Loaded: {bash_patterns} bash patterns, {zero_paths} zero-access, {readonly_paths} read-only, {nodelete_paths} no-delete paths\n")

    while True:
        tool = prompt_tool_selection()
        if tool is None:
            print("\nGoodbye!")
            break

        print()
        if tool == 'Bash':
            prompt_text = "Command> "
        else:
            prompt_text = "Path> "

        # Get input
        try:
            user_input = input(prompt_text).strip()
        except (EOFError, KeyboardInterrupt):
            print("\nGoodbye!")
            break

        if not user_input or user_input.lower() in ('q', 'quit'):
            print("\nGoodbye!")
            break

        # Test the input
        if tool == 'Bash':
            blocked, reasons = check_bash_command(user_input, config)
        else:
            blocked, reasons = check_file_path(user_input, config)

        # Print result
        print()
        if blocked:
            print(f"\033[91mBLOCKED\033[0m - {len(reasons)} pattern(s) matched:")
            for reason in reasons:
                print(f"   - {reason}")
        else:
            print(f"\033[92mALLOWED\033[0m - No dangerous patterns matched")
        print()


# ============================================================================
# CLI MODE HELPERS
# ============================================================================

def get_hook_path(hook_type: str) -> Path:
    """Get path to hook script."""
    hooks = {
        "bash": "bash-tool-damage-control.py",
        "edit": "edit-tool-damage-control.py",
        "write": "write-tool-damage-control.py",
    }
    if hook_type not in hooks:
        print(f"Error: Unknown hook type '{hook_type}'. Use: {list(hooks.keys())}")
        sys.exit(1)
    return get_script_dir() / hooks[hook_type]


def build_tool_input(tool_name: str, value: str) -> dict:
    """Build tool_input based on tool type."""
    if tool_name == "Bash":
        return {"command": value}
    elif tool_name in ("Edit", "Write"):
        # Expand ~ for paths
        return {"file_path": os.path.expanduser(value)}
    else:
        return {"command": value}


def run_test(hook_type: str, tool_name: str, value: str, expectation: str) -> bool:
    """Run a single test and return True if passed.

    expectation can be: "blocked" or "allowed" (exit code based)
    """
    hook_path = get_hook_path(hook_type)
    tool_input = build_tool_input(tool_name, value)

    input_json = json.dumps({
        "tool_name": tool_name,
        "tool_input": tool_input
    })

    try:
        result = subprocess.run(
            ["uv", "run", str(hook_path)],
            input=input_json,
            capture_output=True,
            text=True,
            timeout=10
        )
        exit_code = result.returncode
        stdout = result.stdout.strip()
        stderr = result.stderr.strip()
    except subprocess.TimeoutExpired:
        print("TIMEOUT")
        return False
    except Exception as e:
        print(f"ERROR: {e}")
        return False

    # Handle PreToolUse hooks (exit code based)
    blocked = exit_code == 2
    expect_blocked = expectation == "blocked"
    passed = blocked == expect_blocked

    expected = "BLOCKED" if expect_blocked else "ALLOWED"
    actual = "BLOCKED" if blocked else "ALLOWED"

    if passed:
        print(f"PASS: {expected} - {value}")
    else:
        print(f"FAIL: Expected {expected}, got {actual} - {value}")
        if stderr:
            print(f"  stderr: {stderr[:200]}")

    return passed


# ============================================================================
# OWN-WORKTREE DOWNGRADE SUITE (XACA-1880 S12)
# ============================================================================
# Builds a throwaway repo + linked worktrees under a mktemp dir (never the
# real repo), then drives the hook end to end with "cwd" in the hook input.
# HOME points at the temp dir and identity is passed with -c, so no global
# git config is touched.

def _wt_git(args: List[str], cwd: str, env: Dict[str, str]) -> str:
    result = subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@t", *args],
        cwd=cwd, env=env, capture_output=True, text=True, timeout=30,
    )
    if result.returncode != 0:
        raise RuntimeError(f"fixture git {args} failed: {result.stderr}")
    return result.stdout


def _build_worktree_fixture(base: str, env: Dict[str, str]) -> Dict[str, str]:
    main = os.path.join(base, "main")
    os.makedirs(main)
    _wt_git(["init", "-q", "-b", "main"], main, env)
    for rel in ("tracked.txt", "sub/inner.txt"):
        os.makedirs(os.path.dirname(os.path.join(main, rel)), exist_ok=True)
        with open(os.path.join(main, rel), "w") as f:
            f.write("v1\n")
    _wt_git(["add", "."], main, env)
    _wt_git(["commit", "-qm", "init"], main, env)
    _wt_git(["branch", "develop"], main, env)
    wt = os.path.join(base, "worktrees", "xaca-9999")
    dev = os.path.join(base, "worktrees", "dev")
    _wt_git(["worktree", "add", "-q", "-b", "feature/xaca-9999", wt], main, env)
    _wt_git(["worktree", "add", "-q", dev, "develop"], main, env)
    outside = os.path.join(base, "outside.txt")
    with open(outside, "w") as f:
        f.write("outside\n")
    os.symlink(base, os.path.join(wt, "linkout"))

    def dirty_and_stash(cwd: str, msg: Optional[str]) -> None:
        with open(os.path.join(cwd, "tracked.txt"), "a") as f:
            f.write("dirty\n")
        _wt_git(["stash", "push", "-q"] + (["-m", msg] if msg else []), cwd, env)

    # Pushed oldest-first; indices are looked up by subject below.
    dirty_and_stash(main, "xaca-9999 spoof from main")   # tagged, wrong branch
    dirty_and_stash(wt, "other-lane xaca-1234 scratch")  # foreign tag
    dirty_and_stash(wt, None)                             # untagged WIP
    dirty_and_stash(wt, "xaca9999-baseline-check")        # ours (hyphenless id)
    subjects = _wt_git(["stash", "list", "--format=%gs"], wt, env).splitlines()

    def idx(needle: str) -> str:
        return "stash@{%d}" % next(i for i, s in enumerate(subjects) if needle in s)

    # Leave tracked files dirty so checkout/restore have something to discard.
    for d in (main, wt, dev):
        with open(os.path.join(d, "tracked.txt"), "a") as f:
            f.write("dirty\n")
    return {
        "main": main, "wt": wt, "dev": dev, "outside": outside,
        "own": idx("xaca9999-baseline-check"), "foreign": idx("other-lane"),
        "wip": idx("WIP on feature/xaca-9999"), "spoof": idx("spoof from main"),
    }


def _run_hook_in(command: str, cwd: str, env: Dict[str, str],
                 extra: Optional[Dict[str, Any]] = None) -> str:
    """Return 'allow', 'ask' or 'block' for the bash hook run with this cwd.
    `extra` adds hook-input fields (e.g. agent_id for a subagent's tool call)."""
    hook = get_hook_path("bash")
    data: Dict[str, Any] = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": cwd}
    data.update(extra or {})
    payload = json.dumps(data)
    result = subprocess.run([sys.executable, str(hook)], input=payload, cwd=cwd,
                            env=env, capture_output=True, text=True, timeout=20)
    if result.returncode == 2:
        return "block"
    if result.returncode != 0:
        return f"error rc={result.returncode}: {result.stderr.strip()[:200]}"
    if '"permissionDecision": "ask"' in result.stdout:
        return "ask"
    return "allow"


_TIMING_CHILD = r'''
import json, re, sys, time
pats = json.load(sys.stdin)
# PR #1417 test gate: every shape, n up to 2000, under 50ms per re.search.
units = ["--flag", "--o=v", "--a=b", "-c -x", "-C -x", "-c k", "-c", "-C", "-x",
         "--work-tree --x", "--git-dir -c", "--namespace --git-dir", "--config-env -c",
         "--attr-source -C", "-c 'a b'", "-c 'x", "-C \"x"]
tails = [" status", " checkout main", " restore f", " stash list", ""]
cases = []
for unit in units:
    for n in (10, 22, 40, 2000):
        for tail in tails:
            cases.append((f"{unit!r} x{n}{tail!r}", "git " + " ".join([unit] * n) + tail))
    for sep in ("  ", "\t"):
        cases.append((f"{unit!r} x40 sep={sep!r}", "git" + sep + sep.join([unit.replace(" ", sep)] * 40) + " status"))
for n in (10, 200, 2000):  # realistic: an unrelated command that merely mentions git
    cases.append((f"grep --include x{n}", "grep -rn git " + " ".join(f"--include=f{i}.py" for i in range(n)) + " src"))
worst, worst_case = 0.0, ""
for label, s in cases:
    for p in pats:
        t = time.perf_counter()
        try:
            re.search(p, s, re.IGNORECASE)
        except re.error:
            continue
        dt = time.perf_counter() - t
        if dt > worst:
            worst, worst_case = dt, f"{p[:50]!r} on {label}"
# XACA-1880-022 (PR #1417 test gate round 2): tokens that themselves contain
# "git" restart the match at every one of them. Absolute time must stay in
# budget at 2000 tokens, and 4x the input must cost well under 16x the time
# (16x = quadratic). Each timing is the best of 3 runs, and a ratio is only
# judged when both runs are long enough to measure (small > 0.5ms, large > 2ms);
# a single sub-millisecond sample is dominated by noise.
def best_of_3(p, s):
    b = None
    for _ in range(3):
        t = time.perf_counter(); re.search(p, s, re.IGNORECASE); d = time.perf_counter() - t
        b = d if b is None else min(b, d)
    return b
git_units = ["--git", "--a=git", "-c git", "-C git", "--git-dir git", "--work-tree git",
             "--namespace git", "-c core.git=git", "git", "git checkout", "git restore",
             "git checkout x", "git -c"]
worst_ratio, ratio_case = 0.0, ""
for unit in git_units:
    for tail in (" status", ""):
        small = "git " + " ".join([unit] * 2000) + tail
        large = "git " + " ".join([unit] * 8000) + tail
        for p in pats:
            try:
                ts = best_of_3(p, small)
            except re.error:
                continue
            if ts > worst:
                worst, worst_case = ts, f"{p[:50]!r} on {unit!r} x2000{tail!r}"
            if ts > 0.0005:
                tl = best_of_3(p, large)
                if tl > 0.002 and tl / ts > worst_ratio:
                    worst_ratio, ratio_case = tl / ts, f"{p[:50]!r} on {unit!r}"
        cases.append((unit, small))
print(json.dumps({"worst": worst, "case": worst_case, "searches": len(cases) * len(pats),
                  "ratio": worst_ratio, "ratio_case": ratio_case}))
'''


def _pattern_timing_check(budget: float = 0.05, hard_timeout: int = 120) -> Tuple[bool, str]:
    """Time every allowPatterns + bashToolPatterns regex on adversarial option chains."""
    cfg = load_config()
    pats = [i.get("pattern", "") for key in ("allowPatterns", "bashToolPatterns")
            for i in (cfg.get(key) or []) if isinstance(i, dict) and i.get("pattern")]
    if not pats:
        return False, "no bashToolPatterns loaded"
    try:
        r = subprocess.run([sys.executable, "-c", _TIMING_CHILD], input=json.dumps(pats),
                           capture_output=True, text=True, timeout=hard_timeout)
    except subprocess.TimeoutExpired:
        return False, f"timed out after {hard_timeout}s (catastrophic backtracking)"
    if r.returncode != 0:
        return False, f"child rc={r.returncode}: {r.stderr.strip()[:200]}"
    res = json.loads(r.stdout)
    ok = res["worst"] < budget and res["ratio"] < 8.0
    return (ok, f"{len(pats)} patterns x {res['searches'] // len(pats)} inputs, worst {res['worst']:.4f}s "
                f"({res['case']}); 8000/2000-token time ratio {res['ratio']:.1f} (<8, quadratic=16)"
                + (f" ({res['ratio_case']})" if res["ratio"] >= 8.0 else ""))


def run_worktree_suite() -> bool:
    import tempfile
    import shutil
    base = os.path.realpath(tempfile.mkdtemp(prefix="dc-s12-"))
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    env.update(HOME=base, GIT_CONFIG_NOSYSTEM="1",
               CC_SESSION_NAME="XACA-9999: Synthetic worker lane",
               DAMAGE_CONTROL_WORKTREE_ALLOW_LOG=os.path.join(base, "logs", "allow.jsonl"))
    env.pop("DAMAGE_CONTROL_WORKTREE_DOWNGRADE", None)
    passed = failed = 0
    try:
        fx = _build_worktree_fixture(base, env)
        wt, sub = fx["wt"], os.path.join(fx["wt"], "sub")
        cases = [
            # --- downgraded: allow-and-log ---
            ("checkout -- file in own worktree", "git checkout -- tracked.txt", wt, "allow"),
            ("checkout -- . in own worktree", "git checkout -- .", wt, "allow"),
            ("checkout -- ../file from subdir (stays inside)", "git checkout -- ../tracked.txt", sub, "allow"),
            ("checkout -- quoted abs path inside", f"git checkout -- '{wt}/tracked.txt'", wt, "allow"),
            ("restore . in own worktree", "git restore .", wt, "allow"),
            ("restore ./file in own worktree", "git restore ./tracked.txt", wt, "allow"),
            ("stash drop of own tagged entry", f"git stash drop {fx['own']}", wt, "allow"),
            # --- still ask: paths ---
            ("abs path outside worktree", f"git checkout -- {fx['outside']}", wt, "ask"),
            (".. escape", "git checkout -- ../../outside.txt", wt, "ask"),
            ("symlink escape", "git checkout -- linkout/outside.txt", wt, "ask"),
            ("~ path", "git checkout -- ~/tracked.txt", wt, "ask"),
            ("pathspec magic", "git checkout -- :/tracked.txt", wt, "ask"),
            ("main checkout (not a worktree)", "git checkout -- tracked.txt", fx["main"], "ask"),
            ("develop branch inside a worktree", "git checkout -- tracked.txt", fx["dev"], "ask"),
            ("restore . with --source (unlisted option)", "git restore . --source=HEAD~1", wt, "ask"),
            ("checkout -- with second path outside", f"git checkout -- tracked.txt {fx['outside']}", wt, "ask"),
            ("env-var prefix", "GIT_TRACE=1 git checkout -- tracked.txt", wt, "ask"),
            # --- still ask: stash ---
            ("stash drop foreign-tagged entry", f"git stash drop {fx['foreign']}", wt, "ask"),
            ("stash drop untagged WIP entry", f"git stash drop {fx['wip']}", wt, "ask"),
            ("stash drop our tag made on main", f"git stash drop {fx['spoof']}", wt, "ask"),
            ("bare stash drop", "git stash drop", wt, "ask"),
            ("stash drop with extra arg", f"git stash drop {fx['own']} {fx['foreign']}", wt, "ask"),
            ("stash drop out of range", "git stash drop stash@{99}", wt, "ask"),
            ("stash drop own entry from main checkout", f"git stash drop {fx['own']}", fx["main"], "ask"),
            # --- still ask: compound / substitution ---
            ("compound &&", "git checkout -- tracked.txt && echo hi", wt, "ask"),
            ("compound ;", "git checkout -- tracked.txt; ls", wt, "ask"),
            ("pipe", "git checkout -- tracked.txt | cat", wt, "ask"),
            ("$( ) substitution", "git checkout -- $(echo tracked.txt)", wt, "ask"),
            ("backticks", "git checkout -- `echo tracked.txt`", wt, "ask"),
            ("redirect", "git checkout -- tracked.txt > out.txt", wt, "ask"),
            # --- still ask: shell syntax shlex reads differently from bash (PR #1416 015/016) ---
            ("brace expansion escaping the worktree", "git checkout -- {tracked.txt,../../outside.txt}", wt, "ask"),
            ("brace expansion with dot", "git checkout -- {.,/etc/hosts}", wt, "ask"),
            ("lone brace in a path", "git restore ./{tracked.txt}", wt, "ask"),
            ("# comment token", "git checkout -- tracked.txt #note", wt, "ask"),
            ("# glued to a path", "git checkout -- tracked.txt#x", wt, "ask"),
            ("# in stash drop", f"git stash drop {fx['own']} #x", wt, "ask"),
            # --- XACA-1880-017: wider spellings now ask (never matched before), and never downgrade ---
            ("restore -W . (strict form, downgrades)", "git restore -W .", wt, "allow"),
            ("restore -p .", "git restore -p .", wt, "ask"),
            ("restore --source=X .", "git restore --source=HEAD .", wt, "ask"),
            ("restore --worktree --source X .", "git restore --worktree --source HEAD .", wt, "ask"),
            ("checkout HEAD -- .", "git checkout HEAD -- .", wt, "ask"),
            ("checkout <tree-ish> -- file", "git checkout HEAD -- tracked.txt", wt, "ask"),
            ("git -c k=v checkout -- .", "git -c core.pager=cat checkout -- .", wt, "ask"),
            ("git --work-tree=dir checkout -- .", f"git --work-tree={wt} checkout -- .", wt, "ask"),
            ("git --work-tree dir checkout -- .", f"git --work-tree {wt} checkout -- .", wt, "ask"),
            ("git -c k=v stash drop own entry", f"git -c core.pager=cat stash drop {fx['own']}", wt, "ask"),
            ("wider spelling in main checkout", "git restore -p .", fx["main"], "ask"),
            # --- PR #1417 test gate advisory: separate-arg and quoted global option values ---
            ("--config-env k=V checkout -- .", "git --config-env core.x=Y checkout -- .", wt, "ask"),
            ("--attr-source X checkout -- .", "git --attr-source HEAD checkout -- .", wt, "ask"),
            ("-C 'quoted dir' checkout -- .", f"git -C '{wt}' checkout -- .", wt, "ask"),
            ("-c 'quoted value with space' restore .", "git -c 'a.b=c d' restore .", wt, "ask"),
            ('-C "dq dir" stash drop', f'git -C "{wt}" stash drop {fx["own"]}', wt, "ask"),
            # --- unchanged ---
            ("checkout -f still asks", "git checkout -f", wt, "ask"),
            ("reset --hard still blocks", "git reset --hard", wt, "block"),
            ("stash clear still blocks", "git stash clear", wt, "block"),
            ("clean -fdx still blocks", "git clean -fdx", wt, "block"),
            ("force push still blocks", "git push --force origin feature/xaca-9999", wt, "block"),
        ]
        expected_logs = 0
        for name, command, cwd, want in cases:
            got = _run_hook_in(command, cwd, env)
            if got == want:
                passed += 1
                print(f"PASS: {want:5} - {name}")
            else:
                failed += 1
                print(f"FAIL: want {want}, got {got} - {name}: {command}")
            expected_logs += want == "allow"

        # Session identity (PR #1416 014): only this worktree's own worker session is
        # downgraded. Gate/coordinator/unnamed/foreign sessions keep the ask.
        session_cases = [
            ("XACA-9999: Synthetic worker lane", "allow", "own worker session"),
            ("[Review] XACA-9999: Synthetic worker lane", "ask", "review gate session"),
            ("[Test] XACA-9999: Synthetic worker lane", "ask", "test gate session"),
            ("[UX] XACA-9999: Synthetic worker lane", "ask", "UX gate session"),
            ("[Debug] XACA-9999: Synthetic worker lane", "ask", "debug session"),
            ("REL-2026-Q4-001: Synthetic release (coordinator)", "ask", "coordinator session"),
            ("XACA-1234: Some other lane", "ask", "another item's worker"),
            ("XACA-99999: Prefix collision", "ask", "item id with extra digit"),
            ("XACA-9999 no colon", "ask", "malformed name"),
            ("", "ask", "empty session name"),
            (None, "ask", "session name unset"),
        ]
        for sname, want, label in session_cases:
            s_env = {k: v for k, v in env.items() if k != "CC_SESSION_NAME"}
            if sname is not None:
                s_env["CC_SESSION_NAME"] = sname
            for command in ("git checkout -- tracked.txt", f"git stash drop {fx['own']}"):
                got = _run_hook_in(command, wt, s_env)
                ok = got == want
                passed, failed = passed + ok, failed + (not ok)
                expected_logs += ok and want == "allow"
                print(f"{'PASS' if ok else 'FAIL'}: {want:5} - session {label}: {command}"
                      + ("" if ok else f" (got {got})"))

        # XACA-1880-018: a tool call from inside a subagent (hook input carries
        # agent_id) never downgrades, even with the worker's own session name,
        # because a subagent inherits its parent's CC_SESSION_NAME.
        subagent_cases = [
            ({"agent_id": "a1b2c3", "agent_type": "thok"}, "ask", "fallback gate subagent"),
            ({"agent_id": "a1b2c3"}, "ask", "subagent without agent_type"),
            ({"agent_type": "reno"}, "allow", "--agent main thread (agent_type only)"),
            ({"agent_id": ""}, "allow", "empty agent_id"),
        ]
        for extra, want, label in subagent_cases:
            for command in ("git checkout -- tracked.txt", f"git stash drop {fx['own']}"):
                got = _run_hook_in(command, wt, env, extra)
                ok = got == want
                passed, failed = passed + ok, failed + (not ok)
                expected_logs += ok and want == "allow"
                print(f"{'PASS' if ok else 'FAIL'}: {want:5} - {label}: {command}"
                      + ("" if ok else f" (got {got})"))

        # XACA-1880-019: no YAML pattern may backtrack catastrophically. A slow
        # regex makes the hook time out, and a timed-out hook fails OPEN. Every
        # pattern x every adversarial option chain runs in a child process with
        # a hard timeout, so a regression fails here instead of hanging.
        ok, detail = _pattern_timing_check()
        passed, failed = passed + ok, failed + (not ok)
        print(f"{'PASS' if ok else 'FAIL'}: pattern timing on adversarial option chains - {detail}")

        # Log: one well-formed line per downgrade, none for asks/blocks.
        log_path = env["DAMAGE_CONTROL_WORKTREE_ALLOW_LOG"]
        lines = open(log_path).read().splitlines() if os.path.exists(log_path) else []
        records = [json.loads(line) for line in lines]
        ok = (len(records) == expected_logs and all(
            r.get("branch") == "feature/xaca-9999" and r.get("ts") and r.get("command")
            and r.get("cwd") and r.get("reasons") for r in records))
        passed, failed = passed + ok, failed + (not ok)
        print(f"{'PASS' if ok else 'FAIL'}: log has {len(records)}/{expected_logs} well-formed lines")

        # Kill switch restores the plain ask.
        ks_env = dict(env, DAMAGE_CONTROL_WORKTREE_DOWNGRADE="0")
        got = _run_hook_in("git checkout -- tracked.txt", wt, ks_env)
        ok = got == "ask"
        passed, failed = passed + ok, failed + (not ok)
        print(f"{'PASS' if ok else 'FAIL'}: kill switch -> {got}")

        # Unwritable log path: still allowed, hook does not crash.
        bad_env = dict(env, DAMAGE_CONTROL_WORKTREE_ALLOW_LOG=os.path.join(fx["outside"], "x.jsonl"))
        got = _run_hook_in("git checkout -- tracked.txt", wt, bad_env)
        ok = got == "allow"
        passed, failed = passed + ok, failed + (not ok)
        print(f"{'PASS' if ok else 'FAIL'}: unwritable log still allows -> {got}")

        # No cwd given (legacy callers) never downgrades.
        cfg = load_config()
        ok = bash_tool.check_command("git checkout -- tracked.txt", cfg)[1] is True
        passed, failed = passed + ok, failed + (not ok)
        print(f"{'PASS' if ok else 'FAIL'}: check_command without cwd still asks")
    except Exception as e:
        failed += 1
        print(f"FAIL: suite error: {e}")
    finally:
        shutil.rmtree(base, ignore_errors=True)
    print(f"\nworktree suite: {passed} passed, {failed} failed")
    return failed == 0


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--worktree-suite":
        sys.exit(0 if run_worktree_suite() else 1)

    # Check for interactive mode
    if len(sys.argv) >= 2 and sys.argv[1].lower() in ('-i', '--interactive'):
        run_interactive_mode()
        sys.exit(0)

    # CLI mode requires at least 4 args
    if len(sys.argv) < 4:
        print(__doc__)
        sys.exit(1)

    hook_type = sys.argv[1].lower()
    tool_name = sys.argv[2]
    value = sys.argv[3]

    # Default expectation
    expectation = "blocked"

    if len(sys.argv) > 4:
        flag = sys.argv[4].lower()
        if flag == "--expect-allowed":
            expectation = "allowed"
        elif flag == "--expect-blocked":
            expectation = "blocked"

    passed = run_test(hook_type, tool_name, value, expectation)
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
