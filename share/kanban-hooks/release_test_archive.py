#!/usr/bin/env python3
"""release_test_archive.py -- XACA-2119-013. The ONE place that knows how a shipped release's test records are stored
outside the board.

A big release holds tens of thousands of records in ``tests[]``, and every parse of the board pays for them for ever.
Once a release has shipped, its records move to a file beside the board:

    <kanban_dir>/release-tests/<REL-ID>.json   {"version": 1, "releaseId", "count", "tests": [...]}

and the release on the board has NO ``tests`` key but a pointer:

    "testsArchive": {"file", "count", "sha256", "totals", "archivedAt"}

``sha256`` covers the records themselves (records_sha256), not the file's bytes, so it is also the per-release content
hash. ``totals`` is what LCARS shows on a release card (totals()).

RULES
  * An archived release is never "a release with no tests". hydrate() fails closed, and a pure function that reads
    ``tests`` takes them through inline_tests(), which raises on a release nobody hydrated.
  * Records file first (durable, read back, compared), board second, both under the board write lock. A crash between
    the two leaves an unchanged board and a file the next run recognises as its own.
  * A records file is never overwritten. One that exists with other content is a refusal.
  * hydrate() returns a NEW dict, so hydrated records cannot reach the board through the object a board write saves.

Stdlib only; py3.9-safe (kb-* tools run it under /usr/bin/python3).
"""
import hashlib
import json
import os
import re
import tempfile
from datetime import datetime, timezone

VERSION = 1
DIR_NAME = "release-tests"
KEY = "testsArchive"
_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")   # same rule as releases-archive/ file names
_TOTAL_STAGES = ("PLANNED", "DEV", "QA", "ALPHA", "BETA", "CR", "GAMMA", "PROD")


class TestArchiveError(ValueError):
    """Archived records that cannot be written, read or trusted. The message says which release and why."""
    __test__ = False   # not a pytest class


def is_archived(release):
    return isinstance(release, dict) and release.get(KEY) is not None


def inline_tests(release):
    """``release["tests"]`` exactly as stored (None when absent). Raises when the records are archived."""
    if is_archived(release) and not release.get("tests"):
        raise TestArchiveError("release %s: its test records are archived (%s) and were not loaded; refusing to read "
                               "it as a release without tests" % (release.get("id"), KEY))
    return release.get("tests")


# ------------------------------------------------------------------------------------------ totals

def _row(stage):
    return {"stage": stage, "total": 0, "pass": 0, "fail": 0, "skip": 0, "other": 0, "superseded": 0}


def totals(tests):
    """Per-stage totals; the same rules and shape as computeReleaseStageTestTotals in lcars-ui/js/lcars.js (pinned
    against each other by lcars-ui/tests/test-xaca-2119-release-test-totals.js). Change both or neither."""
    if not isinstance(tests, list):
        return {"recorded": False, "rows": [], "overall": None, "invalid": 0}
    rows, overall, invalid = {}, _row("ALL"), 0
    for rec in tests:
        if not isinstance(rec, dict):
            invalid += 1
            continue
        stage = rec.get("stage")
        if not isinstance(stage, str) or not stage:
            stage = "(no stage)"
        row = rows.get(stage)
        if row is None:
            row = rows[stage] = _row(stage)
        result, sup = rec.get("result"), rec.get("supersededBy")
        field = result.lower() if isinstance(result, str) and result in ("PASS", "FAIL", "SKIP") else "other"
        superseded = isinstance(sup, str) and sup != ""
        for r in (row, overall):
            r["total"] += 1
            r[field] += 1
            if superseded:
                r["superseded"] += 1
    known = [rows[s] for s in _TOTAL_STAGES if s in rows]
    return {"recorded": True, "rows": known + [r for s, r in rows.items() if s not in _TOTAL_STAGES],
            "overall": overall, "invalid": invalid}


def release_totals(release):
    """totals() of a release, archived or inline, without loading archived records."""
    if not is_archived(release) or release.get("tests"):
        return totals(release.get("tests"))
    ptr = release[KEY]
    t = ptr.get("totals") if isinstance(ptr, dict) else None
    if not (isinstance(t, dict) and t.get("recorded") is True and isinstance(t.get("rows"), list)
            and isinstance(t.get("overall"), dict)):
        raise TestArchiveError("release %s: %s.totals is malformed" % (release.get("id"), KEY))
    return t


# ------------------------------------------------------------------------------------------ records file

def records_sha256(tests):
    """Content hash of a records list: independent of whitespace and of the key order inside a record."""
    h = hashlib.sha256()
    for rec in tests:
        h.update(json.dumps(rec, sort_keys=True, separators=(",", ":")).encode("ascii"))
        h.update(b"\n")
    return h.hexdigest()


def _checked_id(release_id):
    if not isinstance(release_id, str) or not _ID_RE.fullmatch(release_id) or ".." in release_id:
        raise TestArchiveError("release id %r is not safe as a file name" % (release_id,))
    return release_id


def relative_path(release_id):
    return "%s/%s.json" % (DIR_NAME, _checked_id(release_id))


def records_path(release_id, kanban_dir):
    return os.path.join(str(kanban_dir), DIR_NAME, _checked_id(release_id) + ".json")


def encode(release_id, tests):
    """The bytes of a records file."""
    doc = {"version": VERSION, "releaseId": _checked_id(release_id), "count": len(tests), "tests": tests}
    return (json.dumps(doc, separators=(",", ":")) + "\n").encode("ascii")


def _read_records(release_id, kanban_dir, count, sha256):
    """The records in the file, or TestArchiveError unless they are exactly the ``count`` / ``sha256`` expected."""
    path = records_path(release_id, kanban_dir)
    pre = "release %s: test records file %s " % (release_id, path)
    try:
        with open(path, "r", encoding="utf-8") as fh:
            doc = json.load(fh)
    except FileNotFoundError:
        raise TestArchiveError(pre + "is missing") from None
    except (OSError, ValueError, RecursionError) as e:
        raise TestArchiveError(pre + "cannot be read: %s" % e) from None
    if not isinstance(doc, dict) or doc.get("version") != VERSION or not isinstance(doc.get("tests"), list):
        raise TestArchiveError(pre + "is not a version %d records file" % VERSION)
    if doc.get("releaseId") != release_id:
        raise TestArchiveError(pre + "belongs to release %r" % (doc.get("releaseId"),))
    tests = doc["tests"]
    if len(tests) != count or doc.get("count") != count:
        raise TestArchiveError(pre + "holds %d records, expected %s" % (len(tests), count))
    if records_sha256(tests) != sha256:
        raise TestArchiveError(pre + "does not match the recorded sha256")
    return tests


def _fsync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _write_records(release_id, tests, kanban_dir):
    path = records_path(release_id, kanban_dir)
    folder = os.path.dirname(path)
    if not os.path.isdir(folder):
        os.mkdir(folder)          # the kanban dir itself is never created here
        _fsync_dir(str(kanban_dir))
    fd, tmp = tempfile.mkstemp(prefix=".%s." % release_id, suffix=".tmp", dir=folder)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(encode(release_id, tests))
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, 0o644)
        os.link(tmp, path)        # unlike a rename, never replaces a file that appeared meanwhile
    finally:
        os.unlink(tmp)
    _fsync_dir(folder)


# ------------------------------------------------------------------------------------------ archive / hydrate

def _swap_key(release, old, new, value):
    """`release` with key `old` replaced by `new`, in the same position (and any other `new` key left out)."""
    out = {}
    for k, v in release.items():
        if k == old:
            out[new] = value
        elif k != new:
            out[k] = v
    return out


def archive(release, kanban_dir, now=None):
    """Move ``release["tests"]`` to its records file and leave the pointer on `release` (edited in place).

    Caller holds the board write lock and saves the board afterwards. Returns True when it archived, False when there
    is nothing to move (no records, or already archived). Raises TestArchiveError with `release` untouched otherwise.
    """
    if not isinstance(release, dict):
        raise TestArchiveError("release is not an object")
    tests = release.get("tests")
    if not tests:
        return False
    rid = _checked_id(release.get("id"))
    if is_archived(release):
        raise TestArchiveError("release %s has both tests and %s; refusing to choose" % (rid, KEY))
    if not isinstance(tests, list):
        raise TestArchiveError("release %s: tests is %s, expected an array" % (rid, type(tests).__name__))
    path = records_path(rid, kanban_dir)
    try:
        sha = records_sha256(tests)
        existed = os.path.lexists(path)
        if not existed:
            _write_records(rid, tests, kanban_dir)
        try:
            _read_records(rid, kanban_dir, len(tests), sha)
        except TestArchiveError as e:
            if existed:
                raise TestArchiveError("%s; a different records file already exists and is never overwritten"
                                       % e) from None
            os.unlink(path)   # ours, written a moment ago and bad: it must not block a retry
            raise
    except TestArchiveError:
        raise
    except (OSError, TypeError, ValueError) as e:
        raise TestArchiveError("release %s: cannot write its test records file: %s" % (rid, e)) from e
    pointer = {"file": relative_path(rid), "count": len(tests), "sha256": sha, "totals": totals(tests),
               "archivedAt": now or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    out = _swap_key(release, "tests", KEY, pointer)
    release.clear()
    release.update(out)
    return True


def file_state(release, kanban_dir):
    """"absent", "same" or "different": what archive() would find where `release`'s records file goes. Read only."""
    rid, tests = _checked_id(release.get("id")), release.get("tests") or []
    if not os.path.lexists(records_path(rid, kanban_dir)):
        return "absent"
    try:
        _read_records(rid, kanban_dir, len(tests), records_sha256(tests))
    except TestArchiveError:
        return "different"
    return "same"


def hydrate(release, kanban_dir):
    """`release` with its records inline: the same object when it is not archived, else a NEW dict (shallow copy with
    ``tests`` in place of the pointer). The argument is never changed. Raises TestArchiveError rather than guess."""
    if not is_archived(release):
        return release
    rid = _checked_id(release.get("id"))
    if release.get("tests"):
        raise TestArchiveError("release %s has both tests and %s; refusing to choose" % (rid, KEY))
    ptr = release[KEY]
    if (not isinstance(ptr, dict) or type(ptr.get("count")) is not int or not isinstance(ptr.get("sha256"), str)
            or ptr.get("file") != relative_path(rid)):
        raise TestArchiveError("release %s: %s is malformed" % (rid, KEY))
    return _swap_key(release, KEY, "tests", _read_records(rid, kanban_dir, ptr["count"], ptr["sha256"]))
