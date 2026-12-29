#!/usr/bin/env python3
"""
XACA-2119-002: GET /api/kanban/plan-index replaces one plan-exists request per
card with one request per render.

Contract pinned here:
  - for every id the UI can ask about, the index says exactly what
    GET /api/kanban/<id>/plan-exists says (absent id == all three false)
  - a directory is listed once, then served from cache until a document is
    added, removed or renamed by ANY process
  - concurrent requests share a listing
  - crExists follows the board, and only the asked-for teams' boards are read

All boards and documents are synthetic files under a tmp dir.

Run with:
    python3 -m pytest lcars-ui/tests/test_xaca2119_plan_index.py -q
"""

import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).parent))

# Reuses the XACA-0161 suite's server import bootstrap and module stubs.
import test_xaca0161_bind_control as _bind_suite  # noqa: E402

server = _bind_suite.server
LCARSHandler = server.LCARSHandler

FLAGS = ("exists", "retroExists", "crExists")
NONE = dict.fromkeys(FLAGS, False)
NEVER_TRUST = 3600 * 10**9  # racy window wider than any test run

# Two teams with their own directory, one freelance-style team, one registered
# prefix whose team has no directory (falls back to the current team's).
PREFIXES = {"XZZT": "zztest", "XYYT": "yytest", "XFQQ": "freelance-acme-app", "XGON": "gone"}


def make_handler(path="/"):
    with patch.object(LCARSHandler, "__init__", lambda self, *a, **kw: None):
        h = LCARSHandler.__new__(LCARSHandler)
    h.path, h.command, h.headers = path, "GET", {}
    h.wfile = io.BytesIO()
    h.server = MagicMock()
    h.client_address = ("127.0.0.1", 9999)
    h.code, h.sent_headers = None, {}
    h.send_response = lambda code, message=None: setattr(h, "code", code)
    h.send_header = lambda k, v: h.sent_headers.__setitem__(k, v)
    h.end_headers = lambda: None
    h.log_message = MagicMock()
    return h


def get(path):
    """Route a GET through do_GET; return (status, parsed JSON)."""
    h = make_handler(path)
    h.do_GET()
    return h.code, json.loads(h.wfile.getvalue())


def index_url(ids):
    return "/api/kanban/plan-index?prefixes=" + ",".join(
        sorted({i.split("-")[0] for i in ids if "-" in i}))


def item(item_id, **extra):
    return dict({"id": item_id, "title": item_id, "status": "todo"}, **extra)


class PlanIndexFixture(unittest.TestCase):
    """zztest is the running team (LCARS_TEAM). Subclasses add files as needed."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dirs = {t: self.root / t for t in ("zztest", "yytest", "freelance-acme-app")}
        for d in self.dirs.values():
            d.mkdir()
        for p in (patch.object(server, "TEAM_KANBAN_DIRS", dict(self.dirs)),
                  patch.object(server, "_ITEM_PREFIX_TO_TEAM", dict(PREFIXES)),
                  patch.object(LCARSHandler, "ITEM_PREFIX_TO_TEAM", dict(PREFIXES)),
                  patch.object(server, "LCARS_TEAM", "zztest")):
            p.start()
            self.addCleanup(p.stop)
        self.clear()
        self.addCleanup(self.clear)

    @staticmethod
    def clear():
        server._plan_index_cache_clear()
        server._board_cache_clear()

    def docs(self, team, *names):
        for n in names:
            (self.dirs[team] / n).write_text("x")

    def board(self, team, backlog, cr_enabled=True):
        """Atomic tmp + rename, like the real board writers."""
        f = self.dirs[team] / f"{team}-board.json"
        t = f.with_suffix(".json.tmp")
        t.write_text(json.dumps({"teamConfig": {"crSupport": {"enabled": cr_enabled}},
                                 "backlog": backlog}))
        os.rename(t, f)

    def window(self, ns):
        """Set the racy window: 0 trusts every entry at once, NEVER_TRUST none."""
        p = patch.object(server, "_PLAN_INDEX_RACY_NS", ns)
        p.start()
        self.addCleanup(p.stop)

    def index(self, *ids):
        """{id: flags} for ids, as the UI reads the response."""
        code, body = get(index_url(ids))
        self.assertEqual(code, 200, body)
        return {i: {**NONE, **body["items"].get(i, {})} for i in ids}

    def scans(self):
        return server._PLAN_INDEX_STATS["scans"]


class TestParityWithPlanExists(PlanIndexFixture):
    IDS = [
        "XZZT-0001", "XZZT-0002", "XZZT-0003", "XZZT-0004", "XZZT-0005", "XZZT-0006",
        "XZZT-0007", "XZZT-0008", "XZZT-0009", "XZZT-0010", "XZZT-21", "XZZT-2119",
        "XZZT-2119-001", "XZZT-0404", "xzzt-0001", "xzzt-0077",
        "XYYT-0001", "XYYT-0002", "XYYT-0003", "XFQQ-0001", "XGON-0001", "ZZZZ-0001",
        "EPIC-0001", "EPIC-0002", "EZZT-0001",
        "REL-2026-Q1-001", "REL-2026-Q1-002", "REL-2026-Q1-01", "REL-2026-Q1",
        "NODASH", "A-1",
    ]

    def setUp(self):
        super().setUp()
        self.docs(
            "zztest",
            "XZZT-0001_plan.md",
            "XZZT-0002-dash-plan.md",
            "XZZT-0003_RETROSPECTIVE.md",                               # retro only
            "XZZT-0004_plan.md", "XZZT-0004_plan_RETROSPECTIVE.md",     # both
            "XZZT-0005-plan.md", "XZZT-0005-plan-Retrospective.md",     # retro, mixed case
            "XZZT-0006.md",                                             # no separator
            "XZZT-0007_plan.txt", "XZZT-0007_notes.MD",                 # wrong extension
            "XZZT-0008_.md",                                            # empty tail
            "XZZT-0009_RETROSPECTIVE_notes.md",                         # not a retro
            "XZZT-2119_plan.md",                                        # is not XZZT-21
            "XZZT-2119-001_sub.md",
            "xzzt-0077_lower.md",
            "XYYT-0002_stray.md",                                       # wrong team's directory
            "XGON-0001_plan.md", "ZZZZ-0001_plan.md",                   # current-team fallback
            "EPIC-0001_overview.md", "EPIC-0001_overview_RETROSPECTIVE.md",
            "EZZT-0001_epic.md",
            "REL-2026-Q1-001_notes.md",
            "NODASH_plan.md", "A-1_plan.md", "README.md", "_.md", "-x.md",
        )
        (self.dirs["zztest"] / "XZZT-0010_folder.md").mkdir()   # glob matches names, not types
        self.docs("yytest", "XYYT-0001_plan.md", "XYYT-0003-RETROSPECTIVE.md",
                  "XZZT-0404_stray.md", "EPIC-0002_stray.md")
        self.docs("freelance-acme-app", "XFQQ-0001-plan.md")
        self.board("zztest", [
            item("XZZT-0001", cr_id="CR-1"),                            # legacy field
            item("XZZT-0002", crAssignment={"crId": "CR-2"}),
            item("XZZT-0003", crAssignment={"crId": "  "}, cr_id=None),
            item("XZZT-0004", crAssignment=None),
            item("XZZT-0005", cr_id=" ", crAssignment={"crId": "CR-3"}),  # blank legacy field
            {"title": "no id", "cr_id": "CR-0"},
            item("XZZT-0404", cr_id="CR-4"),                            # CR, no document
            item("XZZT-2119"), item("XZZT-2119", cr_id="CR-5"),         # first match wins
            item("EPIC-0001", cr_id="CR-6"),                            # EPIC- reads the current board
            item("EZZT-0001", cr_id="CR-7"),                            # EZZT- belongs to no team
            item("REL-2026-Q1-001", cr_id="CR-8"),
            item("XYYT-0001", cr_id="CR-9"),                            # another team's id
        ])
        self.board("yytest", [item("XYYT-0001"), item("XYYT-0002", cr_id="CR-1")])
        self.board("freelance-acme-app", [item("XFQQ-0001", cr_id="CR-1")], cr_enabled=False)

    def old(self, item_id):
        code, body = get(f"/api/kanban/{item_id}/plan-exists")
        self.assertEqual(code, 200)
        return {k: body[k] for k in FLAGS}

    def test_same_answer_for_every_id(self):
        expected = {i: self.old(i) for i in self.IDS}
        # The fixture must exercise every flag both ways, or parity proves little.
        for flag in FLAGS:
            self.assertEqual({v[flag] for v in expected.values()}, {True, False}, flag)
        got = self.index(*self.IDS)
        for i in self.IDS:
            with self.subTest(i):
                self.assertEqual(got[i], expected[i])

    def test_short_id_does_not_match_longer_one(self):
        got = self.index("XZZT-21", "XZZT-2119")
        self.assertFalse(got["XZZT-21"]["exists"])
        self.assertTrue(got["XZZT-2119"]["exists"])

    def test_response_lists_only_asked_prefixes_and_true_flags(self):
        _, body = get("/api/kanban/plan-index?prefixes=XYYT")
        self.assertEqual(body, {"items": {
            "XYYT-0001": {"exists": True},
            "XYYT-0002": {"crExists": True},
            "XYYT-0003": {"retroExists": True}}})

    def test_prefix_is_case_insensitive_and_repeats_are_harmless(self):
        _, a = get("/api/kanban/plan-index?prefixes=XZZT")
        _, b = get("/api/kanban/plan-index?prefixes=xzzt,XZZT,,%20XZZT")
        self.assertEqual(a, b)
        self.assertIn("XZZT-0001", a["items"])
        # lower case ALONE: in the mixed request above the upper-case spelling hides it
        _, c = get("/api/kanban/plan-index?prefixes=xzzt")
        self.assertEqual(c, a)


class TestScanCache(PlanIndexFixture):
    def setUp(self):
        super().setUp()
        self.docs("zztest", "XZZT-0001_plan.md")
        self.window(0)

    def next_tick(self):
        """Wait until a change would get a new timestamp. Linux stamps files from a clock that moves only every few
        ms, and window(0) switches off the guard that covers it."""
        newest = max(max(server._plan_dir_sig(d)[:2]) for d in self.dirs.values() if d.is_dir())
        probe, deadline = self.root / "tick", time.monotonic() + 10
        while True:
            probe.write_text("x")
            if server._plan_dir_sig(probe)[1] > newest:
                return
            self.assertLess(time.monotonic(), deadline, "the file system clock does not move")
            time.sleep(0.001)

    def ask(self, *ids):
        return {i: v["exists"] for i, v in self.index(*(ids or ("XZZT-0001",))).items()}

    def test_unchanged_directory_is_listed_once(self):
        for _ in range(5):
            self.assertTrue(self.ask()["XZZT-0001"])
        self.assertEqual(self.scans(), 1)

    def test_prefixes_sharing_a_directory_share_one_listing(self):
        self.ask("XZZT-0001", "EPIC-0001", "REL-2026-Q1-001", "ZZZZ-0001")
        self.assertEqual(self.scans(), 1)

    def add(self, d):
        self.docs("zztest", "XZZT-0002_plan.md")

    def remove(self, d):
        (d / "XZZT-0001_plan.md").unlink()

    def rename(self, d):
        os.rename(d / "XZZT-0001_plan.md", d / "XZZT-0002_plan.md")

    def add_and_put_mtime_back(self, d):
        """rsync -a and cp -p restore an old directory mtime after writing."""
        st = os.stat(d)
        self.add(d)
        os.utime(d, ns=(st.st_atime_ns, st.st_mtime_ns))
        self.assertEqual(os.stat(d).st_mtime_ns, st.st_mtime_ns)

    def test_every_change_is_seen_by_the_next_request(self):
        """Every kind of change, on both sides of the clock: a new timestamp must be enough by itself (guard off), and
        the guard must be enough when all timestamps are the same. A change DURING a listing is seen only if the
        signature is the one from before it; otherwise the stale listing looks current for ever."""
        before = {"XZZT-0001": True, "XZZT-0002": False}
        added = {"XZZT-0001": True, "XZZT-0002": True}
        d, real_scan, real_sig = self.dirs["zztest"], server._scan_plan_dir, server._plan_dir_sig
        for name, change, during, after in (
                ("added", self.add, False, added),
                ("removed", self.remove, False, {"XZZT-0001": False, "XZZT-0002": False}),
                ("renamed", self.rename, False, {"XZZT-0001": False, "XZZT-0002": True}),
                ("mtime put back", self.add_and_put_mtime_back, False, added),
                ("during a listing", self.add, True, added)):
            for same_tick in (False, True):
                with self.subTest(name, same_tick=same_tick):
                    for f in d.iterdir():
                        f.unlink()
                    self.docs("zztest", "XZZT-0001_plan.md")
                    self.clear()
                    tick = time.time_ns()

                    def step():
                        if not same_tick:
                            self.next_tick()
                        change(d)

                    def scan(path):
                        names = real_scan(path)
                        if during and not (d / "XZZT-0002_plan.md").exists():
                            step()
                        return names

                    def sig(path):      # all times floored to one tick
                        return (tick, tick) + real_sig(path)[2:]

                    with patch.object(server, "_PLAN_INDEX_RACY_NS", NEVER_TRUST if same_tick else 0), \
                            patch.object(server, "_plan_dir_sig", sig if same_tick else real_sig), \
                            patch.object(server, "_scan_plan_dir", scan):
                        self.assertEqual(self.ask(*before), before)
                        if not during:
                            step()
                        self.assertEqual(self.ask(*before), after)
                        self.assertEqual(self.scans(), 2)

    def test_directory_removed_then_recreated(self):
        d = self.dirs["zztest"]
        self.ask()
        (d / "XZZT-0001_plan.md").unlink()
        d.rmdir()
        self.assertFalse(self.ask()["XZZT-0001"])
        d.mkdir()
        self.docs("zztest", "XZZT-0001_plan.md")
        self.assertTrue(self.ask()["XZZT-0001"])


class TestCoarseTimestamps(PlanIndexFixture):
    """Two changes in one clock tick leave the same directory signature."""

    def setUp(self):
        super().setUp()
        self.docs("zztest", "XZZT-0001_plan.md")
        frozen = server._plan_dir_sig(self.dirs["zztest"])
        p = patch.object(server, "_plan_dir_sig", lambda path: frozen)
        p.start()
        self.addCleanup(p.stop)

    def test_same_tick_change_is_seen_inside_the_window(self):
        self.window(NEVER_TRUST)
        self.index("XZZT-0001")
        self.docs("zztest", "XZZT-0002_plan.md")
        self.assertTrue(self.index("XZZT-0002")["XZZT-0002"]["exists"])

    def test_control_without_the_window_the_change_would_be_missed(self):
        self.window(0)
        self.index("XZZT-0001")
        self.docs("zztest", "XZZT-0002_plan.md")
        self.assertFalse(self.index("XZZT-0002")["XZZT-0002"]["exists"])


class TestConcurrentRequests(PlanIndexFixture):
    N = 8

    def test_waiting_requests_share_one_new_listing(self):
        """The first listing is held open while a document lands and N more
        requests arrive. They must not reuse it (it predates the document), and
        must share ONE new listing between them."""
        self.window(NEVER_TRUST)        # so sharing cannot come from the signature
        self.docs("zztest", "XZZT-0001_plan.md")
        real_scan, real_lock = server._scan_plan_dir, server._plan_index_lock
        entered, go, arrived = threading.Event(), threading.Event(), threading.Semaphore(0)
        results = []

        def held_scan(path):
            names = real_scan(path)
            entered.set()
            go.wait(10)
            return names

        def counted_lock(key):          # looked up just before a request waits
            arrived.release()
            return real_lock(key)

        def ask(kind):
            results.append((kind, self.index("XZZT-0002")["XZZT-0002"]["exists"]))

        with patch.object(server, "_scan_plan_dir", held_scan), \
                patch.object(server, "_plan_index_lock", counted_lock):
            threads = [threading.Thread(target=ask, args=("first",))]
            threads[0].start()
            self.assertTrue(entered.wait(10))
            self.docs("zztest", "XZZT-0002_plan.md")
            threads += [threading.Thread(target=ask, args=("later",)) for _ in range(self.N)]
            for t in threads[1:]:
                t.start()
            for _ in threads:
                self.assertTrue(arrived.acquire(timeout=10))
            go.set()
            for t in threads:
                t.join(10)
        self.assertEqual(sorted(results), [("first", False)] + [("later", True)] * self.N)
        self.assertEqual(self.scans(), 2)


class TestCrExists(PlanIndexFixture):
    def cr(self, item_id="XZZT-0001"):
        return self.index(item_id)[item_id]["crExists"]

    def test_follows_board_changes(self):
        self.board("zztest", [item("XZZT-0001")])
        self.assertFalse(self.cr())
        self.board("zztest", [item("XZZT-0001", crAssignment={"crId": "CR-1"})])
        self.assertTrue(self.cr())
        self.board("zztest", [item("XZZT-0001", crAssignment={"crId": "CR-1"})], cr_enabled=False)
        self.assertFalse(self.cr())

    def test_malformed_items_do_not_cost_the_others_their_flag(self):
        self.board("zztest", ["not an item", item("XZZT-0002", crAssignment="CR-9"), item("XZZT-0003", cr_id=7),
                              item("XZZT-0001", crAssignment={"crId": "CR-1"})])
        got = self.index("XZZT-0001", "XZZT-0002", "XZZT-0003")
        self.assertEqual({i: v["crExists"] for i, v in got.items()},
                         {"XZZT-0001": True, "XZZT-0002": False, "XZZT-0003": False})

    def test_reads_each_asked_teams_board_once_and_no_other(self):
        for t in self.dirs:
            self.board(t, [])
        real, seen = server._cached_board, []

        def spy(path):
            seen.append(Path(path).name)
            return real(path)

        with patch.object(server, "_cached_board", spy):
            self.index("XZZT-0001", "EPIC-0001", "REL-2026-Q1-001", "ZZZZ-0001")
        self.assertEqual(seen, ["zztest-board.json"])

    def test_unreadable_board_keeps_document_flags(self):
        self.docs("zztest", "XZZT-0001_plan.md")
        (self.dirs["zztest"] / "zztest-board.json").write_text("{not json")
        got = self.index("XZZT-0001")["XZZT-0001"]
        self.assertEqual(got, {"exists": True, "retroExists": False, "crExists": False})


class TestErrorsAndRouting(PlanIndexFixture):
    def test_missing_prefixes_is_400(self):
        for url in ("/api/kanban/plan-index", "/api/kanban/plan-index?prefixes=",
                    "/api/kanban/plan-index?prefixes=,"):
            with self.subTest(url):
                code, body = get(url)
                self.assertEqual(code, 400)
                self.assertIn("error", body)
        self.assertEqual(self.scans(), 0)

    def test_unexpected_failure_is_500_with_empty_items(self):
        with patch.object(server, "_plan_doc_index", side_effect=RuntimeError("boom")):
            code, body = get("/api/kanban/plan-index?prefixes=XZZT")
        self.assertEqual((code, body), (500, {"items": {}, "error": "boom"}))

    def test_failed_listing_is_empty_and_not_cached(self):
        self.window(0)
        self.docs("zztest", "XZZT-0001_plan.md")
        with patch.object(server, "_scan_plan_dir", side_effect=PermissionError("denied")):
            self.assertFalse(self.index("XZZT-0001")["XZZT-0001"]["exists"])
        self.assertTrue(self.index("XZZT-0001")["XZZT-0001"]["exists"])

    def test_sends_cors_headers(self):
        h = make_handler("/api/kanban/plan-index?prefixes=XZZT")
        h.do_GET()
        self.assertEqual(h.sent_headers.get("Vary"), "Origin")
        self.assertEqual(h.sent_headers.get("Content-Type"), "application/json")


if __name__ == "__main__":
    unittest.main()
