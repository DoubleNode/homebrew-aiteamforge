//
//  xaca-1770-recycle-stuck-alert.test.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * XACA-1770 -- a failed `ci-host.sh recycle` must page, not hold claims silently.
 *
 * 2026-11-07 / 11-20 / 11-25: m1mini's recycle failed ONLINE_TIMEOUT, left its sentinel in state error,
 * and the pool agent took nothing for 14 h to 5 days with no alert naming the cause. The agent now
 * reports the sentinel (`recycleSentinel`, opt-in sendRecycleState) and the dispatcher pages a
 * ci-recycle-stuck INCIDENT per host. Real store/assignments/alerts/dispatcher, FAKE emitter, no network.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { test, describe, after } = require('node:test');
const assert = require('node:assert/strict');

const { createPoolStore } = require('../lib/ci-pool-store');
const { createAssignments } = require('../lib/ci-dispatch-assignments');
const { createAlerts, RECOVERY_TYPE } = require('../lib/ci-dispatch-alerts');
const { createDispatcher, INCIDENT_CLEAR_MS, RECYCLE_STUCK_MS, RECYCLE_REPORT_MAX_AGE_MS } = require('../lib/ci-dispatcher');
const { validatePoll } = require('../lib/ci-pool-routes');

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'xaca1770-'));
after(() => fs.rmSync(TMP, { recursive: true, force: true }));

const T0 = Date.UTC(2026, 10, 7, 12, 0, 0);
const TICK = 15000;
const CREDS = { GITHUB_APP_CLIENT_ID: 'Iv-test-client', GITHUB_APP_PRIVATE_KEY: 'not-a-real-key-fixture' };
const TYPE = 'ci-recycle-stuck';
let seq = 0;

function setup(opts = {}) {
    const dir = path.join(TMP, `s${++seq}`);
    fs.mkdirSync(dir, { recursive: true });
    const clock = { t: T0 };
    const store = createPoolStore({ file: path.join(dir, 'ci-pool.json'), logger: { error() {} } });
    store.load();
    assert.equal(store.upsertMachine('m1mini', { enabled: true }).ok, true);
    const gh = { async generateJitConfig() { return { runnerId: 1, encodedJitConfig: 'X' }; }, async deleteRunner() { return { deleted: true }; } };
    const assignments = createAssignments({ file: path.join(dir, 'state.json'), github: gh, audit: { append() {} }, now: () => clock.t, logger: { error() {}, warn() {} } });
    const sent = [];
    const audits = [];
    const logger = { log() {}, warn() {}, error() {} };
    const alerts = createAlerts({ now: () => clock.t, logger, clearMs: INCIDENT_CLEAR_MS, getEmitter: () => (n) => { sent.push(n); return { ok: true, routed: true, delivered: 1 }; } });
    const reports = new Map();
    const env = Object.assign({ FLEET_CI_DISPATCHER: opts.mode || '1' }, CREDS);
    const d = createDispatcher({
        env, store, assignments, alerts, reports, logger, now: () => clock.t,
        watcher: { async runCycle() { return TICK; }, stop() {} },
        audit: { append(e, f) { audits.push([e, f]); } }, setTimer: () => ({}), clearTimer() {},
        routeCoverage: () => ({ configured: true, missing: [] }),
    });
    // The agent polls every tick unless `polling` is false (a host that went quiet).
    const host = { state: undefined, polling: true };
    const report = () => {
        const r = { receivedAt: clock.t, capacity: {}, slots: [], agentVersion: '1.0.0' };
        if (host.state !== undefined) r.recycleSentinel = host.state;
        reports.set('m1mini', r);
    };
    const tickFor = async (n) => { for (let i = 0; i < n; i++) { clock.t += TICK; if (host.polling) report(); await d.tick(); } };
    const ofType = (t) => sent.filter((n) => n.type === t);
    return { d, clock, host, sent, audits, tickFor, ofType, alerts };
}

describe('poll validation: recycleSentinel (XACA-1770)', () => {
    const body = (over) => Object.assign({
        schemaVersion: 1, agentVersion: '1.0.0',
        capacity: { memTotalBytes: 1, memReclaimableBytes: 1, memFreePct: 50, swapUsedBytes: 0, load1: 0, ncpu: 8, vmState: 'running' },
        slots: [],
    }, over);
    test('each sentinel state is accepted and copied', () => {
        for (const st of ['absent', 'recycling', 'error', 'corrupt']) assert.equal(validatePoll(body({ recycleSentinel: st })).recycleSentinel, st);
    });
    test('omitted (old agent / sendRecycleState off) stays omitted', () => {
        assert.equal('recycleSentinel' in validatePoll(body()), false);
    });
    test('anything else is a 400-class validation error', () => {
        for (const bad of ['stuck', '', 1, null, true, ['error']]) assert.throws(() => validatePoll(body({ recycleSentinel: bad })), /recycleSentinel/);
    });
});

describe('ci-recycle-stuck incident (dispatcher)', () => {
    test('an error sentinel pages ONCE (high, names the host and --recover), then stays silent', async () => {
        const s = setup();
        s.host.state = 'error';
        await s.tickFor(1);
        assert.equal(s.ofType(TYPE).length, 1);
        const n = s.ofType(TYPE)[0];
        assert.deepEqual([n.severity, n.ref], ['high', 'recycle:m1mini']);
        assert.match(n.title, /m1mini.*recycle failed/);
        assert.match(n.body, /--recover/);
        assert.match(n.body, /macOS jobs are unaffected/);
        await s.tickFor(200);                                  // 50 min, past the 15 min dedupe
        assert.equal(s.ofType(TYPE).length, 1);
        assert.deepEqual(s.audits.filter(([e, f]) => e === 'alert' && f.reason === TYPE).length, 1);
    });

    test('a corrupt sentinel pages too', async () => {
        const s = setup();
        s.host.state = 'corrupt';
        await s.tickFor(1);
        assert.equal(s.ofType(TYPE).length, 1);
    });

    test('sentinel cleared -> exactly one recovery after the hysteresis', async () => {
        const s = setup();
        s.host.state = 'error';
        await s.tickFor(2);
        s.host.state = 'absent';
        await s.tickFor(Math.ceil(INCIDENT_CLEAR_MS / TICK) + 2);
        const rec = s.ofType(RECOVERY_TYPE);
        assert.equal(rec.length, 1);
        assert.equal(rec[0].ref, 'recycle:m1mini');
        assert.match(rec[0].title, /recycle sentinel cleared/);
        await s.tickFor(100);
        assert.equal(s.ofType(TYPE).length + s.ofType(RECOVERY_TYPE).length, 2);
    });

    test('a normal recycle (recycling for minutes) never pages; one stuck past RECYCLE_STUCK_MS does', async () => {
        const s = setup();
        s.host.state = 'recycling';
        await s.tickFor(Math.floor(RECYCLE_STUCK_MS / TICK) - 2);
        assert.equal(s.ofType(TYPE).length, 0, 'still inside the normal window');
        await s.tickFor(3);
        assert.equal(s.ofType(TYPE).length, 1);
        assert.match(s.ofType(TYPE)[0].title, /recycle stuck/);
    });

    test('recycling -> absent -> recycling restarts the stuck clock', async () => {
        const s = setup();
        s.host.state = 'recycling';
        await s.tickFor(Math.floor(RECYCLE_STUCK_MS / TICK) - 4);
        s.host.state = 'absent';
        await s.tickFor(1);
        s.host.state = 'recycling';
        await s.tickFor(10);
        assert.equal(s.ofType(TYPE).length, 0);
    });

    test('an agent that does not send the field (old agent / opt-in off) never pages', async () => {
        const s = setup();
        await s.tickFor(300);
        assert.equal(s.ofType(TYPE).length, 0);
    });

    test('a host that stops polling: no page from a stale report, and an open incident closes SILENTLY', async () => {
        const s = setup();
        s.host.state = 'error';
        await s.tickFor(1);
        assert.equal(s.ofType(TYPE).length, 1);
        s.host.polling = false;
        await s.tickFor(Math.ceil(RECYCLE_REPORT_MAX_AGE_MS / TICK) + Math.ceil(INCIDENT_CLEAR_MS / TICK) + 4);
        assert.equal(s.ofType(RECOVERY_TYPE).length, 0, 'unobservable is not recovered');
        assert.equal(s.alerts.openIncidents().filter((i) => i.type === TYPE).length, 0);
    });

});
