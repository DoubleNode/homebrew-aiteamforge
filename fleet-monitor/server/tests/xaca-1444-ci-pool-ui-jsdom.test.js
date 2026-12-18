//
//  xaca-1444-ci-pool-ui-jsdom.test.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';
/**
 * XACA-1444-002 -- jsdom tests for the CI pool machine cards + controls.
 *
 * Loads the REAL shipped public/shared/js/lcars-ci-pool.js (never a paraphrase)
 * and drives window.LCARSCIPool.render against the wave-1 fixtures
 * tests/fixtures/xaca-1444-ci-pool-{mixed,draining,no-capacity}.json.
 * Asserts on stable data-cicd-pool-* hooks, never presentation classes.
 *
 * Vacuous-green guard: a missing implementation file FAILS (loadImpl throws),
 * it never skips.
 */
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { JSDOM } = require('jsdom');

const PUBLIC_ROOT = path.join(__dirname, '..', 'public');
const POOL_JS = path.join(PUBLIC_ROOT, 'shared', 'js', 'lcars-ci-pool.js');
const POOL_CSS = path.join(PUBLIC_ROOT, 'shared', 'css', 'lcars-ci-pool.css');
const CICD_JS = path.join(PUBLIC_ROOT, 'lcars', 'js', 'lcars-cicd.js');
const DASHBOARD_HTML = path.join(PUBLIC_ROOT, 'lcars', 'lcars-dashboard.html');
const FIXTURE_DIR = path.join(__dirname, 'fixtures');

function fixture(name, mutate) {
    const d = JSON.parse(fs.readFileSync(path.join(FIXTURE_DIR, 'xaca-1444-ci-pool-' + name + '.json'), 'utf8'));
    if (mutate) mutate(d);
    return d;
}

function loadImpl() {
    if (!fs.existsSync(POOL_JS)) throw new Error('MISSING IMPLEMENTATION: ' + POOL_JS);
    const dom = new JSDOM('<!doctype html><html><body><div id="cicd-pool"></div></body></html>',
        { runScripts: 'outside-only', url: 'http://localhost/' });
    dom.window.eval(fs.readFileSync(POOL_JS, 'utf8'));
    const api = dom.window.LCARSCIPool;
    assert.ok(api && typeof api.render === 'function', 'window.LCARSCIPool.render must be exposed');
    return { dom, window: dom.window, document: dom.window.document, api, el: dom.window.document.getElementById('cicd-pool') };
}

function mkFetch(responses) {
    const calls = [];
    const queue = (responses || []).slice();
    const f = async function(url, init) {
        calls.push({ url, init, body: init && init.body ? JSON.parse(init.body) : null });
        const r = queue.length ? queue.shift() : { status: 200, data: { ok: true } };
        return { ok: r.status >= 200 && r.status < 300, status: r.status, json: async () => r.data };
    };
    f.calls = calls;
    return f;
}

async function settle() { for (let i = 0; i < 6; i++) await new Promise((r) => setTimeout(r, 0)); }
function card(env, id) {
    return Array.from(env.el.querySelectorAll('[data-cicd-pool-machine-card]'))
        .find((c) => c.getAttribute('data-cicd-pool-machine-card') === id) || null;
}
function btn(env, id, action) { return card(env, id).querySelector('[data-cicd-pool-action="' + action + '"]'); }
// XACA-1476: machine controls live in a collapsed details panel (display:none); a hidden element is not a
// focusable area, so a keyboard/AT user must expand the card first. Mirror that before focusing a control.
function expand(env, id) {
    const t = card(env, id).querySelector('[data-cicd-pool-toggle]');
    if (t.getAttribute('aria-expanded') !== 'true') t.click();
}
function dialog(env) { return env.el.querySelector('[role="dialog"]'); }
function setup(body, fetchImpl) {
    const env = loadImpl();
    env.fetch = fetchImpl || mkFetch();
    env.opts = { fetch: env.fetch, document: env.document };
    env.body = body;
    env.api.render(body, env.el, env.opts);
    return env;
}

test('guard: lcars-ci-pool.js exists and exposes render()', () => {
    assert.ok(fs.existsSync(POOL_JS), 'lcars-ci-pool.js must exist (suite must FAIL, not skip)');
    loadImpl();
});

test('all six states render with text badge + glyph, from the mixed fixture', () => {
    const env = setup(fixture('mixed'));
    const expected = { m4mini: 'enabled', m1mini: 'draining', m1pro: 'paused', m3pro: 'resuming', m2mini: 'disabled', m5mini: 'unknown' };
    Object.entries(expected).forEach(([id, state]) => {
        const c = card(env, id);
        assert.ok(c, id + ' card present');
        assert.equal(c.getAttribute('data-cicd-pool-state'), state);
        const badge = c.querySelector('[data-cicd-pool-state]:not(li)') ;
        assert.ok(badge, id + ' badge');
        assert.equal(badge.getAttribute('data-cicd-pool-state'), state);
        assert.ok(badge.textContent.toUpperCase().includes(state.toUpperCase()), 'badge carries the state as TEXT');
        assert.ok(badge.querySelector('[aria-hidden="true"]'), 'glyph is decorative (aria-hidden)');
    });
    assert.equal(env.el.querySelector('ul[data-cicd-pool-list]').children.length, 6);
    assert.equal(env.el.querySelector('section').getAttribute('aria-labelledby'), 'cicd-pool-heading');
    assert.equal(env.el.querySelector('[role="status"]').getAttribute('aria-live'), 'polite');
});

test('the draining and no-capacity fixtures render too', () => {
    const d = setup(fixture('draining'));
    assert.equal(card(d, 'm4mini').getAttribute('data-cicd-pool-state'), 'draining');
    assert.equal(card(d, 'm1mini').getAttribute('data-cicd-pool-state'), 'enabled');
    const n = setup(fixture('no-capacity'));
    assert.equal(card(n, 'm2mini').getAttribute('data-cicd-pool-state'), 'disabled');
});

test('capacity renders as text with units; null/absent renders an em dash, never 0', () => {
    const env = setup(fixture('mixed'));
    // XACA-1476: details are collapsed by default; the capacity text must still be in the DOM, just hidden.
    const det = card(env, 'm4mini').querySelector('[data-cicd-pool-details]');
    assert.ok(det && det.hasAttribute('hidden'), 'capacity lives in the collapsed (hidden) details region');
    assert.ok(det.querySelector('[data-cicd-pool-capacity]'), 'capacity is inside the details region');
    const t = card(env, 'm4mini').querySelector('[data-cicd-pool-capacity]').textContent;
    assert.match(t, /Reclaimable memory\s*3\.8\s*GiB/);
    assert.match(t, /Swap used \/ total/);
    assert.match(t, /Dispatcher slots \(JIT\)/);
    assert.match(t, /Linux slots \(1\)\s*1 idle · 0 reserved · 0 running/);
    assert.match(t, /macOS slots \(1\)\s*0 idle · 0 reserved · 0 running · 1 busy \(unknown\)/);   // fixture has no assignments to join
    assert.match(t, /10 CPUs/);
    const nullCard = card(env, 'm2mini');
    const dashes = nullCard.querySelectorAll('[aria-label="not reported"]');
    assert.ok(dashes.length >= 5, 'every missing capacity field is an aria-labelled dash');
    Array.from(dashes).forEach((d) => assert.equal(d.textContent, '—'));
    const nt = nullCard.querySelector('[data-cicd-pool-capacity]').textContent;
    assert.ok(!/(^|\s)0(\s|$)/.test(nt) && !/0\.0/.test(nt), 'null capacity never shows a zero: ' + nt);
    const partial = fixture('mixed', (d) => { d.machines.m4mini.capacity.swapUsedBytes = null; delete d.machines.m4mini.capacity.load1; });
    const p = setup(partial);
    const pdash = card(p, 'm4mini').querySelectorAll('[aria-label="not reported"]');
    assert.ok(pdash.length >= 2);
});

test('hostile machine names / reasons are inert text', () => {
    const body = fixture('mixed', (d) => {
        const m = d.machines.m4mini;
        d.machines['<img src=x onerror=alert(1)>'] = Object.assign({}, m, {
            paused: true, state: 'paused', pauseReason: '"><script>window.pwned=1</script>', pausedBy: '<b onclick=x()>op</b>',
            stateReason: '<svg onload=x()>'
        });
    });
    const env = setup(body);
    assert.equal(env.el.querySelectorAll('img, script, svg, b').length, 0);
    assert.equal(env.el.querySelectorAll('[onerror],[onclick],[onload]').length, 0);
    assert.ok(env.el.textContent.includes('<img src=x onerror=alert(1)>'));
    assert.equal(env.window.pwned, undefined);
    // Controls still address the hostile id correctly (attribute round-trips).
    const hostile = card(env, '<img src=x onerror=alert(1)>');
    assert.ok(hostile, 'card found by raw id');
});

test('dormant Enable is aria-disabled, focusable, described, and clicking never fetches', async () => {
    const f = mkFetch();
    const body = fixture('mixed', (d) => { d.machines.m2mini.capability = 'dormant'; });
    const env = setup(body, f);
    const b = btn(env, 'm2mini', 'enable');
    assert.ok(b.closest('[data-cicd-pool-details]').hasAttribute('hidden'), 'XACA-1476: controls sit in the collapsed details but stay in the DOM');
    assert.equal(b.tagName, 'BUTTON');
    assert.equal(b.getAttribute('aria-disabled'), 'true');
    assert.equal(b.hasAttribute('disabled'), false);
    const why = env.document.getElementById(b.getAttribute('aria-describedby'));
    assert.ok(why && why.textContent.includes('dormant'), 'describedby resolves to visible reason text');
    expand(env, 'm2mini');
    assert.equal(b.closest('[data-cicd-pool-details]').hasAttribute('hidden'), false, 'expanded: controls are reachable');
    b.focus();
    assert.equal(env.document.activeElement, b, 'aria-disabled control stays focusable');
    const cmd = card(env, 'm2mini').querySelector('[data-cicd-pool-command]');
    assert.equal(cmd.textContent, 'aiteamforge ci enable');
    assert.ok(card(env, 'm2mini').querySelector('[data-cicd-pool-copy]'));
    b.click();
    await settle();
    assert.equal(f.calls.length, 0, 'click guard blocks the aria-disabled control');
    assert.equal(dialog(env), null);
});

test('non-dormant Enable (unknown capability does not block) and Resume send the right bodies', async () => {
    const f = mkFetch();
    const env = setup(fixture('mixed'), f);
    const en = btn(env, 'm2mini', 'enable');
    assert.equal(en.hasAttribute('aria-disabled'), false, 'unknown capability does not block enrolment');
    en.click();
    await settle();
    assert.equal(f.calls.length, 1);
    assert.equal(f.calls[0].url, '/api/ci-pool/machines/m2mini');
    assert.equal(f.calls[0].init.method, 'PUT');
    assert.deepEqual(f.calls[0].body, { enabled: true });
    btn(env, 'm1mini', 'resume').click();
    await settle();
    assert.deepEqual(f.calls[1].body, { paused: false });
    // resuming (enabled, unpaused): Pause stays reachable and enabled; there is no Resume to offer
    assert.equal(btn(env, 'm3pro', 'resume'), null);
    const r = btn(env, 'm3pro', 'pause');
    assert.equal(r.hasAttribute('aria-disabled'), false);
});

test('PR #1101 r1: every enabled+unpaused report shape (derive -> render) has a focusable, enabled Pause', () => {
    const { deriveMachineState } = require('../lib/ci-pool-derive');
    const NOW = Date.UTC(2026, 9, 7, 18, 0, 0);
    const slot = (state) => ({ os: 'Linux', index: 1, state, assignmentId: null });
    const rep = (over) => Object.assign({ receivedAt: NOW - 5000, slots: [slot('idle')], capacity: null }, over);
    const reports = {
        none: null,
        'stale poll': rep({ receivedAt: NOW - 600000 }),
        'all slots broken': rep({ slots: [slot('broken')] }),
        'empty slots': rep({ slots: [] }),
        'marker paused': rep({ pauseMarker: 'paused' }),
        'marker draining': rep({ pauseMarker: 'draining' }),
        'marker resuming': rep({ pauseMarker: 'resuming' }),
        'marker corrupt': rep({ pauseMarker: 'corrupt' }),
        healthy: rep({}),
    };
    const flags = [
        { enabled: true, paused: false, want: 'pause' },
        { enabled: true, paused: true, want: 'resume' },
        { enabled: false, paused: false, want: 'enable' },
        { enabled: false, paused: true, want: 'enable' },
    ];
    for (const [rname, r] of Object.entries(reports)) {
        for (const fl of flags) {
            const m = { enabled: fl.enabled, paused: fl.paused, pausedBy: null, pausedAt: null, pauseReason: null, hasKey: true,
                capacity: null, slots: r ? r.slots : null, lastPollAt: r ? new Date(r.receivedAt).toISOString() : null,
                pauseMarker: r && r.pauseMarker ? r.pauseMarker : null, pauseDrift: null };
            const d = deriveMachineState(m, r, { nowMs: NOW, pollStaleMs: 30000 });
            m.state = d.state; m.stateReason = d.reason; m.capability = 'unknown';
            const env = setup({ schemaVersion: 1, serverTime: new Date(NOW).toISOString(), machines: { mx: m }, assignments: [] });
            const c = card(env, 'mx');
            const label = rname + ' enabled=' + fl.enabled + ' paused=' + fl.paused;
            assert.equal(c.getAttribute('data-cicd-pool-state'), d.state, label);
            if (fl.enabled && !fl.paused && d.state === 'resuming') {
                assert.equal(r.pauseMarker, 'resuming', label + ': resuming only on the host marker');
            }
            const b = c.querySelector('[data-cicd-pool-action]');
            assert.equal(b.getAttribute('data-cicd-pool-action'), fl.want, label);
            if (fl.want === 'pause') {
                assert.equal(b.hasAttribute('aria-disabled'), false, label + ': Pause is never aria-disabled');
                assert.equal(b.disabled, false, label);
            }
        }
    }
});

test('Pause: confirm dialog copy, posts exactly once with the right body, announces, emits changed', async () => {
    const f = mkFetch();
    const env = setup(fixture('mixed'), f);
    let changed = 0;
    env.el.addEventListener('cicd-pool:changed', () => { changed++; });
    btn(env, 'm4mini', 'pause').click();
    const d = dialog(env);
    assert.ok(d, 'role=dialog opens');
    assert.equal(d.getAttribute('aria-modal'), 'true');
    assert.ok(d.textContent.includes('Jobs in progress finish; none are cancelled.'));
    assert.equal(f.calls.length, 0, 'opening the dialog sends nothing');
    d.querySelector('[data-cicd-pool-reason-input]').value = 'disk cleanup';
    d.querySelector('[data-cicd-pool-dlg="confirm"]').click();
    d.querySelector('[data-cicd-pool-dlg="confirm"]') && d.querySelector('[data-cicd-pool-dlg="confirm"]').click();
    await settle();
    assert.equal(f.calls.length, 1, 'double click posts once');
    assert.equal(f.calls[0].url, '/api/ci-pool/machines/m4mini');
    assert.deepEqual(f.calls[0].body, { paused: true, reason: 'disk cleanup' });
    assert.equal(dialog(env), null, 'dialog closes on success');
    assert.match(env.el.querySelector('[role="status"]').textContent, /m4mini: pause applied/);
    assert.equal(changed, 1);
});

test('409 wouldStrand requires a second confirmation, then re-PUTs with confirm:true', async () => {
    const f = mkFetch([{ status: 409, data: { wouldStrand: true, machine: 'm1mini', action: 'pause', error: 'last' } }, { status: 200, data: {} }]);
    const env = setup(fixture('draining'), f);
    btn(env, 'm1mini', 'pause').click();
    dialog(env).querySelector('[data-cicd-pool-dlg="confirm"]').click();
    await settle();
    assert.equal(f.calls.length, 1);
    assert.deepEqual(f.calls[0].body, { paused: true });
    const d = dialog(env);
    assert.ok(d, 'dialog stays open for the second confirmation');
    assert.match(d.textContent, /last available machine/);
    assert.match(d.textContent, /queued jobs will wait until one is resumed/);
    assert.doesNotMatch(d.textContent, /billing/i);
    assert.equal(f.calls.length, 1, 'no second PUT until the operator confirms');
    assert.ok(d.contains(env.document.activeElement), 'focus stays inside the dialog');
    d.querySelector('[data-cicd-pool-dlg="strand"]').click();
    await settle();
    assert.equal(f.calls.length, 2);
    assert.deepEqual(f.calls[1].body, { paused: true, confirm: true });
    assert.equal(dialog(env), null);
});

test('declining the second confirmation sends nothing more', async () => {
    const f = mkFetch([{ status: 409, data: { wouldStrand: true } }]);
    const env = setup(fixture('draining'), f);
    btn(env, 'm1mini', 'pause').click();
    dialog(env).querySelector('[data-cicd-pool-dlg="confirm"]').click();
    await settle();
    dialog(env).querySelector('[data-cicd-pool-dlg="cancel"]').click();
    await settle();
    assert.equal(f.calls.length, 1);
    assert.equal(dialog(env), null);
});

test('dialog: focus moves in, Escape closes, focus returns to the invoker', async () => {
    const env = setup(fixture('mixed'));
    expand(env, 'm4mini');
    const inv = btn(env, 'm4mini', 'pause');
    inv.focus();
    inv.click();
    const d = dialog(env);
    assert.ok(d.contains(env.document.activeElement), 'focus moved into the dialog');
    d.querySelector('[data-cicd-pool-dlg="cancel"]').dispatchEvent(
        new env.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    assert.equal(dialog(env), null, 'Escape closes');
    assert.equal(env.document.activeElement, btn(env, 'm4mini', 'pause'), 'focus returned to the invoker');
});

test('XACA-1492-011: a successful pause whose refresh already replaced the invoker lands focus on the card\'s new action', async () => {
    const f = mkFetch();
    const env = setup(fixture('mixed'), f);
    expand(env, 'm4mini');
    const inv = btn(env, 'm4mini', 'pause');
    inv.focus();
    inv.click();
    const d = dialog(env);
    assert.ok(d.contains(env.document.activeElement), 'focus moved into the dialog');
    // A poll lands while the dialog is open: the machine now reads paused, so the card is rebuilt and the
    // Pause invoker is replaced by Resume (focus is in the dialog, so no in-card refocus applies).
    const paused = fixture('mixed', (b) => { b.machines.m4mini.paused = true; });
    env.api.render(paused, env.el, env.opts);
    assert.equal(inv.isConnected, false, 'the invoker node was replaced by the refresh');
    assert.equal(btn(env, 'm4mini', 'pause'), null, 'no Pause control remains to restore to');
    d.querySelector('[data-cicd-pool-dlg="confirm"]').click();
    await settle();
    assert.equal(f.calls.length, 1);
    assert.equal(dialog(env), null, 'dialog closed');
    // closeDialog could not restore focus (invoker gone); the dialog is removed so focus is on body.
    assert.equal(env.document.activeElement, env.document.body, 'focus is lost until the post-write refresh renders');
    env.api.render(paused, env.el, env.opts);   // the refresh that follows the successful write
    const resume = btn(env, 'm4mini', 'resume');
    assert.ok(resume, 'the card now offers Resume');
    assert.equal(env.document.activeElement, resume, 'focus lands on the new action, not body or the detached invoker');
});

test('failures and 401 are announced; nothing throws', async () => {
    const f = mkFetch([{ status: 401, data: { error: 'unauthorized' } }, { status: 500, data: { error: 'boom' } }]);
    const env = setup(fixture('mixed'), f);
    btn(env, 'm2mini', 'enable').click();
    await settle();
    assert.match(env.el.querySelector('[role="status"]').textContent, /admin unlock/);
    btn(env, 'm2mini', 'enable').click();
    await settle();
    assert.match(env.el.querySelector('[role="status"]').textContent, /failed \(HTTP 500\)/);
    const rej = setup(fixture('mixed'), async () => { throw new Error('net down'); });
    btn(rej, 'm2mini', 'enable').click();
    await settle();
    assert.match(rej.el.querySelector('[role="status"]').textContent, /net down/);
});

test('repeated render is idempotent: same nodes, no duplicates, focus and dialog preserved', () => {
    const env = setup(fixture('mixed'));
    const before = card(env, 'm4mini');
    env.api.render(fixture('mixed'), env.el, env.opts);
    assert.equal(card(env, 'm4mini'), before, 'unchanged card node is untouched');
    assert.equal(env.el.querySelectorAll('[data-cicd-pool-machine-card]').length, 6);
    assert.equal(env.el.querySelectorAll('[data-cicd-pool-root]').length, 1);
    expand(env, 'm4mini');
    const b = btn(env, 'm4mini', 'pause');
    b.focus();
    const changed = fixture('mixed', (d) => { d.machines.m4mini.capacity.load1 = 3.3; });
    env.api.render(changed, env.el, env.opts);
    const active = env.document.activeElement;
    assert.equal(active.getAttribute('data-cicd-pool-action'), 'pause');
    assert.equal(active.getAttribute('data-cicd-pool-machine'), 'm4mini', 'focus survives a card re-render');
    assert.match(card(env, 'm4mini').textContent, /3\.3/);
    btn(env, 'm4mini', 'pause').click();
    env.api.render(changed, env.el, env.opts);
    assert.ok(dialog(env), 'an open dialog survives a refresh');
    // machine removed => card removed
    env.api.render(fixture('draining'), env.el, env.opts);
    assert.equal(env.el.querySelectorAll('[data-cicd-pool-machine-card]').length, 2);
});

test('null / missing / malformed poolBody renders nothing and hides the container', () => {
    const env = setup(fixture('mixed'));
    [null, undefined, {}, { machines: 'x' }].forEach((b) => {
        env.api.render(b, env.el, env.opts);
        assert.equal(env.el.innerHTML, '');
        assert.equal(env.el.hidden, true);
        env.api.render(fixture('mixed'), env.el, env.opts);
        assert.equal(env.el.hidden, false);
    });
});

test('css: tokens only, no raw hex, no looping animation, reduced-motion respected, focus-visible', () => {
    assert.ok(fs.existsSync(POOL_CSS), 'lcars-ci-pool.css must exist');
    const css = fs.readFileSync(POOL_CSS, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');
    assert.ok(!/#[0-9a-fA-F]{3,8}\b/.test(css), 'no raw hex');
    assert.ok(!/@keyframes|infinite/.test(css), 'no looping animation');
    assert.match(css, /prefers-reduced-motion/);
    assert.match(css, /:focus-visible/);
});

test('wiring: dashboard has both containers in order plus asset tags; cicd.js polls /api/ci-pool', () => {
    const html = fs.readFileSync(DASHBOARD_HTML, 'utf8');
    const iSummary = html.indexOf('id="cicd-summary"'), iPool = html.indexOf('id="cicd-pool"');
    const iQueue = html.indexOf('id="cicd-queue"'), iContent = html.indexOf('id="cicd-content"');
    assert.ok(iSummary > 0 && iPool > iSummary && iQueue > iPool && iContent > iQueue, 'summary, pool, queue, then runners content (XACA-1476)');
    ['shared/css/lcars-ci-pool.css', 'shared/css/lcars-ci-queue.css', 'shared/js/lcars-ci-pool.js', 'shared/js/lcars-ci-queue.js']
        .forEach((a) => assert.match(html, new RegExp(a.replace(/[./]/g, '\\$&') + '\\?v=\\d{8}[a-z]'), a));
    assert.match(fs.readFileSync(CICD_JS, 'utf8'), /\/api\/ci-pool/);
});

test('cicd.js refresh() feeds both modules, hides on 404, and refreshes after a write', async () => {
    const dom = new JSDOM('<!doctype html><html><body><div class="lcars-section active" data-section="cicd">' +
        '<div id="cicd-summary"></div><div id="cicd-pool"></div><div id="cicd-queue"></div><div id="cicd-content"></div></div></body></html>',
    { runScripts: 'outside-only', url: 'http://localhost/' });
    const w = dom.window;
    const seen = { pool: 0, queue: 0 };
    w.LCARSCIPool = { render(b, el) { seen.pool++; el.hidden = false; el.textContent = 'pool'; } };
    w.LCARSCIQueue = { render(b, el) { seen.queue++; el.hidden = false; el.textContent = 'queue'; } };
    const urls = [];
    let poolStatus = 200;
    w.fetch = async (u) => {
        urls.push(u);
        if (u === '/api/ci-pool') return { ok: poolStatus === 200, status: poolStatus, json: async () => fixture('mixed') };
        return { ok: false, status: 404, json: async () => ({}) };
    };
    w.eval(fs.readFileSync(CICD_JS, 'utf8'));
    await settle();
    assert.ok(urls.includes('/api/ci-pool'));
    assert.deepEqual(seen, { pool: 1, queue: 1 });
    poolStatus = 404;
    await w.LCARSCICD.refresh();
    assert.equal(w.document.getElementById('cicd-pool').hidden, true);
    assert.equal(w.document.getElementById('cicd-pool').innerHTML, '');
    assert.equal(w.document.getElementById('cicd-queue').hidden, true);
    const n = urls.length;
    w.document.getElementById('cicd-pool').dispatchEvent(new w.CustomEvent('cicd-pool:changed', { bubbles: true }));
    await settle();
    assert.ok(urls.length > n, 'a successful write triggers an immediate refresh');
});

// XACA-1444-005 checklist gap: "an old payload (pre-XACA-1444, no state/capability/noCapacity/queueAge) renders as before".
test('legacy v1 body (no derived fields) renders every machine without throwing; a missing state is never shown as healthy', () => {
    const legacy = fixture('mixed', (d) => {
        for (const k of ['noCapacity', 'queueAge', 'queueAgeThresholdSec']) delete d[k];
        for (const m of Object.values(d.machines)) { delete m.state; delete m.stateReason; delete m.capability; }
    });
    const env = setup(legacy);
    const cards = env.el.querySelectorAll('[data-cicd-pool-machine-card]');
    assert.equal(cards.length, Object.keys(legacy.machines).length, 'one card per machine');
    Array.from(cards).forEach((c) => {
        assert.notEqual(c.getAttribute('data-cicd-pool-state'), 'enabled', 'a missing state is not rendered as healthy');
    });
});

// ---- XACA-1579-002/003: Dispatcher slots (JIT) rows -----------------------------------------------------
function slotRowsFor(slots, assignments) {
    const d = fixture('mixed', (x) => { x.machines.m1mini.slots = slots; x.assignments = assignments || []; });
    const view = setup(d);
    const out = {};
    Array.from(card(view, 'm1mini').querySelectorAll('[data-cicd-pool-capacity] > div')).forEach((row) => {
        const label = row.querySelector('dt').textContent;
        if (/ slots \(\d+\)$/.test(label)) out[label] = row.querySelector('dd').textContent;
    });
    return { rows: out, text: card(view, 'm1mini').querySelector('[data-cicd-pool-capacity]').textContent, view };
}
const sl = (os, index, state, assignmentId) => ({ os, index, state, assignmentId: assignmentId || null });
const asg = (id, state, boundJob) => ({ id, state, boundJob: boundJob || null });

test('slots split per OS: M1Mini 4 Linux (3 idle + 1 reserved) and 1 macOS idle', () => {
    const r = slotRowsFor([sl('Linux', 1, 'busy', 'a1'), sl('Linux', 2, 'idle'), sl('Linux', 3, 'idle'), sl('Linux', 4, 'idle'), sl('macOS', 1, 'idle')],
        [asg('a1', 'started')]);
    assert.deepEqual(r.rows, {
        'Linux slots (4)': '3 idle · 1 reserved · 0 running',
        'macOS slots (1)': '1 idle · 0 reserved · 0 running'
    });
    assert.match(r.text, /Dispatcher slots \(JIT\)/);
    assert.ok(!/\d+ busy \/ \d+ idle/.test(r.text), 'the old mixed-OS busy/idle line is gone');
});

test('slots legend is visible text and its rows carry the classes the stylesheet styles', () => {
    const r = slotRowsFor([sl('Linux', 1, 'busy', 'a1'), sl('macOS', 1, 'idle')], [asg('a1', 'started')]);
    const cap = card(r.view, 'm1mini').querySelector('[data-cicd-pool-capacity]');
    // "reserved" must be explained on screen, not only in a title= tooltip (keyboard/touch/AT never see those).
    assert.match(cap.querySelector('.cicd-pool-hint').textContent, /Reserved = runner launched, not yet running a job\./);
    assert.equal(cap.querySelectorAll('.cicd-pool-slots-head').length, 1);
    assert.equal(cap.querySelectorAll('.cicd-pool-slot-os').length, 2, 'one nested row per OS');
    const css = fs.readFileSync(POOL_CSS, 'utf8');
    ['.cicd-pool-hint {', '.cicd-pool-slots-head dd {', '.cicd-pool-slot-os dt {'].forEach((sel) =>
        assert.ok(css.includes(sel), 'lcars-ci-pool.css defines ' + sel));
});

test('1583-009: the reserved tooltip matches the hint (runner launched, never "registered")', () => {
    const r = slotRowsFor([sl('Linux', 1, 'busy', 'a1')], [asg('a1', 'delivered')]);
    const tips = Array.from(card(r.view, 'm1mini').querySelectorAll('[data-cicd-pool-capacity] span[title]'))
        .filter((s) => /\breserved\b/.test(s.textContent));
    assert.equal(tips.length, 1, 'one tooltip span wraps the reserved count');
    const tip = tips[0].getAttribute('title');
    assert.equal(tip, 'reserved: runner launched for this slot, no job running on it yet');
    // A delivered assignment's runner has not registered yet, so "registered" would be false here.
    assert.ok(!/registered/i.test(tip), tip);
});

test('all five slot states are accounted for and the printed counts sum to the OS total', () => {
    const r = slotRowsFor([sl('Linux', 1, 'idle'), sl('Linux', 2, 'starting', 'a2'), sl('Linux', 3, 'busy', 'a3'),
        sl('Linux', 4, 'cleaning', 'a4'), sl('Linux', 5, 'broken'), sl('Linux', 6, 'busy', 'a6')],
        [asg('a2', 'delivered'), asg('a3', 'started'), asg('a6', 'running', { id: 1 })]);
    assert.equal(r.rows['Linux slots (6)'], '1 idle · 1 reserved · 1 running · 1 starting · 1 cleaning · 1 broken');
    const sum = r.rows['Linux slots (6)'].split(' · ').reduce((n, p) => n + parseInt(p, 10), 0);
    assert.equal(sum, 6, 'every slot lands in exactly one bucket');
    const warn = card(r.view, 'm1mini').querySelector('.cicd-warn');
    assert.ok(warn && /1 broken/.test(warn.textContent), 'broken carries the warn class');
});

test('starting/cleaning/broken are omitted when zero', () => {
    const r = slotRowsFor([sl('Linux', 1, 'idle')]);
    assert.equal(r.rows['Linux slots (1)'], '1 idle · 0 reserved · 0 running');
});

test('busy slot: assignment started -> reserved, running -> running (join by assignmentId)', () => {
    const slots = [sl('macOS', 1, 'busy', 'x'), sl('macOS', 2, 'busy', 'y')];
    const r = slotRowsFor(slots, [asg('x', 'started'), asg('y', 'running', { id: 7 })]);
    assert.equal(r.rows['macOS slots (2)'], '0 idle · 1 reserved · 1 running');
    const both = slotRowsFor(slots, [asg('x', 'started'), asg('y', 'started')]);
    assert.equal(both.rows['macOS slots (2)'], '0 idle · 2 reserved · 0 running');
});

test('busy slot without a matching assignment is "busy (unknown)", never guessed into running', () => {
    const r = slotRowsFor([sl('Linux', 1, 'busy', 'gone'), sl('Linux', 2, 'busy', null)], [asg('other', 'running', { id: 1 })]);
    assert.equal(r.rows['Linux slots (2)'], '0 idle · 0 reserved · 0 running · 2 busy (unknown)');
});

test('an OS with zero slots gets no row; no slots at all renders a dash', () => {
    const r = slotRowsFor([sl('Linux', 1, 'idle')]);
    assert.deepEqual(Object.getOwnPropertyNames(r.rows), ['Linux slots (1)']);
    assert.deepEqual(slotRowsFor([]).rows, {});
    const nullSlots = slotRowsFor(null);
    assert.deepEqual(nullSlots.rows, {});
    assert.ok(card(nullSlots.view, 'm1mini').querySelectorAll('[aria-label="not reported"]').length >= 1);
});

test('slot OS from the payload is escaped', () => {
    const r = slotRowsFor([sl('<img src=x onerror=1>', 1, 'idle')]);
    assert.equal(card(r.view, 'm1mini').querySelector('[data-cicd-pool-capacity] img'), null);
});

// ---- XACA-1579-006 adversarial (Thok): slot state x assignment state matrix -------------------------------
test('1579-006: every busy-slot x assignment-state combination lands in exactly one bucket (sum == total)', () => {
    const asgStates = ['pending', 'delivered', 'started', 'running', 'completed', 'failed', 'expired', 'cancelled', 'lost', 'bogus', undefined];
    const expectBucket = { delivered: 'reserved', started: 'reserved', running: 'running' };
    asgStates.forEach((as) => {
        [null, { id: 9 }].forEach((bj) => {
            const r = slotRowsFor([sl('Linux', 1, 'busy', 'a')], [asg('a', as, bj)]);
            const row = r.rows['Linux slots (1)'];
            const sum = row.split(' · ').reduce((n, p) => n + parseInt(p, 10), 0);
            assert.equal(sum, 1, as + '/' + !!bj + ' -> ' + row);
            let want = expectBucket[as] || 'busy (unknown)';
            if (as === 'started' && bj) want = 'running';
            assert.match(row, new RegExp('1 ' + want.replace(/[()]/g, '\\$&')), as + '/' + !!bj + ' -> ' + row);
        });
    });
    ['idle', 'starting', 'cleaning', 'broken', 'weird', undefined, null, 42].forEach((st) => {
        const r = slotRowsFor([{ os: 'Linux', index: 1, state: st, assignmentId: 'a' }], [asg('a', 'running', { id: 1 })]);
        const row = r.rows['Linux slots (1)'];
        assert.equal(row.split(' · ').reduce((n, p) => n + parseInt(p, 10), 0), 1, String(st) + ' -> ' + row);
    });
});

test('1579-006: assignmentId 0 / prototype-ish ids / malformed entries do not throw or miscount', () => {
    const r = slotRowsFor([sl('Linux', 1, 'busy', 0), { os: 'Linux', index: 2, state: 'busy', assignmentId: '__proto__' },
        { os: 'Linux', index: 3, state: 'busy', assignmentId: 'constructor' }, null, undefined, {}],
        [asg(0, 'running', { id: 1 }), null, undefined, { state: 'running' }, asg('constructor', 'started')]);
    const labels = Object.getOwnPropertyNames(r.rows);
    assert.ok(labels.length >= 1, JSON.stringify(r.rows));
    let grand = 0;
    labels.forEach((k) => {
        const total = parseInt(k.match(/\((\d+)\)/)[1], 10);
        grand += total;
        assert.equal(r.rows[k].split(' · ').reduce((n, p) => n + parseInt(p, 10), 0), total, k + ' -> ' + r.rows[k]);
    });
    assert.equal(grand, 6, 'null/undefined/{} slots are still counted exactly once each');
});

test('1579-006: rendering the same payload twice does not rebuild the card (signature contract intact)', () => {
    const d = fixture('mixed', (x) => { x.machines.m1mini.slots = [sl('Linux', 1, 'busy', 'a'), sl('macOS', 1, 'idle')]; x.assignments = [asg('a', 'started')]; });
    const env = setup(d);
    const first = card(env, 'm1mini');
    env.api.render(d, env.el, env.opts);
    assert.equal(card(env, 'm1mini'), first, 'same node after identical re-render');
    const d2 = JSON.parse(JSON.stringify(d)); d2.assignments = [asg('a', 'running', { id: 3 })];
    env.api.render(d2, env.el, env.opts);
    assert.match(card(env, 'm1mini').querySelector('[data-cicd-pool-capacity]').textContent, /Linux slots \(1\)\s*0 idle · 0 reserved · 1 running/,
        'an assignment-only change (slot unchanged) must refresh the slot row');
});

test('1579-016: an assignment-only change also refreshes the slot row of an EXPANDED card', () => {
    const d = fixture('mixed', (x) => { x.machines.m1mini.slots = [sl('Linux', 1, 'busy', 'a'), sl('macOS', 1, 'idle')]; x.assignments = [asg('a', 'started')]; });
    const env = setup(d);
    expand(env, 'm1mini');
    assert.equal(card(env, 'm1mini').querySelector('[data-cicd-pool-toggle]').getAttribute('aria-expanded'), 'true');
    const d2 = JSON.parse(JSON.stringify(d)); d2.assignments = [asg('a', 'running', { id: 3 })];
    env.api.render(d2, env.el, env.opts);
    const c = card(env, 'm1mini');
    assert.equal(c.querySelector('[data-cicd-pool-toggle]').getAttribute('aria-expanded'), 'true', 'still expanded after the poll');
    assert.match(c.querySelector('[data-cicd-pool-capacity]').textContent, /Linux slots \(1\)\s*0 idle · 0 reserved · 1 running/,
        'the expanded render path must see the new assignments too');
});

test('1579-006: other capacity rows survive the slots rewrite', () => {
    const env = setup(fixture('mixed'));
    const t = card(env, 'm4mini').querySelector('[data-cicd-pool-capacity]').textContent;
    ['VM CPUs', 'VM memory', 'CI capability'].forEach((l) => assert.ok(t.includes(l), l));
});

// ---- XACA-2078: swap used/total with %, exhaustion flag, honest threshold labels -----------------------
// The 'mixed' fixture's machines are LEGACY agents (no capacity.memPressureLevel). The ratio gate and its row
// apply only to pressure-reporting agents, so pfix() makes m4mini one; legacy rows are tested separately below.
const pfix = (mut) => fixture('mixed', (d) => { d.machines.m4mini.capacity.memPressureLevel = 1; if (mut) mut(d); });
const GIB = 1073741824;
// gib() joins number and unit with a NO-BREAK SPACE (keeps "3.8 GiB" on one line); compare on plain spaces.
const plain = (n) => n.textContent.replace(/\u00a0/g, ' ');
function swapRow(env, id) {
    const rows = Array.from(card(env, id).querySelectorAll('[data-cicd-pool-capacity] > div'));
    const r = rows.find((d) => d.querySelector('dt').textContent === 'Swap used / total');
    assert.ok(r, 'swap row present');
    return r.querySelector('dd');
}

test('2078: swap shows used / total (NN%) when total is positive, unflagged under the limit', () => {
    const env = setup(pfix((d) => { Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 8 * GIB, swapTotalBytes: 32 * GIB }); }));
    const dd = swapRow(env, 'm4mini');
    assert.match(plain(dd), /8\.0 GiB \/ 32\.0 GiB \(25%\)/);
    assert.equal(dd.querySelector('[data-cicd-pool-swap-flag]'), null);
    assert.ok(!/nearly exhausted/.test(plain(dd)));
});

test('2078: swap at/over swapUsedRatio is flagged with visible text, not colour alone (m4mini 29.96/31.14 GB)', () => {
    const env = setup(pfix((d) => { Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 29.96e9, swapTotalBytes: 31.14e9 }); }));
    const f = swapRow(env, 'm4mini').querySelector('[data-cicd-pool-swap-flag]');
    assert.ok(f, 'flag element rendered');
    assert.match(plain(f), /\(96\.2%\) — nearly exhausted/);
    assert.ok(f.classList.contains('cicd-pool-swap-warn'));
    assert.ok(fs.readFileSync(POOL_CSS, 'utf8').includes('.cicd-pool-swap-warn {'), 'stylesheet styles the flag');
});

test('2078: a just-under ratio never displays as the limit (floored), and a lower configured ratio flags', () => {
    const under = setup(pfix((d) => { Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 0.8996 * 1e10, swapTotalBytes: 1e10 }); }));
    assert.match(plain(swapRow(under, 'm4mini')), /\(89\.9%\)/);
    assert.equal(swapRow(under, 'm4mini').querySelector('[data-cicd-pool-swap-flag]'), null);
    const lower = setup(pfix((d) => {
        d.config.thresholds.swapUsedRatio = 0.5;
        Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 6 * GIB, swapTotalBytes: 10 * GIB });
    }));
    assert.ok(swapRow(lower, 'm4mini').querySelector('[data-cicd-pool-swap-flag]'), 'flag follows config.thresholds.swapUsedRatio');
    assert.match(plain(swapRow(lower, 'm4mini')), /Refuses at ≥ 50% of swap used/);
});

test('2078: a swap-exhausted refusal flags even when no total is reported; no total shows used only', () => {
    const env = setup(pfix((d) => {
        const m = d.machines.m4mini;
        delete m.capacity.swapTotalBytes;
        m.capacity.swapUsedBytes = 2 * GIB;
        m.eligibility = { eligible: false, reasons: ['swap-exhausted'], checks: [] };
    }));
    const dd = swapRow(env, 'm4mini');
    assert.ok(dd.querySelector('[data-cicd-pool-swap-flag]'));
    assert.match(plain(dd), /^2\.0 GiB — nearly exhausted/);
    assert.ok(!/\//.test(plain(dd.querySelector('[data-cicd-pool-swap-flag]'))), 'no "/ total" without a total');
});

test('2078: the absolute swapUsedBytes threshold is labelled from config.thresholdNotes', () => {
    const env = setup(pfix());
    const lim = swapRow(env, 'm4mini').querySelector('[data-cicd-pool-swap-limit]');
    assert.equal(plain(lim), 'Refuses at ≥ 90% of swap used; absolute limit 2.8 GiB not applied (legacy agents only)');
    const noNote = setup(pfix((d) => { delete d.config.thresholdNotes; }));
    assert.equal(plain(swapRow(noNote, 'm4mini').querySelector('[data-cicd-pool-swap-limit]')),
        'Refuses at ≥ 90% of swap used; absolute limit 2.8 GiB', 'no note -> no invented label');
});

test('2078: swap-exhausted refusal line formats measured/limit as percentages', () => {
    const env = setup(pfix((d) => {
        d.machines.m4mini.eligibility = { eligible: false, reasons: ['swap-exhausted'],
            checks: [{ reason: 'swap-exhausted', measured: 29.96e9 / 31.14e9, limit: 0.9 }] };
    }));
    const li = card(env, 'm4mini').querySelector('[data-cicd-pool-refusal-reason="swap-exhausted"]');
    assert.equal(plain(li), 'swap nearly exhausted: 96.2% vs limit 90% (swap-exhausted)');
});

test('2078: hostile threshold note is inert text', () => {
    const env = setup(pfix((d) => { d.config.thresholdNotes.swapUsedBytes = '<img src=x onerror=window.pwned=1>'; }));
    const lim = swapRow(env, 'm4mini').querySelector('[data-cicd-pool-swap-limit]');
    assert.equal(lim.querySelector('img'), null);
    assert.equal(env.window.pwned, undefined);
});

// UX gate round 1 (PR #1525, XACA-2078-009/011/012): the row describes the gate THIS host is on, with per-host
// overrides merged over the pool config exactly like the server's effectiveThresholds().
test('2078: a LEGACY agent row shows only its absolute limit and flags on swap-high, never the ratio gate', () => {
    const env = setup(fixture('mixed', (d) => { Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 2.4 * GIB, swapTotalBytes: 2.5 * GIB }); }));
    const dd = swapRow(env, 'm4mini');
    assert.equal(dd.querySelector('[data-cicd-pool-swap-flag]'), null, '96% of a small swap file is still eligible for a legacy agent');
    assert.equal(plain(dd.querySelector('[data-cicd-pool-swap-limit]')), 'Refuses at ≥ 2.8 GiB swap used (legacy agent: absolute limit)');
    assert.ok(!/%\s+of swap used/.test(plain(dd)), 'no ratio hint for a legacy agent');
    const over = setup(fixture('mixed', (d) => { Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 3 * GIB, swapTotalBytes: 4 * GIB }); }));
    assert.match(plain(swapRow(over, 'm4mini').querySelector('[data-cicd-pool-swap-flag]')), /— over limit$/);
});

test('2078: per-machine threshold overrides win over the pool config in the swap row (m4mini 10.2 GB, ratio 0.5)', () => {
    const env = setup(pfix((d) => {
        d.machines.m4mini.thresholds = { swapUsedRatio: 0.5, swapUsedBytes: 10.2e9 };
        Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 6 * GIB, swapTotalBytes: 10 * GIB });
    }));
    const dd = swapRow(env, 'm4mini');
    assert.ok(dd.querySelector('[data-cicd-pool-swap-flag]'), '60% is over the per-host 50% limit');
    assert.equal(plain(dd.querySelector('[data-cicd-pool-swap-limit]')), 'Refuses at ≥ 50% of swap used; absolute limit 9.5 GiB not applied (legacy agents only)');
    const legacy = setup(fixture('mixed', (d) => {
        d.machines.m4mini.thresholds = { swapUsedBytes: 10.2e9 };
        Object.assign(d.machines.m4mini.capacity, { swapUsedBytes: 4 * GIB, swapTotalBytes: 8 * GIB });
    }));
    assert.equal(swapRow(legacy, 'm4mini').querySelector('[data-cicd-pool-swap-flag]'), null, '4 GiB is under the per-host 9.5 GiB');
    const bad = setup(pfix((d) => { d.machines.m4mini.thresholds = { swapUsedRatio: 'x' }; }));
    assert.match(plain(swapRow(bad, 'm4mini').querySelector('[data-cicd-pool-swap-limit]')), /^Refuses at ≥ 90% of swap used/, 'non-numeric override falls back');
});
