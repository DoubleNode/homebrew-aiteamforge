"""release_cr_stage.py -- the resumable CR-stage orchestrator (XACA-1349-002 / -003; spec RELEASE-LIFECYCLE.md 8.3).

`kb-release cr-stage <REL-ID>` runs the spec 8.3 flow against the team board and stops at the first
thing it cannot do for the lead. Every step first asks "did this already happen?" and skips if so, so a
failure leaves the CR in its last good state and a re-run resumes there.

  step          what it does                                                         done when
  cr            reuse the open linked CR (else kb-cr create + assign-release);       a CR is linked AND
                record release.stageSha.CR = release branch HEAD                     stageSha.CR is set
  draft         facts -> render the team `cr` profile template -> mechanical         CR already published
                validation (the testing-log and cr-record links may not exist yet,
                so those checks wait for the strict pass below)
  approval      STOP unless cr_draft_approved_at is set (the engine never approves   approved / not required
                for the lead; the lead runs `kb-cr approve-draft <CR> --by <lead>`)
  testing-log   kb-wiki publish --doc testing-log; store the handle on the release   release.wikiPages has it
                (links.testingLog on the release AND the CR)
  publish       ensure the Release & CR Status page (cr-record) exists FIRST (XACA-  CR state >= cr-published
                1727: resolve the stored handle, else run the cr-record publisher; no page =
                stop, no CR is published), rebuild facts with both links, STRICT validation,
                kb-wiki publish --doc cr, store the handle on the CR, then `kb-cr publish --url`
  notify        kb-notify send --to cr-approver --template cr-submitted; a failure   a receipt exists / state
                STOPS here (nothing is submitted)                                    >= cr-submitted
  submit        kb-cr submit; report cr_approval_expected_at                         CR state >= cr-submitted

Page handles live in ``wikiPages: {"<doc>": {"pageId", "url", "version"}}`` -- on the release for
``testing-log``, on the CR for ``cr`` and ``cr-record`` -- written ONLY through get_wiki_handle /
set_wiki_handle below (the cr-record work imports them). kb-wiki never writes the board; this module does,
through kanban_utils.update_board_safely (the locked read-modify-write every other board writer uses).

Everything outside the board file goes through ``Tools`` (kb-cr, kb-wiki, kb-notify, git), so the tests drive
the whole flow with an in-memory fake and the CLI wires ShellTools.

Exit codes: 0 submitted (or already was) | 1 a tool failed (CR left at its last good state; re-run) |
2 usage / config | 3 refused (state conflict: branch moved, ambiguous CRs, held CR, wrong stage) |
5 STOPPED for the lead's draft approval (not an error) | 6 the draft or Testing Log failed validation.
"""
from __future__ import annotations

import argparse
import copy
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

_HERE = Path(__file__).resolve().parent
for _cand in (_HERE.parent / "scripts", _HERE / "scripts", _HERE):  # repo layout, tap share layout, flat
    if (_cand / "release_profile_resolver.py").is_file():
        if str(_cand) not in sys.path:
            sys.path.insert(0, str(_cand))
        break
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

import approval_providers as ap  # noqa: E402


def _load_kanban_utils():
    """The REAL kanban_utils, never a stand-in.

    Several suites (lcars-ui/tests/test_server.py, the XACA-1382 board-cache suites) install a MagicMock
    under ``sys.modules["kanban_utils"]`` at import time and never remove it. Binding that stub would make
    ``update_board_safely`` a truthy no-op: every board write "succeeds" without writing, and the cr-stage
    steps then read back a board that never changed. A real module is a ModuleType with a file behind it;
    anything else is replaced by loading kanban-hooks/kanban_utils.py privately (sys.modules untouched, so
    the stub's owners keep theirs)."""
    import importlib.util  # noqa: PLC0415
    import types  # noqa: PLC0415
    mod = sys.modules.get("kanban_utils")
    if isinstance(mod, types.ModuleType) and getattr(mod, "__file__", None):
        return mod
    if mod is None:
        try:
            import kanban_utils as real  # noqa: PLC0415
            return real
        except ImportError:
            pass
    spec = importlib.util.spec_from_file_location("_release_cr_stage_kanban_utils", str(_HERE / "kanban_utils.py"))
    real = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(real)
    return real


kanban_utils = _load_kanban_utils()
import release_cr_facts as rcf  # noqa: E402
import release_branches  # noqa: E402
import release_gate  # noqa: E402
import release_test_archive  # noqa: E402
import release_template_render as trender  # noqa: E402

RC_OK, RC_FAILED, RC_USAGE, RC_REFUSED, RC_NEEDS_APPROVAL, RC_DRAFT_INVALID = 0, 1, 2, 3, 5, 6

STEPS = ("cr", "draft", "approval", "testing-log", "publish", "notify", "submit")
RETIRED_STATES = ("cr-closed", "cr-rejected")
# The only crStates a REUSED CR may be in (spec 8.1 flow states; held/emergency are refused with their own message).
REUSABLE_STATES = ("cr-drafted", "cr-published", "cr-submitted", "cr-approved", "deployed-prod", "cr-completed")
# crState at or past which a step's work has happened. cr-held / emergency-deployed are refused earlier.
_AT_LEAST_PUBLISHED = ("cr-published", "cr-submitted", "cr-approved", "deployed-prod", "cr-completed", "cr-closed")
_AT_LEAST_SUBMITTED = ("cr-submitted", "cr-approved", "deployed-prod", "cr-completed", "cr-closed")
NOTICE_ALIAS, NOTICE_TEMPLATE = "cr-approver", "cr-submitted"
_LEAD_NUM = re.compile(r"^\d+[.)]\s+")  # XACA-1510: a step already written "1. Build" must not render "1. 1. Build"
_PLAN_REF = re.compile(r"\{\{\s*content\.implementationPlan\??\s*\}\}")
_STEP_SLOT = re.compile(r"\{\{\s*([A-Za-z_][A-Za-z0-9_.]*)\s*\}\}")  # XACA-1510: {{fact.path}} in deploymentSteps
_CONTENT_REF = re.compile(r"\{\{\s*content\.([A-Za-z0-9_]+)(\??)\s*\}\}")
_CREATED_RE = re.compile(r"Created CR \[([^\]]+)\]")
_TESTING_LINK_RULES = ("link-required-unresolved", "link-required-missing")
# The standard links whose pages are only guaranteed to exist once the publish step runs: the Testing Log (step
# testing-log) and the Release & CR Status page (cr-record, ensured at the top of step publish, XACA-1727). The
# NON-strict draft pass tolerates exactly these being missing/unresolved; the strict publish pass requires all.
_DEFERRED_DRAFT_LINKS = ("testingLog", "crRecord")


def is_gamma_held(cr: Dict[str, Any]) -> bool:
    """True for a CR that `kb-release gamma-fail` held (crState cr-held AND the gammaFailure marker it stamps)."""
    return (isinstance(cr, dict) and cr.get("crState") == "cr-held" and isinstance(cr.get("gammaFailure"), dict)
            and bool(cr["gammaFailure"].get("at")))


class CrStageError(Exception):
    """A step cannot continue. ``rc`` is the CLI exit code; ``step`` names the step."""

    def __init__(self, message: str, rc: int = RC_FAILED, step: str = ""):
        Exception.__init__(self, message)
        self.rc, self.step = rc, step


class ToolError(Exception):
    """An external tool (kb-cr / kb-wiki / kb-notify / git) failed. ``rc`` is its exit code."""

    def __init__(self, message: str, rc: int = 1):
        Exception.__init__(self, message)
        self.rc = rc


# ---------------------------------------------------------------------------------------- board I/O

def read_board(board_file: str) -> Dict[str, Any]:
    with open(board_file, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise CrStageError("board %s is not a JSON object" % board_file, RC_USAGE)
    return data


def load_archived_tests(rel: Dict[str, Any], kanban_dir: str) -> Dict[str, Any]:
    """XACA-2119: `rel` with archived test records loaded (a copy; writes go through update_records, which edits
    the freshly read board record, so the loaded records are never written back)."""
    try:
        return release_test_archive.hydrate(rel, kanban_dir)
    except release_test_archive.TestArchiveError as exc:
        raise CrStageError(str(exc), RC_REFUSED) from None


def update_records(board_file: str, edits: List[Tuple[str, str, Callable[[Dict[str, Any]], None]]]) -> None:
    """Apply ``(collection, record_id, mutator)`` edits in ONE locked read-modify-write. Every record must
    exist (else nothing is written and CrStageError is raised): a silent no-op would let a step believe it
    had recorded state it never did."""
    missing: List[str] = []

    def mutate(board: Dict[str, Any]):
        found = []
        for coll, rid, fn in edits:
            rec = next((r for r in (board.get(coll) or []) if isinstance(r, dict) and r.get("id") == rid), None)
            if rec is None:
                missing.append("%s/%s" % (coll, rid))
            else:
                found.append((rec, fn))
        if missing:
            return None  # skip the write
        for rec, fn in found:
            fn(rec)
        return board

    ok = kanban_utils.update_board_safely(board_file, mutate)
    if missing:
        raise CrStageError("board write refused: record(s) not found: %s" % ", ".join(missing), RC_REFUSED)
    if not ok:
        raise CrStageError("board write failed (%s unreadable or locked)" % board_file, RC_FAILED)


def get_wiki_handle(record: Optional[Dict[str, Any]], doc: str) -> Optional[Dict[str, Any]]:
    """The stored ``wikiPages[doc]`` handle ``{pageId, url, version}`` of a release or CR record, or None.
    A present-but-malformed handle raises: re-publishing "with no page id" over a page that exists would
    be refused by kb-wiki at best and duplicate it at worst."""
    pages = (record or {}).get("wikiPages")
    if pages is None:
        return None
    if not isinstance(pages, dict):
        raise CrStageError("%s.wikiPages is %s, expected an object"
                           % ((record or {}).get("id", "?"), type(pages).__name__), RC_REFUSED)
    h = pages.get(doc)
    if h is None:
        return None
    if (not isinstance(h, dict) or not isinstance(h.get("pageId"), str) or not h["pageId"].strip()
            or not isinstance(h.get("url"), str) or not isinstance(h.get("version"), int)
            or isinstance(h.get("version"), bool)):
        raise CrStageError("%s.wikiPages[%r] is malformed (need string pageId, string url, integer version)"
                           % ((record or {}).get("id", "?"), doc), RC_REFUSED)
    out = {"pageId": h["pageId"], "url": h["url"], "version": h["version"]}
    for opt in _HANDLE_OPTIONAL:  # XACA-1662-017: adopted legacy key / mirror back-pointer; absent stays absent
        v = h.get(opt)
        if isinstance(v, str) and v.strip():
            out[opt] = v
    return out


# Optional string fields a wiki handle may carry beyond {pageId, url, version} (XACA-1662-017): `key` is the
# kb-wiki key of an ADOPTED legacy page (absent = the release id); `releaseId` marks a CR-side mirror.
_HANDLE_OPTIONAL = ("key", "releaseId")


def set_wiki_handle(board_file: str, collection: str, record_id: str, doc: str, handle: Dict[str, Any], *,
                    links: Optional[Dict[str, str]] = None,
                    also: Optional[List[Tuple[str, str, Callable[[Dict[str, Any]], None]]]] = None) -> None:
    """Store ``wikiPages[doc] = {pageId, url, version}`` (plus optional ``links.<k> = url`` on the same record,
    plus any ``also`` edits) in one locked write. ``collection`` is "releases" or "crs"."""
    clean = {"pageId": str(handle["pageId"]), "url": str(handle["url"]), "version": int(handle["version"])}
    for opt in _HANDLE_OPTIONAL:
        v = handle.get(opt)
        if isinstance(v, str) and v.strip():
            clean[opt] = v
    if not clean["pageId"].strip() or not clean["url"].strip():
        raise CrStageError("refusing to store an empty wiki page handle for %s %s" % (doc, record_id), RC_FAILED)

    def mutate(rec: Dict[str, Any]) -> None:
        pages = rec.get("wikiPages")
        if not isinstance(pages, dict):
            pages = rec["wikiPages"] = {}
        pages[doc] = dict(clean)
        if links:
            lk = rec.get("links")
            if not isinstance(lk, dict):
                lk = rec["links"] = {}
            lk.update(links)

    update_records(board_file, [(collection, record_id, mutate)] + list(also or []))


# ---------------------------------------------------------------------------------------- tools

def _clean_env(extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
    env.update(extra or {})
    return env


def _find_script(name: str) -> str:
    override = os.environ.get("KB_%s_BIN" % name.split("-", 1)[-1].upper())
    if override:
        return override
    for cand in (_HERE.parent / "scripts" / name, _HERE / name):
        if cand.is_file():
            return str(cand)
    found = shutil.which(name)
    if found:
        return found
    raise ToolError("cannot find %s (looked next to kanban-hooks/, in scripts/, and on PATH)" % name, 2)


# XACA-1662-020: scripts/kb-cr.sh's dispatcher returns this after a state command whose Release & CR Status page
# refresh failed (the state is already committed) and prints a stderr line containing the marker below.
KB_CR_RECORD_FAIL_RC = 6
_REFRESH_WARNING_MARK = "WARNING: cr-record page"


class ShellTools:
    """The real tools: kb-cr (a zsh function, so each call sources kanban-helpers.sh), kb-wiki, kb-notify, git."""

    def __init__(self, team: str, kanban_dir: str, repo_dir: str, helpers: str, *, run: Callable[..., Any] = subprocess.run,
                 terminal: str = "agent", actor: str = "kb-release cr-stage"):
        self.team, self.kanban_dir, self.repo_dir, self.helpers = team, kanban_dir, repo_dir, helpers
        self.run, self.terminal, self.actor = run, terminal, actor
        self.warnings: List[str] = []   # XACA-1662-020: kb-cr "committed, page refresh failed" (rc 6) notes

    # -- kb-cr
    def _kb_cr(self, *args: str) -> str:
        if not self.helpers or not os.path.isfile(self.helpers):
            raise ToolError("kanban-helpers.sh not found (%r); pass --helpers" % self.helpers, 2)
        cmd = ["zsh", "-c", 'source "$1" >/dev/null 2>&1 || exit 97; shift; kb-cr "$@"', "kb-cr", self.helpers, *args]
        env = _clean_env({"KB_TEAM": self.team, "KB_TERMINAL": self.terminal, "KB_CR_ACTOR": self.actor})
        r = self.run(cmd, capture_output=True, text=True, env=env)
        if r.returncode == KB_CR_RECORD_FAIL_RC and _REFRESH_WARNING_MARK in (r.stderr or ""):
            # XACA-1662-020: rc 6 = "state change COMMITTED, Release & CR Status page refresh failed". The write the
            # caller asked for succeeded; treating it as a failure stops the stage on a CR that is already submitted /
            # held / closed and prints a false message. Success-with-warning: keep it, surface it, carry on. The
            # stderr marker (not the bare rc) is the test, so a 6 from anything else still fails as before.
            note = "kb-cr %s: state committed; status page not refreshed: %s" % (
                args[0] if args else "", ((r.stderr or "") + (r.stdout or "")).strip()[-400:])
            self.warnings.append(note)
            sys.stderr.write("WARNING: %s\n" % note)
            return r.stdout or ""
        if r.returncode != 0:
            raise ToolError("kb-cr %s failed (exit %d): %s" % (args[0] if args else "", r.returncode,
                                                               ((r.stderr or "") + (r.stdout or "")).strip()[-600:]),
                            r.returncode)
        return r.stdout or ""

    def cr_create(self, title: str, *, platform: str = "", summary: str = "", deploy_window: str = "") -> str:
        args = ["create", title, "--type", "major"]
        for flag, val in (("--platform", platform), ("--summary", summary), ("--deploy-window", deploy_window)):
            if val:
                args += [flag, val]
        m = _CREATED_RE.search(self._kb_cr(*args))
        if not m:
            raise ToolError("kb-cr create succeeded but printed no 'Created CR [<id>]' line", 1)
        return m.group(1)

    def cr_assign_release(self, cr_id: str, release_id: str) -> None:
        self._kb_cr("assign-release", cr_id, release_id)

    def cr_publish(self, cr_id: str, url: str, version: str, title: str) -> None:
        self._kb_cr("publish", cr_id, "--url", url, "--version", version, "--title", title)

    def cr_submit(self, cr_id: str) -> None:
        self._kb_cr("submit", cr_id)

    def cr_hold(self, cr_id: str, reason: str) -> None:          # XACA-1349-005 (spec 13.3 step 3)
        self._kb_cr("hold", cr_id, "--reason", reason)

    def cr_close(self, cr_id: str, reason: str) -> None:         # XACA-1349-005 (spec 13.3 step 4: superseded)
        self._kb_cr("close", cr_id, "--reason", reason)

    def cr_publish_record(self, cr_id: str) -> None:             # XACA-1349-005 (spec 13.3 step 6)
        self._kb_cr("publish-record", cr_id)

    # -- the Release & CR Status page (XACA-1727)
    def cr_record_ensure(self, board_file: str, release_id: str) -> Dict[str, Any]:
        """Create (or adopt / re-publish) the release's cr-record page through its ONE publisher,
        release_cr_record_publish.py, which renders it, publishes it and stores the handle (release
        ``wikiPages["cr-record"]`` + ``links.crRecord``, mirrored to linked CRs). Called directly, not through
        ``kb-cr publish-record``: that wrapper reports a skip as rc 0, and the CR publish must FAIL CLOSED on a
        skip. No --lock-timeout: a create-capable run must wait for the per-release lock (XACA-1702), and this
        process holds neither that lock nor the board lock here. Returns the verdict plus ``rc``; never raises
        for the publisher's own 10/11/12 (the caller decides), raises ToolError when it cannot be run/parsed."""
        cmd = [sys.executable, _find_script("release_cr_record_publish.py"), "--board", board_file,
               "--team", self.team, "--release-id", release_id, "--reason", "kb-release:cr-stage:pre-publish"]
        r = self.run(cmd, capture_output=True, text=True, env=_clean_env())
        lines = [ln for ln in (r.stdout or "").splitlines() if ln.strip()]
        try:
            verdict = json.loads(lines[-1]) if lines else None
        except ValueError:
            verdict = None
        if not isinstance(verdict, dict):
            raise ToolError("the cr-record publisher (exit %d) printed no JSON verdict: %s"
                            % (r.returncode, ((r.stderr or "") + (r.stdout or "")).strip()[-400:]), r.returncode or 1)
        verdict["rc"] = r.returncode
        return verdict

    # -- kb-wiki
    def _wiki(self, args: List[str]) -> Tuple[int, Dict[str, Any]]:
        cmd = [sys.executable, _find_script("kb-wiki"), *args, "--team", self.team, "--json"]
        r = self.run(cmd, capture_output=True, text=True, env=_clean_env())
        out: Dict[str, Any] = {}
        if (r.stdout or "").strip():
            try:
                out = json.loads(r.stdout)
            except ValueError:
                raise ToolError("kb-wiki printed non-JSON on stdout: %s" % r.stdout.strip()[:200], 1)
        if r.returncode == 4:
            return 4, out
        if r.returncode != 0:
            raise ToolError("kb-wiki %s failed (exit %d): %s" % (args[0], r.returncode, (r.stderr or "").strip()[-600:]),
                            r.returncode)
        return 0, out

    def wiki_find(self, doc: str, key: str, title: str) -> List[Dict[str, Any]]:
        _, out = self._wiki(["find", "--doc", doc, "--key", key, "--title", title])
        return list(out.get("matches") or [])

    def wiki_publish(self, doc: str, key: str, title: str, body: str, *, page_id: Optional[str] = None,
                     stored_version: Optional[int] = None,
                     attachments: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
        with tempfile.TemporaryDirectory(prefix="kb-cr-stage-") as tmp:
            bf = os.path.join(tmp, "body.md")
            with open(bf, "w", encoding="utf-8") as fh:
                fh.write(body)
            args = ["publish", "--doc", doc, "--key", key, "--title", title, "--body-file", bf,
                    "--body-format", "markdown"]
            if attachments:  # XACA-1512-003: kb-wiki uploads these BEFORE it writes the body
                af = os.path.join(tmp, "attachments.json")
                with open(af, "w", encoding="utf-8") as fh:
                    fh.write(json.dumps(attachments))
                args += ["--attachments-file", af]
            if page_id:
                args += ["--page-id", page_id, "--stored-version", str(stored_version)]
            rc, out = self._wiki(args)
        if rc == 4:
            raise ToolError("the %s page changed in the wiki since it was last published (version guard); "
                            "refusing to overwrite it: %s" % (doc, out.get("message", "")), 4)
        return out

    # -- kb-notify
    def notify_send(self, alias: str, template: str, ref: str, data: Dict[str, Any]) -> None:
        cmd = [sys.executable, _find_script("kb-notify"), "send", "--to", alias, "--template", template,
               "--data", json.dumps(data), "--ref", ref, "--team", self.team, "--json"]
        r = self.run(cmd, capture_output=True, text=True, env=_clean_env())
        if r.returncode != 0:
            raise ToolError("kb-notify exit %d: %s" % (r.returncode, ((r.stderr or "") + (r.stdout or "")).strip()[-500:]),
                            r.returncode)

    # -- git / activity
    def branch_head(self, release: Dict[str, Any]) -> Optional[str]:
        """The release branch tip AS THE REMOTE HAS IT (XACA-1352-018: the cut is remote-only), else None."""
        return release_branches.branch_tip(self.repo_dir, release.get("branch"), run=self.run)

    def activity(self, board_file: str, cr_id: str) -> List[Dict[str, Any]]:
        path = Path(board_file).parent / "change-requests" / "activity" / ("%s.json" % cr_id)
        if not path.is_file():
            return []
        with open(path, "r", encoding="utf-8") as fh:
            doc = json.load(fh)
        ev = doc.get("events") if isinstance(doc, dict) else None
        if not isinstance(ev, list):
            raise CrStageError("activity log %s has no events[] array" % path, RC_REFUSED)
        return ev


# ---------------------------------------------------------------------------------------- orchestrator

def _find(board: Dict[str, Any], coll: str, rid: str) -> Optional[Dict[str, Any]]:
    return next((r for r in (board.get(coll) or []) if isinstance(r, dict) and r.get("id") == rid), None)


def _first_heading(body: str) -> str:
    for line in body.splitlines():
        if line.strip():
            return re.sub(r"^#+\s*", "", line.strip()).strip()
    return ""


def _iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class CrStage:
    """One run of the CR stage for one release. Reads the board fresh at every step (a re-run, or a lead
    running ``kb-cr approve-draft`` between runs, must be seen)."""

    def __init__(self, release_id: str, tools: Any, board_file: str, kanban_dir: str, team: str, *,
                 content: Optional[Dict[str, Any]] = None, only_step: Optional[str] = None,
                 skip_notify: Optional[str] = None, skip_notify_by: Optional[str] = None,
                 now: Optional[Callable[[], datetime]] = None, say: Callable[[str], None] = print,
                 resolve: Optional[Callable[..., Dict[str, Any]]] = None):
        if only_step is not None and only_step not in STEPS:
            raise CrStageError("unknown step %r (steps: %s)" % (only_step, ", ".join(STEPS)), RC_USAGE)
        if skip_notify is not None and (not skip_notify.strip() or not (skip_notify_by or "").strip()):
            raise CrStageError("--skip-notify needs a reason AND --by <lead> (it is the lead's override)", RC_USAGE)
        self.rel_id, self.tools, self.board_file, self.kdir, self.team = release_id, tools, board_file, kanban_dir, team
        self.content_in, self.only = content, only_step
        self.skip_notify, self.skip_by = skip_notify, skip_notify_by
        self.now = now or (lambda: datetime.now(timezone.utc))
        self.say = say
        if resolve is None:
            try:
                import release_profile_resolver as _rpr  # noqa: PLC0415
            except ImportError as exc:  # the resolver validates profiles with jsonschema (absent on a bare /usr/bin/python3)
                raise CrStageError("cannot load the content-profile resolver (%s). Run under a python3 that has "
                                   "jsonschema installed (the same requirement as kb-wiki doctor's validator)" % exc,
                                   RC_USAGE)
            resolve = _rpr.resolve_profile
        self._resolve = resolve
        self.cr_id: Optional[str] = None
        self._plan_waived = False  # XACA-1510-016: set by _facts when an approved legacy plan is published verbatim
        self._gamma_held: List[Dict[str, Any]] = []
        self._profiles: Dict[str, Dict[str, Any]] = {}

    # -- loading ----------------------------------------------------------------------------------
    def _load(self) -> Tuple[Dict[str, Any], Dict[str, Any], Optional[Dict[str, Any]]]:
        board = read_board(self.board_file)
        rel = _find(board, "releases", self.rel_id)
        if rel is None:
            raise CrStageError("release %s not found on %s" % (self.rel_id, self.board_file), RC_USAGE)
        rel = load_archived_tests(rel, self.kdir)
        cr = _find(board, "crs", self.cr_id) if self.cr_id else None
        return board, rel, cr

    def _profile(self, kind: str) -> Dict[str, Any]:
        if kind not in self._profiles:
            try:
                self._profiles[kind] = self._resolve(self.team, kind, kanban_dir=self.kdir)
            except Exception as exc:  # noqa: BLE001 -- ProfileResolutionError / validation errors
                raise CrStageError("cannot resolve the %s profile for team %s: %s" % (kind, self.team, exc), RC_USAGE)
            if not self._profiles[kind].get("template"):
                raise CrStageError("the %s profile has no template.md in any tier" % kind, RC_USAGE)
        return self._profiles[kind]

    def _wiki_platform_name(self) -> str:
        try:
            with open(os.path.join(self.kdir, "config", "wiki.json"), "r", encoding="utf-8") as fh:
                v = json.load(fh).get("platformName")
            return v.strip() if isinstance(v, str) else ""
        except (OSError, ValueError, AttributeError):
            return ""

    def _tz(self, board: Dict[str, Any]) -> str:
        prof = (((board.get("teamConfig") or {}).get("crSupport") or {}).get("approval") or {})
        tz = prof.get("tz") if isinstance(prof, dict) else None
        return tz if isinstance(tz, str) and tz else rcf.DEFAULT_TZ

    # -- facts ------------------------------------------------------------------------------------
    def _facts(self, board, rel, cr, *, content=None, testing_url: Optional[str] = None,
               expected_at: Optional[str] = None, render_plan: bool = False) -> Dict[str, Any]:
        """``render_plan`` (XACA-1510-013): True ONLY where the CR body is produced and validated (the draft step and
        the pre-publish page render). Every other step passes the stored plan through untouched, so a plan stored
        before this rule existed can never fail notify / testing-log / cr."""
        activity = self.tools.activity(self.board_file, cr["id"]) if cr else None
        pname = self._wiki_platform_name()
        crr = rcf.cr_record_for_facts(cr, release=rel, activity=activity) if cr else None
        if crr is not None and expected_at:
            crr["cr_approval_expected_at"] = expected_at
        relr = rcf.release_record_for_facts(rel, cr=cr, platform_name=pname)
        kw = dict(board=board, content=content, tz=self._tz(board), platform_name=pname, now=self.now(),
                  excluded_from_scope=(self._profile("cr")["profile"].get("excludedFromScope")))
        try:
            if testing_url:
                facts = rcf.rebuild_after_testing_log_publish(relr, crr, testing_url, **kw)
            else:
                facts = rcf.build_cr_fact_set(relr, crr, **kw)
        except ValueError as exc:  # FactSetError / ExcludedScopeError
            raise CrStageError("cannot assemble the CR facts: %s" % exc, RC_REFUSED)
        if render_plan:
            self._plan_waived = False
            try:
                self._apply_implementation_plan(facts, relr, cr)
            except CrStageError as exc:
                # XACA-1510-015/016: grandfather only what the rule would otherwise REFUSE. A valid stored plan has
                # already been normalized above, exactly as when it was approved; only an approved plan that does
                # not parse (pre-rule prose) falls back to verbatim, with section-steps waived.
                if exc.rc != RC_DRAFT_INVALID or not self._plan_grandfathered(cr):
                    raise
                self._plan_waived = True
                self._legacy_plan_verbatim(facts, relr)
        else:
            self._passthrough_plan(facts)
        return facts

    @staticmethod
    def _plan_grandfathered(cr: Optional[Dict[str, Any]]) -> bool:
        """XACA-1510-015: the ordered-steps rule is a DRAFTING rule. Once the lead has approved the draft
        (``timestamps.cr_draft_approved_at``, the record ``kb-cr approve-draft`` writes and the same signal the
        approval step and ``_content`` key on) the stored plan is what was approved: accepted as is, never
        re-validated or re-rendered, so an approved pre-rule CR cannot deadlock at publish."""
        if not isinstance(cr, dict):
            return False
        if not ((cr.get("timestamps") or {}).get("cr_draft_approved_at")):
            return False
        dc = cr.get("draftContent")
        plan = dc.get("implementationPlan") if isinstance(dc, dict) else None
        return isinstance(plan, str) and bool(plan.strip())

    def _legacy_plan_verbatim(self, facts: Dict[str, Any], rel: Dict[str, Any]) -> None:
        """An approved plan that is not an ordered list stays as approved. Only line endings are normalized (CRLF -> LF) and newlines are collapsed to ``<br>``
        when the slot sits in a pipe-table row, so the row cannot split (the text itself is not altered)."""
        content = facts["content"]
        plan = content["implementationPlan"].replace("\r\n", "\n").replace("\r", "\n")   # no stray CRs either way
        if self._plan_in_table_row(self._profile("cr")["template"]):
            plan = "<br>".join(part.strip() for part in re.split(r"\r\n|\r|\n", plan) if part.strip())
        content["implementationPlan"] = plan

    def _passthrough_plan(self, facts: Dict[str, Any]) -> None:
        """No render, no validation. A plan the draft never stored reads as '' so a whole-template render
        (the title helper) cannot trip on an absent slot."""
        content = facts.get("content")
        if isinstance(content, dict) and "implementationPlan" not in content:
            content["implementationPlan"] = ""

    # -- implementation plan (XACA-1510) ------------------------------------------------------------
    def _render_deployment_steps(self, steps: Any, facts: Dict[str, Any]) -> str:
        """The resolved profile's ordered ``deploymentSteps`` with every ``{{fact}}`` slot filled. A slot that
        is missing or empty fails loudly; a literal ``{{...}}`` is never rendered."""
        if not isinstance(steps, list) or not steps or any(not isinstance(t, str) or not t.strip() for t in steps):
            raise CrStageError("the cr profile's deploymentSteps must be a list of non-empty step strings", RC_DRAFT_INVALID)
        out: List[str] = []
        for n, text in enumerate(steps, 1):
            def fill(m, n=n):
                path = m.group(1)
                val: Any = facts
                for part in path.split("."):
                    val = val.get(part) if isinstance(val, dict) else None
                if isinstance(val, bool) or not isinstance(val, (str, int, float)) or not str(val).strip():
                    raise CrStageError("Implementation Plan: deployment step %d needs the fact {{%s}} but it is missing "
                                       "or empty for this release. To recover: record that fact on the release (e.g. its platform) "
                                       "and re-run the draft, or supply a numbered implementationPlan in --content-file"
                                       % (n, path), RC_DRAFT_INVALID)
                return str(val).strip()
            line = _STEP_SLOT.sub(fill, text)
            if "{{" in line or "}}" in line:
                raise CrStageError("Implementation Plan: deployment step %d has an unsupported template tag: %r"
                                   % (n, text), RC_DRAFT_INVALID)
            out.append("%d. %s" % (n, _LEAD_NUM.sub("", line.strip())))
        return "\n".join(out)

    def _apply_implementation_plan(self, facts: Dict[str, Any], rel: Dict[str, Any], cr: Optional[Dict[str, Any]]) -> None:
        """Set ``facts.content.implementationPlan`` to the ordered PROD deployment procedure.

        Source: a supplied (team override) value if there is one, else the resolved profile's
        ``deploymentSteps`` (a team's list replaces the default's; per-platform procedures live in team profiles). Either way the result must pass the ordered-steps
        validator (>= 2 numbered steps, fail-closed). Steps are newline-joined markdown, so the default template
        puts them in their own ``## Implementation Plan:`` section (raw ``<br>`` in a draft would leave the
        validator's relaxed scan path, and a table cell cannot hold a list)."""
        res = self._profile("cr")
        if "implementationPlan" not in self._required_slots(res["template"]):
            return
        content = facts.get("content")
        if content is None:
            content = facts["content"] = {}
        if not isinstance(content, dict):
            raise CrStageError("the draft content must be an object", RC_USAGE)
        given = content.get("implementationPlan")
        spec = res["profile"].get("deploymentSteps")
        if isinstance(given, str) and given.strip():
            text = given
        elif spec is not None:
            text = self._render_deployment_steps(spec, facts)
        else:
            return  # no override and no profile steps: _content() already refused a blank slot
        import release_profile_validate as rpv  # noqa: PLC0415
        mn = res["profile"].get("implementationPlanMinSteps", rpv.MIN_ORDERED_STEPS)
        mn = max(mn, rpv.MIN_ORDERED_STEPS) if isinstance(mn, int) and not isinstance(mn, bool) else rpv.MIN_ORDERED_STEPS
        steps, err = rpv.parse_ordered_steps(text)
        if err is None:
            err = rpv.check_ordered_steps(text, mn)
        if err:
            raise CrStageError("Implementation Plan: must be the ordered production deployment steps, "
                               "numbered 1. 2. 3. ... (at least %d): %s. To recover: re-run the draft with --content-file whose "
                               "implementationPlan is a numbered list (or omit implementationPlan so the profile's "
                               "deploymentSteps are used). A draft the lead has already approved keeps its stored plan "
                               "as approved and is not re-checked" % (mn, err), RC_DRAFT_INVALID)
        # Joiner follows the RESOLVED TEMPLATE: a pipe-table row cannot hold a newline (it would split the row),
        # so a plan living in a table cell is <br>-joined (md_to_storage turns that into <td><ol>); else newline.
        joiner = "<br>" if self._plan_in_table_row(res["template"]) else "\n"
        content["implementationPlan"] = joiner.join("%d. %s" % (i, t) for i, t in enumerate(steps, 1))

    @staticmethod
    def _plan_in_table_row(template: str) -> bool:
        return any(_PLAN_REF.search(ln) and ln.lstrip().startswith("|") for ln in template.splitlines())

    # -- run --------------------------------------------------------------------------------------
    def run(self) -> Dict[str, Any]:
        result: Dict[str, Any] = {"release": self.rel_id, "cr": None, "steps": [], "ok": False, "stopped": None,
                                  "expectedApprovalAt": None, "message": ""}
        impl = {"cr": self._step_cr, "draft": self._step_draft, "approval": self._step_approval,
                "testing-log": self._step_testing_log, "publish": self._step_publish,
                "notify": self._step_notify, "submit": self._step_submit}
        stop_at = STEPS.index(self.only) if self.only else len(STEPS) - 1
        # XACA-1727-015: name the cause BEFORE any side effect when the cr-record fail-closed would block the CR.
        if stop_at >= STEPS.index("draft"):
            problems = self._cr_record_preflight()
            if problems and stop_at >= STEPS.index("publish"):
                msg = "\n".join(problems)
                result["steps"].append({"step": "preflight", "status": "failed", "detail": msg})
                result.update(cr=self.cr_id, stopped="preflight", message=msg, rc=RC_USAGE)
                return result
            for p in problems:  # draft-only run: the draft still renders, so this is a warning, not a stop
                self.say("[preflight] WARNING (the publish step would refuse): " + p)
        for i, name in enumerate(STEPS):
            if i > stop_at:
                break
            try:
                status, detail = impl[name](only=(self.only == name))
            except CrStageError as exc:
                exc.step = exc.step or name
                result["steps"].append({"step": name, "status": "stopped" if exc.rc == RC_NEEDS_APPROVAL else "failed",
                                        "detail": str(exc)})
                result.update(cr=self.cr_id, stopped=name, message=str(exc), rc=exc.rc)
                return result
            except ToolError as exc:
                result["steps"].append({"step": name, "status": "failed", "detail": str(exc)})
                result.update(cr=self.cr_id, stopped=name, message=str(exc), rc=RC_FAILED)
                return result
            result["steps"].append({"step": name, "status": status, "detail": detail})
            self.say("[%s] %s%s" % (name, status, (": " + detail) if detail else ""))
        result["cr"] = self.cr_id
        result["ok"], result["rc"] = True, RC_OK
        if self.only is None or self.only == "submit":
            _board, _rel, cr = self._load()
            exp = ((cr or {}).get("timestamps") or {}).get("cr_approval_expected_at")
            result["expectedApprovalAt"] = exp or None
            result["message"] = ("Expected approval: %s" % exp) if exp else "manual approval, no expected time"
            self.say(result["message"])
        return result

    def status(self) -> List[Dict[str, Any]]:
        """Read-only: which steps are already done (no tool is called, nothing is written)."""
        board, rel, _ = self._load()
        cr = self._open_cr(board, rel)
        self.cr_id = cr["id"] if cr else None
        state = (cr or {}).get("crState")
        has_log = get_wiki_handle(rel, "testing-log") is not None
        notified = bool(cr) and (self._has_receipt(cr) or bool(cr.get("noticeOverride")))
        _ss = rel.get("stageSha")   # XACA-2004: shape-safe status read
        sha = _ss.get("CR") if isinstance(_ss, dict) else None
        approved = bool(((cr or {}).get("timestamps") or {}).get("cr_draft_approved_at"))
        pub = state in _AT_LEAST_PUBLISHED
        done = {"cr": bool(cr) and bool(sha), "draft": pub, "approval": pub or approved,
                "testing-log": has_log, "publish": pub, "notify": state in _AT_LEAST_SUBMITTED or notified,
                "submit": state in _AT_LEAST_SUBMITTED}
        return [{"step": s, "done": bool(done[s])} for s in STEPS]

    # -- step 1 -----------------------------------------------------------------------------------
    def _open_cr(self, board, rel) -> Optional[Dict[str, Any]]:
        try:
            crs, missing = ap._linked_crs(board, rel)  # same linkage rule the gate feed uses
        except Exception as exc:  # noqa: BLE001
            raise CrStageError("cannot read the CRs linked to %s: %s" % (self.rel_id, exc), RC_REFUSED)
        if missing:
            raise CrStageError("release %s links CR(s) that are not on the board: %s"
                               % (self.rel_id, ", ".join(map(str, missing))), RC_REFUSED)
        # XACA-1349-005 (spec 13.3 / G9): a CR held by a GAMMA failure is NOT reusable and NOT an "open CR" for the
        # one-CR rule: the fix ships under a NEW CR and the held one is closed as superseded once that exists.
        self._gamma_held = [c for c in crs if is_gamma_held(c)]
        open_crs = [c for c in crs if c.get("crState") not in RETIRED_STATES and not is_gamma_held(c)]
        if len(open_crs) > 1:
            raise CrStageError("release %s has %d open CRs (%s); close the extras (kb-cr close <CR> --reason ...) so "
                               "exactly one remains" % (self.rel_id, len(open_crs), ", ".join(c["id"] for c in open_crs)),
                               RC_REFUSED)
        return open_crs[0] if open_crs else None

    @staticmethod
    def _refuse_malformed(rel) -> None:
        # XACA-2004: a stage record the gate cannot read is named and refused, never read as "unrecorded".
        shape = release_gate.record_shape_problems(rel)
        if shape:
            raise CrStageError("release has a malformed record (%s); repair it before recording stageSha.CR"
                               % "; ".join(shape), RC_REFUSED)

    def _step_cr(self, only: bool = False) -> Tuple[str, str]:
        board, rel, _ = self._load()
        cs = (board.get("teamConfig") or {}).get("crSupport")
        if not (isinstance(cs, dict) and cs.get("enabled") is True):
            raise CrStageError("CR support is not enabled for team %s (teamConfig.crSupport.enabled)" % self.team, RC_REFUSED)
        stage = rel.get("stage") or rel.get("currentStage")
        if stage != "CR":
            raise CrStageError("release %s is at stage %s; the CR stage runs only while it is in CR" % (self.rel_id, stage),
                               RC_REFUSED)
        self._refuse_malformed(rel)   # XACA-2004-016: before ANY side effect (no CR is created or linked over it)
        facts = self._facts(board, rel, None)
        gaps = rcf.missing_cr_title_inputs(facts)
        cr = self._open_cr(board, rel)
        detail = []
        if cr is None:
            if gaps:
                raise CrStageError("cannot create the CR: %s is empty (set the release's briefTitle or name first)"
                                   % ", ".join(gaps), RC_REFUSED)
            f = facts["release"]
            title = "%s: %s %s" % (f["releaseType"], f["platform"], f["briefTitle"])
            cr = self._adopt_orphan(board, title)
            if cr is None:
                plat = (rcf.resolve_release_platform(rel, None, None) if rel.get("platforms") else "").lower()
                tdate = rel.get("targetDate")
                window = tdate if isinstance(tdate, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}(T[0-9:]+Z)?", tdate) else ""
                new_id = self.tools.cr_create(title, platform=plat if plat in ("ios", "android", "firebase", "crossplatform") else "",
                                              summary="", deploy_window=window)
                self.cr_id = new_id
                detail.append("created %s" % new_id)
            else:
                self.cr_id = cr["id"]
                detail.append("adopted unlinked %s" % self.cr_id)
            try:
                self.tools.cr_assign_release(self.cr_id, self.rel_id)
            except ToolError as exc:
                raise CrStageError("CR %s exists but is not linked to %s (%s). Re-run, or link it by hand: "
                                   "kb-cr assign-release %s %s" % (self.cr_id, self.rel_id, exc, self.cr_id, self.rel_id),
                                   RC_FAILED)
        else:
            self.cr_id = cr["id"]
            if cr.get("crState") in ("cr-held",):
                raise CrStageError("CR %s is on hold; resume it (kb-cr resume %s) before running the CR stage"
                                   % (self.cr_id, self.cr_id), RC_REFUSED)
            if cr.get("crState") == "emergency-deployed":
                raise CrStageError("CR %s took the emergency path; the CR stage does not apply" % self.cr_id, RC_REFUSED)
            if cr.get("crState") not in REUSABLE_STATES:  # XACA-1349-007: legacy implementing/deployed-dev, junk, absent
                raise CrStageError("CR %s is in state %r, which the CR stage does not drive (it handles %s). Resolve or "
                                   "close it (kb-cr close <CR> --force-close --reason ...; a release-linked CR's close is refused "
                                   "without --force-close until close-out runs) so a CR in a stage-flow state remains"
                                   % (self.cr_id, cr.get("crState"), ", ".join(REUSABLE_STATES)), RC_REFUSED)
            detail.append("reusing %s (%s)" % (self.cr_id, cr.get("crState")))
        # stageSha.CR (the SHA the CR describes; the CR exit gate reads this field)
        board, rel, _ = self._load()
        head = self.tools.branch_head(rel)
        self._refuse_malformed(rel)   # XACA-2004: re-read under the reload; never record stageSha.CR over a malformed field
        cur = rel["stageSha"].get("CR") if isinstance(rel.get("stageSha"), dict) else None
        if cur:
            if not head:
                raise CrStageError("cannot resolve release branch HEAD to verify stageSha.CR (%s); refusing to guess"
                                   % cur[:12], RC_REFUSED)
            if head.lower() != cur.lower():
                raise CrStageError("the release branch moved since the CR was prepared: stageSha.CR is %s, HEAD is %s. "
                                   "The CR describes the old SHA; report it with `kb-release new-sha` / regress "
                                   "(spec 13.2) instead of continuing" % (cur[:12], head[:12]), RC_REFUSED)
        elif not head:
            raise CrStageError("cannot resolve the release branch HEAD (release.branch=%r) to record stageSha.CR"
                               % rel.get("branch"), RC_REFUSED)
        # XACA-1349 QA F1: the CR record carries the SHA its approval was written for (cr_stage_sha).
        # A CR created/adopted in this run, or a still-drafted one nothing has been approved on, is
        # (re)stamped with HEAD. Any other reused CR must already carry a stamp == HEAD: after a
        # regress + new-sha the old CR's approval describes the OLD code, so it is refused, NOT
        # auto-closed (closing the superseded CR is the lead's call, spec 13.2).
        fresh = any(d.startswith(("created", "adopted")) for d in detail)
        crec = next((c for c in (board.get("crs") or []) if isinstance(c, dict) and c.get("id") == self.cr_id), None) or {}
        stamp = ap.cr_stamped_sha(crec)
        stamp_ok = bool(stamp) and stamp.lower() == head.lower()
        restamp = False
        if not stamp_ok and not fresh:
            ts = crec.get("timestamps") or {}
            if crec.get("crState") == "cr-drafted" and not ts.get("cr_draft_approved_at"):
                restamp = True   # nothing approved yet: re-stamping is the simple, safe move
            else:
                raise CrStageError(
                    "CR %s (%s) was prepared for SHA %s but the release is now at %s: it does not "
                    "describe this code. Close it: kb-cr close %s --reason \"superseded by new SHA %s\" --force-close, then "
                    "re-run cr-stage to create a fresh CR" % (self.cr_id, crec.get("crState"),
                                                              (stamp[:12] if stamp else "<none stamped>"), head[:12],
                                                              self.cr_id, head), RC_REFUSED)
        edits: List[Tuple[str, str, Callable[[Dict[str, Any]], None]]] = []
        if not cur:
            def set_sha(r: Dict[str, Any]) -> None:
                ss = r.get("stageSha")
                if not isinstance(ss, dict):
                    ss = r["stageSha"] = {}
                ss["CR"] = head
            edits.append(("releases", self.rel_id, set_sha))
        if not stamp_ok:
            edits.append(("crs", self.cr_id, lambda r, h=head: r.__setitem__("cr_stage_sha", h)))
        if edits:
            update_records(self.board_file, edits)   # one locked write: stageSha.CR and cr_stage_sha together
            if not cur:
                detail.append("stageSha.CR=%s" % head[:12])
            detail.append("%sed cr_stage_sha=%s" % ("re-stamp" if restamp else "stamp", head[:12]))
        detail.extend(self._close_superseded())
        return ("done" if any(d.startswith(("created", "adopted", "stageSha", "stamp", "re-stamp", "closed")) for d in detail)
                else "skipped", "; ".join(detail))

    def _close_superseded(self) -> List[str]:
        """Spec 13.3 step 4 / G9: the NEW CR now exists and is linked (and stamped), so close every GAMMA-held CR of
        this release as superseded. Order matters for resumability: create+link first, close second; a crash or a
        failed close leaves the held CR held and the next run closes it (the held CR is never reused meanwhile).
        After the close, make sure its cr-record exists: `kb-cr close` only re-publishes a page that is already there."""
        out: List[str] = []
        for held in list(self._gamma_held):
            hid = held["id"]
            try:
                self.tools.cr_close(hid, "superseded by %s" % self.cr_id)
            except ToolError as exc:
                raise CrStageError("the new CR %s is linked, but closing the GAMMA-held %s as superseded failed (%s). "
                                   "Re-run; or close it by hand: kb-cr close %s --reason \"superseded by %s\""
                                   % (self.cr_id, hid, exc, hid, self.cr_id), RC_FAILED)
            out.append("closed %s (superseded by %s)" % (hid, self.cr_id))
            board = read_board(self.board_file)
            if get_wiki_handle(_find(board, "crs", hid), "cr-record") is None:
                try:
                    self.tools.cr_publish_record(hid)
                except ToolError as exc:
                    out.append("WARNING: cr-record for %s not published (%s); run: kb-cr publish-record %s" % (hid, exc, hid))
        self._gamma_held = []
        return out

    def _adopt_orphan(self, board: Dict[str, Any], title: str) -> Optional[Dict[str, Any]]:
        """A CR a previous run created but never linked (kb-cr create succeeded, assign-release did not):
        v2, still cr-drafted, no release assignment, our exact title. Adopting beats creating a second one."""
        cands = [c for c in (board.get("crs") or []) if isinstance(c, dict) and c.get("title") == title
                 and c.get("crState") == "cr-drafted" and c.get("cr_lifecycle") == "v2"
                 and not (isinstance(c.get("releaseAssignment"), dict) and c["releaseAssignment"].get("releaseId"))]
        if len(cands) > 1:
            raise CrStageError("%d unlinked drafted CRs are titled %r (%s); link or close the extras first"
                               % (len(cands), title, ", ".join(c["id"] for c in cands)), RC_REFUSED)
        return cands[0] if cands else None

    # -- steps 2-3 --------------------------------------------------------------------------------
    def _required_slots(self, template: str) -> List[str]:
        return sorted({m.group(1) for m in _CONTENT_REF.finditer(template) if not m.group(2)})

    def _content(self, cr: Dict[str, Any], template: str) -> Dict[str, Any]:
        stored = cr.get("draftContent") if isinstance(cr.get("draftContent"), dict) else None
        given = self.content_in
        if given is not None:
            if not isinstance(given, dict) or any(not isinstance(v, str) for v in given.values()):
                raise CrStageError("draft content must be a JSON object of string slots", RC_USAGE)
            approved = ((cr.get("timestamps") or {}).get("cr_draft_approved_at"))
            if approved and given != stored:
                raise CrStageError("the draft was approved at %s; its content cannot change now. Ask the lead for a new "
                                   "approval path (a new CR) rather than editing an approved draft" % approved, RC_REFUSED)
            if given != stored:
                update_records(self.board_file, [("crs", cr["id"], lambda r, g=dict(given): r.__setitem__("draftContent", g))])
            stored = given
        slots = self._required_slots(template)
        # XACA-1510: the engine renders the Implementation Plan from the profile's deploymentSteps, so the
        # drafter need not (and normally does not) supply it; a supplied value is an override, validated later.
        auto = {"implementationPlan"} if self._profile("cr")["profile"].get("deploymentSteps") else set()
        blank = [s for s in slots if s not in auto and not str((stored or {}).get(s, "")).strip()]
        if stored is None or blank:
            raise CrStageError("the CR draft has no content for: %s. Supply them with --content-file <json> "
                               "(an object keyed by slot name: %s)" % (", ".join(blank or slots), ", ".join(slots)),
                               RC_DRAFT_INVALID)
        return dict(stored)

    def _render_validate(self, kind: str, facts: Dict[str, Any], *, strict: bool, title_hint: str = "",
                         grandfathered: bool = False):
        import release_profile_validate as rpv  # noqa: PLC0415
        res = self._profile(kind)
        try:
            body = trender.render(res["template"], facts)
        except trender.TemplateRenderError as exc:
            raise CrStageError("the %s template did not render: %s" % (kind, exc), RC_DRAFT_INVALID)
        title = _first_heading(body) or title_hint
        violations = rpv.validate_draft(body, title, res["profile"], facts=facts)
        if grandfathered:  # XACA-1510-015: the approved stored plan is accepted as approved
            violations = [v for v in violations if v.rule != "section-steps"]
        if not strict:  # the Testing Log / status page may not exist yet: only THEIR links may be missing
            violations = [v for v in violations
                          if not (v.rule in _TESTING_LINK_RULES
                                  and any(name in v.detail for name in _DEFERRED_DRAFT_LINKS))]
        if violations:
            lines = ["  - %s%s: %s" % (v.rule, (" (line %d)" % v.line) if v.line else "", v.detail) for v in violations[:12]]
            raise CrStageError("the %s draft failed validation (%d violation(s)):\n%s" % (kind, len(violations), "\n".join(lines)),
                               RC_DRAFT_INVALID)
        return body, title

    def _step_draft(self, only: bool = False) -> Tuple[str, str]:
        board, rel, cr = self._load()
        if cr and cr.get("crState") in _AT_LEAST_PUBLISHED:
            return "skipped", "CR already published"
        content = self._content(cr, self._profile("cr")["template"])
        board, rel, cr = self._load()
        facts = self._facts(board, rel, cr, content=content, render_plan=True)
        body, title = self._render_validate("cr", facts, strict=False, grandfathered=self._plan_waived)
        out_dir = Path(self.kdir) / "release-drafts"
        out_dir.mkdir(parents=True, exist_ok=True)
        path = out_dir / ("%s.md" % cr["id"])
        path.write_text(body, encoding="utf-8")
        return "done", "draft valid (%s); written to %s" % (title, path)

    # -- step 4 -----------------------------------------------------------------------------------
    def _step_approval(self, only: bool = False) -> Tuple[str, str]:
        board, rel, cr = self._load()
        if cr.get("crState") in _AT_LEAST_PUBLISHED:
            return "skipped", "CR already published"
        approved = (cr.get("timestamps") or {}).get("cr_draft_approved_at")
        cs = (board.get("teamConfig") or {}).get("crSupport") or {}
        required = bool(self._profile("cr")["profile"].get("requireLeadDraftApproval")) or cs.get("requireLeadDraftApproval") is True
        if approved:
            return "done", "draft approved at %s by %s" % (approved, cr.get("cr_draft_approved_by", "?"))
        if not required:
            return "skipped", "this team does not require lead draft approval"
        raise CrStageError(
            "STOPPED for the lead: review the draft at %s and, if it is good, run\n"
            "    kb-cr approve-draft %s --by <lead>\n"
            "then re-run `kb-release cr-stage %s`. For edits, re-run with a changed --content-file first. "
            "The engine never approves a draft on the lead's behalf."
            % (Path(self.kdir) / "release-drafts" / ("%s.md" % cr["id"]), cr["id"], self.rel_id),
            RC_NEEDS_APPROVAL, "approval")

    # -- wiki helper ------------------------------------------------------------------------------
    def _testing_log_attachments(self, rel: Dict[str, Any], tz: str) -> List[Dict[str, Any]]:
        """XACA-1512-003: the evidence files the rendered Testing Log links, verified on disk. An evidence
        problem fails the publish loudly (RC_FAILED) BEFORE anything is written to the wiki."""
        import release_evidence as _ev  # noqa: PLC0415
        try:
            return rcf.testing_log_attachments(rel, lambda: _ev.release_evidence_dir(self.kdir, self.rel_id), tz=tz)
        except _ev.EvidenceError as exc:
            raise CrStageError("Testing Log evidence is not publishable, nothing was written to the wiki: %s" % exc,
                               RC_FAILED)

    def _publish_page(self, doc: str, key: str, title: str, body: str, stored: Optional[Dict[str, Any]],
                      attachments: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
        handle = stored
        kw: Dict[str, Any] = {"attachments": attachments} if attachments else {}
        if handle is None:  # a crash between kb-wiki and the board write left a labelled page: adopt, don't re-create
            label = "kb-wiki-%s-%s" % (doc, key.lower())
            hits = [m for m in self.tools.wiki_find(doc, key, title) if label in (m.get("labels") or [])]
            if len(hits) > 1:
                raise CrStageError("%d wiki pages carry the label %s; resolve that in the wiki first" % (len(hits), label), RC_REFUSED)
            if hits:
                m = hits[0]
                handle = {"pageId": str(m["pageId"]), "url": m.get("url", ""), "version": int(m["version"])}
        try:
            if handle:
                out = self.tools.wiki_publish(doc, key, title, body, page_id=handle["pageId"],
                                              stored_version=handle["version"], **kw)
            else:
                out = self.tools.wiki_publish(doc, key, title, body, **kw)
        except ToolError as exc:
            raise CrStageError("%s page publish failed: %s" % (doc, exc), RC_FAILED)
        if not all(k in out for k in ("pageId", "url", "version")):
            raise CrStageError("kb-wiki returned no {pageId,url,version} for the %s page: %r" % (doc, out), RC_FAILED)
        return {"pageId": str(out["pageId"]), "url": str(out["url"]), "version": int(out["version"])}

    # -- step 5 -----------------------------------------------------------------------------------
    def _compose_testing_log(self, facts: Dict[str, Any], rel: Dict[str, Any], tz: str) -> Tuple[str, str]:
        """Render the testing-log template once per stage that has records and splice the per-stage sections
        (the template's `### <stage.name>` block up to the next `##` heading) after the first one."""
        res = self._profile("testing-log")
        views = rcf.build_testing_log_stage_views(rel, tz=tz)
        if not views:
            body, title = self._render_validate("testing-log", facts, strict=True)
            return body, title
        renders = [trender.render(res["template"], rcf.facts_for_stage(facts, v)) for v in views]
        first, names = renders[0], [v["name"] for v in views]

        def block(text: str, name: str) -> Optional[Tuple[int, int]]:
            m = re.search(r"^### %s[ \t]*$" % re.escape(name), text, re.M)
            if not m:
                return None
            nxt = re.search(r"^#{1,2} ", text[m.end():], re.M)
            return m.start(), (m.end() + nxt.start()) if nxt else len(text)

        b0 = block(first, names[0])
        if b0 is None and len(renders) > 1:
            raise CrStageError("the testing-log template has no '### <stage.name>' section to repeat per stage; "
                               "add one or the log would show only one stage", RC_DRAFT_INVALID)
        extra = []
        for text, name in zip(renders[1:], names[1:]):
            b = block(text, name)
            if b is None:
                raise CrStageError("stage %s did not render a '### %s' section" % (name, name), RC_DRAFT_INVALID)
            extra.append(text[b[0]:b[1]].rstrip("\n") + "\n\n")
        body = first if b0 is None else first[:b0[1]].rstrip("\n") + "\n\n" + "".join(extra) + first[b0[1]:]
        import release_profile_validate as rpv  # noqa: PLC0415
        title = _first_heading(body)
        viol = rpv.validate_draft(body, title, res["profile"], facts=facts)
        if viol:
            raise CrStageError("the testing-log draft failed validation (%d): %s"
                               % (len(viol), "; ".join("%s: %s" % (v.rule, v.detail) for v in viol[:6])), RC_DRAFT_INVALID)
        return body, title

    def _publish_testing_log(self, cr: Optional[Dict[str, Any]], *, update: bool,
                             mirror_cr_ids: Optional[List[str]] = None) -> Dict[str, Any]:
        """Render + publish (or, with ``update``, re-publish in place) the release's Testing Log and store the
        handle on the release (links.testingLog on the release and on every CR in ``mirror_cr_ids``).
        ``cr`` may be None: the log is release-scoped and renders strictly valid with zero test records
        (XACA-1662-002; the living status page creates it at DEV, before any CR exists)."""
        board, rel, _ = self._load()
        stored = get_wiki_handle(rel, "testing-log")
        if stored and not update:
            return {"action": "skipped", "handle": stored}
        facts = self._facts(board, rel, cr, content=(cr or {}).get("draftContent"))
        body, title = self._compose_testing_log(facts, rel, self._tz(board))
        atts = self._testing_log_attachments(rel, self._tz(board))
        handle = self._publish_page("testing-log", self.rel_id, title, body, stored, atts)
        url = handle["url"]

        def cr_links(r: Dict[str, Any]) -> None:
            lk = r.get("links")
            if not isinstance(lk, dict):
                lk = r["links"] = {}
            lk["testingLog"] = url

        ids = list(mirror_cr_ids if mirror_cr_ids is not None else ([cr["id"]] if cr else []))
        set_wiki_handle(self.board_file, "releases", self.rel_id, "testing-log", handle, links={"testingLog": url},
                        also=[("crs", cid, cr_links) for cid in ids])
        return {"action": "updated" if stored else "created", "handle": handle}

    def _step_testing_log(self, only: bool = False) -> Tuple[str, str]:
        # XACA-1662-002: the log now exists from DEV (the living status page links it), so an existing log is
        # RE-PUBLISHED in place here until the CR page is out: the CR Request must link a current log, not one
        # frozen at DEV time. After that a re-run stays a no-op.
        board, rel, cr = self._load()
        if get_wiki_handle(rel, "testing-log") and cr.get("crState") in _AT_LEAST_PUBLISHED:
            return "skipped", "Testing Log already published and the CR page is out (a finished CR's re-run is a no-op)"
        res = self._publish_testing_log(cr, update=True)
        h = res["handle"]
        return "done", "%s %s (v%d)" % ("refreshed" if res["action"] == "updated" else "published", h["url"], h["version"])

    # -- step 6 -----------------------------------------------------------------------------------
    def _step_publish(self, only: bool = False) -> Tuple[str, str]:
        board, rel, cr = self._load()
        if cr.get("crState") in _AT_LEAST_PUBLISHED:
            return "skipped", "CR already published"
        if get_wiki_handle(rel, "testing-log") is None:
            raise CrStageError("the Testing Log is not published yet (step testing-log); the CR links to it", RC_REFUSED)
        approved = (cr.get("timestamps") or {}).get("cr_draft_approved_at")
        cs = (board.get("teamConfig") or {}).get("crSupport") or {}
        if not approved and (bool(self._profile("cr")["profile"].get("requireLeadDraftApproval"))
                             or cs.get("requireLeadDraftApproval") is True):
            raise CrStageError("no draft approval on record for %s (kb-cr approve-draft)" % cr["id"], RC_NEEDS_APPROVAL, "approval")
        handle = get_wiki_handle(cr, "cr")
        note = []
        if handle is None:
            # XACA-1727: the CR body links the Release & CR Status page, so that page must exist BEFORE the body
            # renders. No page = stop here; a CR is never published with that link unresolved.
            # XACA-1727-013: only when the RESOLVED cr profile declares the crRecord standard link; a team whose
            # override omits it (Android) publishes exactly as before, with no publisher call and no new failure mode.
            needs_rec = self._profile_declares_cr_record()
            rec = None
            if needs_rec:
                rec, how = self._ensure_cr_record()
                note.append("cr-record %s %s" % (how, rec["url"]))
            board, rel, cr = self._load()
            url_tl = get_wiki_handle(rel, "testing-log")["url"]
            content = self._content(cr, self._profile("cr")["template"])
            facts = self._facts(board, rel, cr, content=content, testing_url=url_tl, render_plan=True)
            body, title = self._render_validate("cr", facts, strict=True, grandfathered=self._plan_waived)
            if needs_rec and facts["links"].get("crRecord") != rec["url"]:  # belt and braces: the body links THE stored page
                raise CrStageError("the CR facts resolved the Release & CR Status link to %r, but the stored "
                                   "cr-record page is %s; fix the stale links.crRecord on %s or %s and re-run"
                                   % (facts["links"].get("crRecord"), rec["url"], cr["id"], self.rel_id), RC_REFUSED)
            # XACA-1513 (planned, not built): a DPD2 published copy must be written from THIS ``body``, never a
            # re-render with other facts, so it carries the same Testing Log and Release & CR Status links.
            handle = self._publish_page("cr", cr["id"], title, body, None)
            set_wiki_handle(self.board_file, "crs", cr["id"], "cr", handle, links={"crRequestPage": handle["url"]})
            note.append("cr page %s (v%d)" % (handle["url"], handle["version"]))
        else:  # resumed after the page was created: the record step still needs the published title
            title = _first_heading(self._render_title(board, rel, cr))
        try:
            self.tools.cr_publish(cr["id"], handle["url"], str(handle["version"]), title)
        except ToolError as exc:
            raise CrStageError("kb-cr publish failed after the CR page was created (%s). The page handle is stored; "
                               "re-run to retry the record step" % exc, RC_FAILED)
        note.append("kb-cr publish")
        return "done", "; ".join(note)

    def _template_source(self, kind: str) -> str:
        """Where the resolved ``template.md`` came from, as a path (XACA-1727-015). Reads the resolver's own
        ``profileResolvedFrom`` provenance; the tier dirs mirror release_profile_resolver.resolve_profile."""
        tier = (self._profile(kind).get("profileResolvedFrom") or {}).get("template.md")
        cfg = os.path.join(self.kdir, "config", "profiles")
        if tier == "team":
            return "team override %s" % os.path.join(cfg, kind, "template.md")
        if tier == "group":
            return "group override %s" % os.path.join(cfg, "_group", kind, "template.md")
        try:
            import release_profile_resolver as _rpr  # noqa: PLC0415
            return "built-in default %s" % (_rpr._DEFAULTS_ROOT / kind / "template.md")
        except Exception:  # noqa: BLE001 -- injected resolver / bare python: still name the default tier
            return "built-in default scripts/release_profile_defaults/%s/template.md" % kind

    def _cr_record_preflight(self) -> List[str]:
        """XACA-1727-015: problems that would make the cr-record fail-closed block this CR, each naming its cause
        and fix. Empty when the resolved cr profile does not declare crRecord (Android-style override), when the CR
        is already published, or when nothing is wrong. Read-only: no tool call, no board write."""
        try:
            if not self._profile_declares_cr_record():
                return []
            board, rel, _ = self._load()
            cr = self._open_cr(board, rel)
            if cr and (cr.get("crState") in _AT_LEAST_PUBLISHED or get_wiki_handle(cr, "cr") is not None):
                return []  # the publish step skips/resumes; config gaps no longer matter
            prof = self._profile("cr")
        except CrStageError:
            return []  # the step that needs it reports the real error
        problems: List[str] = []
        entry = next((e for e in prof["profile"]["linkPolicy"]["standardLinks"]
                      if isinstance(e, dict) and e.get("id") == "crRecord"), {})
        if entry.get("required") is not False and not re.search(r"\{\{\s*links\.crRecord\s*\}\}", prof["template"] or ""):
            problems.append(
                "the cr profile requires the Release & CR Status link (linkPolicy.standardLinks has crRecord) but the "
                "resolved template (%s) does not contain {{links.crRecord}}, so every CR would fail validation. "
                "Fix: add a line with {{links.crRecord}} to that template (the default puts it right after "
                "{{links.testingLog}}), or override linkPolicy.standardLinks in your cr profile.json without crRecord."
                % self._template_source("cr"))
        if get_wiki_handle(rel, "cr-record") is None:  # a stored handle means no page needs creating
            wiki = os.path.join(self.kdir, "config", "wiki.json")
            fix = "Fix: add a 'cr-record' entry to docTypes in that file (next to 'cr')."
            why = ""
            try:
                with open(wiki, "r", encoding="utf-8") as fh:
                    cfg = json.load(fh)
            except FileNotFoundError:
                cfg = None  # genuinely absent: kb-wiki / the publisher name the missing file themselves
            except (OSError, ValueError) as exc:  # unreadable, a directory, or not JSON: fail closed, like kb-wiki
                cfg = None
                why = ("the wiki config %s exists but cannot be read (%s), so the Release & CR Status page cannot be "
                       "created and the CR cannot be published. Fix: make it a readable JSON file."
                       % (wiki, type(exc).__name__))
            else:
                dts = cfg.get("docTypes") if isinstance(cfg, dict) else None
                if not isinstance(cfg, dict):
                    why = ("the wiki config %s must be a JSON object, so the Release & CR Status page cannot be "
                           "created. Fix: make it an object with a docTypes object." % wiki)
                elif not isinstance(dts, dict):
                    why = ("%s: docTypes must be an object, so the Release & CR Status page cannot be created and the "
                           "CR cannot be published. %s" % (wiki, fix))
                elif dts.get("cr-record") is None:  # kb-wiki's own test: a missing OR null entry is unmapped
                    why = ("the cr profile requires the Release & CR Status page, but the wiki config %s has no "
                           "'cr-record' doc type (missing or null), so the page cannot be created and the CR cannot be "
                           "published. %s" % (wiki, fix))
                elif not isinstance(dts["cr-record"], dict):
                    why = ("the wiki config %s has a 'cr-record' doc type that is not an object, so the page cannot be "
                           "created. %s" % (wiki, fix))
            if why:
                problems.append(why)
        return problems

    def _profile_declares_cr_record(self) -> bool:
        """XACA-1727-013: does the resolved CR profile (the one render/validate uses) list a crRecord standard link?"""
        pol = self._profile("cr")["profile"].get("linkPolicy")
        std = pol.get("standardLinks") if isinstance(pol, dict) else None
        return isinstance(std, list) and any(isinstance(e, dict) and e.get("id") == "crRecord" for e in std)

    def _ensure_cr_record(self) -> Tuple[Dict[str, Any], str]:
        """XACA-1727: the release's cr-record handle, resolving the stored one (idempotent: an existing page is
        reused, never duplicated) or else creating it through ``tools.cr_record_ensure`` (the cr-record
        publisher, which adopts a labelled page whose handle was lost before it ever creates). Returns
        (handle, "present"|"created"). Raises CrStageError (fail closed) when no handle is stored afterwards."""
        _board, rel, _cr = self._load()
        have = get_wiki_handle(rel, "cr-record")
        if have is not None:
            return have, "present"
        why = ""
        try:
            verdict = self.tools.cr_record_ensure(self.board_file, self.rel_id)
        except ToolError as exc:
            verdict, why = {}, str(exc)
        if not why and verdict.get("rc") != 0:
            why = "publisher %s (exit %s): %s" % (verdict.get("status", "?"), verdict.get("rc"),
                                                 verdict.get("reason", "no detail"))
            if verdict.get("handleUnstored"):
                why += " [the page WAS published but its handle is not on the board; store it before re-running]"
        _board, rel, _cr = self._load()
        have = get_wiki_handle(rel, "cr-record")
        if have is None:
            raise CrStageError(
                "the Release & CR Status page (cr-record) for %s does not exist and could not be created (%s). The CR "
                "page was NOT published: it must link that page. Fix the cause, then re-run `kb-release cr-stage %s` "
                "(or create the page first: kb-cr publish-record %s)"
                % (self.rel_id, why or "the publisher stored no handle", self.rel_id, self.rel_id), RC_FAILED)
        return have, "created"

    def _render_title(self, board, rel, cr) -> str:
        """The page title for kb-cr's cr_published_title stamp: the template's own heading, rendered."""
        content = self._content(cr, self._profile("cr")["template"])
        url_tl = (get_wiki_handle(rel, "testing-log") or {}).get("url")
        facts = self._facts(board, rel, cr, content=content, testing_url=url_tl)
        return trender.render(self._profile("cr")["template"], facts)

    # -- step 7 -----------------------------------------------------------------------------------
    @staticmethod
    def _has_receipt(cr: Dict[str, Any]) -> bool:
        return any(isinstance(n, dict) and n.get("alias") == NOTICE_ALIAS and n.get("template") == NOTICE_TEMPLATE
                   and n.get("ok") is True for n in (cr.get("notices") or []))

    def _preview_expected(self, board: Dict[str, Any]) -> str:
        """The expected approval time the notice shows. `kb-cr submit` stamps the authoritative value AFTER the
        notice (spec 8.3 order), so this is the same provider rule run for `now`; '' for a manual team."""
        try:
            provider, prof = ap.board_profile(board)
            if provider.name == "manual":
                return ""
            return provider.compute_expected({"timestamps": {"cr_submitted_at": _iso(self.now())}}, prof) or ""
        except ap.ProviderError as exc:
            raise CrStageError("the team's approval profile is unusable (%s); fix it before notifying the approver" % exc, RC_REFUSED)

    def _step_notify(self, only: bool = False) -> Tuple[str, str]:
        board, rel, cr = self._load()
        if cr.get("crState") in _AT_LEAST_SUBMITTED:
            return "skipped", "CR already submitted"
        if cr.get("crState") not in ("cr-published",):
            raise CrStageError("CR %s is %s; it must be cr-published before the approver is notified" % (cr["id"], cr.get("crState")), RC_REFUSED)
        if self._has_receipt(cr):
            return "skipped", "a successful %s notice receipt is already on the CR" % NOTICE_ALIAS
        if cr.get("noticeOverride"):
            return "skipped", "lead override on record: %s" % cr["noticeOverride"].get("reason", "")
        if self.skip_notify:
            # The override is the LEAD's: --by must be in releaseConfig.leads (the same check the LCARS
            # lead endpoints use, release_gate.actor_is_lead). No leads configured = refused (fail closed).
            ok_lead, why = release_gate.actor_is_lead(self.skip_by, board.get("releaseConfig"))
            if not ok_lead:
                raise CrStageError("--skip-notify refused: %s. Add the lead to releaseConfig.leads on the board "
                                   "(the same list the release lead commands use), or let the notice send "
                                   "normally. Nothing was written." % why, RC_REFUSED)
            ov = {"reason": self.skip_notify.strip(), "by": self.skip_by.strip(), "ts": _iso(self.now())}
            update_records(self.board_file, [("crs", cr["id"], lambda r, o=ov: r.__setitem__("noticeOverride", o))])
            return "done", "notice skipped by lead override (%s: %s)" % (ov["by"], ov["reason"])
        expected = self._preview_expected(board)
        facts = self._facts(board, rel, cr, content=cr.get("draftContent"), expected_at=expected or None,
                            testing_url=(get_wiki_handle(rel, "testing-log") or {}).get("url"))
        data = {"cr": {k: facts["cr"][k] for k in ("id", "title", "scheduledWindow", "approvalExpectedAt")},
                "links": facts["links"],
                "release": {k: facts["release"][k] for k in ("id", "version", "platform")}}
        try:
            self.tools.notify_send(NOTICE_ALIAS, NOTICE_TEMPLATE, cr["id"], data)
        except ToolError as exc:
            if exc.rc == 3:
                raise CrStageError("the %s notice may have been SENT but its receipt could not be written (%s). Check "
                                   "the approver's channel; if it arrived, re-run with --skip-notify \"<reason>\" "
                                   "--by <lead>. Nothing was submitted." % (NOTICE_ALIAS, exc), RC_FAILED)
            raise CrStageError("the %s notice was not delivered (%s). Nothing was submitted; the CR stays cr-published. "
                               "Fix notify.json / the secret and re-run." % (NOTICE_ALIAS, exc), RC_FAILED)
        return "done", "%s notified (%s)" % (NOTICE_ALIAS, NOTICE_TEMPLATE)

    # -- step 8 -----------------------------------------------------------------------------------
    def _step_submit(self, only: bool = False) -> Tuple[str, str]:
        board, rel, cr = self._load()
        if cr.get("crState") in _AT_LEAST_SUBMITTED:
            return "skipped", "CR already %s" % cr["crState"]
        if cr.get("crState") != "cr-published":
            raise CrStageError("CR %s is %s; it must be cr-published to submit" % (cr["id"], cr.get("crState")), RC_REFUSED)
        if not (self._has_receipt(cr) or cr.get("noticeOverride")):
            raise CrStageError("no %s notice receipt (or lead override) on %s; run the notify step first" % (NOTICE_ALIAS, cr["id"]), RC_REFUSED)
        try:
            self.tools.cr_submit(cr["id"])
        except ToolError as exc:
            raise CrStageError("kb-cr submit failed (%s); the CR stays cr-published" % exc, RC_FAILED)
        return "done", "submitted"


# ---------------------------------------------------------------------------------------- CLI

def publish_testing_log(board_file: str, rel_id: str, team: str, kanban_dir: str, tools: Any, *, update: bool = False,
                        mirror_cr_ids: Optional[List[str]] = None,
                        resolve: Optional[Callable[..., Dict[str, Any]]] = None,
                        now: Optional[Callable[[], datetime]] = None) -> Dict[str, Any]:
    """Publish the release's Testing Log with NO CR required (XACA-1662-002). Returns
    ``{"action": "created"|"updated"|"skipped", "handle": {pageId,url,version}}``. ``update=False`` skips when a
    handle is already stored; ``update=True`` re-publishes in place. Raises CrStageError / ToolError."""
    st = CrStage(rel_id, tools, board_file, kanban_dir, team, resolve=resolve, now=now, say=lambda _m: None)
    return st._publish_testing_log(None, update=update, mirror_cr_ids=mirror_cr_ids)


def _locate_board(kanban_dir: str, team: str, release_id: str, explicit: Optional[str]) -> str:
    if explicit:
        return explicit
    cand = os.path.join(kanban_dir, "%s-board.json" % team)
    if os.path.isfile(cand):
        return cand
    import glob  # noqa: PLC0415
    for path in sorted(glob.glob(os.path.join(kanban_dir, "*-board.json"))):
        try:
            if _find(read_board(path), "releases", release_id):
                return path
        except (OSError, ValueError, CrStageError):
            continue
    raise CrStageError("no board under %s holds release %s" % (kanban_dir, release_id), RC_USAGE)


def build_parser() -> argparse.ArgumentParser:
    ap_ = argparse.ArgumentParser(prog="kb-release cr-stage",
                                  description="Resumable CR-stage flow (spec 8.3): reuse/create the CR, draft, lead "
                                              "approval checkpoint, publish Testing Log + CR, notify, submit.")
    ap_.add_argument("release")
    ap_.add_argument("--team", required=True)
    ap_.add_argument("--kanban-dir", required=True)
    ap_.add_argument("--board-file", default=None)
    ap_.add_argument("--repo-dir", default=os.getcwd(), help="git repo holding the release branch (default: cwd)")
    ap_.add_argument("--helpers", default=os.environ.get("KB_HELPERS_PATH", ""), help="path to kanban-helpers.sh")
    ap_.add_argument("--content-file", default=None, help="JSON object of the drafted prose slots (content.*)")
    ap_.add_argument("--step", choices=STEPS, default=None, help="run only through this step (earlier steps still run if not done)")
    ap_.add_argument("--status", action="store_true", help="show which steps are done; change nothing")
    ap_.add_argument("--skip-notify", default=None, metavar="REASON", help="lead override of the approver notice (needs --by)")
    ap_.add_argument("--by", default=None, help="the lead taking responsibility for --skip-notify")
    ap_.add_argument("--json", action="store_true", help="print the result as one JSON line (the last stdout line)")
    return ap_


def main(argv: Optional[List[str]] = None, *, tools: Any = None, resolve: Optional[Callable[..., Any]] = None,
         now: Optional[Callable[[], datetime]] = None) -> int:
    a = build_parser().parse_args(argv)
    try:
        content = None
        if a.content_file:
            with open(a.content_file, "r", encoding="utf-8") as fh:
                content = json.load(fh)
        board_file = _locate_board(a.kanban_dir, a.team, a.release, a.board_file)
        tools = tools or ShellTools(a.team, a.kanban_dir, a.repo_dir, a.helpers)
        say = (lambda s: print(s, file=sys.stderr)) if a.json else print
        stage = CrStage(a.release, tools, board_file, a.kanban_dir, a.team, content=content, only_step=a.step,
                        skip_notify=a.skip_notify, skip_notify_by=a.by, now=now, say=say, resolve=resolve)
        if a.status:
            rows = stage.status()
            if a.json:
                print(json.dumps({"release": a.release, "cr": stage.cr_id, "steps": rows}))
            else:
                for r in rows:
                    print("%-12s %s" % (r["step"], "done" if r["done"] else "pending"))
            return RC_OK
        result = stage.run()
    except (OSError, ValueError) as exc:
        print("kb-release cr-stage: %s" % exc, file=sys.stderr)
        return RC_USAGE
    except CrStageError as exc:
        print("kb-release cr-stage: %s" % exc, file=sys.stderr)
        return exc.rc
    if a.json:
        print(json.dumps(result))
    if not result["ok"]:
        print("kb-release cr-stage: step '%s' stopped:\n%s" % (result["stopped"], result["message"]), file=sys.stderr)
    return result.get("rc", RC_FAILED)


if __name__ == "__main__":
    sys.exit(main())
