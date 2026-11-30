//
//  xaca-2014-retired-dashboard-redirects.test.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * XACA-2014-023: URLs of the removed client dashboard must land on the default
 * dashboard, not on Express's bare "Cannot GET" text.
 *
 *   Server: lib/retired-routes.js answers 301 for each retired path. The test
 *           mounts the SAME module server.js registers (not a hand mirror).
 *   Client: loadDashboardConfig() falls back to 'academy' on a 404 for an
 *           unknown ?dashboard= id, heals the address bar and retries once.
 */

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const express = require('express');
const request = require('./helpers/loopback-request');

const {
    RETIRED_REDIRECTS,
    DEFAULT_DASHBOARD_URL,
    registerRetiredRedirects,
} = require('../lib/retired-routes');

const RETIRED_ID = 'main' + 'event';

function appWithRedirects() {
    const app = express();
    registerRetiredRedirects(app);
    return app;
}

// ------------------------------------------------------------------ server

test('every retired path answers 301 to the default dashboard', async () => {
    const app = appWithRedirects();
    for (const { from } of RETIRED_REDIRECTS) {
        const res = await request(app).get(from);
        assert.strictEqual(res.status, 301, `${from} status`);
        assert.strictEqual(res.headers.location, DEFAULT_DASHBOARD_URL, `${from} Location`);
    }
});

test('the bookmarked paths an operator actually used are covered', () => {
    const froms = RETIRED_REDIRECTS.map((r) => r.from);
    for (const p of [`/${RETIRED_ID}`, `/lcars/${RETIRED_ID}`,
        `/lcars/lcars-${RETIRED_ID}.html`, `/lcars2/lcars-${RETIRED_ID}.html`]) {
        assert.ok(froms.includes(p), `${p} is not redirected`);
    }
});

test('the redirect target is the default dashboard, which still exists', () => {
    assert.strictEqual(DEFAULT_DASHBOARD_URL, '/lcars/lcars-dashboard.html?dashboard=academy');
    assert.ok(fs.existsSync(path.join(__dirname, '../public/lcars/lcars-dashboard.html')));
    const dashboards = JSON.parse(fs.readFileSync(path.join(__dirname, '../data/dashboards.json'), 'utf8'));
    const ids = (dashboards.dashboards || []).map((d) => d.id);
    assert.ok(ids.includes('academy'), `academy dashboard missing from dashboards.json (${ids})`);
});

test('the redirect is not cached forever by a browser', async () => {
    const res = await request(appWithRedirects()).get(`/${RETIRED_ID}`);
    assert.match(res.headers['cache-control'] || '', /no-cache/);
});

test('paths that are still live are not captured by the retired table', async () => {
    const res = await request(appWithRedirects()).get('/lcars/doublenode');
    assert.strictEqual(res.status, 404, 'an unrelated path must fall through untouched');
});

test('server.js registers the retired redirects before the static mount', () => {
    const src = fs.readFileSync(path.join(__dirname, '../server.js'), 'utf8');
    const reg = src.indexOf("require('./lib/retired-routes').registerRetiredRedirects(app)");
    const stat = src.indexOf("app.use(express.static(path.join(__dirname, 'public')");
    assert.ok(reg !== -1, 'server.js does not register the retired redirects');
    assert.ok(stat !== -1, 'static mount not found (update this test)');
    assert.ok(reg < stat, 'redirects must be registered before express.static');
});

// ------------------------------------------------------------------ client

const APP_SRC = fs.readFileSync(path.join(__dirname, '../public/lcars/js/lcars-dashboard-app.js'), 'utf8');
const START = '    const DEFAULT_DASHBOARD_ID = ';
const END = '    /**\n     * Apply dashboard configuration to the page';

function loadClient(responses, startId, href) {
    const a = APP_SRC.indexOf(START);
    const b = APP_SRC.indexOf(END, a);
    assert.ok(a !== -1 && b !== -1, 'loadDashboardConfig slice markers moved (update this test)');
    const fetched = [];
    const replaced = [];
    const applied = [];
    const ctx = {
        CONFIG: { apiBase: '', dashboardId: startId },
        dashboardConfig: null,
        applyDashboardConfig: (c) => applied.push(c),
        fetch: async (url) => {
            fetched.push(url);
            const r = responses.shift() || { status: 500 };
            return { ok: r.status === 200, status: r.status, json: async () => r.body };
        },
        window: {
            location: { href },
            history: { replaceState: (s, t, u) => replaced.push(u) },
        },
        URL,
        console: { warn() {}, log() {}, error() {} },
    };
    vm.createContext(ctx);
    vm.runInContext(APP_SRC.slice(a, b) + '\nthis.loadDashboardConfig = loadDashboardConfig;', ctx);
    return { ctx, fetched, replaced, applied };
}

test('client: a 404 for a retired id falls back to academy and heals the URL', async () => {
    const env = loadClient([{ status: 404 }, { status: 200, body: { id: 'academy', name: 'ACADEMY' } }],
        RETIRED_ID, `https://fleet.example/lcars/lcars-dashboard.html?dashboard=${RETIRED_ID}`);
    await env.ctx.loadDashboardConfig();
    assert.deepStrictEqual(env.fetched, [`/api/dashboards/${RETIRED_ID}`, '/api/dashboards/academy']);
    assert.strictEqual(env.ctx.CONFIG.dashboardId, 'academy');
    assert.strictEqual(env.applied.length, 1, 'academy config was not applied');
    assert.deepStrictEqual(env.replaced,
        ['https://fleet.example/lcars/lcars-dashboard.html?dashboard=academy']);
});

test('client: a 404 for academy itself does not loop', async () => {
    const env = loadClient([{ status: 404 }, { status: 404 }], 'academy',
        'https://fleet.example/lcars/lcars-dashboard.html?dashboard=academy');
    await env.ctx.loadDashboardConfig();
    assert.strictEqual(env.fetched.length, 1, 'must not retry the default dashboard');
    assert.deepStrictEqual(env.replaced, []);
});

test('client: a server error (not 404) keeps the requested id', async () => {
    const env = loadClient([{ status: 503 }], 'doublenode',
        'https://fleet.example/lcars/lcars-dashboard.html?dashboard=doublenode');
    await env.ctx.loadDashboardConfig();
    assert.strictEqual(env.fetched.length, 1);
    assert.strictEqual(env.ctx.CONFIG.dashboardId, 'doublenode', 'a transient error must not rewrite the URL');
    assert.deepStrictEqual(env.replaced, []);
});

test('client: a fallback whose retry also 404s stops after one retry', async () => {
    const env = loadClient([{ status: 404 }, { status: 404 }, { status: 404 }], RETIRED_ID,
        `https://fleet.example/lcars/lcars-dashboard.html?dashboard=${RETIRED_ID}`);
    await env.ctx.loadDashboardConfig();
    assert.strictEqual(env.fetched.length, 2);
});
