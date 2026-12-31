//
//  test-xaca-1869-terminal-routing-render.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 DoubleNode.com. All rights reserved.
//

/**
 * Node-native headless coverage for the XACA-1869 TERMINAL ROUTING block in lcars.js
 * (SETTINGS > TEAM CONFIG > Terminals). Same harness as
 * test-xaca-1485-release-leads-render.js: extract the marked block, run it in a vm
 * sandbox with stubbed document/apiFetch/apiUrl/CONFIG/setTimeout.
 *
 * Covers: chip/COORDINATOR mutual exclusion, the lane lock, the team banner (server
 * warnings and the client fallback), inline 400/409 errors, the transient "Saved",
 * and fail-closed loading.
 *
 * Usage: node --test lcars-ui/tests/test-xaca-1869-terminal-routing-render.js
 */

'use strict';

var test   = require('node:test');
var assert = require('node:assert/strict');
var path   = require('path');
var fs     = require('fs');
var vm     = require('vm');

var SRC = fs.readFileSync(path.join(__dirname, '../js/lcars.js'), 'utf8');

var START_MARKER = '// =============================================================================\n// TERMINAL ROUTING — XACA-1869';
var END_MARKER   = '// =============================================================================\n// BOARD SETTINGS — XACA-1083-005';

function extractSrc() {
    var start = SRC.indexOf(START_MARKER);
    assert.ok(start !== -1, 'Could not locate TERMINAL ROUTING block start marker in lcars.js');
    var end = SRC.indexOf(END_MARKER, start);
    assert.ok(end !== -1, 'Could not locate BOARD SETTINGS end marker in lcars.js');
    return SRC.slice(start, end);
}
var blockSrc = extractSrc();

var ELEMENT_IDS = [
    'terminal-routing-team-label', 'terminal-routing-banner', 'terminal-routing-banner-list',
    'terminal-routing-list', 'terminal-routing-empty', 'terminal-routing-error-row',
    'terminal-routing-error-text',
];

function makeCollection(arr) {
    var c = { length: arr.length, item: function (i) { return arr[i] || null; } };
    arr.forEach(function (x, i) { c[i] = x; });
    c[Symbol.iterator] = function () { return arr[Symbol.iterator](); };
    return c;
}

function makeElement(id, tag) {
    var kids = [];
    var el = {
        id: id, tagName: tag || 'DIV', disabled: false, onclick: null, onerror: null, type: '',
        className: '', title: '', src: '', alt: '', style: { display: '' }, focusCount: 0, attrs: {},
        innerHTMLWrites: 0,
        appendChild: function (c) { kids.push(c); return c; },
        setAttribute: function (k, v) { el.attrs[k] = String(v); },
        getAttribute: function (k) { return Object.prototype.hasOwnProperty.call(el.attrs, k) ? el.attrs[k] : null; },
        focus: function () { el.focusCount++; },
    };
    var text = '';
    Object.defineProperty(el, 'textContent', {
        get: function () { return text; },
        set: function (v) { text = v; if (v === '') kids.length = 0; },
    });
    Object.defineProperty(el, 'children', { get: function () { return makeCollection(kids); } });
    Object.defineProperty(el, 'innerHTML', {
        get: function () { return ''; },
        set: function () { el.innerHTMLWrites++; },
    });
    el._kids = kids;
    return el;
}

function makeEnv(fetchImpl) {
    var elements = {};
    ELEMENT_IDS.forEach(function (id) { elements[id] = makeElement(id); });
    elements['terminal-routing-banner'].style.display = 'none';
    elements['terminal-routing-error-row'].style.display = 'none';
    var created = [];
    var calls = [];
    var timers = [];
    var sandbox = {
        console: { log: function () {}, warn: function () {}, error: function () {} },
        document: {
            getElementById: function (id) { return Object.prototype.hasOwnProperty.call(elements, id) ? elements[id] : null; },
            createElement: function (tag) { var e = makeElement('dyn', String(tag).toUpperCase()); created.push(e); return e; },
        },
        CONFIG: { team: 'academy' },
        apiUrl: function (p) { return p; },
        apiFetch: function (url, init) { calls.push({ url: url, init: init }); return fetchImpl(url, init, calls.length); },
        setTimeout: function (fn, ms) { timers.push({ fn: fn, ms: ms }); return timers.length; },
        encodeURIComponent: encodeURIComponent,
        JSON: JSON,
    };
    vm.createContext(sandbox);
    vm.runInContext(blockSrc, sandbox, { filename: 'lcars-terminal-routing-extract.js' });
    return { sandbox: sandbox, el: elements, calls: calls, timers: timers, created: created };
}

function resp(status, body) {
    return { ok: status >= 200 && status < 300, status: status, json: function () { return Promise.resolve(body); } };
}
function term(name, roles, co, extra) {
    var t = { name: name, developer: 'Dev ' + name, avatar: name, roles: roles, coordinatorOnly: co,
        session: 'academy-' + name, session_exists: true, state: 'present', lane_windows: 0 };
    if (extra) Object.keys(extra).forEach(function (k) { t[k] = extra[k]; });
    return t;
}
function body(terms, warnings, extra) {
    var b = { team: 'academy', terminals: terms, warnings: warnings || [], warningsAvailable: true };
    if (extra) Object.keys(extra).forEach(function (k) { b[k] = extra[k]; });
    return b;
}
var STANDARD = [term('chancellor', [], true), term('engineering', ['code', 'ui'], false), term('training', ['test', 'code'], false)];

/** GET -> getBody (or a resp); POST -> postImpl(init, url). */
function seeded(getBody, postImpl) {
    return makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.resolve(postImpl(init, url));
        return Promise.resolve(getBody && typeof getBody.json === 'function' ? getBody : resp(200, getBody));
    });
}
function posts(env) { return env.calls.filter(function (c) { return c.init && c.init.method === 'POST'; }); }
function postBody(c) { return JSON.parse(c.init.body); }
function slot(env, name) { return vm.runInContext('_terminalRowEls', env.sandbox)[name]; }
function chip(env, name, kind) { return slot(env, name).controls[kind]; }
function pressed(btn) { return btn.getAttribute('aria-pressed') === 'true'; }
function rows(env) { return env.el['terminal-routing-list']._kids; }
function bannerLines(env) { return env.el['terminal-routing-banner-list']._kids.map(function (li) { return li.textContent; }); }
function okPost(t, extra) {
    var b = { success: true, changed: true, terminal: t, warnings: [], warningsAvailable: true };
    if (extra) Object.keys(extra).forEach(function (k) { b[k] = extra[k]; });
    return resp(200, b);
}
function assertFailClosed(env) {
    assert.equal(rows(env).length, 0, 'no rows render when the load fails');
    assert.equal(env.el['terminal-routing-error-row'].style.display, '');
    assert.match(env.el['terminal-routing-error-text'].textContent, /^Failed to load terminals: /);
    assert.equal(env.el['terminal-routing-banner'].style.display, 'none', 'no banner from unknown data');
    assert.equal(env.el['terminal-routing-empty'].style.display, 'none');
}

// ── wiring ────────────────────────────────────────────────────────────────────

test('TEAM_SCOPED_PREFIXES includes /api/terminal-routing', function () {
    var m = /const TEAM_SCOPED_PREFIXES = \[([\s\S]*?)\];/.exec(SRC);
    assert.ok(m, 'TEAM_SCOPED_PREFIXES not found');
    assert.match(m[1], /'\/api\/terminal-routing'/);
});

test('switching to team-config loads terminal routing', function () {
    var m = /if \(sectionName === 'team-config'\) \{([\s\S]*?)\n    \}/.exec(SRC);
    assert.ok(m, 'team-config section loader not found');
    assert.match(m[1], /loadTerminalRouting\(\);/);
});

test('index.html carries every element id the block reads', function () {
    var html = fs.readFileSync(path.join(__dirname, '../index.html'), 'utf8');
    ELEMENT_IDS.forEach(function (id) { assert.ok(html.indexOf('id="' + id + '"') !== -1, 'missing #' + id); });
});

// ── pure model: mutual exclusion and lane lock ─────────────────────────────────

test('model: a coordinator terminal has every chip unpressed and disabled with a hint', function () {
    var env = seeded(body([]));
    var m = env.sandbox._terminalRowModel(term('chancellor', [], true), false);
    assert.equal(m.coordinator.pressed, true);
    assert.equal(m.coordinator.disabled, false);
    ['code', 'test', 'docs', 'ui'].forEach(function (k) {
        assert.equal(m.chips[k].pressed, false);
        assert.equal(m.chips[k].disabled, true, k + ' must be disabled while COORDINATOR is on');
        assert.match(m.chips[k].title, /Turn COORDINATOR off/);
    });
});

test('model: a worker terminal has its chips pressed and enabled', function () {
    var env = seeded(body([]));
    var m = env.sandbox._terminalRowModel(term('engineering', ['code', 'ui'], false), false);
    assert.equal(m.chips.code.pressed, true);
    assert.equal(m.chips.ui.pressed, true);
    assert.equal(m.chips.test.pressed, false);
    ['code', 'test', 'docs', 'ui'].forEach(function (k) { assert.equal(m.chips[k].disabled, false); });
    assert.equal(m.coordinator.pressed, false);
    assert.equal(m.coordinator.disabled, false);
});

test('model: pending disables every control', function () {
    var env = seeded(body([]));
    var m = env.sandbox._terminalRowModel(term('engineering', ['code'], false), true);
    ['code', 'test', 'docs', 'ui'].forEach(function (k) { assert.equal(m.chips[k].disabled, true); });
    assert.equal(m.coordinator.disabled, true);
});

test('model: a lane lock keeps held roles and COORDINATOR off, but adding a role stays open', function () {
    var env = seeded(body([]));
    var m = env.sandbox._terminalRowModel(term('training', ['test'], false, { lane_windows: 2 }), false);
    assert.equal(m.lanes, 2);
    assert.equal(m.chips.test.disabled, true, 'removing a held role while a lane runs is refused');
    assert.match(m.chips.test.title, /holds 2 orchestrated lane windows/);
    assert.equal(m.chips.code.disabled, false, 'adding a role is still allowed');
    assert.equal(m.coordinator.disabled, true, 'turning COORDINATOR on while a lane runs is refused');
    assert.match(m.coordinator.title, /holds 2 orchestrated lane windows/);
});

test('model: non-integer or non-positive lane_windows is no lane', function () {
    var env = seeded(body([]));
    [0, -1, 1.5, '3', null, true].forEach(function (v) {
        var m = env.sandbox._terminalRowModel(term('training', ['test'], false, { lane_windows: v }), false);
        assert.equal(m.lanes, 0, 'lane_windows=' + JSON.stringify(v));
        assert.equal(m.chips.test.disabled, false);
    });
});

test('next body: COORDINATOR on clears roles in the same request; off sends only the flag', function () {
    var env = seeded(body([]));
    var on = env.sandbox._terminalNextBody(term('engineering', ['code', 'ui'], false), { kind: 'coordinator' });
    assert.deepEqual(JSON.parse(JSON.stringify(on)), { roles: [], coordinatorOnly: true });
    var off = env.sandbox._terminalNextBody(term('chancellor', [], true), { kind: 'coordinator' });
    assert.deepEqual(JSON.parse(JSON.stringify(off)), { coordinatorOnly: false });
});

test('next body: a chip toggles one role and keeps canonical order', function () {
    var env = seeded(body([]));
    var t = term('training', ['test', 'code'], false);
    assert.deepEqual(JSON.parse(JSON.stringify(env.sandbox._terminalNextBody(t, { kind: 'role', role: 'docs' }))), { roles: ['code', 'test', 'docs'] });
    assert.deepEqual(JSON.parse(JSON.stringify(env.sandbox._terminalNextBody(t, { kind: 'role', role: 'test' }))), { roles: ['code'] });
});

test('next body: refused clicks return null (chip on a coordinator, locked chip, unknown role)', function () {
    var env = seeded(body([]));
    assert.equal(env.sandbox._terminalNextBody(term('chancellor', [], true), { kind: 'role', role: 'code' }), null);
    var locked = term('training', ['test'], false, { lane_windows: 1 });
    assert.equal(env.sandbox._terminalNextBody(locked, { kind: 'role', role: 'test' }), null);
    assert.equal(env.sandbox._terminalNextBody(locked, { kind: 'coordinator' }), null);
    assert.equal(env.sandbox._terminalNextBody(term('training', [], false), { kind: 'role', role: 'admin' }), null);
});

// ── pure banner ──────────────────────────────────────────────────────────────

test('banner: server warnings render in the kb-doctor wording', function () {
    var env = seeded(body([]));
    var lines = env.sandbox._terminalBannerLines(body([], [
        { code: 'no-dispatchable', message: 'no dispatchable terminal (no terminal has routing roles)' },
        { code: 'no-coordinator', message: 'no coordinator-capable terminal (none is coordinatorOnly or role-less)' },
    ]));
    assert.deepEqual(Array.from(lines), [
        'WARN academy: no dispatchable terminal (no terminal has routing roles)',
        'WARN academy: no coordinator-capable terminal (none is coordinatorOnly or role-less)',
    ]);
});

test('banner: no server warnings -> no lines', function () {
    var env = seeded(body([]));
    assert.equal(env.sandbox._terminalBannerLines(body(STANDARD, [])).length, 0);
});

test('banner fallback (warningsAvailable false) mirrors terminal_roles.team_warnings', function () {
    var env = seeded(body([]));
    function lines(terms) { return Array.from(env.sandbox._terminalBannerLines(body(terms, [], { warningsAvailable: false }))); }
    assert.deepEqual(lines(STANDARD), []);
    assert.deepEqual(lines([term('a', ['code'], false)]), ['WARN academy: no coordinator-capable terminal (none is coordinatorOnly or role-less)']);
    assert.deepEqual(lines([term('a', [], true)]), ['WARN academy: no dispatchable terminal (no terminal has routing roles)']);
    // A role-less non-coordinator terminal is coordinator-capable but not dispatchable.
    assert.deepEqual(lines([term('a', [], false)]), ['WARN academy: no dispatchable terminal (no terminal has routing roles)']);
    assert.equal(lines([]).length, 2, 'no terminals at all -> both warnings');
});

test('banner fallback wording equals terminal_roles.WARNING_MESSAGES (one wording)', function () {
    var py = fs.readFileSync(path.join(__dirname, '../../kanban-hooks/terminal_roles.py'), 'utf8');
    var env = seeded(body([]));
    var js = vm.runInContext('_TERMINAL_WARNING_MESSAGES', env.sandbox);
    Object.keys(js).forEach(function (code) {
        assert.ok(py.indexOf('"' + code + '": "' + js[code] + '"') !== -1, code + ' wording drifted from terminal_roles.py');
    });
});

// ── load / render ────────────────────────────────────────────────────────────

test('render: one row per terminal with name, developer, state and team label', async function () {
    var env = seeded(body(STANDARD));
    await env.sandbox.loadTerminalRouting();
    assert.equal(rows(env).length, 3);
    assert.equal(env.el['terminal-routing-team-label'].textContent, 'academy');
    var r = rows(env)[1];
    assert.equal(r.getAttribute('role'), 'listitem');
    var names = r._kids[0]._kids[1];
    assert.equal(names._kids[0].textContent, 'engineering');
    assert.equal(names._kids[1].textContent, 'Dev engineering');
    assert.equal(names._kids[2]._kids[0].textContent, 'LIVE');
    assert.equal(r._kids[0]._kids[0].src, 'images/academy_engineering_avatar.png');
    assert.equal(pressed(chip(env, 'engineering', 'code')), true);
    assert.equal(pressed(chip(env, 'engineering', 'test')), false);
    assert.equal(chip(env, 'engineering', 'code').getAttribute('aria-label'), 'code role for terminal engineering');
    assert.equal(pressed(chip(env, 'chancellor', 'coordinator')), true);
    assert.equal(chip(env, 'chancellor', 'code').disabled, true);
    assert.equal(env.el['terminal-routing-error-row'].style.display, 'none');
    assert.equal(env.el['terminal-routing-banner'].style.display, 'none');
    env.created.forEach(function (e) { assert.equal(e.innerHTMLWrites, 0, 'innerHTML must never be written'); });
});

test('render: an absent session reads OFFLINE; a lane shows a focusable LANE badge with the tooltip', async function () {
    var env = seeded(body([term('training', ['test'], false, { state: 'absent', session_exists: false, lane_windows: 1 })]));
    await env.sandbox.loadTerminalRouting();
    var meta = rows(env)[0]._kids[0]._kids[1]._kids[2];
    assert.equal(meta._kids[0].textContent, 'OFFLINE');
    assert.equal(meta._kids[1].textContent, 'LANE \u00d71');
    assert.match(meta._kids[1].title, /holds 1 orchestrated lane window\./);
    assert.equal(meta._kids[1].getAttribute('tabindex'), '0');
    assert.match(rows(env)[0].className, /is-lane-locked/);
    assert.equal(chip(env, 'training', 'test').disabled, true);
    assert.equal(chip(env, 'training', 'test').onclick, null);
});

test('render: a hostile avatar never reaches the image path', async function () {
    var env = seeded(body([term('engineering', ['code'], false, { avatar: '../../x" onerror="y' })]));
    await env.sandbox.loadTerminalRouting();
    assert.equal(rows(env)[0]._kids[0]._kids[0].src, 'images/default_avatar.svg');
});

test('render: server warnings show the banner', async function () {
    var env = seeded(body([term('a', ['code'], false)], [{ code: 'no-coordinator', message: 'no coordinator-capable terminal (none is coordinatorOnly or role-less)' }]));
    await env.sandbox.loadTerminalRouting();
    assert.equal(env.el['terminal-routing-banner'].style.display, '');
    assert.deepEqual(bannerLines(env), ['WARN academy: no coordinator-capable terminal (none is coordinatorOnly or role-less)']);
});

test('render: no terminals shows the empty hint and both warnings', async function () {
    var env = seeded(body([], [{ code: 'no-dispatchable', message: 'm1' }, { code: 'no-coordinator', message: 'm2' }]));
    await env.sandbox.loadTerminalRouting();
    assert.equal(env.el['terminal-routing-empty'].style.display, '');
    assert.equal(bannerLines(env).length, 2);
});

test('fail-closed: HTTP error shows the server reason and renders no rows', async function () {
    var env = seeded(resp(500, { success: false, code: 'HELPERS_UNAVAILABLE', error: 'kanban-helpers.sh not found' }));
    await env.sandbox.loadTerminalRouting();
    assertFailClosed(env);
    assert.match(env.el['terminal-routing-error-text'].textContent, /kanban-helpers\.sh not found/);
});

test('fail-closed: a network rejection renders no rows', async function () {
    var env = makeEnv(function () { return Promise.reject(new Error('offline')); });
    await env.sandbox.loadTerminalRouting();
    assertFailClosed(env);
});

test('fail-closed: malformed bodies render no rows', async function () {
    var bad = [
        null, {}, { terminals: 'x' },
        { terminals: [{ name: 'Bad Name', roles: [], coordinatorOnly: false }] },
        { terminals: [{ name: 'a', roles: 'code', coordinatorOnly: false }] },
        { terminals: [{ name: 'a', roles: [], coordinatorOnly: 'yes' }] },
    ];
    for (var i = 0; i < bad.length; i++) {
        var env = seeded(bad[i]);
        await env.sandbox.loadTerminalRouting();
        assertFailClosed(env);
    }
});

test('fail-closed after a good load: a failed reload drops the old rows', async function () {
    var n = 0;
    var env = makeEnv(function () { n++; return Promise.resolve(n === 1 ? resp(200, body(STANDARD)) : resp(500, { error: 'boom' })); });
    await env.sandbox.loadTerminalRouting();
    assert.equal(rows(env).length, 3);
    await env.sandbox.loadTerminalRouting();
    assertFailClosed(env);
});

// ── save ─────────────────────────────────────────────────────────────────────

test('save: a chip click POSTs the new role set and renders from the response, then flashes Saved', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('engineering', ['code', 'docs', 'ui'], false)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    var p = posts(env);
    assert.equal(p.length, 1);
    assert.equal(p[0].url, '/api/terminal-routing/engineering');
    assert.deepEqual(postBody(p[0]), { team: 'academy', roles: ['code', 'docs', 'ui'] });
    assert.equal(pressed(chip(env, 'engineering', 'docs')), true);
    var st = slot(env, 'engineering').status;
    assert.equal(st.textContent, 'Saved');
    assert.equal(st.className, 'team-config-status saved');
    var t = env.timers.filter(function (x) { return x.ms === 2000; });
    assert.equal(t.length, 1, 'one 2 s transient, as saveBoardSettingsFlag');
    t[0].fn();
    assert.equal(st.textContent, '');
    assert.equal(st.className, 'team-config-status');
    assert.ok(chip(env, 'engineering', 'docs').focusCount >= 1, 'focus returns to the clicked chip');
});

test('save: the row renders the server re-read, not the request', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('engineering', ['code'], false)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.equal(pressed(chip(env, 'engineering', 'docs')), false);
    assert.equal(pressed(chip(env, 'engineering', 'ui')), false);
});

test('save: COORDINATOR on sends roles:[] with it, then every chip is disabled', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('engineering', [], true)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'coordinator').onclick();
    assert.deepEqual(postBody(posts(env)[0]), { team: 'academy', roles: [], coordinatorOnly: true });
    ['code', 'test', 'docs', 'ui'].forEach(function (k) {
        assert.equal(pressed(chip(env, 'engineering', k)), false);
        assert.equal(chip(env, 'engineering', k).disabled, true);
    });
    assert.equal(pressed(chip(env, 'engineering', 'coordinator')), true);
    assert.ok(chip(env, 'engineering', 'coordinator').focusCount >= 1);
});

test('save: COORDINATOR off sends only the flag and re-enables the chips', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('chancellor', [], false)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'chancellor', 'coordinator').onclick();
    assert.deepEqual(postBody(posts(env)[0]), { team: 'academy', coordinatorOnly: false });
    assert.equal(chip(env, 'chancellor', 'code').disabled, false);
});

test('save: changed:false flashes "No change needed"', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('engineering', ['code', 'docs', 'ui'], false), { changed: false }); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.equal(slot(env, 'engineering').status.textContent, 'No change needed');
});

test('save: the banner follows the POST response warnings', async function () {
    var env = seeded(body(STANDARD), function () {
        return okPost(term('chancellor', [], false), { warnings: [] });
    });
    await env.sandbox.loadTerminalRouting();
    assert.equal(env.el['terminal-routing-banner'].style.display, 'none');
    env = seeded(body(STANDARD), function () {
        return okPost(term('chancellor', ['code'], false), { warnings: [{ code: 'no-coordinator', message: 'no coordinator-capable terminal (none is coordinatorOnly or role-less)' }] });
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'chancellor', 'coordinator').onclick();
    assert.deepEqual(bannerLines(env), ['WARN academy: no coordinator-capable terminal (none is coordinatorOnly or role-less)']);
});

// timeout: without the in-flight guard the second click parks the first POST forever; fail, don't hang.
test('save: controls are disabled while the POST is in flight and a second click is ignored', { timeout: 5000 }, async function () {
    var release;
    var env = seeded(body(STANDARD), function () {
        return new Promise(function (r) { release = function () { r(okPost(term('engineering', ['code', 'docs', 'ui'], false))); }; });
    });
    await env.sandbox.loadTerminalRouting();
    var done = chip(env, 'engineering', 'docs').onclick();
    await Promise.resolve();
    assert.equal(chip(env, 'engineering', 'test').disabled, true);
    assert.equal(chip(env, 'engineering', 'coordinator').disabled, true);
    assert.equal(slot(env, 'engineering').status.textContent, 'Saving...');
    await env.sandbox.onTerminalRoutingToggle('engineering', { kind: 'role', role: 'test' });
    release();
    await done;
    assert.equal(posts(env).length, 1, 'the in-flight guard dropped the second click');
    assert.equal(chip(env, 'engineering', 'test').disabled, false);
});

test('inline 400: the server message shows on the row, the row is unchanged, the field is marked', async function () {
    var env = seeded(body(STANDARD), function () {
        return resp(400, { success: false, code: 'INVALID_ROLE', field: 'roles', error: 'terminal engineering: unknown role "x" (allowed: code, test, docs, ui)' });
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    var s = slot(env, 'engineering');
    assert.equal(s.error.style.display, '');
    assert.equal(s.error.getAttribute('role'), 'alert');
    assert.match(s.error.textContent, /^Not saved: terminal engineering: unknown role/);
    assert.equal(pressed(chip(env, 'engineering', 'docs')), false, 'row stays as the server last reported it');
    assert.equal(pressed(chip(env, 'engineering', 'code')), true);
    assert.equal(chip(env, 'engineering', 'docs').getAttribute('aria-invalid'), 'true');
    assert.equal(chip(env, 'engineering', 'coordinator').getAttribute('aria-invalid'), null);
    assert.equal(s.status.textContent, 'Unchanged');
    assert.equal(s.status.className, 'team-config-status error');
    assert.equal(env.el['terminal-routing-error-row'].style.display, 'none', 'the error is inline, not team-level');
});

test('inline 409 LANE_HELD: "Locked:" message, row re-rendered from the 409 terminal (now locked)', async function () {
    var env = seeded(body(STANDARD), function () {
        return resp(409, { success: false, code: 'LANE_HELD', field: 'roles',
            error: 'terminal training may hold an orchestrated lane (1 live lane window(s)), so this change is refused',
            terminal: term('training', ['test', 'code'], false, { lane_windows: 1 }),
            lanes: { tmuxWindows: 1, boardItems: [] } });
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'training', 'test').onclick();
    var s = slot(env, 'training');
    assert.match(s.error.textContent, /^Not saved: Locked: terminal training may hold an orchestrated lane/);
    assert.equal(pressed(chip(env, 'training', 'test')), true);
    assert.equal(chip(env, 'training', 'test').disabled, true, 'the 409 terminal row now shows the lock');
    assert.match(rows(env)[2].className, /is-lane-locked/);
    // a retry of the same click is now refused client-side (no second POST)
    await env.sandbox.onTerminalRoutingToggle('training', { kind: 'role', role: 'test' });
    assert.equal(posts(env).length, 1);
});

test('inline coordinatorOnly error marks the COORDINATOR toggle', async function () {
    var env = seeded(body(STANDARD), function () {
        return resp(400, { success: false, code: 'COORDINATOR_WITH_ROLES', field: 'coordinatorOnly', error: 'contradicts a non-empty roles array' });
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'coordinator').onclick();
    assert.equal(chip(env, 'engineering', 'coordinator').getAttribute('aria-invalid'), 'true');
    assert.equal(chip(env, 'engineering', 'code').getAttribute('aria-invalid'), null);
});

test('a network failure on save shows inline and keeps the row', async function () {
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.reject(new Error('Action not completed — could not reach the server.'));
        return Promise.resolve(resp(200, body(STANDARD)));
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.match(slot(env, 'engineering').error.textContent, /could not reach the server/);
    assert.equal(pressed(chip(env, 'engineering', 'code')), true);
});

test('an unconfirmed 200 reloads the list and says so at team level', async function () {
    var gets = 0;
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.resolve(resp(200, { success: true, changed: true, terminal: null }));
        gets++;
        return Promise.resolve(resp(200, body(gets === 1 ? STANDARD : [STANDARD[0], term('engineering', ['code', 'docs', 'ui'], false), STANDARD[2]])));
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.equal(gets, 2, 'the list was re-read');
    assert.equal(pressed(chip(env, 'engineering', 'docs')), true, 'rows show the re-read truth');
    assert.equal(env.el['terminal-routing-error-row'].style.display, '');
    assert.match(env.el['terminal-routing-error-text'].textContent, /not confirmed by the server/);
});

test('a 200 for another terminal is not trusted', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('training', ['docs'], false)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.equal(pressed(chip(env, 'training', 'docs')), false);
    assert.equal(pressed(chip(env, 'training', 'test')), true);
});

test('a safe terminal name goes into the POST path verbatim', async function () {
    var env = seeded(body([term('dev_1-a', ['code'], false)]), function () { return okPost(term('dev_1-a', ['code', 'test'], false)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'dev_1-a', 'test').onclick();
    assert.equal(posts(env)[0].url, '/api/terminal-routing/dev_1-a');
});

// XACA-1869-019: the name regex (= server _TERMINAL_ROUTING_NAME_RE) is the guard; every
// name that would need URL-encoding, or is otherwise not a terminal key, fails the load closed.
var HOSTILE_NAMES = ['a/b', 'a b', '../x', 'a?b', 'a#b', '%2e', 'Upper', '-lead', 'x'.repeat(33), '', 'a&b', 'a\u00e9', 'a\nb'];
HOSTILE_NAMES.forEach(function (bad) {
    test('fail-closed: terminal name ' + JSON.stringify(bad) + ' is refused at load', async function () {
        var env = seeded(body([term('engineering', ['code'], false), term(bad, ['code'], false)]));
        await env.sandbox.loadTerminalRouting();
        assertFailClosed(env);
        assert.equal(posts(env).length, 0);
    });
});

test('defence in depth: a name that skipped validation is still %-encoded into the POST path', async function () {
    var env = seeded(body([]), function () { return resp(404, { success: false, code: 'UNKNOWN_TERMINAL', error: 'unknown terminal' }); });
    await env.sandbox.loadTerminalRouting();
    var odd = 'a/b?c#d e';
    vm.runInContext('_lastGoodTerminalRouting = { team: "academy", terminals: [{ name: ' + JSON.stringify(odd) +
        ', roles: [], coordinatorOnly: false }], warnings: [], warningsAvailable: true }', env.sandbox);
    await env.sandbox.onTerminalRoutingToggle(odd, { kind: 'role', role: 'code' });
    assert.equal(posts(env)[0].url, '/api/terminal-routing/a%2Fb%3Fc%23d%20e');
});

// ── gate-round fixes ──────────────────────────────────────────────────────────

test('XACA-1869-020: a network error after a possible write says "Not confirmed" / Unknown, never Unchanged', async function () {
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.reject(new Error('Action not completed — could not reach the server.'));
        return Promise.resolve(resp(200, body(STANDARD)));
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    var s = slot(env, 'engineering');
    assert.match(s.error.textContent, /^Not confirmed: /);
    assert.match(s.error.textContent, /may or may not have been saved/);
    assert.equal(s.status.textContent, 'Unknown');
    assert.notEqual(s.status.textContent, 'Unchanged');
    assert.ok(chip(env, 'engineering', 'docs').focusCount >= 1);
});

test('XACA-1869-018: a GET that resolves after a later save is dropped', async function () {
    var gets = 0;
    var releaseGet;
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.resolve(okPost(term('engineering', ['code', 'docs', 'ui'], false)));
        gets++;
        if (gets === 1) return Promise.resolve(resp(200, body(STANDARD)));
        return new Promise(function (r) { releaseGet = function () { r(resp(200, body(STANDARD))); }; });
    });
    await env.sandbox.loadTerminalRouting();
    var staleLoad = env.sandbox.loadTerminalRouting();   // GET #2 in flight with the OLD rows
    await chip(env, 'engineering', 'docs').onclick();     // save lands first
    releaseGet();
    await staleLoad;
    assert.equal(pressed(chip(env, 'engineering', 'docs')), true, 'the stale GET did not overwrite the saved row');
    assert.equal(slot(env, 'engineering').status.textContent, 'Saved');
});

test('XACA-1869-018: of two overlapping loads only the latest renders', async function () {
    var n = 0;
    var first;
    var env = makeEnv(function () {
        n++;
        if (n === 1) return new Promise(function (r) { first = function () { r(resp(200, body([term('old', ['code'], false)]))); }; });
        return Promise.resolve(resp(200, body(STANDARD)));
    });
    var a = env.sandbox.loadTerminalRouting();
    await env.sandbox.loadTerminalRouting();
    first();
    await a;
    assert.equal(rows(env).length, 3);
});

test('XACA-1869-015: the row status/error live regions persist across re-renders', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('engineering', ['code', 'docs', 'ui'], false)); });
    await env.sandbox.loadTerminalRouting();
    var s0 = slot(env, 'engineering');
    var status0 = s0.status, error0 = s0.error, row0 = s0.row;
    await chip(env, 'engineering', 'docs').onclick();
    var s1 = slot(env, 'engineering');
    assert.equal(s1.status, status0, 'same role=status element');
    assert.equal(s1.error, error0, 'same role=alert element');
    assert.equal(s1.row, row0);
    assert.equal(row0._kids.length, 4, 'ident, controls, status, error');
    assert.equal(row0._kids[2], status0);
    assert.equal(status0.getAttribute('aria-live'), 'polite');
});

test('XACA-1869-016: an unchanged banner is not rewritten; a changed one is', async function () {
    var w = [{ code: 'no-coordinator', message: 'no coordinator-capable terminal (none is coordinatorOnly or role-less)' }];
    var env = seeded(body([term('a', ['code'], false)], w), function () {
        return okPost(term('a', ['code', 'test'], false), { warnings: w });
    });
    await env.sandbox.loadTerminalRouting();
    var li0 = env.el['terminal-routing-banner-list']._kids[0];
    await chip(env, 'a', 'test').onclick();
    assert.equal(env.el['terminal-routing-banner-list']._kids[0], li0, 'same <li>: nothing re-announced');
    await env.sandbox.loadTerminalRouting();
    assert.equal(env.el['terminal-routing-banner-list']._kids[0], li0);
    env.sandbox._renderTerminalBanner([]);
    assert.equal(env.el['terminal-routing-banner'].style.display, 'none');
    env.sandbox._renderTerminalBanner(['WARN academy: x']);
    assert.notEqual(env.el['terminal-routing-banner-list']._kids[0], li0);
});

test('XACA-1869-017: lane-locked and coordinator rows show a visible lock reason; others do not', async function () {
    var env = seeded(body([term('chancellor', [], true), term('engineering', ['code'], false), term('training', ['test'], false, { lane_windows: 1 })]));
    await env.sandbox.loadTerminalRouting();
    function note(i) { var k = rows(env)[i]._kids[0]._kids[1]._kids; return k.length > 3 ? k[3] : null; }
    assert.match(note(0).textContent, /^Coordinator: takes no worker roles/);
    assert.equal(note(1), null);
    assert.match(note(2).textContent, /^Locked while a lane runs/);
    assert.equal(note(2).className, 'terminal-routing-note');
});

// ── follow-up advisories (XACA-1869-021/022/023) ──────────────────────────────

[502, 503, 504].forEach(function (code) {
    test('XACA-1869-021: a ' + code + ' save reply says "Not confirmed" / Unknown, never Unchanged', async function () {
        var env = seeded(body(STANDARD), function () { return resp(code, { success: false, error: 'upstream timed out' }); });
        await env.sandbox.loadTerminalRouting();
        await chip(env, 'engineering', 'docs').onclick();
        var s = slot(env, 'engineering');
        assert.match(s.error.textContent, /^Not confirmed: upstream timed out\. The change may or may not have been saved\./);
        assert.equal(s.status.textContent, 'Unknown');
        assert.ok(chip(env, 'engineering', 'docs').focusCount >= 1);
    });
});

// XACA-1869-024: every (status, body) a failed save can produce, mapped to what the row
// must claim. UNKNOWN = the write may (or did) land; DEFINITE = nothing was written.
var UNKNOWN = { error: /^Not confirmed: /, status: 'Unknown' };
var DEFINITE = { error: /^Not saved: /, status: 'Unchanged' };
var SAVE_OUTCOMES = [
    ['0 (no answer)', null, null, UNKNOWN],
    ['500 HELPERS_UNAVAILABLE (set timeout / re-read)', 500, { success: false, code: 'HELPERS_UNAVAILABLE', error: 'kb-terminals set timed out' }, UNKNOWN],
    ['500 INTERNAL (after set)', 500, { success: false, code: 'INTERNAL', error: 'boom' }, UNKNOWN],
    ['500 non-envelope body', 500, null, UNKNOWN],
    ['500 unrecognised code', 500, { success: false, code: 'SOMETHING_NEW', error: 'x' }, UNKNOWN],
    ['500 code not a string', 500, { success: false, code: 7, error: 'x' }, UNKNOWN],
    ['500 WRITE_FAILED', 500, { success: false, code: 'WRITE_FAILED', error: 'kb-terminals set failed (rc=1), nothing changed' }, DEFINITE],
    ['500 BOARD_READ_FAILED', 500, { success: false, code: 'BOARD_READ_FAILED', error: 'board unreadable' }, DEFINITE],
    ['502 WRITE_FAILED (a proxy cannot vouch)', 502, { success: false, code: 'WRITE_FAILED', error: 'x' }, UNKNOWN],
    ['502 non-envelope', 502, null, UNKNOWN],
    ['503', 503, { success: false, error: 'upstream' }, UNKNOWN],
    ['504 non-envelope', 504, null, UNKNOWN],
    ['400 INVALID_ROLE', 400, { success: false, code: 'INVALID_ROLE', error: 'bad role', field: 'roles' }, DEFINITE],
    ['404 UNKNOWN_TERMINAL', 404, { success: false, code: 'UNKNOWN_TERMINAL', error: 'no such terminal' }, DEFINITE],
    ['409 LANE_HELD', 409, { success: false, code: 'LANE_HELD', error: 'lane', field: 'roles' }, DEFINITE],
];
SAVE_OUTCOMES.forEach(function (c) {
    test('XACA-1869-024: save outcome ' + c[0] + ' -> ' + (c[3] === UNKNOWN ? 'Not confirmed / Unknown' : 'Not saved / Unchanged'), async function () {
        var env = makeEnv(function (url, init) {
            if (init && init.method === 'POST') {
                if (c[1] === null) return Promise.reject(new Error('could not reach the server'));
                if (c[2] === null) return Promise.resolve({ ok: false, status: c[1], json: function () { return Promise.reject(new SyntaxError('not json')); } });
                return Promise.resolve(resp(c[1], c[2]));
            }
            return Promise.resolve(resp(200, body(STANDARD)));
        });
        await env.sandbox.loadTerminalRouting();
        await chip(env, 'engineering', 'docs').onclick();
        var s = slot(env, 'engineering');
        assert.match(s.error.textContent, c[3].error);
        assert.equal(s.status.textContent, c[3].status);
        assert.ok(chip(env, 'engineering', 'docs').focusCount >= 1);
    });
});

test('XACA-1869-024: an unreadable 200 never flashes Unchanged before it reloads', async function () {
    var seen = [];
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.resolve(resp(200, { success: true, changed: true, terminal: null }));
        var s = slot(env, 'engineering');
        if (s) seen.push(s.status.textContent);
        return Promise.resolve(resp(200, body(STANDARD)));
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.deepEqual(seen, ['Unknown'], 'status at the moment the reload GET went out');
});

test('XACA-1869-024: the server docstring no longer says every 500 means nothing changed', function () {
    var src = fs.readFileSync(path.join(__dirname, '../server.py'), 'utf8');
    var start = src.indexOf('def handle_update_terminal_routing');
    assert.ok(start !== -1);
    var doc = src.slice(start, src.indexOf('def _terminal_routing_apply', start));
    assert.doesNotMatch(doc, /write failed\. Its write is atomic, so nothing\s+changed/);
    assert.match(doc, /HELPERS_UNAVAILABLE, INTERNAL\) may come after `kb-terminals set`/);
});

test('XACA-1869-021: the unconfirmed message never runs two sentences together', function () {
    var f = vm.runInContext('_terminalSentence', makeEnv(function () { return Promise.resolve(resp(200, body([]))); }).sandbox);
    assert.equal(f('no answer'), 'no answer.');
    assert.equal(f('no answer.'), 'no answer.');
    assert.equal(f('really?'), 'really?');
    assert.equal(f('  spaced  '), 'spaced.');
});

test('XACA-1869-022: after an unconfirmed 200 reload, focus goes back to the same control', async function () {
    var gets = 0;
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.resolve(resp(200, { success: true, changed: true, terminal: null }));
        gets++;
        return Promise.resolve(resp(200, body(gets === 1 ? STANDARD : [STANDARD[0], term('engineering', ['code', 'docs', 'ui'], false), STANDARD[2]])));
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.equal(gets, 2);
    assert.ok(chip(env, 'engineering', 'docs').focusCount >= 1, 'the rebuilt DOCS chip has focus');
    assert.equal(env.el['terminal-routing-error-text'].focusCount, 0);
});

test('XACA-1869-022: if the terminal vanished on reload, focus goes to the panel message', async function () {
    var gets = 0;
    var env = makeEnv(function (url, init) {
        if (init && init.method === 'POST') return Promise.resolve(resp(200, { success: true, changed: true, terminal: null }));
        gets++;
        return Promise.resolve(resp(200, body(gets === 1 ? STANDARD : [STANDARD[0], STANDARD[2]])));
    });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'docs').onclick();
    assert.equal(slot(env, 'engineering'), undefined);
    assert.equal(env.el['terminal-routing-error-text'].focusCount, 1);
});

test('XACA-1869-022: index.html makes the panel message programmatically focusable', function () {
    var html = fs.readFileSync(path.join(__dirname, '../index.html'), 'utf8');
    assert.match(html, /id="terminal-routing-error-text"[^>]*tabindex="-1"/);
});

test('XACA-1869-023: turning COORDINATOR on says which roles were cleared', async function () {
    var env = seeded(body(STANDARD), function () { return okPost(term('engineering', [], true)); });
    await env.sandbox.loadTerminalRouting();
    await chip(env, 'engineering', 'coordinator').onclick();
    assert.equal(slot(env, 'engineering').status.textContent, 'Saved. Roles cleared: CODE, UI');
});

test('XACA-1869-023: Saved stays plain for a role click and for a role-less COORDINATOR on', async function () {
    var f = vm.runInContext('_terminalSavedText', makeEnv(function () { return Promise.resolve(resp(200, body([]))); }).sandbox);
    assert.equal(f(term('a', ['code'], false), term('a', ['code', 'test'], false), { kind: 'role', role: 'test' }, true), 'Saved');
    assert.equal(f(term('a', [], false), term('a', [], true), { kind: 'coordinator' }, true), 'Saved');
    assert.equal(f(term('a', ['code'], true), term('a', [], false), { kind: 'coordinator' }, true), 'Saved');
    assert.equal(f(term('a', ['code'], false), term('a', ['code'], false), { kind: 'coordinator' }, false), 'No change needed');
});

test('XACA-1869-023: the clearing consequence is visible copy, wired to each off COORDINATOR button', async function () {
    var html = fs.readFileSync(path.join(__dirname, '../index.html'), 'utf8');
    var m = html.match(/<span id="terminal-routing-coord-warning">([^<]+)<\/span>/);
    assert.ok(m, 'visible warning span present');
    assert.match(m[1], /clears that terminal's roles/);
    assert.match(m[1], /does not bring them back/);
    var env = seeded(body(STANDARD));
    await env.sandbox.loadTerminalRouting();
    assert.equal(chip(env, 'engineering', 'coordinator').getAttribute('aria-describedby'), 'terminal-routing-coord-warning');
    assert.equal(chip(env, 'chancellor', 'coordinator').getAttribute('aria-describedby') || null, null, 'already-on toggle clears nothing');
    assert.match(chip(env, 'engineering', 'coordinator').title, /not restored when COORDINATOR is turned off/);
});
