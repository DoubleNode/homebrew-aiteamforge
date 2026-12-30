'use strict';
// XACA-2155-003: sharded / matrix job names class as their base name (offline).
const test = require('node:test');
const assert = require('node:assert/strict');

const P = require('../lib/ci-dispatch-placement');
const { GIB, DEFAULT_THRESHOLDS, DEFAULT_JOB_CLASSES } = require('../lib/ci-pool-store');

const NOW = 1_800_000_000_000;
const t = DEFAULT_JOB_CLASSES;

test('jobClass: shard suffix classes by the base name', () => {
    assert.equal(P.jobClass('shell-suite shard 2/4', t), 'long');
    assert.equal(P.jobClass('shell-suite shard 12/16', t), 'long');
    assert.equal(P.jobClass('shell-suite shard 2/4', undefined), 'long');
});

test('jobClass: matrix suffix classes by the base name', () => {
    assert.equal(P.jobClass('bats (zsh-foo)', t), 'long');
    assert.equal(P.jobClass('bats (tests/cr-lifecycle)', t), 'long');
});

test('jobClass: only a real suffix is stripped', () => {
    assert.equal(P.jobClass('shell-suite budget', t), 'short');
    assert.equal(P.jobClass('shell-suite shard x/y', t), 'short');
    assert.equal(P.jobClass('shell-suite shard 2/4 extra', t), 'short');
    assert.equal(P.jobClass('bats(x)', t), 'short');
});

test('jobClass: exact key still works and wins over the base name', () => {
    assert.equal(P.jobClass('pytest-suite', t), 'long');
    const over = Object.assign({}, t, { 'shell-suite shard 1/4': 'short' });
    assert.equal(P.jobClass('shell-suite shard 1/4', over), 'short');
    assert.equal(P.jobClass('shell-suite shard 2/4', over), 'long');
});

test('jobClass: unknown, hostile and non-string names are short', () => {
    for (const n of ['lint', 'lint (x)', 'lint shard 1/4', 'constructor (x)', '__proto__ shard 1/2', null, undefined, 7, {}]) {
        assert.equal(P.jobClass(n, t), 'short', String(n));
    }
});

test('evaluateMachines: a prefers:long machine ranks first for a shard or matrix job', () => {
    const report = () => ({
        receivedAt: NOW - 5000,
        capacity: {
            memTotalBytes: 16 * GIB, memReclaimableBytes: 4 * GIB, memFreePct: 45,
            swapUsedBytes: 1 * GIB, swapTotalBytes: 3 * GIB, load1: 2, load5: 2, load15: 2,
            ncpu: 10, teamSessions: 0, vmState: 'running',
        },
        slots: [{ os: 'Linux', index: 1, state: 'idle', assignmentId: null }],
    });
    // Ids chosen so the id tie-break would put the short-preferring host first.
    const machines = {
        m1mini: { enabled: true, paused: false, prefers: 'short', thresholds: {} },
        m4mini: { enabled: true, paused: false, prefers: 'long', thresholds: {} },
    };
    const reports = { m1mini: report(), m4mini: report() };
    const cfg = { now: NOW, thresholds: DEFAULT_THRESHOLDS, jobClasses: t, poolLabel: 'fleet-pool' };
    for (const name of ['shell-suite shard 2/4', 'bats (tests/bats)']) {
        const out = P.evaluateMachines(machines, reports, { name, labels: ['self-hosted', 'Linux', 'ARM64', 'fleet-pool'] }, cfg);
        assert.deepEqual(out.map((r) => [r.id, r.eligible, r.preferred]), [['m4mini', true, true], ['m1mini', true, false]], name);
    }
});

test('jobClass: matrix suffix match stays linear on pathological names (XACA-2155-014)', () => {
    // Many ' (' and no closing paren: the old / \(.*\)$/ backtracked quadratically
    // (~100 ms per call at 16 KB). 64 KB must stay well under a dispatcher tick.
    const evil = 'bats' + ' (x'.repeat(64 * 1024 / 3);
    const t0 = process.hrtime.bigint();
    assert.equal(P.jobClass(evil, t), 'short');
    const ms = Number(process.hrtime.bigint() - t0) / 1e6;
    assert.ok(ms < 50, `jobClass took ${ms.toFixed(1)} ms on a 64 KB name`);
    // A long matrix value still strips to its base name.
    assert.equal(P.jobClass('bats (' + 'v'.repeat(300) + ')', t), 'long');
    // Nested parens are not a matrix suffix this matcher strips.
    assert.equal(P.jobClass('bats (a (b))', t), 'short');
});
