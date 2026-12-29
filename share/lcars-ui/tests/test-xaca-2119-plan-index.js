#!/usr/bin/env node
//
//  test-xaca-2119-plan-index.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright (c) 2026 DoubleNode.com. All rights reserved.
//
// XACA-2119-002: one plan-index request per render, however many cards it draws.
// Runs the real functions from lcars.js (all four callers) against stubs.
// Run: node lcars-ui/tests/test-xaca-2119-plan-index.js

'use strict';

const fs = require('fs');
const path = require('path');
const assert = require('assert');

const src = fs.readFileSync(path.join(__dirname, '..', 'js', 'lcars.js'), 'utf8');

// Whole top-level declaration, up to the closing brace in column 0.
function extract(name) {
    const m = new RegExp('^(?:async )?function ' + name + '\\([\\s\\S]*?^}', 'm').exec(src);
    assert(m, name + ' not found in lcars.js');
    return m[0];
}
const queueDecl = /^let _planIndexQueue = .*;$/m.exec(src);
assert(queueDecl, '_planIndexQueue declaration not found in lcars.js');
const block = [queueDecl[0]].concat(['checkPlanExists', '_flushPlanIndexQueue', 'checkPlanDocsButtons',
    'checkEpicItemsDocs', 'checkReleaseItemsDocs'].map(extract)).join('\n');

function button(id) {
    return { dataset: { itemId: id }, style: { display: 'none' }, attrs: {}, isConnected: true,
        setAttribute(k, v) { this.attrs[k] = v; } };
}

// respond: (url) => response | Promise; the default serves env.items.
function setup(items, respond) {
    const env = { items, urls: [], errors: [], logs: [], options: [], bySelector: {} };
    const reply = respond || (() => ({ ok: true, status: 200, json: async () => ({ items: env.items }) }));
    const fetchStub = async (url, options) => { env.urls.push(url); env.options.push(options); return reply(url); };
    const consoleStub = { log: (...a) => env.logs.push(a), error: (...a) => env.errors.push(a) };
    const documentStub = { querySelector: sel => env.bySelector[sel] || null };
    Object.assign(env, new Function('fetch', 'apiUrl', 'console', 'document',
        block + '\nreturn { checkPlanExists, checkPlanDocsButtons, checkEpicItemsDocs, checkReleaseItemsDocs };')(
        fetchStub, p => '/base' + p, consoleStub, documentStub));
    return env;
}
const settle = () => new Promise(r => setImmediate(r));
const shown = b => b.style.display === '';
const prefixesOf = url => decodeURIComponent(url.split('prefixes=')[1]).split(',').sort();

const tests = [];
const test = (name, fn) => tests.push([name, fn]);

test('2,000 cards make one request, and only cards with a plan show DOCS', async () => {
    const items = {};
    const buttons = [];
    for (let i = 0; i < 2000; i++) {
        const id = 'XACA-' + String(i).padStart(4, '0');
        if (i % 2) items[id] = { exists: true };
        buttons.push([id, button(id)]);
    }
    const env = setup(items);
    buttons.forEach(([id, b]) => env.checkPlanExists(id, b));
    await settle();
    assert.deepStrictEqual(env.urls, ['/base/api/kanban/plan-index?prefixes=XACA']);
    buttons.forEach(([id, b], i) => assert.strictEqual(shown(b), i % 2 === 1, id));
});

test('all four callers in one render share one request', async () => {
    const env = setup({ 'XACA-0001': { exists: true }, 'REL-2026-Q1-001': { exists: true },
        'XDNS-0002': { exists: true }, 'EPIC-0003': { exists: true }, 'XIOS-0004': { exists: true } });
    const card = button('XACA-0001');
    const rel = button('REL-2026-Q1-001');
    const epic = button('EPIC-0003');
    const relItem = button('XDNS-0002');
    const epicItem = button('XIOS-0004');
    env.bySelector['.release-item-docs[data-item-id="XDNS-0002"]'] = relItem;
    env.bySelector['.epic-item-docs[data-item-id="XIOS-0004"]'] = epicItem;
    env.checkPlanExists('XACA-0001', card);
    env.checkPlanDocsButtons({ querySelectorAll: () => [rel, epic] });
    env.checkReleaseItemsDocs([{ itemId: 'XDNS-0002' }, { itemId: 'XACA-9999' }]);
    env.checkEpicItemsDocs([{ itemId: 'XIOS-0004' }]);
    await settle();
    assert.strictEqual(env.urls.length, 1);
    assert.deepStrictEqual(prefixesOf(env.urls[0]), ['EPIC', 'REL', 'XACA', 'XDNS', 'XIOS']);
    [card, rel, epic, relItem, epicItem].forEach(b => assert(shown(b), b.dataset.itemId));
});

test('retro and CR flags reach the button; absent flags set nothing', async () => {
    const env = setup({ 'XACA-0001': { exists: true, retroExists: true, crExists: true },
        'XACA-0002': { exists: true }, 'XACA-0003': { retroExists: true, crExists: true } });
    const [a, b, c] = ['XACA-0001', 'XACA-0002', 'XACA-0003'].map(id => {
        const el = button(id);
        env.checkPlanExists(id, el);
        return el;
    });
    await settle();
    assert.deepStrictEqual(a.attrs, { 'data-retro-exists': 'true', 'data-cr-exists': 'true' });
    assert.deepStrictEqual(b.attrs, {});
    assert(!shown(c), 'no plan document: stays hidden');
    assert.deepStrictEqual(c.attrs, {});
});

test('a later render asks again and sees a new document', async () => {
    const env = setup({});
    const first = button('XACA-0001');
    env.checkPlanExists('XACA-0001', first);
    await settle();
    assert(!shown(first));
    env.items = { 'XACA-0001': { exists: true } };
    const second = button('XACA-0001');
    env.checkPlanExists('XACA-0001', second);
    await settle();
    assert.strictEqual(env.urls.length, 2);
    assert(shown(second));
    assert(env.options.every(o => o && o.cache === 'no-store'), 'browser cache must not answer');
});

test('a render during a pending request sends its own request', async () => {
    const pending = [];
    const env = setup({}, () => new Promise(r => pending.push(r)));
    const answer = items => ({ ok: true, status: 200, json: async () => ({ items }) });
    const old = button('XACA-0001');
    env.checkPlanExists('XACA-0001', old);
    await settle();
    const fresh = button('XACA-0001');
    env.checkPlanExists('XACA-0001', fresh);
    await settle();
    assert.strictEqual(pending.length, 2);
    pending[1](answer({ 'XACA-0001': { exists: true } }));
    pending[0](answer({}));
    await settle();
    assert(shown(fresh), 'the older response must not affect the newer render');
    assert(!shown(old));
});

test('a button removed before the response is left alone', async () => {
    const env = setup({ 'XACA-0001': { exists: true, retroExists: true } });
    const gone = button('XACA-0001');
    const kept = button('XACA-0001');
    env.checkPlanExists('XACA-0001', gone);
    env.checkPlanExists('XACA-0001', kept);
    gone.isConnected = false;
    await settle();
    assert(!shown(gone));
    assert.deepStrictEqual(gone.attrs, {});
    assert(shown(kept));
});

const failures = {
    // the server's own 500 body carries an (empty) items map, so only the status gives it away
    'HTTP 500': () => ({ ok: false, status: 500, json: async () => ({ items: {}, error: 'boom' }) }),
    'network error': () => Promise.reject(new Error('down')),
    'invalid JSON': () => ({ ok: true, status: 200, json: async () => { throw new SyntaxError('bad'); } }),
    'body without items': () => ({ ok: true, status: 200, json: async () => ({}) }),
};
Object.entries(failures).forEach(([label, respond]) => {
    test(label + ': buttons stay hidden with one console error', async () => {
        const env = setup({}, respond);
        const buttons = Array.from({ length: 50 }, (_, i) => button('XACA-' + i));
        buttons.forEach(b => env.checkPlanExists(b.dataset.itemId, b));
        await settle();
        assert.strictEqual(env.errors.length, 1);
        assert(buttons.every(b => !shown(b)));
    });
});

test('a failed request does not block the next render', async () => {
    let fail = true;
    const env = setup({}, () => (fail ? Promise.reject(new Error('down'))
        : { ok: true, status: 200, json: async () => ({ items: { 'XACA-1': { exists: true } } }) }));
    env.checkPlanExists('XACA-1', button('XACA-1'));
    await settle();
    fail = false;
    const b = button('XACA-1');
    env.checkPlanExists('XACA-1', b);
    await settle();
    assert(shown(b));
});

test('ids that cannot have a document make no request', async () => {
    const env = setup({});
    [undefined, null, '', 'NODASH'].forEach(id => env.checkPlanExists(id, button(id)));
    await settle();
    assert.deepStrictEqual(env.urls, []);
    assert.deepStrictEqual(env.errors, []);
});

test('a normal render logs nothing', async () => {
    const env = setup({ 'XACA-0001': { exists: true } });
    env.checkPlanExists('XACA-0001', button('XACA-0001'));
    env.checkPlanExists('XACA-0002', button('XACA-0002'));
    await settle();
    assert.deepStrictEqual(env.logs, []);
    assert.deepStrictEqual(env.errors, []);
});

// Structural: the card renderer is too entangled with the DOM to run here.
test('the backlog card renderer still asks for its DOCS button', async () => {
    assert(/^ +checkPlanExists\(item\.id, docsButton\);$/m.test(src));
});

test('nothing in lcars.js calls the per-item endpoint any more', async () => {
    assert(!/`[^`]*\/plan-exists`/.test(src));
});

(async () => {
    let failed = 0;
    for (const [name, fn] of tests) {
        try {
            await fn();
            console.log('ok - ' + name);
        } catch (e) {
            failed += 1;
            console.log('FAIL: ' + name + '\n  ' + (e && e.stack));
        }
    }
    process.exit(failed ? 1 : 0);
})();
