# /// script
# requires-python = ">=3.8"
# dependencies = ["pyyaml"]
# ///
r"""
Kanban auth token regression battery (XACA-0384).

Tests the TOCTOU-resistant nonce + private-dir auth scheme introduced to
replace the predictable /tmp/kanban-allow-removal-<id> sentinel.

Run:
  uv run test-kanban-auth.py        # exit 0 = all pass, 1 = failure
"""

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, List, Tuple

_DIR = Path(__file__).parent

# ---------------------------------------------------------------------------
# Load the modules under test via importlib (hyphenated filenames)
# ---------------------------------------------------------------------------

def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    # Ensure _kanban_auth is importable from the same dir
    if str(path.parent) not in sys.path:
        sys.path.insert(0, str(path.parent))
    spec.loader.exec_module(mod)
    return mod


edit_hook = _load_module("edit_hook", _DIR / "edit-tool-damage-control.py")
write_hook = _load_module("write_hook", _DIR / "write-tool-damage-control.py")

import _kanban_auth as _auth


# ---------------------------------------------------------------------------
# Test harness
# ---------------------------------------------------------------------------

_FAILS: List[str] = []


def _ok(name: str) -> None:
    print(f"PASS: {name}")


def _fail(name: str, detail: str) -> None:
    _FAILS.append(name)
    print(f"FAIL: {name} — {detail}")


def _run(name: str, fn: Callable[[], None]) -> None:
    try:
        fn()
    except AssertionError as exc:
        _fail(name, str(exc) or "AssertionError")
    except Exception as exc:
        _fail(name, f"{type(exc).__name__}: {exc}")


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

def _fake_board_with_ids(*ids: str) -> str:
    """Minimal JSON board content containing the given IDs."""
    items = [f'{{"id": "{id_}"}}' for id_ in ids]
    return "[" + ", ".join(items) + "]"


def _with_temp_auth_dir(fn):
    """
    Run fn(tmp_home) with AUTH_DIR monkeypatched to a temp directory.
    Restores the original after.
    """
    with tempfile.TemporaryDirectory() as tmp:
        tmp_auth_dir = os.path.join(tmp, ".aiteamforge", "kanban-auth")
        original_get_auth_dir = _auth.get_auth_dir

        def _patched_get_auth_dir():
            return tmp_auth_dir

        _auth.get_auth_dir = _patched_get_auth_dir
        try:
            fn(tmp_auth_dir)
        finally:
            _auth.get_auth_dir = original_get_auth_dir


# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------

def test_blocked_when_no_token():
    """Deletion is BLOCKED when no token file exists."""
    def _run_test(auth_dir: str):
        # Create a temp board file with two items
        with tempfile.NamedTemporaryFile(suffix="-board.json", mode="w", delete=False) as f:
            f.write(_fake_board_with_ids("XACA-9001", "XACA-9002"))
            board_path = f.name
        try:
            config = {"kanbanProtectedPaths": ["*-board.json"]}
            # Write new content that removes XACA-9001
            new_content = _fake_board_with_ids("XACA-9002")
            blocked, reason = write_hook.check_kanban_deletion(board_path, new_content)
            assert blocked, "Expected BLOCKED but got ALLOWED"
            assert "XACA-9001" in reason, f"Expected XACA-9001 in reason, got: {reason}"
            # Ensure the old predictable /tmp path is NOT suggested (the dead vector)
            assert "/tmp/kanban-allow-removal-" not in reason, (
                f"Reason must not suggest old /tmp sentinel path: {reason}"
            )
            assert "kanban-auth" in reason, f"Expected kanban-auth dir in reason: {reason}"
        finally:
            os.unlink(board_path)

    _with_temp_auth_dir(_run_test)


def test_allowed_when_correct_nonce_token_present():
    """Deletion is ALLOWED when the correct-nonce token file is present in AUTH_DIR."""
    def _run_test(auth_dir: str):
        item_id = "XACA-9010"
        with tempfile.NamedTemporaryFile(suffix="-board.json", mode="w", delete=False) as f:
            f.write(_fake_board_with_ids(item_id, "XACA-9011"))
            board_path = f.name
        try:
            # Get a nonce from the helper (creates .expected)
            returned_dir, nonce = _auth.get_or_create_nonce(item_id)
            assert returned_dir == auth_dir, "get_or_create_nonce returned wrong dir"

            # Place the token file
            token_path = _auth.get_auth_dir() + f"/kanban-allow-removal-{item_id}-{nonce}"
            with open(token_path, "w") as tf:
                tf.write("")
            os.chmod(token_path, 0o600)

            new_content = _fake_board_with_ids("XACA-9011")
            blocked, reason = write_hook.check_kanban_deletion(board_path, new_content)
            assert not blocked, f"Expected ALLOWED but got BLOCKED. Reason: {reason}"
        finally:
            os.unlink(board_path)

    _with_temp_auth_dir(_run_test)


def test_old_tmp_token_does_not_authorize():
    """Regression: planting the OLD /tmp/kanban-allow-removal-<id> does NOT authorize."""
    def _run_test(auth_dir: str):
        item_id = "XACA-9020"
        with tempfile.NamedTemporaryFile(suffix="-board.json", mode="w", delete=False) as f:
            f.write(_fake_board_with_ids(item_id))
            board_path = f.name
        try:
            # Plant the old-style /tmp sentinel (the dead vector)
            old_path = f"/tmp/kanban-allow-removal-{item_id}"
            with open(old_path, "w") as of:
                of.write("")
            try:
                new_content = "[]"
                blocked, reason = write_hook.check_kanban_deletion(board_path, new_content)
                assert blocked, (
                    "SECURITY REGRESSION: old /tmp token should NOT authorize removal "
                    "but the hook returned ALLOWED."
                )
            finally:
                try:
                    os.unlink(old_path)
                except OSError:
                    pass
        finally:
            os.unlink(board_path)

    _with_temp_auth_dir(_run_test)


def test_tokens_consumed_after_authorized_write():
    """Token + .expected are removed (consumed) after a successful authorized write."""
    def _run_test(auth_dir: str):
        item_id = "XACA-9030"
        with tempfile.NamedTemporaryFile(suffix="-board.json", mode="w", delete=False) as f:
            f.write(_fake_board_with_ids(item_id, "XACA-9031"))
            board_path = f.name
        try:
            returned_dir, nonce = _auth.get_or_create_nonce(item_id)

            token_path = os.path.join(auth_dir, f"kanban-allow-removal-{item_id}-{nonce}")
            state_path = os.path.join(auth_dir, f"{item_id}.expected")

            with open(token_path, "w") as tf:
                tf.write("")
            os.chmod(token_path, 0o600)

            assert os.path.exists(token_path), "Token file should exist before write"
            assert os.path.exists(state_path), ".expected file should exist before write"

            new_content = _fake_board_with_ids("XACA-9031")
            blocked, reason = write_hook.check_kanban_deletion(board_path, new_content)
            assert not blocked, f"Expected ALLOWED but got BLOCKED. Reason: {reason}"

            assert not os.path.exists(token_path), "Token file should be consumed after write"
            assert not os.path.exists(state_path), ".expected file should be consumed after write"
        finally:
            os.unlink(board_path)

    _with_temp_auth_dir(_run_test)


def test_auth_dir_created_with_mode_0700():
    """AUTH_DIR is created with mode 0700."""
    def _run_test(auth_dir: str):
        assert not os.path.exists(auth_dir), "Pre-condition: auth dir should not exist yet"

        # Trigger creation via check_authorization on an empty set
        _auth._ensure_auth_dir(auth_dir)

        assert os.path.isdir(auth_dir), "AUTH_DIR should be created"
        st = os.stat(auth_dir)
        mode = stat.S_IMODE(st.st_mode)
        assert mode == 0o700, f"Expected mode 0700, got {oct(mode)}"

    _with_temp_auth_dir(_run_test)


def test_edit_hook_blocked_no_token():
    """Edit hook: deletion blocked when no token present (mirrors write hook test)."""
    def _run_test(auth_dir: str):
        with tempfile.NamedTemporaryFile(suffix="-board.json", mode="w", delete=False) as f:
            f.write(_fake_board_with_ids("XACA-9040", "XACA-9041"))
            board_path = f.name
        try:
            blocked, reason = edit_hook.check_kanban_edit_deletion(
                file_path=board_path,
                old_string='"id": "XACA-9040"',
                new_string='"id": "REMOVED"',
                replace_all=False,
            )
            assert blocked, "Expected BLOCKED but got ALLOWED"
            assert "kanban-auth" in reason, f"Expected kanban-auth dir in reason: {reason}"
        finally:
            os.unlink(board_path)

    _with_temp_auth_dir(_run_test)


def test_nonce_reuse_across_block_calls():
    """If .expected exists with a valid nonce, get_or_create_nonce reuses it."""
    def _run_test(auth_dir: str):
        item_id = "XACA-9050"
        _auth._ensure_auth_dir(auth_dir)

        dir1, nonce1 = _auth.get_or_create_nonce(item_id)
        dir2, nonce2 = _auth.get_or_create_nonce(item_id)
        assert nonce1 == nonce2, (
            f"Expected nonce to be reused but got {nonce1!r} then {nonce2!r}"
        )

    _with_temp_auth_dir(_run_test)


def test_auth_dir_symlink_is_rejected():
    """If AUTH_DIR is a symlink, treat as hostile and block."""
    with tempfile.TemporaryDirectory() as tmp:
        real_dir = os.path.join(tmp, "real")
        os.makedirs(real_dir, mode=0o700)
        symlink_path = os.path.join(tmp, "symlink-auth")
        os.symlink(real_dir, symlink_path)

        ok, err = _auth._ensure_auth_dir(symlink_path)
        assert not ok, "Expected hostile-symlink detection to fail"
        assert "symlink" in err.lower(), f"Error should mention symlink: {err!r}"


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

TESTS = [
    ("blocked_when_no_token",                    test_blocked_when_no_token),
    ("allowed_when_correct_nonce_token_present", test_allowed_when_correct_nonce_token_present),
    ("old_tmp_token_does_not_authorize",         test_old_tmp_token_does_not_authorize),
    ("tokens_consumed_after_authorized_write",   test_tokens_consumed_after_authorized_write),
    ("auth_dir_created_with_mode_0700",          test_auth_dir_created_with_mode_0700),
    ("edit_hook_blocked_no_token",               test_edit_hook_blocked_no_token),
    ("nonce_reuse_across_block_calls",           test_nonce_reuse_across_block_calls),
    ("auth_dir_symlink_is_rejected",             test_auth_dir_symlink_is_rejected),
]


def main() -> int:
    for name, fn in TESTS:
        _run(name, fn)
    total = len(TESTS)
    if _FAILS:
        print(f"\n{len(_FAILS)} FAILURE(S) of {total}:")
        for f in _FAILS:
            print(f"  - {f}")
        return 1
    print(f"\nALL PASS ({total} cases)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
