#!/usr/bin/env python3

#
#  atomic_json.py
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
#  Copyright (c) 2026 - 2025 DoubleNode.com. All rights reserved.
#

"""Shared atomic JSON writer (XACA-1810).

One helper for scripts that rewrite a JSON document in place, such as
release manifests. A reader, or a run that dies mid-write, sees either the
old file or the new one, never a truncated one.

Behaviour, modelled on ``aiteamforge_paths._atomic_write_json``
(XACA-0794-008/009) minus its registry-only size floor:

- **Follows symlinks.** The write replaces the RESOLVED target.
  ``os.replace(tmp, link)`` would swap the link itself for a regular file and
  orphan the real file it pointed at.
- **Preserves mode.** ``mkstemp`` creates the temp file 0600. The original's
  mode is copied onto it BEFORE the replace, so the mode change is atomic
  with the content. A file that does not exist yet gets ``default_mode``.
- **Same directory.** The temp file lives in the resolved target's own
  directory, because ``os.replace`` is only atomic within one filesystem.
- **Durable.** The file is fsynced before the rename. The directory is
  fsynced after it, best-effort.
- **Clean failure.** On any failure, KeyboardInterrupt included, the temp
  file is removed, the original is left as it was, and the exception is
  re-raised.

No cross-process lock: LCARS guards manifests with an in-process RLock, so a
file lock here would not coordinate with it. The atomic replace is the
guarantee both sides share.

Python 3.9 compatible (launchd / CLT python3): no PEP-604 unions.
"""

import json
import os
import stat
import tempfile
from pathlib import Path
from typing import Any, Optional, Union

__all__ = ["write_json_atomic"]


def write_json_atomic(
    path: Union[str, "os.PathLike[str]"],
    doc: Any,
    *,
    indent: Optional[int] = 2,
    default_mode: int = 0o644,
) -> None:
    """Atomically write *doc* as JSON to *path*.

    Serialises with ``json.dump(doc, f, indent=indent)``, the format both
    sync-release-manifests scripts have always written. Serialisation happens
    into the temp file, so an unserialisable *doc* also leaves the original
    untouched.

    Raises OSError on I/O failure, or TypeError/ValueError from ``json.dump``.
    """
    resolved = Path(path).resolve()

    try:
        mode = stat.S_IMODE(os.stat(resolved).st_mode)
    except OSError:
        mode = default_mode

    fd, tmp = tempfile.mkstemp(
        prefix=f".{resolved.name}.", suffix=".tmp", dir=str(resolved.parent)
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(doc, f, indent=indent)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, str(resolved))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

    try:
        dir_fd = os.open(str(resolved.parent), os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except OSError:
        pass  # best-effort: the rename itself already succeeded
