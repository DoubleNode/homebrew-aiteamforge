#!/usr/bin/env node
//
//  test-xaca-2119-release-test-totals.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright (c) 2026 DoubleNode.com. All rights reserved.
//

/**
 * XACA-2119-013: the server sends `testTotals` instead of a release's test records.
 *   - totals() in kanban-hooks/release_test_archive.py and computeReleaseStageTestTotals() in lcars.js agree on the
 *     same input, odd input included (the real Python runs here, nothing is copied).
 *   - A release card's HTML is identical from `testTotals` and from `tests`.
 *   - Records the server cannot account for read "unavailable", never "not recorded" and never zero.
 *
 * Run: node lcars-ui/tests/test-xaca-2119-release-test-totals.js   (needs python3)
 */

'use strict';

const cp = require('child_process');
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const ROOT = path.join(__dirname, '..');
const HOOKS = path.join(ROOT, '..', 'kanban-hooks');
const source = fs.readFileSync(path.join(ROOT, 'js', 'lcars.js'), 'utf8');

let failures = 0;
function check(name, actual, expected) {
    const a = JSON.stringify(actual);
    const e = JSON.stringify(expected);
    if (a === e) {
        console.log('ok - ' + name);
    } else {
        failures += 1;
        console.error('FAIL: ' + name + '\n  expected ' + e + '\n  actual   ' + a);
    }
}

/** Slice `function name(...) {...}` out of lcars.js by brace matching. */
function extractFunction(name) {
    const start = source.indexOf('\nfunction ' + name + '(');
    if (start === -1) throw new Error('function not found: ' + name);
    let depth = 0;
    for (let i = source.indexOf('{', source.indexOf(')', start)); i < source.length; i++) {
        if (source[i] === '{') depth++;
        else if (source[i] === '}' && --depth === 0) return source.slice(start + 1, i + 1);
    }
    throw new Error('unbalanced braces in ' + name);
}

const sandbox = {};
vm.createContext(sandbox);
vm.runInContext(
    'function escapeHtml(t) { return String(t == null ? "" : t).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;"); }\n' +
    ['escapeAttr', 'computeReleaseStageTestTotals', 'releaseLifecycleHtml', 'formatAbsoluteTime'].map(extractFunction).join('\n'),
    sandbox);

function rec(stage, result, extra) {
    return Object.assign({ id: 'T', stage: stage, result: result, test: 't', supersededBy: null }, extra || {});
}

const CASES = {
    'normal': [rec('QA', 'PASS'), rec('DEV', 'PASS'), rec('DEV', 'FAIL', { supersededBy: 'T9' }), rec('QA', 'SKIP')],
    'empty list': [],
    'absent': null,
    'tests is an object': { a: 1 },
    'tests is a string': 'PASS',
    'canonical stages out of order': ['PROD', 'GAMMA', 'CR', 'BETA', 'ALPHA', 'QA', 'DEV', 'PLANNED'].map((s) => rec(s, 'PASS')),
    'unknown stages keep first-seen order': ['zeta', 'QA', '10', '2', 'alpha', 'qa', '2'].map((s) => rec(s, 'PASS')),
    'odd stage values': [null, '', 0, 7, true, ['QA'], { a: 1 }, ' ', '__proto__', 'constructor', '<b>'].map((s) => rec(s, 'PASS')),
    'odd results': [null, '', 'pass', 'Pass', ' PASS', 0, 1, true, ['PASS'], { a: 1 }, 'MAYBE'].map((r) => rec('QA', r)),
    'odd supersededBy': [null, '', 0, 1, true, false, [], ['T1'], {}, 'T1', ' '].map((s) => rec('QA', 'PASS', { supersededBy: s })),
    'missing fields': [{}, { stage: 'QA' }, { result: 'FAIL' }],
    'not records': [null, 'junk', 7, true, [], [rec('QA', 'PASS')], rec('QA', 'PASS')],
};

const py = cp.spawnSync('python3', ['-c',
    'import sys, json; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); import release_test_archive as a; ' +
    'print(json.dumps({k: a.totals(v) for k, v in json.load(sys.stdin).items()}))', HOOKS],
    { input: JSON.stringify(CASES), encoding: 'utf8' });
if (py.status !== 0) throw new Error('python3 totals failed: ' + (py.stderr || py.error));
const fromPython = JSON.parse(py.stdout);

for (const name of Object.keys(CASES)) {
    check('Python and JS totals agree: ' + name, fromPython[name], sandbox.computeReleaseStageTestTotals(CASES[name]));

    const base = { id: 'REL-1', stage: 'QA', stages: { DEV: { status: 'passed' }, QA: { status: 'pending' }, PROD: {} } };
    const inline = sandbox.releaseLifecycleHtml(Object.assign({ tests: CASES[name] }, base), []);
    check('same HTML from testTotals: ' + name,
        sandbox.releaseLifecycleHtml(Object.assign({ testTotals: fromPython[name] }, base), []), inline);
}

const normal = sandbox.releaseLifecycleHtml({ stage: 'QA', testTotals: fromPython.normal }, []);
check('the HTML really shows the sent totals', /not recorded<|unavailable/.test(normal.replace(/release-lifecycle-nr">not recorded/g, '')), false);
const lost = sandbox.releaseLifecycleHtml({ stage: 'QA', testTotals: { recorded: false, rows: [], overall: null, invalid: 0, unavailable: true } }, []);
check('unaccounted records read "unavailable"', [lost.includes('test records unavailable'), lost.includes('tests not recorded')], [true, false]);
check('malformed testTotals falls back to tests',
    sandbox.releaseLifecycleHtml({ stage: 'QA', testTotals: 'x', tests: CASES.normal }, []), normal);

// 016: a server without the archive module sends the pointer and no totals.
const pointer = { file: 'release-tests/REL-1.json', count: 2 };
[['no tests key', {}], ['tests null', { tests: null }], ['tests empty', { tests: [] }], ['malformed testTotals', { testTotals: 'x' }]]
    .forEach(([name, extra]) => {
        const html = sandbox.releaseLifecycleHtml(Object.assign({ stage: 'QA', testsArchive: pointer }, extra), []);
        check('testsArchive without totals reads "unavailable": ' + name,
            [html.includes('test records unavailable'), /tests not recorded|no results recorded/.test(html)], [true, false]);
    });
check('testTotals win over a testsArchive pointer',
    sandbox.releaseLifecycleHtml({ stage: 'QA', testsArchive: pointer, testTotals: fromPython.normal }, []), normal);
check('records that are there win over a testsArchive pointer',
    sandbox.releaseLifecycleHtml({ stage: 'QA', testsArchive: pointer, tests: CASES.normal }, []), normal);

// 015: the Release Notes window opens although the release cannot be sent with its records.
(async function releaseNotesWindow() {
    const start = source.indexOf('\nasync function viewReleaseNotes(');
    const body = source.slice(start + 1, source.indexOf('\n}\n', start) + 3);
    const urls = [];
    const seen = { error: null, generated: 0 };
    const box = {
        relnotesModalState: null, console: { log() {}, error() {} }, apiUrl: (u) => u, switchRelnotesTab() {},
        document: { getElementById: () => ({ style: {}, innerHTML: '' }) },
        generateReleaseNotes: async () => { seen.generated += 1; }, showRelnotesError: (m) => { seen.error = m; },
        fetch: async (url) => {
            urls.push(url);
            return new URL(url, 'http://x').searchParams.get('tests') === 'totals'
                ? { ok: true, json: async () => ({ id: 'REL-1', name: 'n', status: 'released' }) }
                : { ok: false, status: 500 };   // what the full GET answers when the records file is damaged
        },
    };
    vm.createContext(box);
    vm.runInContext(body, box);
    await box.viewReleaseNotes('REL-1');
    check('Release Notes asks for the release without its records', urls, ['/api/releases/REL-1?tests=totals']);
    check('Release Notes opens with a damaged records file', seen, { error: null, generated: 1 });
    finish();
})().catch((e) => { failures += 1; console.error('FAIL: ' + (e.stack || e)); finish(); });

function finish() {
    if (failures > 0) {
        console.error('\n' + failures + ' test(s) failed.');
        process.exit(1);
    }
    console.log('All XACA-2119 release test totals tests passed.');
}
