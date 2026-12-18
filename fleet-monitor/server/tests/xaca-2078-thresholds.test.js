'use strict';
// XACA-2078-002: swapUsedRatio threshold (range (0, 1]) and the legacy-only marker on swapUsedBytes.
const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const { test, after } = require('node:test');
const assert = require('node:assert/strict');
const express = require('express');
const request = require('./helpers/loopback-request');

const S = require('../lib/ci-pool-store');
const { createAssignments } = require('../lib/ci-dispatch-assignments');
const { createAudit } = require('../lib/ci-dispatch-audit');
const { registerCiPoolRoutes } = require('../lib/ci-pool-routes');

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'xaca2078-'));
const servers = [];
after(() => { for (const s of servers) s.close(); fs.rmSync(TMP, { recursive: true, force: true }); });

function machineWith(thresholds) {
    return Object.assign(S.defaultMachine(), { thresholds });
}

test('swapUsedRatio defaults to 0.90 and is in the seeded pool config', () => {
    assert.equal(S.DEFAULT_THRESHOLDS.swapUsedRatio, 0.9);
    assert.equal(S.defaultConfig().thresholds.swapUsedRatio, 0.9);
    assert.deepEqual(S.validatePool(S.defaultPool()), []);
});

test('per-machine swapUsedRatio accepts 0.9 and 1 (max inclusive)', () => {
    for (const v of [0.9, 1, 0.01]) {
        assert.deepEqual(S.validateMachine(machineWith({ swapUsedRatio: v }), 'm'), [], `value ${v}`);
    }
});

test('per-machine swapUsedRatio rejects 0 (min exclusive), 1.5, -0.1, non-numbers', () => {
    for (const v of [0, 1.5, -0.1, 'x', NaN, Infinity, null]) {
        const errs = S.validateMachine(machineWith({ swapUsedRatio: v }), 'm');
        assert.equal(errs.length, 1, `value ${String(v)}: ${JSON.stringify(errs)}`);
        assert.match(errs[0], /swapUsedRatio: must be a number in \(0, 1\]/);
    }
});

test('inclusive-min thresholds still accept their min (exclusive flag is opt-in)', () => {
    assert.deepEqual(S.validateMachine(machineWith({ memFreePct: 0, swapUsedBytes: 0 }), 'm'), []);
});

test('a pool stored BEFORE swapUsedRatio existed still validates (optional in storage)', () => {
    const old = S.defaultPool();
    delete old.config.thresholds.swapUsedRatio;
    assert.deepEqual(S.validatePool(old), []);
});

test('THRESHOLD_NOTES marks swapUsedBytes as legacy-agents-only and is frozen', () => {
    assert.deepEqual(S.THRESHOLD_NOTES, { swapUsedBytes: 'legacy-agents-only' });
    assert.ok(Object.isFrozen(S.THRESHOLD_NOTES));
});

test('GET /api/ci-pool serves config.thresholdNotes alongside config.thresholds', async () => {
    const T0 = Date.UTC(2026, 11, 17, 12, 0, 0);
    const store = S.createPoolStore({ file: path.join(TMP, 'ci-pool.json'), logger: { error() {} } });
    store.load();
    const audit = createAudit({ path: path.join(TMP, 'a.jsonl'), keep: 2, now: () => new Date(T0) });
    const assignments = createAssignments({ file: path.join(TMP, 'st.json'), github: { async generateJitConfig() { return {}; }, async deleteRunner() { return {}; } }, audit, now: () => T0, logger: { error() {}, warn() {} } });
    const app = express();
    registerCiPoolRoutes(app, { store, assignments, audit, reports: new Map(), now: () => T0, logger: { log() {}, warn() {}, error() {} } });
    const srv = http.createServer(app);
    servers.push(srv);
    await new Promise((r) => srv.listen(0, '127.0.0.1', r));
    const res = await request(srv).get('/api/ci-pool');
    assert.equal(res.status, 200);
    assert.deepEqual(res.body.config.thresholdNotes, { swapUsedBytes: 'legacy-agents-only' });
    assert.equal(res.body.config.thresholds.swapUsedRatio, 0.9);
});
