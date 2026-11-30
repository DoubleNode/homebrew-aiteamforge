//
//  test-xaca-2014-jira-chip.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

/**
 * XACA-2014: legacy jiraId chips get their link from the integrations config,
 * never a hard-coded client site.
 *
 *   029  the loader fetches the ROUTED GET path and reads browseUrl from it
 *        (before: '/api/integrations/list' 404'd, so no chip ever got a link)
 *   026  a chip with no link stays keyboard-operable (role=button, Enter/Space
 *        opens the editor); a completed chip with no link is not focusable
 *   027  the tooltip only promises "Cmd+Click to open" when there is a link
 *
 * lcars.js is a browser-only script, so the block from the INTEGRATIONS_LIST_PATH
 * comment to the GitHub-repos table is extracted by markers and run in a fresh
 * vm context with a stubbed fetch/document. A missing marker fails loudly.
 *
 * Usage:  node --test lcars-ui/tests/test-xaca-2014-jira-chip.js
 */

'use strict';

var test   = require('node:test');
var assert = require('node:assert/strict');
var path   = require('path');
var fs     = require('fs');
var vm     = require('vm');

var LCARS_JS = path.join(__dirname, '../js/lcars.js');
var START = '// GET route served by server.py do_GET (XACA-2014-029';
var END = '// Team default GitHub repos for shorthand issue format (#123)';

function extract() {
    var src = fs.readFileSync(LCARS_JS, 'utf8');
    var s = src.indexOf(START);
    assert.ok(s !== -1, 'start marker not found: ' + START);
    var e = src.indexOf(END, s);
    assert.ok(e !== -1, 'end marker not found: ' + END);
    // The two module-level lets live just above the start marker.
    return 'let jiraBrowseUrlTemplate = null;\nlet jiraBrowseUrlRequested = false;\n'
        + src.slice(s, e);
}

var BLOCK = extract();

// Fake <a> chip: just enough DOM for setJiraHref / jiraChipKeydown.
function fakeChip(classes) {
    var attrs = {};
    var listeners = {};
    var cls = new Set(classes);
    var el = {
        title: '',
        textContent: '',
        dataset: {},
        clicks: 0,
        classList: {
            contains: function (c) { return cls.has(c); },
            toggle: function (c, on) { if (on) cls.add(c); else cls.delete(c); },
            remove: function (c) { cls.delete(c); },
        },
        hasClass: function (c) { return cls.has(c); },
        setAttribute: function (k, v) { attrs[k] = String(v); },
        getAttribute: function (k) { return k in attrs ? attrs[k] : null; },
        hasAttribute: function (k) { return k in attrs; },
        removeAttribute: function (k) { delete attrs[k]; },
        addEventListener: function (t, fn) { (listeners[t] = listeners[t] || []).push(fn); },
        click: function () { el.clicks += 1; },
        listenerCount: function (t) { return (listeners[t] || []).length; },
        press: function (k, opts) {
            var ev = {
                key: k, currentTarget: el,
                defaultPrevented: !!(opts && opts.prevented),
                preventDefault: function () { ev.defaultPrevented = true; },
                stopPropagation: function () {},
            };
            (listeners.keydown || []).forEach(function (fn) { fn(ev); });
            return ev;
        },
    };
    return el;
}

// Fresh context per test. `payload` is what GET /api/integrations returns.
function load(payload, opts) {
    var fetched = [];
    var chips = (opts && opts.chips) || [];
    var sandbox = {
        console: { warn: function () {} },
        apiUrl: function (p) { return 'http://lcars.test' + p; },
        fetch: function (url) {
            fetched.push(url);
            var ok = !(opts && opts.status && opts.status !== 200);
            return Promise.resolve({
                ok: ok,
                status: (opts && opts.status) || 200,
                json: function () { return Promise.resolve(payload); },
            });
        },
        document: { querySelectorAll: function () { return chips; } },
    };
    var ctx = vm.createContext(sandbox);
    vm.runInContext(BLOCK, ctx, { filename: 'lcars.js#jira-chip' });
    return { ctx: ctx, fetched: fetched, run: function (c) { return vm.runInContext(c, ctx); } };
}

function flush() { return new Promise(function (r) { setImmediate(r); }); }

var JIRA = { type: 'jira', enabled: true, browseUrl: 'https://x/browse/{ticketId}' };

// ---------------------------------------------------------------- 029: loader
test('loader fetches the routed GET path, not /api/integrations/list', async function () {
    var env = load({ integrations: [JIRA] });
    env.ctx.getJiraUrl('ABC-1');
    await flush();
    assert.deepEqual(env.fetched, ['http://lcars.test/api/integrations']);
});

test('configured Jira integration: getJiraUrl(ABC-1) builds the browse URL', async function () {
    var env = load({ integrations: [JIRA] });
    assert.equal(env.ctx.getJiraUrl('ABC-1'), '', 'empty until the config arrives');
    await flush();
    assert.equal(env.ctx.getJiraUrl('ABC-1'), 'https://x/browse/ABC-1');
    env.ctx.getJiraUrl('ABC-2');
    assert.equal(env.fetched.length, 1, 'config is fetched once');
});

test('no Jira integration configured: getJiraUrl returns empty', async function () {
    var env = load({ integrations: [] });
    env.ctx.getJiraUrl('ABC-1');
    await flush();
    assert.equal(env.ctx.getJiraUrl('ABC-1'), '');
});

test('a 404 from the integrations route leaves chips without a link', async function () {
    var env = load({ integrations: [JIRA] }, { status: 404 });
    env.ctx.getJiraUrl('ABC-1');
    await flush();
    assert.equal(env.ctx.getJiraUrl('ABC-1'), '');
});

test('chips rendered before the config arrived are back-filled', async function () {
    var chip = fakeChip(['backlog-jira', 'editable']);
    chip.textContent = 'ABC-9';
    var env = load({ integrations: [JIRA] }, { chips: [chip] });
    env.ctx.setJiraHref(chip, 'ABC-9');
    assert.equal(chip.getAttribute('href'), null);
    assert.equal(chip.getAttribute('role'), 'button');
    await flush();
    assert.equal(chip.getAttribute('href'), 'https://x/browse/ABC-9');
    assert.equal(chip.getAttribute('role'), null, 'native link again');
    assert.equal(chip.getAttribute('tabindex'), null);
    assert.equal(chip.title, 'ABC-9 - Click to edit, Cmd+Click to open');
    assert.equal(chip.hasClass('no-link'), false);
});

// ------------------------------------------------------------- pure helpers
var PICK_CASES = [
    ['first enabled jira', { integrations: [{ type: 'github', browseUrl: 'g' }, JIRA] }, JIRA.browseUrl],
    ['disabled jira skipped', { integrations: [{ type: 'jira', enabled: false, browseUrl: 'd' }] }, ''],
    ['jira without browseUrl', { integrations: [{ type: 'jira', enabled: true }] }, ''],
    ['no integrations key', {}, ''],
    ['null payload', null, ''],
];
PICK_CASES.forEach(function (c) {
    test('pickJiraBrowseUrl: ' + c[0], function () {
        assert.equal(load({}).ctx.pickJiraBrowseUrl(c[1]), c[2]);
    });
});

var URL_CASES = [
    ['{ticketId} template', 'https://x/browse/{ticketId}', 'ABC-1', 'https://x/browse/ABC-1'],
    ['base URL, trailing slash', 'https://x/browse/', 'ABC-1', 'https://x/browse/ABC-1'],
    ['id is URL-encoded', 'https://x/b/{ticketId}', 'A B/1', 'https://x/b/A%20B%2F1'],
    ['no template', '', 'ABC-1', ''],
    ['no id', 'https://x/b/{ticketId}', '', ''],
];
URL_CASES.forEach(function (c) {
    test('buildJiraUrl: ' + c[0], function () {
        assert.equal(load({}).ctx.buildJiraUrl(c[1], c[2]), c[3]);
    });
});

// ---------------------------------------------------- 026/027: chip variants
var CHIP_CASES = [
    // name, classes, url, expected {href, role, tabindex, title, noLink}
    ['link + editable', ['backlog-jira', 'editable'], 'https://x/browse/ABC-1',
        { href: 'https://x/browse/ABC-1', role: null, tabindex: null,
          title: 'ABC-1 - Click to edit, Cmd+Click to open', noLink: false }],
    ['link + readonly (completed)', ['backlog-jira', 'readonly'], 'https://x/browse/ABC-1',
        { href: 'https://x/browse/ABC-1', role: null, tabindex: null,
          title: 'ABC-1 - Cmd+Click to open', noLink: false }],
    ['no link + editable', ['backlog-jira', 'editable'], '',
        { href: null, role: 'button', tabindex: '0',
          title: 'ABC-1 - Click to edit (no Jira site configured)', noLink: true }],
    ['no link + editable subitem', ['backlog-jira', 'subitem-jira', 'editable'], '',
        { href: null, role: 'button', tabindex: '0',
          title: 'ABC-1 - Click to edit (no Jira site configured)', noLink: true }],
    ['no link + readonly (completed)', ['backlog-jira', 'readonly'], '',
        { href: null, role: null, tabindex: null,
          title: 'ABC-1 - no Jira site configured', noLink: true }],
];
CHIP_CASES.forEach(function (c) {
    test('setJiraHref: ' + c[0], function () {
        var env = load({});
        // Pin the URL source so the chip state is the only variable.
        env.run('jiraBrowseUrlRequested = true; jiraBrowseUrlTemplate = '
            + JSON.stringify(c[2] ? 'https://x/browse/{ticketId}' : null) + ';');
        var chip = fakeChip(c[1]);
        env.ctx.setJiraHref(chip, 'ABC-1');
        var want = c[3];
        assert.equal(chip.getAttribute('href'), want.href);
        assert.equal(chip.getAttribute('role'), want.role);
        assert.equal(chip.getAttribute('tabindex'), want.tabindex);
        assert.equal(chip.title, want.title);
        assert.equal(chip.hasClass('no-link'), want.noLink);
        assert.equal(/Cmd\+Click to open/.test(chip.title), !!want.href,
            'tooltip promises opening only when there is a link (027)');
    });
});

// ------------------------------------------------------ 026: keyboard access
function noLinkEditable() {
    var env = load({});
    env.run('jiraBrowseUrlRequested = true; jiraBrowseUrlTemplate = null;');
    var chip = fakeChip(['backlog-jira', 'editable']);
    env.ctx.setJiraHref(chip, 'ABC-1');
    return { env: env, chip: chip };
}

['Enter', ' '].forEach(function (k) {
    test('no-link editable chip: ' + JSON.stringify(k) + ' opens the editor once', function () {
        var t = noLinkEditable();
        var ev = t.chip.press(k);
        assert.equal(t.chip.clicks, 1);
        assert.equal(ev.defaultPrevented, true, 'Space must not scroll the page');
    });
});

test('no-link editable chip: other keys do nothing', function () {
    var t = noLinkEditable();
    t.chip.press('a');
    t.chip.press('Tab');
    assert.equal(t.chip.clicks, 0);
});

test('linked chip: keydown is left to the native link', function () {
    var env = load({});
    env.run('jiraBrowseUrlRequested = true; jiraBrowseUrlTemplate = "https://x/browse/{ticketId}";');
    var chip = fakeChip(['backlog-jira', 'editable']);
    env.ctx.setJiraHref(chip, 'ABC-1');
    chip.press('Enter');
    assert.equal(chip.clicks, 0);
});

test('an already-handled key (converted +LINK) never opens the editor twice', function () {
    var t = noLinkEditable();
    t.chip.press('Enter', { prevented: true });
    assert.equal(t.chip.clicks, 0);
});

test('repeated setJiraHref attaches the key handler once', function () {
    var t = noLinkEditable();
    t.env.ctx.setJiraHref(t.chip, 'ABC-1');
    t.env.ctx.setJiraHref(t.chip, 'ABC-2');
    assert.equal(t.chip.listenerCount('keydown'), 1);
    t.chip.press('Enter');
    assert.equal(t.chip.clicks, 1);
});
