#!/usr/bin/env python3
"""
XACA-2119-004: a tailnet address that is not assigned to this host must not
take the whole LCARS server down in mode=auto.

`tailscale ip -4` keeps answering (rc 0) with this node's address after the
user stops Tailscale, when no interface holds it. The bind then fails with
EADDRNOTAVAIL and the server used to exit, so lcars-health could never bring a
dead server back while Tailscale was off.

Contract pinned here:
  - auto + EADDRNOTAVAIL on the tailnet address -> loopback, loud NOTICE,
    status degraded, and the SAME address is bound later if it appears
  - mode=tailscale, EADDRINUSE, or a loopback failure stay fatal
  - nothing outside the resolved host list is ever bound

Run with:
    python3 -m pytest lcars-ui/tests/test_xaca2119_bind_degrade.py -q
"""

import errno
import io
import os
import sys
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))

# Reuses the XACA-0161 suite's server import bootstrap and module stubs.
import test_xaca0161_bind_control as _bind_suite  # noqa: E402

server = _bind_suite.server
FAKE_TS_IP = _bind_suite.FAKE_TS_IP
LOOPBACK = "127.0.0.1"
PORT = 8903


class _Harness:
    """Fake LCARSServer: `errors` maps host -> errno, and may change mid-test."""

    def __init__(self, errors):
        self.errors = dict(errors)
        self.attempts = []
        self.created = {}
        self.release = threading.Event()
        harness = self

        class _FakeServer:
            def __init__(self, address, handler_cls):
                harness.attempts.append(address)
                code = harness.errors.get(address[0])
                if code is not None:
                    raise OSError(code, os.strerror(code))
                self.server_address = address
                self.serving = threading.Event()
                self.closed = False
                harness.created[address[0]] = self

            def serve_forever(self):
                self.serving.set()
                harness.release.wait(10)

            def shutdown(self):
                pass

            def server_close(self):
                self.closed = True

        self.cls = _FakeServer


class BindDegradeTest(unittest.TestCase):

    def setUp(self):
        for name in ("start_reconcile_refresher", "stop_reconcile_refresher"):
            p = patch.object(server, name)
            p.start()
            self.addCleanup(p.stop)
        p = patch.dict(server._LCARS_BIND_STATUS)
        p.start()
        self.addCleanup(p.stop)
        # create=True so this suite fails on behaviour, not on the missing
        # constant, when it is run against the pre-fix server.
        p = patch.object(server, "_LCARS_TAILNET_REBIND_INTERVAL_SEC", 0.02, create=True)
        p.start()
        self.addCleanup(p.stop)

    def _start(self, errors, mode="auto", source="detected"):
        hosts = [LOOPBACK, FAKE_TS_IP]
        server._lcars_record_bind_status(
            mode, hosts, tailscale_ip=FAKE_TS_IP, source=source
        )
        h = _Harness(errors)
        h.err = io.StringIO()
        h.exit_code = None

        def run():
            try:
                server._lcars_serve_forever_on(hosts, PORT)
            except SystemExit as exc:
                h.exit_code = exc.code

        for p in (patch.object(server, "LCARSServer", h.cls), patch.object(sys, "stderr", h.err)):
            p.start()
            self.addCleanup(p.stop)
        h.thread = threading.Thread(target=run, daemon=True)
        h.thread.start()
        self.addCleanup(h.thread.join, 5)
        self.addCleanup(h.release.set)
        return h

    def _wait(self, predicate, what):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(0.01)
        self.fail(f"timed out waiting for: {what}")

    def _assert_fatal(self, h):
        h.thread.join(5)
        self.assertFalse(h.thread.is_alive(), "server kept running")
        self.assertEqual(h.exit_code, 1)
        self.assertIn("FATAL", h.err.getvalue())

    def _loopback_serving(self, h):
        srv = h.created.get(LOOPBACK)
        return srv is not None and srv.serving.is_set()

    def test_auto_unassigned_address_serves_loopback_and_says_so(self):
        h = self._start({FAKE_TS_IP: errno.EADDRNOTAVAIL})
        self._wait(lambda: self._loopback_serving(h) or not h.thread.is_alive(), "start")
        self.assertTrue(self._loopback_serving(h), h.err.getvalue())
        self.assertIn("NOTICE", h.err.getvalue())
        self.assertIn(FAKE_TS_IP, h.err.getvalue())
        self.assertNotIn("already listening", h.err.getvalue())
        status = server._lcars_bind_status_for_api()
        self.assertTrue(status["degraded"])
        self.assertFalse(status["tailnet_bound"])
        self.assertEqual(status["hosts"], [LOOPBACK])

    def test_pinned_address_in_auto_mode_degrades_too(self):
        h = self._start({FAKE_TS_IP: errno.EADDRNOTAVAIL}, source="env-override")
        self._wait(lambda: self._loopback_serving(h) or not h.thread.is_alive(), "start")
        self.assertTrue(self._loopback_serving(h), h.err.getvalue())

    def test_address_that_appears_later_is_bound_without_a_restart(self):
        h = self._start({FAKE_TS_IP: errno.EADDRNOTAVAIL})
        self._wait(lambda: len(h.attempts) >= 4 or not h.thread.is_alive(), "retries")
        del h.errors[FAKE_TS_IP]
        self._wait(
            lambda: FAKE_TS_IP in h.created and h.created[FAKE_TS_IP].serving.is_set(),
            "late tailnet listener",
        )
        status = server._lcars_bind_status_for_api()
        self.assertFalse(status["degraded"])
        self.assertTrue(status["tailnet_bound"])
        self.assertEqual(status["hosts"], [LOOPBACK, FAKE_TS_IP])
        self.assertEqual(status["source"], "detected")
        # Never widens: only the two resolved addresses were ever tried.
        self.assertEqual(set(h.attempts), {(LOOPBACK, PORT), (FAKE_TS_IP, PORT)})
        h.release.set()
        h.thread.join(5)
        self.assertTrue(h.created[FAKE_TS_IP].closed, "late listener leaked")

    def test_late_eaddrinuse_stops_retrying_but_keeps_loopback(self):
        h = self._start({FAKE_TS_IP: errno.EADDRNOTAVAIL})
        self._wait(lambda: len(h.attempts) >= 3 or not h.thread.is_alive(), "retries")
        h.errors[FAKE_TS_IP] = errno.EADDRINUSE
        self._wait(lambda: "giving up" in h.err.getvalue(), "give-up message")
        count = len(h.attempts)
        time.sleep(0.15)
        self.assertEqual(len(h.attempts), count)
        self.assertTrue(h.thread.is_alive())
        self.assertTrue(server._lcars_bind_status_for_api()["degraded"])

    def test_retry_stops_when_the_server_stops(self):
        h = self._start({FAKE_TS_IP: errno.EADDRNOTAVAIL})
        self._wait(lambda: self._loopback_serving(h) or not h.thread.is_alive(), "start")
        h.release.set()
        h.thread.join(5)
        time.sleep(0.05)
        count = len(h.attempts)
        time.sleep(0.15)
        self.assertEqual(len(h.attempts), count, "still binding after shutdown")

    def test_tailscale_mode_stays_fatal_with_an_accurate_message(self):
        h = self._start({FAKE_TS_IP: errno.EADDRNOTAVAIL}, mode="tailscale")
        self._assert_fatal(h)
        self.assertTrue(h.created[LOOPBACK].closed)
        self.assertIn("not assigned", h.err.getvalue())
        self.assertNotIn("already listening", h.err.getvalue())

    def test_eaddrinuse_on_tailnet_stays_fatal_in_auto(self):
        h = self._start({FAKE_TS_IP: errno.EADDRINUSE})
        self._assert_fatal(h)
        self.assertIn("already listening", h.err.getvalue())

    def test_loopback_failure_stays_fatal_in_auto(self):
        for code in (errno.EADDRINUSE, errno.EADDRNOTAVAIL):
            with self.subTest(errno=code):
                h = self._start({LOOPBACK: code})
                self._assert_fatal(h)
                self.assertEqual(h.attempts, [(LOOPBACK, PORT)])


if __name__ == "__main__":
    unittest.main(verbosity=2)
