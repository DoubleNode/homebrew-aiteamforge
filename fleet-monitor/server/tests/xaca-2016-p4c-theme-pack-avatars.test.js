//
//  xaca-2016-p4c-theme-pack-avatars.test.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * XACA-2016 P4c (subitem 010, plan D3/D8): fleet-monitor reads crew art from
 * theme packs.
 *
 *   - /avatars/<prefix>_<name>_<kind>.png is answered from the pack whose
 *     legacy.team_prefix is <prefix>, when that pack holds the file; anything
 *     else falls through to express.static (crews that have not moved).
 *   - GET /api/registered-teams carries an additive `theme` field.
 *
 * Every pack here is a tmp fixture (AITEAMFORGE_THEMES_DIR or explicit roots):
 * the real SNW files are being moved by another subitem, and the real packs
 * change ticket by ticket, so no assertion depends on them.
 *
 * The route tests mount lib/theme-packs.js, the SAME module server.js
 * registers (server.js cannot be required: it listens at require time). The
 * wiring test pins that server.js registers it before express.static.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');

const TEST_VAULT_FILE = path.join(os.tmpdir(), `xaca-2016-p4c-vault-${process.pid}-${Date.now()}.json`);
process.env.FLEET_VAULT_FILE = TEST_VAULT_FILE;

const { test, after } = require('node:test');
const assert = require('node:assert/strict');
const express = require('express');
const request = require('./helpers/loopback-request');
const { createApp } = require('./helpers/app-factory.js');

const {
    createThemePackIndex,
    defaultRoots,
    normalizeThemeSeries,
    parseLegacyName,
    registerThemePackAvatarRoute,
} = require('../lib/theme-packs');

// ------------------------------------------------------------------ fixture

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'xaca-2016-p4c-'));
after(() => {
    fs.rmSync(TMP, { recursive: true, force: true });
    try { fs.unlinkSync(TEST_VAULT_FILE); } catch (_) {}
});

function put(file, content) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, content);
}

function pack(root, dir, manifest, files = {}) {
    put(path.join(root, dir, 'pack.json'), JSON.stringify(manifest));
    for (const [rel, content] of Object.entries(files)) put(path.join(root, dir, rel), content);
}

const SNW_MANIFEST = {
    schema: 1,
    series: 'SNW',
    status: 'active',
    title: 'FIXTURE: STRANGE NEW WORLDS',
    subtitle: 'FIXTURE',
    location: 'fixture',
    terminals: [
        { terminal: 'bridge', codename: 'pike-snw', legacy_codename: 'pike', agent: 'snw_pike-snw_bridge_persona.md' },
        { terminal: 'science', codename: 'spock-snw', legacy_codename: 'spock', legacy_logo: 'science_lab', agent: 'snw_spock-snw_science_persona.md' },
        { terminal: 'firstofficer', codename: 'una-snw', legacy_codename: 'una', agent: 'snw_una-snw_firstofficer_persona.md' },
    ],
    legacy: { team_prefix: 'snw', tap_dir: null },
};

// Env root: the packs under test.
// Under a dot dir on purpose: the real dev root is .claude/themes-master, and
// res.sendFile refuses dot segments unless told otherwise.
const ENV_ROOT = path.join(TMP, '.claude', 'env-themes');
pack(ENV_ROOT, 'snw', SNW_MANIFEST, {
    'avatars/pike-snw_avatar.png': 'PACK pike-snw avatar',
    'avatars/pike-snw_avatar_thumb.png': 'PACK pike-snw thumb',
    'avatars/pike-snw_avatar_panel.png': 'PACK pike-snw panel',
    // Decoy named after the LEGACY codename: a correct mapping never reads it.
    'avatars/pike_avatar.png': 'DECOY legacy-named file',
    'logos/bridge_logo.png': 'PACK bridge logo',
    'logos/bridge_logo_panel.png': 'PACK bridge logo panel',
    'logos/science_logo.png': 'PACK science logo',
    'logos/lcars_logo.png': 'PACK lcars logo',
    'logos/pack_logo.png': 'PACK pack logo',
});
// A planned pack claims prefix 'pln' and even holds a file: it must serve nothing.
pack(ENV_ROOT, 'pln', {
    schema: 1, series: 'PLN', status: 'planned', title: 'FIXTURE PLANNED', subtitle: 'x', location: '',
    terminals: [{ terminal: 'bridge', codename: 'cap-pln', legacy_codename: 'cap' }],
    legacy: { team_prefix: 'pln', tap_dir: null },
}, { 'avatars/cap-pln_avatar.png': 'PACK planned avatar' });

// Traversal target outside every pack, plus a symlink in the pack pointing at it.
const OUTSIDE = path.join(TMP, 'outside');
put(path.join(OUTSIDE, 'secret.png'), 'OUTSIDE secret');
fs.symlinkSync(path.join(OUTSIDE, 'secret.png'), path.join(ENV_ROOT, 'snw', 'avatars', 'una-snw_avatar.png'));

// The static public dir express.static serves after the pack route.
const PUBLIC = path.join(TMP, 'public');
put(path.join(PUBLIC, 'avatars', 'snw_pike_avatar.png'), 'STATIC snw pike (stale copy)');
put(path.join(PUBLIC, 'avatars', 'snw_spock_avatar.png'), 'STATIC snw spock');
put(path.join(PUBLIC, 'avatars', 'snw_una_avatar.png'), 'STATIC snw una');
put(path.join(PUBLIC, 'avatars', 'ios_kirk_avatar.png'), 'STATIC ios kirk');
put(path.join(PUBLIC, 'avatars', 'pln_cap_avatar.png'), 'STATIC planned cap');

function appWith(roots) {
    const app = express();
    const index = createThemePackIndex({ roots, ttlMs: 0 });
    registerThemePackAvatarRoute(app, index);
    app.use(express.static(PUBLIC, { redirect: false }));
    return app;
}

async function body(app, url) {
    const res = await request(app).get(url).buffer(true).parse((r, cb) => {
        const chunks = [];
        r.on('data', (c) => chunks.push(c));
        r.on('end', () => cb(null, Buffer.concat(chunks)));
    });
    return { status: res.status, text: res.status === 200 ? res.body.toString('utf8') : null, res };
}

// ------------------------------------------------------------------ route

test('pack hit: a moved crew avatar is served from the pack, not the stale static copy', async () => {
    const r = await body(appWith([ENV_ROOT]), '/avatars/snw_pike_avatar.png');
    assert.equal(r.status, 200);
    assert.equal(r.text, 'PACK pike-snw avatar');
    assert.match(r.res.headers['content-type'] || '', /image\/png/);
});

test('legacy codename maps to the pack codename through pack.json (all avatar kinds)', async () => {
    const app = appWith([ENV_ROOT]);
    assert.equal((await body(app, '/avatars/snw_pike_avatar_thumb.png')).text, 'PACK pike-snw thumb');
    assert.equal((await body(app, '/avatars/snw_pike_avatar_panel.png')).text, 'PACK pike-snw panel');
    // The pack codename itself is accepted too (pack_codename: codename first).
    assert.equal((await body(app, '/avatars/snw_pike-snw_avatar.png')).text, 'PACK pike-snw avatar');
});

test('logos are keyed by terminal (and legacy_logo maps to the terminal)', async () => {
    const app = appWith([ENV_ROOT]);
    assert.equal((await body(app, '/avatars/snw_bridge_logo.png')).text, 'PACK bridge logo');
    assert.equal((await body(app, '/avatars/snw_bridge_logo_panel.png')).text, 'PACK bridge logo panel');
    assert.equal((await body(app, '/avatars/snw_science_lab_logo.png')).text, 'PACK science logo');
    // A non-terminal logo the pack holds (snw_lcars_logo.png -> logos/lcars_logo.png).
    assert.equal((await body(app, '/avatars/snw_lcars_logo.png')).text, 'PACK lcars logo');
    assert.equal((await body(app, '/avatars/snw_logo.png')).text, 'PACK pack logo');
});

test('an asset the pack does not hold falls through to express.static', async () => {
    const app = appWith([ENV_ROOT]);
    assert.equal((await body(app, '/avatars/snw_spock_avatar.png')).text, 'STATIC snw spock');
    // Neither pack nor static: the static layer's 404, untouched.
    assert.equal((await body(app, '/avatars/snw_nobody_avatar.png')).status, 404);
    assert.equal((await body(app, '/avatars/snw_bridge_logo_thumb.png')).status, 404);
});

test('a prefix no pack claims (a crew that has not moved) falls through unchanged', async () => {
    const r = await body(appWith([ENV_ROOT]), '/avatars/ios_kirk_avatar.png');
    assert.equal(r.text, 'STATIC ios kirk');
});

test('traversal is rejected: encoded ../, and a pack symlink escaping its pack', async () => {
    const app = appWith([ENV_ROOT]);
    for (const url of [
        '/avatars/..%2F..%2Foutside%2Fsecret.png',
        '/avatars/snw_..%2F..%2F..%2Foutside%2Fsecret_avatar.png',
        '/avatars/snw_pike%2F..%2F..%2F..%2Foutside%2Fsecret_avatar.png',
    ]) {
        const r = await body(app, url);
        assert.notEqual(r.text, 'OUTSIDE secret', `${url} leaked a file outside the packs`);
    }
    // una-snw_avatar.png is a symlink out of the pack: the route refuses it and
    // the static copy answers instead.
    assert.equal((await body(app, '/avatars/snw_una_avatar.png')).text, 'STATIC snw una');
    const index = createThemePackIndex({ roots: [ENV_ROOT], ttlMs: 0 });
    assert.equal(index.resolveLegacyAvatar('snw_una_avatar.png'), null);
    assert.equal(index.resolveLegacyAvatar('../outside/secret.png'), null);
});

test('a planned (inactive) pack is ignored: its prefix falls through to static', async () => {
    const r = await body(appWith([ENV_ROOT]), '/avatars/pln_cap_avatar.png');
    assert.equal(r.text, 'STATIC planned cap');
});

test('AITEAMFORGE_THEMES_DIR is searched first, before the dev and tap layouts', () => {
    // A fake server dir whose ../../.claude/themes-master holds a SECOND SNW pack.
    const serverDir = path.join(TMP, 'repo', 'fleet-monitor', 'server');
    fs.mkdirSync(serverDir, { recursive: true });
    const devRoot = path.join(TMP, 'repo', '.claude', 'themes-master');
    pack(devRoot, 'snw', SNW_MANIFEST, { 'avatars/pike-snw_avatar.png': 'DEV pike' });

    const roots = defaultRoots(serverDir, { AITEAMFORGE_THEMES_DIR: `${path.join(TMP, 'missing')}:${ENV_ROOT}` });
    assert.deepEqual(roots, [
        path.join(TMP, 'missing'),
        ENV_ROOT,
        devRoot,
        path.join(TMP, 'repo', 'share', 'themes'),
        path.join(serverDir, 'themes'),
    ]);
    const prev = process.env.AITEAMFORGE_THEMES_DIR;
    process.env.AITEAMFORGE_THEMES_DIR = ENV_ROOT;
    try {
        const fromEnv = createThemePackIndex({ serverDir, ttlMs: 0 });
        assert.equal(fs.readFileSync(fromEnv.resolveLegacyAvatar('snw_pike_avatar.png'), 'utf8'), 'PACK pike-snw avatar');
        delete process.env.AITEAMFORGE_THEMES_DIR;
        const devOnly = createThemePackIndex({ serverDir, ttlMs: 0 });
        assert.equal(fs.readFileSync(devOnly.resolveLegacyAvatar('snw_pike_avatar.png'), 'utf8'), 'DEV pike');
    } finally {
        if (prev === undefined) delete process.env.AITEAMFORGE_THEMES_DIR;
        else process.env.AITEAMFORGE_THEMES_DIR = prev;
    }
});

// Option A (coordinator, thread c2dfec1f): the 37 flat SNW copies stay in
// public/avatars because the Fly.io image is built from fleet-monitor/server
// alone and carries no packs. Both layouts below use the DEFAULT roots
// (defaultRoots(serverDir)), not an explicit roots list, so they exercise the
// same root discovery server.js gets.
function withThemesEnv(value, fn) {
    const prev = process.env.AITEAMFORGE_THEMES_DIR;
    process.env.AITEAMFORGE_THEMES_DIR = value;
    try {
        return fn();
    } finally {
        if (prev === undefined) delete process.env.AITEAMFORGE_THEMES_DIR;
        else process.env.AITEAMFORGE_THEMES_DIR = prev;
    }
}

function appWithIndex(index) {
    const app = express();
    registerThemePackAvatarRoute(app, index);
    app.use(express.static(PUBLIC, { redirect: false }));
    return app;
}

test('option A dev layout: the pack wins over the flat public/avatars copy', async () => {
    // <repo>/fleet-monitor/server with <repo>/.claude/themes-master/snw holding
    // pike's art; public/avatars ALSO holds snw_pike_avatar.png (different bytes).
    const repo = path.join(TMP, 'optA-dev');
    const serverDir = path.join(repo, 'fleet-monitor', 'server');
    fs.mkdirSync(serverDir, { recursive: true });
    pack(path.join(repo, '.claude', 'themes-master'), 'snw', SNW_MANIFEST,
        { 'avatars/pike-snw_avatar.png': 'DEVPACK pike-snw avatar' });
    const emptyEnv = path.join(TMP, 'optA-dev-empty-env');
    fs.mkdirSync(emptyEnv, { recursive: true });
    const index = withThemesEnv(emptyEnv, () => {
        const idx = createThemePackIndex({ serverDir, ttlMs: 60 * 60 * 1000 });
        idx.index();   // build now, while the env points at the empty dir
        return idx;
    });
    assert.ok(fs.existsSync(path.join(PUBLIC, 'avatars', 'snw_pike_avatar.png')), 'precondition: flat copy present');
    const r = await body(appWithIndex(index), '/avatars/snw_pike_avatar.png');
    assert.equal(r.status, 200);
    assert.equal(r.text, 'DEVPACK pike-snw avatar');
});

test('option A production layout: no pack root anywhere, the flat copy is served', async () => {
    // The Fly.io image: the server dir alone (no ../../.claude/themes-master,
    // no ../../share/themes, no ./themes), AITEAMFORGE_THEMES_DIR an empty dir.
    const serverDir = path.join(TMP, 'optA-prod', 'image', 'app');
    fs.mkdirSync(serverDir, { recursive: true });
    const emptyEnv = path.join(TMP, 'optA-prod-empty-env');
    fs.mkdirSync(emptyEnv, { recursive: true });
    const index = withThemesEnv(emptyEnv, () => {
        const roots = defaultRoots(serverDir);
        assert.equal(roots.length, 4);
        assert.equal(roots[0], emptyEnv);
        assert.deepEqual(fs.readdirSync(emptyEnv), [], 'env root must be empty');
        for (const root of roots.slice(1)) {
            assert.equal(fs.existsSync(root), false, `relative root unexpectedly present: ${root}`);
        }
        const idx = createThemePackIndex({ serverDir, ttlMs: 60 * 60 * 1000 });
        idx.index();
        return idx;
    });
    assert.equal(index.index().bySeries.size, 0, 'no pack may be discovered in the production layout');
    assert.equal(index.resolveLegacyAvatar('snw_pike_avatar.png'), null);
    const r = await body(appWithIndex(index), '/avatars/snw_pike_avatar.png');
    assert.equal(r.status, 200);
    assert.equal(r.text, 'STATIC snw pike (stale copy)');
});

test('the pack index is cached within its TTL and rebuilt after it', () => {
    const root = path.join(TMP, 'ttl-themes');
    pack(root, 'snw', SNW_MANIFEST, {});
    let clock = 1000;
    const index = createThemePackIndex({ roots: [root], ttlMs: 5000, now: () => clock });
    assert.equal(index.resolveLegacyAvatar('snw_pike_avatar.png'), null);
    put(path.join(root, 'snw', 'avatars', 'pike-snw_avatar.png'), 'late');
    // Cached: the file exists but the pack.json was not re-read; the file
    // check itself is live, so the hit appears even within the TTL.
    assert.ok(index.resolveLegacyAvatar('snw_pike_avatar.png'));
    const first = index.index();
    clock += 4999;
    assert.equal(index.index(), first, 'index rebuilt before the TTL expired');
    clock += 1;
    assert.notEqual(index.index(), first, 'index not rebuilt after the TTL');
});

test('legacy URL grammar: longest kind suffix wins, junk is rejected', () => {
    assert.deepEqual(parseLegacyName('snw_pike_avatar_thumb.png'), { prefix: 'snw', name: 'pike', kind: 'avatar_thumb' });
    assert.deepEqual(parseLegacyName('snw_bridge_logo_panel.png'), { prefix: 'snw', name: 'bridge', kind: 'logo_panel' });
    assert.deepEqual(parseLegacyName('ios_stellar_cartography_logo.png'), { prefix: 'ios', name: 'stellar_cartography', kind: 'logo' });
    assert.deepEqual(parseLegacyName('snw_logo_panel.png'), { prefix: 'snw', name: '', kind: 'pack_logo_panel' });
    for (const bad of ['snw_pike_avatar.jpg', 'snw__avatar.png', '../snw_pike_avatar.png', 'SNW_pike_avatar.png', 'snw_pike.png', 'snw_pike_avatar.png/x']) {
        assert.equal(parseLegacyName(bad), null, bad);
    }
});

test('server.js registers the pack avatar route before the static mount', () => {
    const src = fs.readFileSync(path.join(__dirname, '../server.js'), 'utf8');
    const reg = src.indexOf('registerThemePackAvatarRoute(app, themePackIndex, setStaticCacheHeaders);');
    const stat = src.indexOf("app.use(express.static(path.join(__dirname, 'public')");
    assert.ok(reg !== -1, 'server.js does not register the theme-pack avatar route');
    assert.ok(stat !== -1, 'static mount not found (update this test)');
    assert.ok(reg < stat, 'the pack route must be registered before express.static');
});

// ------------------------------------------------------------------ payload

test('normalizeThemeSeries accepts the board theme.series as a string or {series}', () => {
    assert.equal(normalizeThemeSeries('snw'), 'SNW');
    assert.equal(normalizeThemeSeries({ series: 'TNG' }), 'TNG');
    for (const bad of [undefined, null, '', 'TOOLONG', 'S N', { series: 7 }, ['SNW']]) {
        assert.equal(normalizeThemeSeries(bad), null, JSON.stringify(bad));
    }
});

test('GET /api/registered-teams carries an additive theme {series, title}', async () => {
    const { app } = createApp({ themeRoots: [ENV_ROOT] });
    const base = { organization: 'starfleet', kanbanDir: '/tmp/kanban', terminals: { bridge: { developer: 'x' } } };
    // Bound by its prefix (legacy.team_prefix), runtime suffix stripped like base_team().
    await request(app).post('/api/team-register').send({ ...base, team: 'snw-sandbox' }).expect(201);
    // Bound by the board's theme.series (a planned pack still names a theme).
    await request(app).post('/api/team-register').send({ ...base, team: 'zzz', theme: { series: 'pln' } }).expect(201);
    // A board series no pack has is ignored (resolve_theme: a typo never blanks a team).
    await request(app).post('/api/team-register').send({ ...base, team: 'ios', theme: 'NOPE' }).expect(201);

    const res = await request(app).get('/api/registered-teams').expect(200);
    const byTeam = Object.fromEntries(res.body.teams.map((t) => [t.team, t]));
    assert.deepEqual(byTeam['snw-sandbox'].theme, { series: 'SNW', title: 'FIXTURE: STRANGE NEW WORLDS' });
    assert.deepEqual(byTeam.zzz.theme, { series: 'PLN', title: 'FIXTURE PLANNED' });
    assert.ok(Object.prototype.hasOwnProperty.call(byTeam.ios, 'theme'), 'theme key must always be present');
    assert.equal(byTeam.ios.theme, null);
});
