'use strict';
// XACA-2078-004: warning-level ci-swap-exhausted fleet alert, raised from the agent poll once per crossing of
// swapUsedBytes / swapTotalBytes >= swapUsedRatio, re-armed on recovery. Driven through the real poll route and
// the real ci-dispatch-alerts shim (fake emitter), with no queue and no dispatcher.
const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const { test, after } = require('node:test');
const assert = require('node:assert/strict');
const express = require('express');
const request = require('./helpers/loopback-request');

const { createPoolStore, GIB } = require('../lib/ci-pool-store');
const { createAssignments } = require('../lib/ci-dispatch-assignments');
const { createAudit } = require('../lib/ci-dispatch-audit');
const { createAlerts } = require('../lib/ci-dispatch-alerts');
const { registerCiPoolRoutes, swapExhaustion, SWAP_ALERT_TYPE } = require('../lib/ci-pool-routes');

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'xaca2078-004-'));
const servers = [];
after(() => { for (const s of servers) s.close(); fs.rmSync(TMP, { recursive: true, force: true }); });

const T0 = Date.UTC(2026, 11, 17, 12, 0, 0);
// The incident: m4mini (Vulcan) dispatched at 29.96 of 31.14 GB swap (96.2%).
const TOTAL = Math.round(31.14 * GIB);
const usedAt = (ratio) => Math.round(TOTAL * ratio);
let seq = 0;

function pollBody(cap) {
    return {
        schemaVersion: 1, agentVersion: '1.0.0',
        capacity: Object.assign({
            memTotalBytes: 16 * GIB, memReclaimableBytes: 4 * GIB, memFreePct: 45,
            swapUsedBytes: 100, swapTotalBytes: TOTAL, memPressureLevel: 1,
            load1: 1, load5: 1, load15: 1, ncpu: 10, vmState: 'running',
        }, cap),
        slots: [{ os: 'Linux', index: 1, state: 'idle', assignmentId: null }],
    };
}

async function setup({ machineThresholds, withAlerts = true } = {}) {
    const dir = path.join(TMP, `s${++seq}`);
    fs.mkdirSync(dir, { recursive: true });
    const store = createPoolStore({ file: path.join(dir, 'ci-pool.json'), logger: { error() {} } });
    store.load();
    const rec = { enabled: true };
    if (machineThresholds) rec.thresholds = machineThresholds;
    assert.equal(store.upsertMachine('m4mini', rec).ok, true);
    assert.equal(store.upsertMachine('m1mini', { enabled: true }).ok, true);
    const audit = createAudit({ path: path.join(dir, 'a.jsonl'), keep: 2, now: () => new Date(T0) });
    const assignments = createAssignments({ file: path.join(dir, 'st.json'), github: { async generateJitConfig() { return {}; }, async deleteRunner() { return {}; } }, audit, now: () => T0, logger: { error() {}, warn() {} } });
    const sent = [];
    const logs = [];
    const logger = { log: (m) => logs.push(String(m)), warn: (m) => logs.push(String(m)), error: (...a) => logs.push(a.join(' ')) };
    const alerts = createAlerts({ now: () => T0, logger, getEmitter: () => (n) => { sent.push(n); return { ok: true }; } });
    const app = express();
    app.use(express.json());
    // Test-only host auth: the machine id comes from a header (the real per-host key gate is covered elsewhere).
    const hostAuth = (req, res, next) => { req.ciMachine = req.get('x-test-machine'); next(); };
    registerCiPoolRoutes(app, {
        store, assignments, audit, reports: new Map(), now: () => T0, logger, hostAuth,
        dispatcher: { isEnabled: () => false, alerts: () => alerts.list() },
        alerts: withAlerts ? alerts : undefined,
    });
    const srv = http.createServer(app);
    servers.push(srv);
    await new Promise((r) => srv.listen(0, '127.0.0.1', r));
    const poll = async (cap, machine = 'm4mini') => {
        const res = await request(srv).post('/api/ci-pool/agent/poll').set('x-test-machine', machine).send(pollBody(cap));
        assert.equal(res.status, 200, JSON.stringify(res.body));
        return res;
    };
    const swapAlerts = () => sent.filter((n) => n.type === SWAP_ALERT_TYPE);
    return { srv, poll, sent, logs, swapAlerts };
}

test('fires ONE warning at 96% (Vulcan 29.96 / 31.14 GB) with machine, GiB, %, and a hint; visible in alerts[]', async () => {
    const s = await setup();
    await s.poll({ swapUsedBytes: Math.round(29.96 * GIB) });
    const a = s.swapAlerts();
    assert.equal(a.length, 1);
    assert.equal(a[0].severity, 'warning');
    assert.equal(a[0].ref, 'swap:m4mini');
    assert.match(a[0].title, /m4mini/);
    assert.match(a[0].body, /m4mini/);
    assert.match(a[0].body, /29\.96 of 31\.14 GiB/);
    assert.match(a[0].body, /96\.2%/);
    assert.match(a[0].body, /limit 90%/);
    assert.match(a[0].body, /runaway process/);
    assert.match(a[0].body, /long-lived terminal/);
    const view = await request(s.srv).get('/api/ci-pool');
    assert.equal(view.status, 200);
    assert.equal(view.body.alerts.filter((x) => x.type === SWAP_ALERT_TYPE).length, 1);
});

test('fires once across repeated over-threshold reports (latched, not on the 15 min dedupe)', async () => {
    const s = await setup();
    for (const r of [0.96, 0.97, 0.99, 0.95, 1]) await s.poll({ swapUsedBytes: usedAt(r) });
    assert.equal(s.swapAlerts().length, 1);
});

test('clears on recovery (50%) with a log line and re-fires on a second crossing', async () => {
    const s = await setup();
    await s.poll({ swapUsedBytes: usedAt(0.96) });
    await s.poll({ swapUsedBytes: usedAt(0.5) });
    assert.equal(s.swapAlerts().length, 1, 'recovery sends no extra notice');
    assert.ok(s.logs.some((l) => /ci-swap-exhausted cleared on m4mini/.test(l)), s.logs.join('\n'));
    await s.poll({ swapUsedBytes: usedAt(0.5) });
    assert.equal(s.logs.filter((l) => /cleared on m4mini/.test(l)).length, 1, 'cleared is logged once per recovery');
    await s.poll({ swapUsedBytes: usedAt(0.93) });
    assert.equal(s.swapAlerts().length, 2);
});

test('exactly at the ratio fires (>=), 89.9% does not', async () => {
    const s = await setup();
    await s.poll({ swapUsedBytes: usedAt(0.899) });
    assert.equal(s.swapAlerts().length, 0);
    await s.poll({ swapUsedBytes: Math.ceil(TOTAL * 0.9) });   // ceil: round() can land a byte under 0.9
    assert.equal(s.swapAlerts().length, 1);
});

test('each machine is latched independently', async () => {
    const s = await setup();
    await s.poll({ swapUsedBytes: usedAt(0.96) }, 'm4mini');
    await s.poll({ swapUsedBytes: usedAt(0.96) }, 'm1mini');
    assert.deepEqual(s.swapAlerts().map((n) => n.ref).sort(), ['swap:m1mini', 'swap:m4mini']);
});

test('per-machine swapUsedRatio override is honoured (0.99: 96% is fine)', async () => {
    const s = await setup({ machineThresholds: { swapUsedRatio: 0.99 } });
    await s.poll({ swapUsedBytes: usedAt(0.96) });
    assert.equal(s.swapAlerts().length, 0);
    await s.poll({ swapUsedBytes: usedAt(0.995) });
    assert.equal(s.swapAlerts().length, 1);
});

test('legacy agent (no memPressureLevel) never raises it, even at 99%', async () => {
    const s = await setup();
    await s.poll({ memPressureLevel: undefined, swapUsedBytes: usedAt(0.99) });
    assert.equal(s.swapAlerts().length, 0);
});

test('absent swapTotalBytes raises nothing and leaves an open latch alone', async () => {
    const s = await setup();
    await s.poll({ swapTotalBytes: undefined, swapUsedBytes: 30 * GIB });
    assert.equal(s.swapAlerts().length, 0);
    await s.poll({ swapUsedBytes: usedAt(0.96) });
    await s.poll({ swapTotalBytes: undefined, swapUsedBytes: 100 });   // no verdict: not a recovery
    await s.poll({ swapUsedBytes: usedAt(0.96) });
    assert.equal(s.swapAlerts().length, 1);
});

test('no alerts shim wired: the poll still succeeds and nothing is raised', async () => {
    const s = await setup({ withAlerts: false });
    await s.poll({ swapUsedBytes: usedAt(0.99) });
    assert.equal(s.sent.length, 0);
});

test('swapExhaustion(): malformed totals and used are no verdict; bad limit falls back to 0.90', () => {
    const cap = (o) => Object.assign({ memPressureLevel: 1, swapUsedBytes: 95, swapTotalBytes: 100 }, o);
    for (const t of [undefined, null, 0, -1, 'x', NaN, Infinity]) {
        assert.equal(swapExhaustion(cap({ swapTotalBytes: t }), {}), null, `total ${String(t)}`);
    }
    for (const u of [undefined, null, 'x', NaN]) {
        assert.equal(swapExhaustion(cap({ swapUsedBytes: u }), {}), null, `used ${String(u)}`);
    }
    assert.equal(swapExhaustion(cap({ memPressureLevel: undefined }), {}), null);
    assert.equal(swapExhaustion(null, {}), null);
    for (const lim of [undefined, null, 'x', NaN]) {
        const v = swapExhaustion(cap({}), { swapUsedRatio: lim });
        assert.equal(v.limit, 0.9);
        assert.equal(v.exhausted, true);
    }
    assert.equal(swapExhaustion(cap({ swapUsedBytes: 89 }), {}).exhausted, false);
});

// Gate-review round 1 (PR #1525): a macOS host with no swapfile yet reports total 0 / used 0. End to end through
// the real poll route (the route's validator accepts it: swapTotalBytes min 0) and the GET /api/ci-pool eligibility
// view, it must stay ELIGIBLE and raise no alert; used > 0 with total 0 is inconsistent and fails closed.
test('total 0 / used 0 (no swapfile yet) POSTed via the agent route stays eligible in GET /api/ci-pool, no alert', async () => {
    const s = await setup();
    await s.poll({ swapUsedBytes: 0, swapTotalBytes: 0 });
    const res = await request(s.srv).get('/api/ci-pool');
    assert.equal(res.status, 200);
    const e = res.body.machines.m4mini.eligibility;
    assert.equal(e.eligible, true, JSON.stringify(e.reasons));
    assert.deepEqual(e.reasons.filter((x) => x.startsWith('swap-')), []);
    assert.equal(s.swapAlerts().length, 0);

    await s.poll({ swapUsedBytes: GIB, swapTotalBytes: 0 });
    const bad = (await request(s.srv).get('/api/ci-pool')).body.machines.m4mini.eligibility;
    assert.equal(bad.eligible, false);
    assert.ok(bad.reasons.includes('swap-total-malformed'), JSON.stringify(bad.reasons));
    assert.equal(s.swapAlerts().length, 0);
});
