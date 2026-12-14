//
//  xaca-1993-003-ci-stall-routing.test.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * XACA-1993-003 -- CI stall incidents (ci-queue-age / ci-no-capacity) reach people who can act.
 *
 * Regression for 2026-11-25 / 2026-11-27: m1mini sat at mem-pressure for 2-4.5 h, the HIGH incidents fired into
 * the LCARS notice feed only, the run coordinator never heard and the lead got one page then silence.
 *
 * Covers: lib/ci-stall-router.js (onset once, no duplicate, repeat at 1 h and 3 h, nothing after clear, re-arm,
 * payload, failure isolation), ci-dispatch-alerts facts, the dispatcher wiring (real store/alerts/dispatcher,
 * fake clock), lib/ci-stall-coordinator.js (board -> coordinator -> machine -> sealed relay envelope, opened
 * here with the recipient's key to prove the record) and msg-relay-routes enqueueSealedEnvelope.
 * NO network, NO real kb-msg, NO real notification: every sink is a stub.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { test, describe, after } = require('node:test');
const assert = require('node:assert/strict');

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'xaca1993-003-'));
after(() => fs.rmSync(TMP, { recursive: true, force: true }));
process.env.FLEET_MSG_FILE = path.join(TMP, 'messages.json');   // before msg-relay-routes loads (module-level path)

const { createStallRouter, describe: describeStall, formatWait } = require('../lib/ci-stall-router');
const { createAlerts } = require('../lib/ci-dispatch-alerts');
const { createCoordinatorMessenger, activeCoordinators, hasPrInFlight, machinesOf } = require('../lib/ci-stall-coordinator');
const { enqueueSealedEnvelope, readStore } = require('../lib/msg-relay-routes');
const { ensureReady, generateKeypair, seal, sealOpen } = require('../lib/vault-crypto');
const { createPoolStore } = require('../lib/ci-pool-store');
const { createAssignments } = require('../lib/ci-dispatch-assignments');
const { createDispatcher } = require('../lib/ci-dispatcher');

const HOUR = 3600000;
const T0 = Date.UTC(2026, 10, 25, 14, 0, 0);
const QUIET = { warn() {}, log() {}, error() {} };
const FACTS = { host: 'm1mini', labels: 'arm64,fleet-pool,m1mini,macos,self-hosted', depth: 3, oldestWaitSec: 1500, reason: 'm1mini:mem-pressure', repos: 'DoubleNode/dev-team' };

function incident(over) {
    return Object.assign({ type: 'ci-queue-age', ref: 'queue:arm64,fleet-pool,m1mini,macos,self-hosted', openedAt: T0, clearSince: null, facts: Object.assign({}, FACTS) }, over);
}

function mkRouter(extra) {
    const clock = { t: T0 };
    const coord = [];
    const lead = [];
    const logs = [];
    const router = createStallRouter(Object.assign({
        now: () => clock.t,
        logger: { warn: (m) => logs.push(m), log: (m) => logs.push(m) },
        sinks: [
            { name: 'coordinator', send: (m) => { coord.push(m); return Promise.resolve({ ok: true }); } },
            { name: 'lead', stages: [1, 2], send: (m) => { lead.push(m); return Promise.resolve({ ok: true }); } },
        ],
    }, extra || {}));
    return { clock, coord, lead, logs, router };
}

// ------------------------------------------------------------------------------------------------ router
describe('ci-stall-router', () => {
    test('onset sends ONCE to the coordinator (not the lead: alerts already paged it); repeated evaluation sends nothing more', () => {
        const r = mkRouter();
        const inc = incident();
        assert.deepEqual(r.router.evaluate([inc]).map((x) => x.stage), ['onset']);
        for (let i = 0; i < 200; i++) { r.clock.t += 15000; r.router.evaluate([inc]); }   // 50 min of ticks
        assert.equal(r.coord.length, 1);
        assert.equal(r.coord[0].stage, 'onset');
        assert.equal(r.lead.length, 0);
    });

    test('repeats at 1 h and 3 h while it lasts, to both sinks; nothing after 3 h', () => {
        const r = mkRouter();
        const inc = incident();
        r.router.evaluate([inc]);
        r.clock.t = T0 + HOUR - 1000; r.router.evaluate([inc]);
        assert.equal(r.coord.length, 1, '1 s before the hour: still only onset');
        r.clock.t = T0 + HOUR; r.router.evaluate([inc]);
        r.clock.t = T0 + 2 * HOUR; r.router.evaluate([inc]);
        r.clock.t = T0 + 3 * HOUR; r.router.evaluate([inc]);
        for (let i = 0; i < 100; i++) { r.clock.t += 5 * 60000; r.router.evaluate([inc]); }   // to ~11 h
        assert.deepEqual(r.coord.map((m) => m.stage), ['onset', '1h', '3h']);
        assert.deepEqual(r.lead.map((m) => m.stage), ['1h', '3h']);
        assert.match(r.lead[0].title, /still active after 1h/);
    });

    test('a late tick past several boundaries sends only the latest due stage (no burst)', () => {
        const r = mkRouter();
        r.clock.t = T0 + 4 * HOUR;   // e.g. a server restart mid-stall picked the incident up late
        r.router.evaluate([incident()]);
        assert.deepEqual(r.coord.map((m) => m.stage), ['3h']);
    });

    test('no send once the stall clears: not while clearing (clearSince set), not after the incident closes', () => {
        const r = mkRouter();
        r.router.evaluate([incident()]);
        r.clock.t = T0 + HOUR + 1000;
        r.router.evaluate([incident({ clearSince: T0 + HOUR - 60000 })]);   // condition stopped before the 1 h mark
        r.clock.t = T0 + 2 * HOUR;
        r.router.evaluate([]);                                               // incident closed
        r.clock.t = T0 + 4 * HOUR;
        r.router.evaluate([]);
        assert.deepEqual(r.coord.map((m) => m.stage), ['onset']);
        assert.equal(r.lead.length, 0);
        assert.deepEqual(r.router.tracked(), []);
    });

    test('a NEW stall (new incident, new openedAt) re-arms: onset again, then its own 1 h', () => {
        const r = mkRouter();
        r.router.evaluate([incident()]);
        r.clock.t = T0 + 30 * 60000;
        r.router.evaluate([]);   // closed
        const again = incident({ openedAt: T0 + 40 * 60000 });
        r.clock.t = again.openedAt;
        r.router.evaluate([again]);
        r.clock.t = again.openedAt + HOUR;
        r.router.evaluate([again]);
        assert.deepEqual(r.coord.map((m) => m.stage), ['onset', 'onset', '1h']);
    });

    test('distinct incidents are independent stall keys (one per type+ref)', () => {
        const r = mkRouter();
        r.router.evaluate([incident(), incident({ type: 'ci-no-capacity', ref: 'class:long' }), incident({ type: 'ci-dispatcher-degraded', ref: 'x' })]);
        assert.deepEqual(r.coord.map((m) => `${m.type}|${m.ref}`).sort(), ['ci-no-capacity|class:long', 'ci-queue-age|queue:arm64,fleet-pool,m1mini,macos,self-hosted']);
    });

    test('payload carries host, labels, depth, oldest wait and reason', () => {
        const r = mkRouter();
        r.router.evaluate([incident()]);
        const m = r.coord[0];
        assert.deepEqual(m.facts, FACTS);
        for (const want of ['host=m1mini', 'labels=arm64,fleet-pool,m1mini,macos,self-hosted', 'depth=3', 'oldest_wait=25m00s', 'reason=m1mini:mem-pressure', 'repos=DoubleNode/dev-team', 'never 0', 'ci-queue-age']) {
            assert.ok(m.text.includes(want), `text has ${want}: ${m.text}`);
        }
        assert.equal(formatWait(7260), '2h01m');
        assert.equal(formatWait(null), 'unknown');
        assert.match(describeStall(incident({ facts: null }), 0).text, /host=unknown .*reason=none reported/);
    });

    test('a sink that throws or rejects never escapes evaluate(), and the other sink still gets the message', async () => {
        const logs = [];
        const got = [];
        const router = createStallRouter({
            now: () => T0, logger: { warn: (m) => logs.push(m) },
            sinks: [
                { name: 'boom', send: () => { throw new Error('relay down'); } },
                { name: 'reject', send: () => Promise.reject(new TypeError('fetch failed')) },
                { name: 'notok', send: () => Promise.resolve({ ok: false, reason: 'no-active-run' }) },
                { name: 'ok', send: (m) => { got.push(m); } },
            ],
        });
        assert.doesNotThrow(() => router.evaluate([incident()]));
        assert.doesNotThrow(() => router.evaluate('not-an-array'));
        assert.doesNotThrow(() => router.evaluate([null, 42, { type: 'ci-queue-age' }]));
        await new Promise((res) => setImmediate(res));
        assert.equal(got.length, 1);
        assert.ok(logs.some((l) => /boom threw on onset .*relay down/.test(l)));
        assert.ok(logs.some((l) => /reject rejected onset .*TypeError/.test(l)));
        assert.ok(logs.some((l) => /notok did not deliver onset .*no-active-run/.test(l)));
    });
});

// ------------------------------------------------------------------------------------------------ alerts facts
describe('ci-dispatch-alerts carries stall facts', () => {
    test('raiseIncident stores sanitized facts + openedAt and refreshes the facts while open', () => {
        const clock = { t: T0 };
        const alerts = createAlerts({ now: () => clock.t, logger: QUIET, getEmitter: () => null });
        alerts.raiseIncident('ci-queue-age', { severity: 'high', title: 't', ref: 'queue:a', facts: Object.assign({}, FACTS, { reason: 'm1mini:mem-pressure\u0007' }) });
        clock.t += 60000;
        alerts.raiseIncident('ci-queue-age', { severity: 'high', title: 't', ref: 'queue:a', facts: Object.assign({}, FACTS, { depth: 5, oldestWaitSec: 1560.7 }) });
        const [inc] = alerts.openIncidents();
        assert.equal(inc.openedAt, T0);
        assert.equal(inc.facts.depth, 5);
        assert.equal(inc.facts.oldestWaitSec, 1560);
        assert.equal(inc.facts.repos, 'DoubleNode/dev-team', 'PR #1503 review: the stalled jobs\' repos travel with the incident');
        inc.facts.depth = 99;   // a copy: the router cannot mutate alert state
        assert.equal(alerts.openIncidents()[0].facts.depth, 5);
        alerts.raiseIncident('ci-no-capacity', { title: 't', ref: 'class:x' });   // no facts: unchanged behaviour
        assert.equal(alerts.openIncidents().find((i) => i.type === 'ci-no-capacity').facts, null);
    });
});

// ------------------------------------------------------------------------------------------------ dispatcher wiring
describe('dispatcher drives the stall router once per tick', () => {
    const REPO = 'DoubleNode/dev-team';
    const LABELS = ['self-hosted', 'macOS', 'ARM64', 'fleet-pool', 'm1mini'];
    let seq = 0;
    function rec(jobId, minutesOld) {
        return {
            key: `${REPO}#${jobId}#1`, owner: 'DoubleNode', repo: 'dev-team', runId: 5, runAttempt: 1, jobId,
            name: 'unit', labels: LABELS.slice(), status: 'queued', conclusion: null, runnerName: null,
            createdAt: new Date(T0 - minutesOld * 60000).toISOString(), firstSeenAt: new Date(T0).toISOString(),
            inProgressAt: null, completedAt: null, run: { event: 'push', repoFullName: REPO, headRepoFullName: REPO },
        };
    }
    function setup(stallRouter) {
        const dir = path.join(TMP, `d${++seq}`);
        fs.mkdirSync(dir, { recursive: true });
        const clock = { t: T0 };
        const store = createPoolStore({ file: path.join(dir, 'ci-pool.json'), logger: QUIET });
        store.load();
        assert.equal(store.updateConfig({ allowlist: [REPO] }).ok, true);
        assert.equal(store.upsertMachine('m1mini', { enabled: true }).ok, true);
        const gh = { async generateJitConfig() { return { runnerId: 1, encodedJitConfig: 'J' }; }, async deleteRunner() { return { deleted: true }; } };
        const assignments = createAssignments({ file: path.join(dir, 'state.json'), github: gh, audit: { append() {} }, now: () => clock.t, logger: QUIET });
        const lines = [];
        const logger = { log: (m) => lines.push(m), warn: (m) => lines.push(m), error: (m) => lines.push(m) };
        const alerts = createAlerts({ now: () => clock.t, logger, getEmitter: () => null });
        const reports = new Map();
        reports.set('m1mini', {
            receivedAt: T0, slots: [{ os: 'macOS', index: 1, state: 'busy', assignmentId: 'a_1' }],
            capacity: { memTotalBytes: 17179869184, memReclaimableBytes: 4080000000, memFreePct: 45, swapUsedBytes: 100, load1: 1, ncpu: 10, vmState: 'running' },
        });
        const d = createDispatcher({
            env: { FLEET_CI_DISPATCHER: 'shadow', GITHUB_APP_CLIENT_ID: 'Iv-test', GITHUB_APP_PRIVATE_KEY: 'not-a-real-key-fixture' },
            store, assignments, alerts, reports, logger, now: () => clock.t, stallRouter,
            watcher: { async runCycle() { return 15000; }, stop() {} },
            setTimer: () => ({}), clearTimer() {},
        });
        return { d, clock, lines, reports };
    }

    test('REGRESSION 2026-11-25: queue-age stall -> coordinator onset with host/labels/depth/wait/reason, then 1 h and 3 h', async () => {
        const msgs = [];
        const router = createStallRouter({ now: () => s.clock.t, logger: QUIET, sinks: [{ name: 'coordinator', send: (m) => { msgs.push(m); } }] });
        const s = setup(router);
        for (let i = 1; i <= 3; i++) s.d.onJob(rec(i, 25 - i * 0.01), 'queued');
        await s.d.tick();
        await s.d.tick();
        assert.equal(msgs.length, 1);
        const m = msgs[0];
        assert.equal(m.type, 'ci-queue-age');
        assert.equal(m.stage, 'onset');
        assert.equal(m.facts.host, 'm1mini');
        assert.equal(m.facts.labels, 'arm64,fleet-pool,m1mini,macos,self-hosted');
        assert.equal(m.facts.depth, 3);
        assert.ok(m.facts.oldestWaitSec >= 25 * 60 - 2, `oldest ${m.facts.oldestWaitSec}`);
        assert.match(m.facts.reason, /^m1mini:/, 'reason names the host');
        assert.equal(m.facts.repos, 'DoubleNode/dev-team', 'the message names whose CI is stalled');
        for (let k = 1; k <= 13; k++) {
            s.clock.t = T0 + k * 15 * 60000;
            s.reports.get('m1mini').receivedAt = s.clock.t;
            await s.d.tick();
        }
        assert.deepEqual(msgs.map((x) => x.stage), ['onset', '1h', '3h']);
        assert.ok(msgs[2].facts.oldestWaitSec > 3 * 3600, 'repeat carries the CURRENT wait');
    });

    test('a stall router that throws never breaks the tick', async () => {
        const s = setup({ evaluate() { throw new Error('router exploded'); } });
        s.d.onJob(rec(1, 25), 'queued');
        await assert.doesNotReject(s.d.tick());
        assert.ok(s.lines.some((l) => /stall router failed \(Error\)/.test(l)));
    });
});

// ------------------------------------------------------------------------------------------------ coordinator kb-msg
describe('ci-stall-coordinator (server-side kb-msg via the Tier-2 relay)', () => {
    const PR_LANE = [{ lane: 1, current: { id: 'XACA-1', status: 'IN_REVIEW', stage: 'review', prNumber: 12 } }, { lane: 2, current: null }];
    const board = (orch) => ({ board: { team: 'academy', releases: [{ id: 'REL-ACA-0042',
        orchestration: orch && typeof orch === 'object' && !('lanes' in orch) ? Object.assign({ lanes: PR_LANE }, orch) : orch }] } });

    test('activeCoordinators: open runs only, address or {address}, unique, malformed ignored', () => {
        const boards = [
            board({ activeRunId: 'run-1', coordinator: 'academy:chancellor' }),
            board({ activeRunId: 'run-2', coordinator: { address: 'ios:lead' } }),
            board({ activeRunId: 'run-3', closedAt: '2026-11-25T00:00:00Z', coordinator: 'android:x' }),
            board({ coordinator: 'firebase:x' }),
            board({ activeRunId: 'run-4', coordinator: 'academy:chancellor' }),
            board({ activeRunId: 'run-5', coordinator: 'BAD ADDR; rm' }),
            { board: { releases: 'nope' } }, null,
        ];
        assert.deepEqual(activeCoordinators(boards).map((c) => c.address), ['academy:chancellor', 'ios:lead']);
        assert.deepEqual(machinesOf({ machines: { 'm3pro': { lastSeen: '2026-11-01T00:00:00Z' }, 'm4mini': { lastSeen: '2026-11-20T00:00:00Z' }, 'Bad Slug': {} } }), ['m4mini', 'm3pro']);
        assert.deepEqual(machinesOf(undefined), []);
    });

    test('PR #1503 review: only a run with a PR in flight is messaged (a run with no open PR cannot be waiting on CI)', () => {
        const lanes = (...cur) => cur.map((c, i) => ({ lane: i + 1, current: c }));
        const table = [
            [lanes({ id: 'A', prNumber: 7 }), true],
            [lanes(null, { id: 'B', prNumber: 1503 }), true],
            [lanes({ id: 'A' }), false],                       // working, no PR yet
            [lanes({ id: 'A', prNumber: '7' }), false],        // malformed
            [lanes({ id: 'A', prNumber: 0 }), false],
            [lanes(null, null), false],
            [[], false], [undefined, false], ['x', false],
        ];
        for (const [l, want] of table) assert.equal(hasPrInFlight({ lanes: l }), want, JSON.stringify(l));
        const boards = [
            board({ activeRunId: 'run-1', coordinator: 'academy:chancellor', lanes: lanes(null) }),
            board({ activeRunId: 'run-2', coordinator: 'ios:lead', lanes: lanes({ id: 'X', prNumber: 3 }) }),
        ];
        assert.deepEqual(activeCoordinators(boards).map((c) => c.address), ['ios:lead']);
    });

    test('seals the kb-msg record to the coordinator machine and enqueues it in the relay; the recipient key opens it', async () => {
        await ensureReady();
        const kp = await generateKeypair();
        const env = [];
        const m = createCoordinatorMessenger({
            listBoards: () => [board({ activeRunId: 'run-1', coordinator: 'academy:chancellor' })],
            getTeam: (t) => (t === 'academy' ? { machines: { m3pro: { lastSeen: '2026-11-25T00:00:00Z' } } } : undefined),
            findPublicKey: (slug) => (slug === 'm3pro' ? kp.publicKey : null),
            seal, enqueue: async (e) => { env.push(e); return enqueueSealedEnvelope(e); },
            now: () => T0, logger: QUIET,
        });
        const msg = describeStall(incident(), 0);
        const out = await m.send(msg);
        assert.equal(out.ok, true);
        assert.deepEqual(out.to, ['academy:chancellor@m3pro']);
        assert.equal(env.length, 1);
        assert.deepEqual([env[0].machine, env[0].to_team, env[0].to_terminal, env[0].from], ['m3pro', 'academy', 'chancellor', 'fleet-monitor:ci-stall']);
        const stored = readStore().messages.filter((x) => x.id === env[0].id);
        assert.equal(stored.length, 1, 'the envelope is in the relay store the recipient pulls from');
        const record = JSON.parse(await sealOpen(stored[0].ciphertext, kp.publicKey, kp.privateKey));
        assert.equal(record.to, 'academy:chancellor');
        assert.equal(record.origin, 'relay');
        assert.equal(record.body, msg.text);
        assert.match(record.body, /host=m1mini .*depth=3 .*oldest_wait=25m00s .*reason=m1mini:mem-pressure/);
        // idempotent re-post of the same envelope is a duplicate, not a second message
        assert.deepEqual(await enqueueSealedEnvelope(env[0]), { ok: true, id: env[0].id, duplicate: true });
        assert.deepEqual(await enqueueSealedEnvelope({ id: 'x' }), { ok: false, error: 'invalid-envelope' });
    });

    test('no active run, no machine, no key, or a throwing seal/enqueue -> resolves ok:false, never rejects', async () => {
        const base = {
            listBoards: () => [board({ activeRunId: 'run-1', coordinator: 'academy:chancellor' })],
            getTeam: () => ({ machines: { m3pro: {} } }), findPublicKey: () => 'k', logger: QUIET,
            seal: async () => 'c', enqueue: async () => ({ ok: true }),
        };
        const msg = describeStall(incident(), 0);
        assert.deepEqual(await createCoordinatorMessenger(Object.assign({}, base, { listBoards: () => [] })).send(msg), { ok: false, sent: 0, reason: 'no-active-run' });
        assert.deepEqual(await createCoordinatorMessenger(Object.assign({}, base, { getTeam: () => undefined })).send(msg), { ok: false, sent: 0, reason: 'no-route' });
        assert.deepEqual(await createCoordinatorMessenger(Object.assign({}, base, { findPublicKey: () => null })).send(msg), { ok: false, sent: 0, reason: 'no-route' });
        assert.deepEqual(await createCoordinatorMessenger(Object.assign({}, base, { seal: async () => { throw new Error('x'); } })).send(msg), { ok: false, sent: 0, reason: 'no-route' });
        assert.deepEqual(await createCoordinatorMessenger(Object.assign({}, base, { enqueue: async () => ({ ok: false, error: 'queue-full' }) })).send(msg), { ok: false, sent: 0, reason: 'no-route' });
        assert.deepEqual(await createCoordinatorMessenger(Object.assign({}, base, { listBoards: () => { throw new Error('boom'); } })).send(msg), { ok: false, sent: 0, reason: 'send-failed' });
    });
});
