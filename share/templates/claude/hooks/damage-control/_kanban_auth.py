"""
Kanban auth token helper — TOCTOU-resistant nonce + private dir scheme.

XACA-0384 / Audit F-04-004

Replaces the world-writable /tmp/kanban-allow-removal-<id> sentinel with:
  - AUTH_DIR: ~/.aiteamforge/kanban-auth/  (mode 0700, owner-only)
  - State file: <AUTH_DIR>/<id>.expected   (mode 0600, stores hex nonce)
  - Token file: <AUTH_DIR>/kanban-allow-removal-<id>-<nonce>

O_NOFOLLOW + fstat-after-open defeats symlink-swap races.
"""

import os
import secrets
import stat
import tempfile
from typing import Set, Tuple


# ---------------------------------------------------------------------------
# Auth directory
# ---------------------------------------------------------------------------

def get_auth_dir() -> str:
    """Return the expanded path for the private auth directory."""
    return os.path.expanduser("~/.aiteamforge/kanban-auth")


def _ensure_auth_dir(auth_dir: str) -> Tuple[bool, str]:
    """
    Ensure AUTH_DIR exists with mode 0700 and is owned by the current user.

    Returns (ok, error_message). error_message is empty on success.
    Treats a symlink-as-auth-dir as hostile and refuses to proceed.
    """
    # Create if missing (0700 is set at mkdir time; exist_ok handles races)
    os.makedirs(auth_dir, mode=0o700, exist_ok=True)

    # Now harden / validate the existing directory
    try:
        st = os.lstat(auth_dir)
    except OSError as exc:
        return False, f"cannot stat auth dir {auth_dir!r}: {exc}"

    if stat.S_ISLNK(st.st_mode):
        return False, (
            f"AUTH_DIR {auth_dir!r} is a symlink — treating as hostile. "
            "Remove the symlink and re-try."
        )

    if not stat.S_ISDIR(st.st_mode):
        return False, f"AUTH_DIR {auth_dir!r} exists but is not a directory."

    if st.st_uid != os.getuid():
        return False, (
            f"AUTH_DIR {auth_dir!r} is owned by uid {st.st_uid}, "
            f"not the current user ({os.getuid()}) — treating as hostile."
        )

    if st.st_mode & 0o077:
        # Permissions are too loose — tighten them
        os.chmod(auth_dir, 0o700)

    return True, ""


# ---------------------------------------------------------------------------
# Token helpers
# ---------------------------------------------------------------------------

def _state_path(auth_dir: str, item_id: str) -> str:
    return os.path.join(auth_dir, f"{item_id}.expected")


def _token_path(auth_dir: str, item_id: str, nonce: str) -> str:
    return os.path.join(auth_dir, f"kanban-allow-removal-{item_id}-{nonce}")


def _read_nonce(state_path: str) -> str:
    """Return the stored nonce, or '' if missing / invalid."""
    try:
        fd = os.open(state_path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return ""
    try:
        data = os.read(fd, 64).decode("ascii", errors="replace").strip()
    finally:
        os.close(fd)
    # Valid nonce: 32 lowercase hex chars
    if len(data) == 32 and all(c in "0123456789abcdef" for c in data):
        return data
    return ""


def _write_nonce_atomic(auth_dir: str, state_path: str, nonce: str) -> None:
    """Write nonce to state_path atomically (write-then-replace), mode 0600.

    Cleans up the temp file if anything (including os.replace) fails, so a
    raised error never leaks an orphaned 0600 temp file in AUTH_DIR.
    """
    # Write to a temp file in the same dir so os.replace is atomic
    fd, tmp_path = tempfile.mkstemp(dir=auth_dir)
    try:
        os.write(fd, nonce.encode("ascii"))
        os.fchmod(fd, 0o600)
        os.close(fd)
        fd = -1
        os.replace(tmp_path, state_path)
    except OSError:
        if fd != -1:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise


def _token_is_valid(auth_dir: str, item_id: str, nonce: str) -> bool:
    """
    Return True iff a valid (regular, owner-only) token file exists for item_id/nonce.
    Uses O_NOFOLLOW + fstat to defeat symlink-swap races.
    """
    path = _token_path(auth_dir, item_id, nonce)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return False
    try:
        st = os.fstat(fd)
    finally:
        os.close(fd)

    if not stat.S_ISREG(st.st_mode):
        return False
    if st.st_uid != os.getuid():
        return False
    return True


# ---------------------------------------------------------------------------
# Public API — called by edit-tool and write-tool damage-control hooks
# ---------------------------------------------------------------------------

def check_authorization(
    missing_ids: Set[str],
) -> Tuple[bool, Set[str], Set[str], str]:
    """
    Check whether all item IDs in missing_ids are authorized for removal.

    Returns (all_authorized, authorized_ids, unauthorized_ids, error_message).

    - all_authorized: True only when every id has a valid token.
    - authorized_ids: ids that passed the token check.
    - unauthorized_ids: ids that failed (or all ids on auth-dir error).
    - error_message: non-empty if AUTH_DIR setup failed; caller should surface it.

    On success (all_authorized=True), the caller MUST call consume_tokens()
    immediately before allowing the operation.
    """
    auth_dir = get_auth_dir()
    ok, err = _ensure_auth_dir(auth_dir)
    if not ok:
        # Hostile/broken auth dir — block everything and surface the error
        return False, set(), set(missing_ids), err

    authorized: Set[str] = set()
    unauthorized: Set[str] = set()

    for item_id in missing_ids:
        state_path = _state_path(auth_dir, item_id)
        nonce = _read_nonce(state_path)
        if nonce and _token_is_valid(auth_dir, item_id, nonce):
            authorized.add(item_id)
        else:
            unauthorized.add(item_id)

    all_authorized = len(unauthorized) == 0
    return all_authorized, authorized, unauthorized, ""


def consume_tokens(authorized_ids: Set[str]) -> None:
    """Remove token + state files for all authorized ids (best-effort)."""
    auth_dir = get_auth_dir()
    for item_id in authorized_ids:
        state_path = _state_path(auth_dir, item_id)
        nonce = _read_nonce(state_path)
        if nonce:
            try:
                os.remove(_token_path(auth_dir, item_id, nonce))
            except OSError:
                pass
        try:
            os.remove(state_path)
        except OSError:
            pass


def get_or_create_nonce(item_id: str) -> Tuple[str, str]:
    """
    Return (auth_dir, nonce) for item_id, reusing an existing nonce when valid.

    If a .expected state file already exists with a valid nonce AND no token has
    been consumed yet, the existing nonce is reused (preserving a prior instruction).
    Otherwise a fresh nonce is generated and written atomically.
    """
    auth_dir = get_auth_dir()
    # _ensure_auth_dir already called by check_authorization before we block,
    # but call it here too in case this is the first time we run.
    ok, _ = _ensure_auth_dir(auth_dir)
    if not ok:
        # Fallback: generate nonce but don't write (caller will show the touch cmd)
        return auth_dir, secrets.token_hex(16)

    state_path = _state_path(auth_dir, item_id)
    existing_nonce = _read_nonce(state_path)
    if existing_nonce:
        return auth_dir, existing_nonce

    nonce = secrets.token_hex(16)
    _write_nonce_atomic(auth_dir, state_path, nonce)
    return auth_dir, nonce


def build_block_message(
    file_basename: str,
    missing_ids: Set[str],
    unauthorized_ids: Set[str],
    auth_dir_error: str,
    operation: str = "Edit",
) -> str:
    """
    Build the human-readable block message shown to the agent.

    operation should be "Edit" or "Write".
    """
    auth_dir = get_auth_dir()

    lines = [
        f"KANBAN PROTECTION: {operation} to {file_basename} would "
        f"remove {len(missing_ids)} item/subitem ID(s).",
        "",
    ]
    for item_id in sorted(unauthorized_ids):
        lines.append(f"  - {item_id}")
    lines.append("")
    lines.append("Items must NEVER be deleted from kanban boards.")
    lines.append("To mark items as done, set their 'status' to 'completed'.")
    lines.append("")

    if auth_dir_error:
        lines.append(f"AUTH DIR ERROR: {auth_dir_error}")
        lines.append("")
    else:
        lines.append("If removal is truly intentional, authorize each ID first:")
        for item_id in sorted(unauthorized_ids):
            _, nonce = get_or_create_nonce(item_id)
            token_path = _token_path(auth_dir, item_id, nonce)
            lines.append(f"  touch {token_path}")
        lines.append("")
        lines.append(
            "Auth files are single-use and consumed after the operation.\n"
            f"Tokens live in {auth_dir}/ (mode 0700, owner-only)."
        )

    return "\n".join(lines)
