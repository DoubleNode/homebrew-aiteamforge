//
//  theme-packs.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//
'use strict';

/**
 * Crew art from theme packs (XACA-2016 P4c, plan D3/D8).
 *
 * A crew whose art moved into its pack (`.claude/themes-master/<series>/`)
 * keeps its OLD fleet-monitor URL: LCARS and the dashboards still ask for
 * `/avatars/<prefix>_<name>_<kind>.png` (e.g. `snw_pike_avatar.png`). The
 * route below answers those URLs from the pack and calls next() for anything
 * the pack does not hold, so express.static keeps serving every crew that has
 * not moved, byte for byte as before.
 *
 * This is the JS twin of scripts/theme_packs.py (load_packs,
 * legacy_default_map, pack_codename, pack_terminal, resolve_asset, PACK_ASSETS)
 * and reads the same pack.json files directly. It never shells out to python:
 * this runs per image request.
 *
 * Name mapping goes through pack.json, never through string tricks:
 *   avatar*  : codename, else legacy_codename -> codename ('pike' -> 'pike-snw')
 *   logo*    : terminal, else legacy_logo    -> terminal
 *   neither  : the name is used as-is, exactly like resolve_asset's
 *              `pack_codename(...) or name` (this is how `snw_lcars_logo.png`
 *              finds `logos/lcars_logo.png`, which is not a terminal).
 * The pack file must exist; if it does not, the request falls through.
 *
 * Kept in its own module so the tests mount the SAME code server.js uses
 * (tests/helpers/app-factory.js hand-mirrors routes and would test a copy).
 */

const fs = require('fs');
const path = require('path');

// Same rules as theme_packs.py SLUG_RE / SERIES_RE.
const SLUG_RE = /^[a-z0-9][a-z0-9_-]*$/;
const SERIES_RE = /^[A-Z0-9]{2,4}$/;
// A team prefix carries no '_' (it is the first '_'-separated URL segment).
const PREFIX_RE = /^[a-z0-9][a-z0-9-]*$/;

// theme_packs.py PACK_ASSETS, restricted to the image kinds fleet-monitor serves.
// {n} is a codename (avatar*) or a terminal id (logo*).
const PACK_ASSETS = Object.freeze({
    avatar: ['avatars', '{n}_avatar.png'],
    avatar_thumb: ['avatars', '{n}_avatar_thumb.png'],
    avatar_panel: ['avatars', '{n}_avatar_panel.png'],
    logo: ['logos', '{n}_logo.png'],
    logo_panel: ['logos', '{n}_logo_panel.png'],
    pack_logo: ['logos', 'pack_logo.png'],
    pack_logo_thumb: ['logos', 'pack_logo_thumb.png'],
    pack_logo_panel: ['logos', 'pack_logo_panel.png'],
});

// Legacy URL grammar (the inverse of theme_packs.py _legacy_candidates):
//   <prefix>_<name>_<kind>.png   name is lazy so the LONGEST kind suffix wins
//   <prefix>_logo[_thumb|_panel].png  the pack logo (no name)
const LEGACY_ASSET_RE = /^([a-z0-9][a-z0-9-]*)_([a-z0-9][a-z0-9_-]*?)_(avatar_thumb|avatar_panel|avatar|logo_panel|logo)\.png$/;
const LEGACY_PACK_LOGO_RE = /^([a-z0-9][a-z0-9-]*)_logo(|_thumb|_panel)\.png$/;

const DEFAULT_TTL_MS = 30 * 1000;

/**
 * Pack roots in search order: $AITEAMFORGE_THEMES_DIR (colon-separated) first,
 * then the dev layout, the tap layout, and an in-image copy (`<server>/themes`,
 * for a deploy whose build context is the server dir alone).
 */
function defaultRoots(serverDir, env = process.env) {
    const fromEnv = String(env.AITEAMFORGE_THEMES_DIR || '')
        .split(':')
        .filter(Boolean)
        .map((p) => path.resolve(p));
    return [
        ...fromEnv,
        path.resolve(serverDir, '..', '..', '.claude', 'themes-master'),
        path.resolve(serverDir, '..', '..', 'share', 'themes'),
        path.resolve(serverDir, 'themes'),
    ];
}

function readManifest(file) {
    try {
        const data = JSON.parse(fs.readFileSync(file, 'utf8'));
        return data && typeof data === 'object' && !Array.isArray(data) ? data : null;
    } catch (err) {
        return null;
    }
}

function teamPrefixOf(manifest) {
    const legacy = manifest.legacy;
    const prefix = legacy && typeof legacy === 'object' ? legacy.team_prefix : null;
    return typeof prefix === 'string' && PREFIX_RE.test(prefix) ? prefix : null;
}

function isActive(manifest) {
    // theme_packs.py agent_files: a missing status reads as active.
    return (manifest.status === undefined ? 'active' : manifest.status) === 'active';
}

/**
 * Build the index: {SERIES: pack} (first root that has a series wins, as
 * load_packs does), plus {team_prefix: SERIES} maps derived the way
 * legacy_default_map does (sorted by series, first claim wins).
 */
function buildIndex(roots) {
    const bySeries = new Map();
    for (const root of roots) {
        let realRoot;
        let entries;
        try {
            realRoot = fs.realpathSync(root);
            if (!fs.statSync(realRoot).isDirectory()) continue;
            entries = fs.readdirSync(realRoot).sort();
        } catch (err) {
            continue;
        }
        for (const entry of entries) {
            const dir = path.join(realRoot, entry);
            const manifest = readManifest(path.join(dir, 'pack.json'));
            if (!manifest) continue;
            const series = manifest.series;
            if (typeof series !== 'string' || !SERIES_RE.test(series) || bySeries.has(series)) continue;
            let realDir;
            try {
                realDir = fs.realpathSync(dir);
            } catch (err) {
                continue;
            }
            // The pack dir itself must sit inside its root (a symlinked pack dir
            // pointing elsewhere is not a pack of this root).
            if (!realDir.startsWith(realRoot + path.sep)) continue;
            bySeries.set(series, { series, dir: realDir, manifest });
        }
    }

    const themeByPrefix = new Map();   // every pack (resolve_theme semantics)
    const artByPrefix = new Map();     // active packs only (planned packs serve nothing)
    for (const series of [...bySeries.keys()].sort()) {
        const pack = bySeries.get(series);
        const prefix = teamPrefixOf(pack.manifest);
        if (!prefix) continue;
        if (!themeByPrefix.has(prefix)) themeByPrefix.set(prefix, series);
        if (isActive(pack.manifest) && !artByPrefix.has(prefix)) artByPrefix.set(prefix, series);
    }
    return { bySeries, themeByPrefix, artByPrefix };
}

function terminalEntry(manifest, key, value) {
    const terminals = Array.isArray(manifest.terminals) ? manifest.terminals : [];
    return terminals.find((e) => e && typeof e === 'object' && e[key] === value) || null;
}

/** theme_packs.py pack_codename: a real codename wins over a legacy_codename. */
function packCodename(manifest, name) {
    for (const key of ['codename', 'legacy_codename']) {
        const entry = terminalEntry(manifest, key, name);
        if (entry && typeof entry.codename === 'string') return entry.codename;
    }
    return null;
}

/** theme_packs.py pack_terminal: terminal, else legacy_logo. */
function packTerminal(manifest, name) {
    for (const key of ['terminal', 'legacy_logo']) {
        const entry = terminalEntry(manifest, key, name);
        if (entry && typeof entry.terminal === 'string') return entry.terminal;
    }
    return null;
}

/**
 * Parse a legacy avatar URL file name. Returns {prefix, kind, name} or null.
 */
function parseLegacyName(fileName) {
    if (typeof fileName !== 'string') return null;
    const m = LEGACY_ASSET_RE.exec(fileName);
    if (m) return { prefix: m[1], name: m[2], kind: m[3] };
    const p = LEGACY_PACK_LOGO_RE.exec(fileName);
    if (p) return { prefix: p[1], name: '', kind: `pack_logo${p[2]}` };
    return null;
}

/**
 * @param {object} [opts]
 * @param {string[]} [opts.roots]     explicit pack roots (tests); default defaultRoots(serverDir)
 * @param {string}   [opts.serverDir] fleet-monitor/server (default: this lib's parent)
 * @param {number}   [opts.ttlMs]     index cache lifetime (default 30s; 0 = rebuild every call)
 * @param {() => number} [opts.now]
 */
function createThemePackIndex(opts = {}) {
    const serverDir = opts.serverDir || path.join(__dirname, '..');
    const ttlMs = Number.isFinite(opts.ttlMs) ? opts.ttlMs : DEFAULT_TTL_MS;
    const now = opts.now || Date.now;
    let cached = null;
    let builtAt = 0;

    function index() {
        const t = now();
        if (!cached || t - builtAt >= ttlMs) {
            const roots = Array.isArray(opts.roots) ? opts.roots.map((r) => path.resolve(r)) : defaultRoots(serverDir);
            cached = buildIndex(roots);
            builtAt = t;
        }
        return cached;
    }

    /**
     * Absolute path of the pack file behind a legacy avatar URL file name, or
     * null (unknown prefix, planned pack, unmapped name, missing file, or a
     * path that escapes its pack).
     */
    function resolveLegacyAvatar(fileName) {
        const parsed = parseLegacyName(fileName);
        if (!parsed) return null;
        const idx = index();
        const series = idx.artByPrefix.get(parsed.prefix);
        if (!series) return null;
        const pack = idx.bySeries.get(series);
        const { kind } = parsed;
        let name = parsed.name;
        if (kind.startsWith('avatar')) {
            name = packCodename(pack.manifest, name) || name;
        } else if (kind === 'logo' || kind === 'logo_panel') {
            name = packTerminal(pack.manifest, name) || name;
        }
        if (!kind.startsWith('pack_logo') && !SLUG_RE.test(name)) return null;

        const [sub, tmpl] = PACK_ASSETS[kind];
        const candidate = path.join(pack.dir, sub, tmpl.replace('{n}', name));
        let real;
        try {
            real = fs.realpathSync(candidate);
            if (!fs.statSync(real).isFile()) return null;
        } catch (err) {
            return null;
        }
        // Containment: the REAL file (symlinks resolved) must sit under the pack dir.
        if (!real.startsWith(pack.dir + path.sep)) return null;
        return real;
    }

    /**
     * Theme a registered team wears, for the /api/registered-teams payload:
     * the board's theme.series when a pack of that series exists, else the
     * pack whose legacy.team_prefix claims the team's base id (resolve_theme
     * order, minus the conf file the server cannot see). null when neither.
     */
    function teamTheme(teamId, boardSeries) {
        const idx = index();
        let series = null;
        if (typeof boardSeries === 'string' && idx.bySeries.has(boardSeries.toUpperCase())) {
            series = boardSeries.toUpperCase();
        } else if (typeof teamId === 'string' && teamId) {
            series = idx.themeByPrefix.get(teamId.split('-', 1)[0]) || null;
        }
        if (!series) return null;
        const { manifest } = idx.bySeries.get(series);
        return {
            series,
            title: typeof manifest.title === 'string' && manifest.title ? manifest.title : null,
        };
    }

    return { resolveLegacyAvatar, teamTheme, index };
}

/**
 * Normalise the optional `theme` field of POST /api/team-register: the board's
 * theme.series, sent either as 'SNW' or as {series: 'SNW'}. Anything else is
 * null (ignored, never a 400: a typo on a board must not block registration).
 */
function normalizeThemeSeries(theme) {
    const raw = theme && typeof theme === 'object' ? theme.series : theme;
    if (typeof raw !== 'string') return null;
    const series = raw.toUpperCase();
    return SERIES_RE.test(series) ? series : null;
}

/**
 * Register GET /avatars/<file>.png, answered from the packs. Register BEFORE
 * express.static(public): a pack miss calls next() and static serves as before.
 *
 * @param {import('express').Application} app
 * @param {ReturnType<typeof createThemePackIndex>} packIndex
 * @param {(res: object, filePath: string) => void} [setHeaders]
 */
function registerThemePackAvatarRoute(app, packIndex, setHeaders) {
    app.get('/avatars/:file', (req, res, next) => {
        const file = packIndex.resolveLegacyAvatar(req.params.file);
        if (!file) return next();
        if (typeof setHeaders === 'function') setHeaders(res, file);
        // dotfiles: 'allow' is explicit because the dev pack root sits under
        // `.claude/` (send's default only blocks a dot LAST segment today);
        // the path was already proven to be a real file inside its pack.
        res.sendFile(file, { dotfiles: 'allow' }, (err) => {
            if (err && !res.headersSent) next();
        });
    });
}

module.exports = {
    PACK_ASSETS,
    createThemePackIndex,
    defaultRoots,
    normalizeThemeSeries,
    parseLegacyName,
    registerThemePackAvatarRoute,
};
