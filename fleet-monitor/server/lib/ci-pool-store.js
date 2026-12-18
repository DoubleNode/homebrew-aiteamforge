//
//  ci-pool-store.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * CI pool store (XACA-1441-004, plan D4/D8, Contract §C7).
 *
 * Persists data/ci-pool.json: dispatcher config (allowlist, poolLabel,
 * jobClasses, thresholds) and one record per machine (enabled, paused + who/
 * when/why, host preference, threshold overrides, host-credential hash).
 *
 *  - DORMANT BY DEFAULT: a machine with no record is not enabled; a new record
 *    is `enabled:false`; an empty allowlist admits no repo.
 *  - FAIL CLOSED: unknown fields and bad types are rejected, never coerced or
 *    dropped. A corrupt file on load is moved aside (".corrupt-<ts>") and the
 *    store starts from dormant defaults; it never crashes boot.
 *  - `machines[m].paused` is the ONLY pause field the dispatcher reads (§C7).
 *  - NO PLAINTEXT CREDENTIALS: per-host secrets (minted by the operator routes,
 *    XACA-1422-012) are stored only as sha256 hex and compared with
 *    crypto.timingSafeEqual. Each machine has TWO independent hashes: `keyHash`
 *    (pool agent credential, `fcp_`) and `telemetryKeyHash` (CI telemetry
 *    credential, `fct_`, XACA-1422). A file written before XACA-1422 has no
 *    `telemetryKeyHash`; load() reads that one missing field as null.
 *  - Every mutation validates the whole candidate, writes atomically
 *    (temp + rename) and rolls the in-memory state back if the write fails.
 */

const fs     = require('fs');
const path   = require('path');
const crypto = require('crypto');
const { exactNamesOf } = require('./ci-machine-aliases');

const SCHEMA_VERSION = 1;
const GIB = 1024 * 1024 * 1024;

const MACHINE_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const REPO_RE = /^[A-Za-z0-9-]{1,39}\/[A-Za-z0-9._-]{1,100}$/;
const LABEL_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const JOB_NAME_RE = /^[^\u0000-\u001f]{1,200}$/;
const HASH_RE = /^[0-9a-f]{64}$/;
const MAX_MACHINES = 64;
const MAX_ALLOWLIST = 256;
const MAX_JOB_CLASSES = 256;
const MAX_REASON = 500;
const JOB_CLASS_VALUES = ['long', 'short'];

/**
 * Threshold name -> [min, max, integer?, minExclusive?]. Bounds are inclusive unless the optional 4th
 * element is true, which makes `min` EXCLUSIVE (XACA-2078: a ratio of 0 would refuse every host).
 */
const THRESHOLD_BOUNDS = {
    memReclaimableBytes: [0, 1024 * GIB, true],
    swapUsedBytes:       [0, 1024 * GIB, true],
    memFreePct:          [0, 100, false],
    loadPerCpu:          [0, 64, false],
    pollStaleMs:         [1000, 600000, true],
    memPressureLevel:    [1, 4, true],
    swapGrowthBytesPerHour: [0, 1024 * GIB, true],
    swapUsedRatio:       [0, 1, false, true],
};

/**
 * XACA-1708-003: thresholds added after pools were already on disk. `config.thresholds` is validated
 * requireAll, so a stored pool written before these existed would fail to load if they were required.
 * They are OPTIONAL in storage; effectiveThresholds() fills them from DEFAULT_THRESHOLDS when absent.
 */
// XACA-2078: swapUsedRatio joins them for the same reason.
const OPTIONAL_THRESHOLDS = ['memPressureLevel', 'swapGrowthBytesPerHour', 'swapUsedRatio'];

const DEFAULT_THRESHOLDS = Object.freeze({
    memReclaimableBytes: 1.5 * GIB,   // macOS job needs >= 1.5 GiB (XACA-1436)
    swapUsedBytes: Math.round(2.8 * GIB), // LEGACY agents only (no memPressureLevel): gate is swapUsed < this
    memFreePct: 35,                   // gate is memFreePct >= this
    loadPerCpu: 0.75,                 // refuse 'load-high' only when load1/ncpu >= this AND load5/ncpu >= this (sustained); agents without load5: load1-only (XACA-1763)
    pollStaleMs: 30000,               // gate is now - lastPoll <= this
    // XACA-1708-003: pressure-based gate for agents that report memPressureLevel.
    memPressureLevel: 2,              // refuse when kern.memorystatus_vm_pressure_level >= this (1 normal, 2 warn, 4 critical)
    // Refuse when swap is GROWING faster than this (normalized to per hour). 1 GiB/h is a first guess, not
    // measured: a host genuinely thrashing pages out far more than that on a 16 GiB box, while a sticky
    // high-water mark (the 2026-10-31 m1mini case: 3.6 GiB used, flat) reads ~0. Revisit with fleet data.
    swapGrowthBytesPerHour: GIB,
    // XACA-2078: refuse when swapUsed / swapTotal >= this, for PRESSURE-REPORTING agents (memPressureLevel
    // present) that send swapTotalBytes; legacy agents keep the absolute swapUsedBytes gate instead.
    // macOS grows swap on demand, so near-full swap means the
    // host is out of headroom even while memPressureLevel still reads normal.
    swapUsedRatio: 0.90,
});

/**
 * XACA-2078: machine-readable notes on thresholds whose scope is narrower than the name suggests.
 * Served as `config.thresholdNotes` by GET /api/ci-pool so the UI can label them honestly.
 */
const THRESHOLD_NOTES = Object.freeze({
    swapUsedBytes: 'legacy-agents-only', // only gates agents that do not report memPressureLevel
});

const DEFAULT_JOB_CLASSES = Object.freeze({
    'shell-suite': 'long', 'bats': 'long', 'pytest-suite': 'long',
});

const CONFIG_FIELDS = ['allowlist', 'poolLabel', 'jobClasses', 'thresholds'];
const MACHINE_FIELDS = ['enabled', 'paused', 'pausedBy', 'pausedAt', 'pauseReason',
                        'prefers', 'thresholds', 'keyHash', 'telemetryKeyHash', 'mode', 'repos'];
// XACA-1445-011: `mode` is OPTIONAL (absent = 'live'), so pools written before it existed stay valid
// and defaultMachine() is unchanged. 'shadow' = decide and record, never mint (per-host rollback R1).
// XACA-1459: `repos` is OPTIONAL too (absent / null = UNBOUND). A non-empty array of exact "owner/repo"
// strings BINDS the machine: it serves only those repos, and those repos place only on machines bound to them.
const OPTIONAL_MACHINE_FIELDS = ['mode', 'repos'];
const MAX_BOUND_REPOS = 50;
const MACHINE_MODES = ['live', 'shadow'];
// XACA-1465-003: `fallbackSwitches` is OPTIONAL at the top level (absent = never set = defaults), so a pool
// written before it existed stays valid and defaultPool() is unchanged. An explicit [] means "read nothing".
const TOP_FIELDS = ['schemaVersion', 'config', 'machines', 'fallbackSwitches'];

const SWITCH_OWNER_RE = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/;
const SWITCH_REPO_RE = /^[A-Za-z0-9._-]{1,100}$/;
const SWITCH_VARIABLE_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
const SWITCH_LABEL_RE = /^[\x20-\x7e]{1,32}$/;   // printable ASCII, trimmed by the validator
// XACA-1465-017: `fallsBackTo` is OPTIONAL -- names another switch (same owner/repo) the workflow's `||` chain
// falls through to when this variable is unset/empty (CI_LINUX_RUNNER_HEAVY -> CI_LINUX_RUNNER).
const SWITCH_FIELDS = ['owner', 'repo', 'variable', 'label', 'fallsBackTo'];
const MAX_SWITCH_VARIABLE = 255;
const MAX_FALLBACK_SWITCHES = 20;

/** Routing switches read when none were ever configured: dev-team's three. Frozen, deep. */
const DEFAULT_FALLBACK_SWITCHES = Object.freeze([
    Object.freeze({ owner: 'DoubleNode', repo: 'dev-team', variable: 'CI_LINUX_RUNNER', label: 'LINUX' }),
    Object.freeze({ owner: 'DoubleNode', repo: 'dev-team', variable: 'CI_MACOS_RUNNER', label: 'MACOS' }),
    Object.freeze({ owner: 'DoubleNode', repo: 'dev-team', variable: 'CI_LINUX_RUNNER_HEAVY', label: 'LINUX HEAVY', fallsBackTo: 'CI_LINUX_RUNNER' }),
]);

const has = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
const isPlainObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const clone = (o) => JSON.parse(JSON.stringify(o));

function defaultConfig() {
    return {
        allowlist: [],
        poolLabel: 'fleet-pool',
        jobClasses: Object.assign({}, DEFAULT_JOB_CLASSES),
        thresholds: Object.assign({}, DEFAULT_THRESHOLDS),
    };
}

function defaultMachine() {
    return {
        enabled: false, paused: false, pausedBy: null, pausedAt: null,
        pauseReason: null, prefers: null, thresholds: {}, keyHash: null,
        telemetryKeyHash: null,
    };
}

function defaultPool() {
    return { schemaVersion: SCHEMA_VERSION, config: defaultConfig(), machines: {} };
}

/** sha256 hex of a host secret. Throws on empty / non-string input. */
function hashSecret(secret) {
    if (typeof secret !== 'string' || secret.length === 0) throw new TypeError('secret must be a non-empty string');
    return crypto.createHash('sha256').update(secret, 'utf8').digest('hex');
}

// ---------------------------------------------------------------- validation
// Each validator returns an array of problem strings (empty = valid).

function unknownFields(obj, allowed, where) {
    return Object.keys(obj).filter((k) => !allowed.includes(k)).map((k) => `${where}: unknown field "${k}"`);
}

function validateThresholds(t, where, requireAll) {
    if (!isPlainObject(t)) return [`${where}: must be an object`];
    const errs = unknownFields(t, Object.keys(THRESHOLD_BOUNDS), where);
    for (const [name, [min, max, int, minExclusive]] of Object.entries(THRESHOLD_BOUNDS)) {
        if (!has(t, name)) {
            if (requireAll && !OPTIONAL_THRESHOLDS.includes(name)) errs.push(`${where}.${name}: required`);
            continue;
        }
        const v = t[name];
        const belowMin = minExclusive ? v <= min : v < min;
        if (typeof v !== 'number' || !Number.isFinite(v) || belowMin || v > max || (int && !Number.isInteger(v))) {
            errs.push(`${where}.${name}: must be a ${int ? 'integer' : 'number'} in ${minExclusive ? '(' : '['}${min}, ${max}]`);
        }
    }
    return errs;
}

function validateConfig(c) {
    if (!isPlainObject(c)) return ['config: must be an object'];
    const errs = unknownFields(c, CONFIG_FIELDS, 'config');
    for (const f of CONFIG_FIELDS) if (!has(c, f)) errs.push(`config.${f}: required`);
    if (errs.length) return errs;

    if (!Array.isArray(c.allowlist) || c.allowlist.length > MAX_ALLOWLIST ||
        !c.allowlist.every((r) => typeof r === 'string' && REPO_RE.test(r))) {
        errs.push('config.allowlist: must be an array of "owner/repo" strings');
    } else if (new Set(c.allowlist.map((r) => r.toLowerCase())).size !== c.allowlist.length) {
        errs.push('config.allowlist: duplicate entry');
    }
    if (typeof c.poolLabel !== 'string' || !LABEL_RE.test(c.poolLabel)) {
        errs.push('config.poolLabel: must be a label string');
    }
    if (!isPlainObject(c.jobClasses)) {
        errs.push('config.jobClasses: must be an object');
    } else {
        const names = Object.keys(c.jobClasses);
        if (names.length > MAX_JOB_CLASSES) errs.push('config.jobClasses: too many entries');
        for (const n of names) {
            if (!JOB_NAME_RE.test(n)) errs.push(`config.jobClasses: bad job name "${n}"`);
            if (!JOB_CLASS_VALUES.includes(c.jobClasses[n])) errs.push(`config.jobClasses["${n}"]: must be long|short`);
        }
    }
    errs.push(...validateThresholds(c.thresholds, 'config.thresholds', true));
    return errs;
}

/** XACA-1459: `repos` must be null (unbound) or a non-empty, duplicate-free (case-insensitive) array of "owner/repo". */
function validateRepos(v, where) {
    if (v === null) return [];
    if (!Array.isArray(v) || v.length === 0 || v.length > MAX_BOUND_REPOS) {
        return [`${where}: must be null (unbound) or a non-empty array of at most ${MAX_BOUND_REPOS} "owner/repo" strings`];
    }
    if (!v.every((r) => typeof r === 'string' && REPO_RE.test(r) && !/\/\.{1,2}$/.test(r))) return [`${where}: every entry must be an exact "owner/repo" string`];
    if (new Set(v.map((r) => r.toLowerCase())).size !== v.length) return [`${where}: duplicate entry`];
    return [];
}

function validateMachine(m, id) {
    const where = `machines["${id}"]`;
    if (!MACHINE_ID_RE.test(id)) return [`${where}: bad machine id`];
    if (!isPlainObject(m)) return [`${where}: must be an object`];
    const errs = unknownFields(m, MACHINE_FIELDS, where);
    for (const f of MACHINE_FIELDS) if (!OPTIONAL_MACHINE_FIELDS.includes(f) && !has(m, f)) errs.push(`${where}.${f}: required`);
    if (errs.length) return errs;

    if (typeof m.enabled !== 'boolean') errs.push(`${where}.enabled: must be boolean`);
    if (typeof m.paused !== 'boolean') errs.push(`${where}.paused: must be boolean`);
    for (const f of ['pausedBy', 'pauseReason']) {
        if (m[f] !== null && (typeof m[f] !== 'string' || m[f].length > MAX_REASON)) {
            errs.push(`${where}.${f}: must be null or a string (max ${MAX_REASON})`);
        }
    }
    if (m.pausedAt !== null && (typeof m.pausedAt !== 'string' || Number.isNaN(Date.parse(m.pausedAt)))) {
        errs.push(`${where}.pausedAt: must be null or an ISO timestamp`);
    }
    if (has(m, 'mode') && !MACHINE_MODES.includes(m.mode)) errs.push(`${where}.mode: must be "live" or "shadow"`);
    if (has(m, 'repos')) errs.push(...validateRepos(m.repos, `${where}.repos`));
    if (m.prefers !== null && !JOB_CLASS_VALUES.includes(m.prefers)) {
        errs.push(`${where}.prefers: must be null, "long" or "short"`);
    }
    errs.push(...validateThresholds(m.thresholds, `${where}.thresholds`, false));
    if (m.keyHash !== null && (typeof m.keyHash !== 'string' || !HASH_RE.test(m.keyHash))) {
        errs.push(`${where}.keyHash: must be null or 64 lowercase hex chars (sha256)`);
    }
    if (m.telemetryKeyHash !== null && (typeof m.telemetryKeyHash !== 'string' || !HASH_RE.test(m.telemetryKeyHash))) {
        errs.push(`${where}.telemetryKeyHash: must be null or 64 lowercase hex chars (sha256)`);
    }
    return errs;
}

/** Validate the fallback-switch list. Returns problem strings (empty = valid). */
function validateFallbackSwitches(list, where = 'fallbackSwitches') {
    if (!Array.isArray(list)) return [`${where}: must be an array`];
    if (list.length > MAX_FALLBACK_SWITCHES) return [`${where}: at most ${MAX_FALLBACK_SWITCHES} entries`];
    const errs = [];
    const seen = new Set();
    list.forEach((e, i) => {
        const w = `${where}[${i}]`;
        if (!isPlainObject(e)) { errs.push(`${w}: must be an object`); return; }
        errs.push(...unknownFields(e, SWITCH_FIELDS, w));
        const str = (f) => (typeof e[f] === 'string' ? e[f] : null);
        if (str('owner') === null || !SWITCH_OWNER_RE.test(e.owner)) errs.push(`${w}.owner: must be a GitHub owner name`);
        if (str('repo') === null || !SWITCH_REPO_RE.test(e.repo)) errs.push(`${w}.repo: must be a repository name`);
        if (str('variable') === null || e.variable.length > MAX_SWITCH_VARIABLE || !SWITCH_VARIABLE_RE.test(e.variable)) {
            errs.push(`${w}.variable: must be an Actions variable name (letters, digits, underscore; max ${MAX_SWITCH_VARIABLE})`);
        }
        if (str('label') === null || e.label !== e.label.trim() || !SWITCH_LABEL_RE.test(e.label)) {
            errs.push(`${w}.label: must be 1-32 printable characters with no leading/trailing space`);
        }
        if (errs.length === 0 || !errs.some((m) => m.startsWith(w))) {
            const key = `${e.owner}/${e.repo}/${e.variable}`.toLowerCase();
            if (seen.has(key)) errs.push(`${w}: duplicate (owner, repo, variable)`);
            seen.add(key);
        }
    });
    // XACA-1465-017: fallsBackTo must name ANOTHER switch of the SAME owner/repo in this list; no cycles.
    const keyOf = (e) => `${e.owner}/${e.repo}/${e.variable}`.toLowerCase();
    const byKey = new Map();
    list.forEach((e) => {
        if (isPlainObject(e) && typeof e.owner === 'string' && typeof e.repo === 'string' && typeof e.variable === 'string') byKey.set(keyOf(e), e);
    });
    const linkTarget = (e) => (isPlainObject(e) && typeof e.fallsBackTo === 'string'
        ? byKey.get(`${e.owner}/${e.repo}/${e.fallsBackTo}`.toLowerCase()) : undefined);
    list.forEach((e, i) => {
        if (!isPlainObject(e) || !has(e, 'fallsBackTo')) return;
        const w = `${where}[${i}].fallsBackTo`;
        if (typeof e.fallsBackTo !== 'string' || e.fallsBackTo.length > MAX_SWITCH_VARIABLE || !SWITCH_VARIABLE_RE.test(e.fallsBackTo)) {
            errs.push(`${w}: must be an Actions variable name`); return;
        }
        if (typeof e.variable === 'string' && e.fallsBackTo.toLowerCase() === e.variable.toLowerCase()) {
            errs.push(`${w}: cannot refer to itself`); return;
        }
        if (!linkTarget(e)) { errs.push(`${w}: must name another switch of the same owner/repo in the list`); return; }
        let cur = linkTarget(e);
        const trail = new Set([keyOf(e)]);
        while (cur) {
            if (trail.has(keyOf(cur))) { errs.push(`${w}: forms a cycle`); return; }
            trail.add(keyOf(cur));
            cur = linkTarget(cur);
        }
    });
    return errs;
}

function validatePool(p) {
    if (!isPlainObject(p)) return ['pool: must be an object'];
    const errs = unknownFields(p, TOP_FIELDS, 'pool');
    if (p.schemaVersion !== SCHEMA_VERSION) errs.push(`pool.schemaVersion: must be ${SCHEMA_VERSION}`);
    errs.push(...validateConfig(p.config));
    if (has(p, 'fallbackSwitches')) errs.push(...validateFallbackSwitches(p.fallbackSwitches));
    if (!isPlainObject(p.machines)) {
        errs.push('pool.machines: must be an object');
    } else {
        const ids = Object.keys(p.machines);
        if (ids.length > MAX_MACHINES) errs.push('pool.machines: too many machines');
        for (const id of ids) errs.push(...validateMachine(p.machines[id], id));
    }
    return errs;
}

/**
 * XACA-1422: a ci-pool.json written before the telemetry credential existed has no
 * `telemetryKeyHash`. Read that one missing field as null so an upgrade does not move a
 * valid file aside and wipe every machine's config. Nothing else is defaulted: any other
 * missing or unknown field still fails validation.
 */
function upgradeLegacy(parsed) {
    if (!isPlainObject(parsed) || !isPlainObject(parsed.machines)) return;
    for (const m of Object.values(parsed.machines)) {
        if (isPlainObject(m) && !has(m, 'telemetryKeyHash')) m.telemetryKeyHash = null;
    }
}

/**
 * XACA-1937: rename every record keyed by an OLD machine name (ci-machine-aliases) to its new name,
 * carrying every field as-is (keyHash, telemetryKeyHash, enabled, paused + who/when/why, thresholds,
 * prefers, mode, repos). Idempotent: a pool with no old-name keys is untouched.
 *
 * If BOTH the old and the new key exist, nothing is merged: the new-name record is kept and the old one
 * is returned in `conflicts` (the caller writes it to a side file and logs it) so an operator can
 * reconcile by hand. Mutates `parsed`. Returns {renamed: [[old, new]], conflicts: [{from, to, record}]}.
 */
function migrateAliases(parsed) {
    const out = { renamed: [], conflicts: [] };
    if (!isPlainObject(parsed) || !isPlainObject(parsed.machines)) return out;
    const next = {};
    const ids = Object.keys(parsed.machines);
    // New-name records first, so a both-present conflict always keeps the new one whatever the key order.
    // Exact table spellings only (exactNamesOf), the same rule resolveId() and the routes use: a record keyed
    // 'M1Mini' is an unknown name, not an alias, so it is never renamed and later dropped as a conflict (PR #1400 test).
    const target = (id) => exactNamesOf(id)[0];
    for (const id of ids) if (target(id) === id) next[id] = parsed.machines[id];
    for (const id of ids) {
        const to = target(id);
        if (to === id) continue;
        if (has(next, to)) { out.conflicts.push({ from: id, to, record: parsed.machines[id] }); continue; }
        next[to] = parsed.machines[id];
        out.renamed.push([id, to]);
    }
    if (out.renamed.length || out.conflicts.length) parsed.machines = next;
    return out;
}

// --------------------------------------------------------------- persistence

/** temp + rename (same idiom as ci-runners-routes.js). */
function writeAtomic(file, obj) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const tmp = `${file}.tmp-${process.pid}`;
    try {
        fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), { mode: 0o600 });
        fs.renameSync(tmp, file);
    } catch (e) {
        try { fs.unlinkSync(tmp); } catch (_) { /* nothing to clean */ }
        throw e;
    }
}

/**
 * @param {{file: string, logger?: {error?: Function}}} opts
 */
function createPoolStore(opts) {
    if (!opts || typeof opts.file !== 'string' || !opts.file) throw new TypeError('createPoolStore: file is required');
    const file = opts.file;
    const log = opts.logger || console;
    let pool = defaultPool();
    // XACA-1937: what the last load() did to old-name records (load() itself still returns {ok:true}).
    let migration = { renamed: [], conflicts: [], conflictsFile: null };

    /**
     * XACA-1937: the record key a lookup by `id` acts on. An exact key wins; otherwise the record stored
     * under another name of the same machine (old or new). Nothing stored for the group -> `id` itself, so
     * a create keeps the name it was given (load() renames an old-name record on the next boot).
     */
    function resolveId(id) {
        if (typeof id !== 'string' || has(pool.machines, id)) return id;
        for (const n of exactNamesOf(id)) if (has(pool.machines, n)) return n;
        return id;
    }

    function commit(candidate) {
        const errs = validatePool(candidate);
        if (errs.length) return { ok: false, error: errs.join('; ') };
        const previous = pool;
        pool = candidate;
        try {
            writeAtomic(file, pool);
        } catch (e) {
            pool = previous;
            return { ok: false, error: `write failed: ${e.message}` };
        }
        return { ok: true };
    }

    /** Never throws. Missing file = dormant defaults. Corrupt/invalid = moved aside + defaults. */
    function load() {
        let raw;
        try {
            raw = fs.readFileSync(file, 'utf8');
        } catch (e) {
            pool = defaultPool();
            if (e.code === 'ENOENT') return { ok: true, fresh: true };
            if (log.error) log.error(`[CI-POOL] cannot read ${file}: ${e.message}`);
            return { ok: false, error: e.message };
        }
        let parsed;
        let errs;
        let migrated = { renamed: [], conflicts: [] };
        try {
            parsed = JSON.parse(raw); upgradeLegacy(parsed); migrated = migrateAliases(parsed); errs = validatePool(parsed);
        } catch (e) { errs = [`not valid JSON: ${e.message}`]; }
        if (errs.length) {
            const aside = `${file}.corrupt-${Date.now()}`;
            try { fs.renameSync(file, aside); } catch (_) { /* best effort */ }
            if (log.error) log.error(`[CI-POOL] ${file} rejected (${errs[0]}); moved aside, starting dormant`);
            pool = defaultPool();
            return { ok: false, error: errs.join('; '), movedTo: aside };
        }
        pool = parsed;
        migration = { renamed: [], conflicts: [], conflictsFile: null };
        if (migrated.renamed.length || migrated.conflicts.length) {
            for (const [from, to] of migrated.renamed) {
                if (log.log) log.log(`[CI-POOL] XACA-1937: renamed machine record '${from}' -> '${to}' (all fields carried)`);
            }
            migration.renamed = migrated.renamed.map(([from, to]) => ({ from, to }));
            let asideSaved = true;
            if (migrated.conflicts.length) {
                const aside = `${file}.alias-conflict-${Date.now()}`;
                try { writeAtomic(aside, { conflicts: migrated.conflicts }); } catch (e) {
                    // The dropped record exists nowhere else: never persist a pool that loses it. The file on
                    // disk keeps the old record, and the next load retries the side file (PR #1400 review).
                    // It is also put BACK in memory under its old name, so a later admin write (updateConfig,
                    // upsertMachine, a secret setter) cannot save the pool without it either (PR #1400 round 2).
                    // Both names then stay live until an operator reconciles; data beats tidy routing here.
                    asideSaved = false;
                    for (const c of migrated.conflicts) pool.machines[c.from] = c.record;
                    if (log.error) log.error(`[CI-POOL] XACA-1937: cannot write ${aside} (${e.message}); alias migration NOT persisted, ${file} left unchanged`);
                }
                for (const c of migrated.conflicts) {
                    if (log.error) log.error(`[CI-POOL] XACA-1937: both '${c.from}' and '${c.to}' records exist; ${asideSaved ? `kept '${c.to}', dropped '${c.from}' WITHOUT merging (saved to ${aside})` : `side file failed, so BOTH are kept; reconcile by hand`}`);
                }
                migration.conflicts = migrated.conflicts.map((c) => ({ from: c.from, to: c.to }));
                migration.conflictsFile = asideSaved ? aside : null;
            }
            if (asideSaved) {
                const saved = save();
                if (!saved.ok && log.error) log.error(`[CI-POOL] XACA-1937: alias migration not persisted: ${saved.error}`);
            }
        }
        return { ok: true };
    }

    function save() {
        try { writeAtomic(file, pool); return { ok: true }; } catch (e) { return { ok: false, error: e.message }; }
    }

    const getConfig = () => clone(pool.config);
    const listMachines = () => clone(pool.machines);
    const getMachine = (id) => {
        const k = resolveId(id);
        return typeof k === 'string' && has(pool.machines, k) ? clone(pool.machines[k]) : null;
    };

    /** Replace any subset of config fields; the merged result must validate. */
    function updateConfig(patch) {
        if (!isPlainObject(patch)) return { ok: false, error: 'patch must be an object' };
        const bad = unknownFields(patch, CONFIG_FIELDS, 'config');
        if (bad.length) return { ok: false, error: bad.join('; ') };
        const next = clone(pool);
        for (const f of Object.keys(patch)) next.config[f] = clone(patch[f]);
        return commit(next);
    }

    /**
     * Create or update a machine. Patchable: enabled, paused, pauseReason,
     * prefers, thresholds. pausedBy/pausedAt are server-set from `meta.by` /
     * `meta.now` when `paused` flips (never client-supplied); un-pausing clears
     * all three. The credential hash is set only via setHostSecret().
     */
    function upsertMachine(rawId, patch, meta) {
        if (typeof rawId !== 'string' || !MACHINE_ID_RE.test(rawId)) return { ok: false, error: 'bad machine id' };
        const id = resolveId(rawId);
        if (!isPlainObject(patch)) return { ok: false, error: 'patch must be an object' };
        const patchable = ['enabled', 'paused', 'pauseReason', 'prefers', 'thresholds', 'mode', 'repos'];
        const bad = unknownFields(patch, patchable, 'machine patch');
        if (bad.length) return { ok: false, error: bad.join('; ') };

        const next = clone(pool);
        const exists = has(next.machines, id);
        if (!exists && Object.keys(next.machines).length >= MAX_MACHINES) return { ok: false, error: 'too many machines' };
        const m = exists ? next.machines[id] : defaultMachine();
        const wasPaused = m.paused;
        for (const f of Object.keys(patch)) m[f] = clone(patch[f]);
        if (m.paused === true && wasPaused !== true) {
            const by = meta && meta.by;
            const now = meta && Number.isFinite(meta.now) ? meta.now : Date.now();
            m.pausedBy = typeof by === 'string' ? by.slice(0, MAX_REASON) : null;
            m.pausedAt = new Date(now).toISOString();
        } else if (m.paused === false) {
            m.pausedBy = null; m.pausedAt = null; m.pauseReason = null;
        }
        next.machines[id] = m;
        return commit(next);
    }

    /** Store only sha256(secret). The plaintext is never retained. */
    function setHostSecret(rawId, secret) {
        if (!getMachine(rawId)) return { ok: false, error: 'unknown machine' };
        const id = resolveId(rawId);
        let h;
        try { h = hashSecret(secret); } catch (e) { return { ok: false, error: e.message }; }
        const next = clone(pool);
        next.machines[id].keyHash = h;
        return commit(next);
    }

    function clearHostSecret(rawId) {
        if (!getMachine(rawId)) return { ok: false, error: 'unknown machine' };
        const id = resolveId(rawId);
        const next = clone(pool);
        next.machines[id].keyHash = null;
        return commit(next);
    }

    /** Constant-time compare of sha256(candidate) with the stored hash. Unknown machine / none stored / bad input -> false. */
    function verifyHostSecret(id, secret) {
        return verifyHash(id, 'keyHash', secret);
    }

    function verifyHash(id, field, secret) {
        const m = getMachine(id);
        if (!m || !m[field] || typeof secret !== 'string' || secret.length === 0) return false;
        const a = Buffer.from(hashSecret(secret), 'hex');
        const b = Buffer.from(m[field], 'hex');
        return a.length === b.length && crypto.timingSafeEqual(a, b);
    }

    /** CI telemetry credential (`fct_`, XACA-1422): same contract as the host-secret trio, independent hash. */
    function setTelemetrySecret(rawId, secret) {
        if (!getMachine(rawId)) return { ok: false, error: 'unknown machine' };
        const id = resolveId(rawId);
        let h;
        try { h = hashSecret(secret); } catch (e) { return { ok: false, error: e.message }; }
        const next = clone(pool);
        next.machines[id].telemetryKeyHash = h;
        return commit(next);
    }

    function clearTelemetrySecret(rawId) {
        if (!getMachine(rawId)) return { ok: false, error: 'unknown machine' };
        const id = resolveId(rawId);
        const next = clone(pool);
        next.machines[id].telemetryKeyHash = null;
        return commit(next);
    }

    function verifyTelemetrySecret(id, secret) {
        return verifyHash(id, 'telemetryKeyHash', secret);
    }

    /** Configured routing switches, or dev-team's defaults when never set. Always a defensive copy. */
    const getFallbackSwitches = () => clone(has(pool, 'fallbackSwitches') ? pool.fallbackSwitches : DEFAULT_FALLBACK_SWITCHES);

    /**
     * Replace the switch list. `null` clears it back to "never set" (defaults). `[]` is stored and means
     * "read nothing". Entries are stored as the validated {owner, repo, variable, label} only.
     */
    function setFallbackSwitches(list) {
        const next = clone(pool);
        if (list === null) {
            delete next.fallbackSwitches;
        } else {
            const errs = validateFallbackSwitches(list);
            if (errs.length) return { ok: false, error: errs.join('; ') };
            next.fallbackSwitches = list.map((e) => (has(e, 'fallsBackTo')
                ? { owner: e.owner, repo: e.repo, variable: e.variable, label: e.label, fallsBackTo: e.fallsBackTo }
                : { owner: e.owner, repo: e.repo, variable: e.variable, label: e.label }));
        }
        return commit(next);
    }

    return {
        getFallbackSwitches, setFallbackSwitches,
        load, save, getConfig, updateConfig, listMachines, getMachine, upsertMachine, resolveId,
        lastMigration: () => clone(migration),
        setHostSecret, clearHostSecret, verifyHostSecret,
        setTelemetrySecret, clearTelemetrySecret, verifyTelemetrySecret, file,
    };
}

module.exports = {
    SCHEMA_VERSION, GIB, DEFAULT_THRESHOLDS, DEFAULT_JOB_CLASSES, THRESHOLD_BOUNDS, THRESHOLD_NOTES,
    MACHINE_ID_RE, REPO_RE, DEFAULT_FALLBACK_SWITCHES, MAX_FALLBACK_SWITCHES, validateFallbackSwitches,
    defaultPool, defaultConfig, defaultMachine, validatePool, validateConfig, validateMachine,
    hashSecret, migrateAliases, createPoolStore, validateRepos, MAX_BOUND_REPOS,
};
