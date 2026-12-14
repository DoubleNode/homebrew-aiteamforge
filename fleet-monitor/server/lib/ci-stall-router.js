//
//  ci-stall-router.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * CI stall router (XACA-1993-003).
 *
 * WHY. On 2026-11-25 and 2026-11-27 the only eligible macOS host sat at `mem-pressure` for 2-4.5 h. The
 * ci-queue-age / ci-no-capacity HIGH incidents fired, reached the LCARS notice feed, and nobody who could act
 * was told: the run coordinator never heard, and the lead got (at most) one page at onset and then silence.
 *
 * WHAT. evaluate(alerts.openIncidents()) is called once per dispatcher tick. For every OPEN stall incident
 * (types in STALL_TYPES) it sends ONE message per stage of SCHEDULE_MS, measured from the incident's
 * openedAt: onset, then 1 h, then 3 h while it lasts. Each sink is told the stage and may opt out of some:
 * the coordinator sink gets every stage; the lead sink skips onset because ci-dispatch-alerts already paged
 * the lead at onset through the fleet notice route.
 *
 * DEDUPE. One incident = one stall key: `type|ref|openedAt`. ci-dispatch-alerts already folds flapping
 * inside its clear-hysteresis into one incident, so a flap is not a new stall; a stall that genuinely closes
 * and comes back is a NEW incident with a new openedAt, so it re-arms (onset again). A key that is no longer
 * open is forgotten on the next evaluate(). An incident in its clear window (clearSince set) sends nothing:
 * the condition has stopped, so a 1 h / 3 h "still stalled" would be false.
 *
 * MISSED STAGES. When a tick arrives after more than one stage boundary (server restart, long tick) only the
 * LATEST due stage is sent, never a burst. A stage is marked sent when it is ATTEMPTED: a sink failure is
 * logged and the next stage is the retry (no 15-minute re-send loop at the coordinator's inbox).
 *
 * NEVER THROWS. A sink that throws or rejects is logged (error type and short message only) and never
 * propagates into the dispatcher's alert loop.
 */

const STALL_TYPES = Object.freeze(['ci-queue-age', 'ci-no-capacity']);
const HOUR = 60 * 60 * 1000;
const SCHEDULE_MS = Object.freeze([0, HOUR, 3 * HOUR]);
const STAGE_NAMES = Object.freeze(['onset', '1h', '3h']);

function clean(v, max) {
    // eslint-disable-next-line no-control-regex
    return String(v === undefined || v === null ? '' : v).replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, max);
}

/** 125 -> "2m05s", 7260 -> "2h01m", null -> "unknown". */
function formatWait(sec) {
    if (!Number.isFinite(sec) || sec < 0) return 'unknown';
    const s = Math.floor(sec);
    if (s < 60) return `${s}s`;
    if (s < 3600) return `${Math.floor(s / 60)}m${String(s % 60).padStart(2, '0')}s`;
    return `${Math.floor(s / 3600)}h${String(Math.floor((s % 3600) / 60)).padStart(2, '0')}m`;
}

/**
 * The message for one incident at one stage. Pure.
 * @returns {{key, type, ref, stage, stageIndex, title, text, facts}}
 */
function describe(inc, stageIndex) {
    const f = inc.facts || {};
    const stage = STAGE_NAMES[stageIndex] || `stage${stageIndex}`;
    const what = inc.type === 'ci-no-capacity' ? 'no eligible CI machine' : 'CI jobs queued past the threshold';
    const host = f.host || 'unknown';
    const labels = f.labels || 'unknown';
    const depth = Number.isFinite(f.depth) ? String(f.depth) : 'unknown';
    const wait = formatWait(f.oldestWaitSec);
    const reason = f.reason || 'none reported';
    const repos = f.repos || 'unknown';
    const lead = stageIndex === 0 ? 'CI STALL' : `CI STALL still active after ${stage}`;
    const title = clean(`${lead}: ${what} on ${labels} (host ${host})`, 200);
    const text = clean([
        `${lead} [${inc.type}]: ${what}.`,
        `host=${host} labels=${labels} depth=${depth} oldest_wait=${wait} reason=${reason} repos=${repos}`,
        `ref=${inc.ref}.`,
        'Act: free the host (Fleet Monitor CI/CD tab shows each host\'s eligibility reasons), wait it out (raise --ci-queue-stall-minutes, never 0), or ask the lead to merge without a NON-required check.',
        'kb-pr-monitor reports the same stall as CI_QUEUED_STALL (exit 25).',
    ].join(' '), 1000);
    return { key: keyOf(inc), type: inc.type, ref: inc.ref, stage, stageIndex, title, text, facts: Object.assign({}, f) };
}

function keyOf(inc) { return `${inc.type}|${inc.ref}|${inc.openedAt}`; }

/**
 * @param {object} opts
 * @param {Array<{name: string, send: Function, stages?: number[]}>} opts.sinks
 *        send(message) may return anything or a Promise; stages = the stage indexes this sink wants (default all)
 * @param {Function} [opts.now]
 * @param {object}   [opts.logger]
 * @param {number[]} [opts.scheduleMs]  default SCHEDULE_MS (tests may shrink it)
 */
function createStallRouter(opts) {
    const o = opts || {};
    const now = typeof o.now === 'function' ? o.now : Date.now;
    const log = o.logger || console;
    const schedule = Array.isArray(o.scheduleMs) && o.scheduleMs.length ? o.scheduleMs.slice() : SCHEDULE_MS.slice();
    const sinks = (Array.isArray(o.sinks) ? o.sinks : []).filter((s) => s && typeof s.send === 'function');
    /** stall key -> highest stage index already sent */
    const sent = new Map();

    function warn(msg) {
        const fn = log.warn || log.log;
        if (typeof fn === 'function') { try { fn.call(log, `[CI-STALL] ${msg}`); } catch (_) { /* never throw */ } }
    }
    const errText = (e) => `${(e && e.name) || 'Error'}: ${clean(e && e.message, 120)}`;

    function deliver(msg) {
        for (const s of sinks) {
            if (Array.isArray(s.stages) && !s.stages.includes(msg.stageIndex)) continue;
            try {
                const out = s.send(Object.assign({}, msg, { facts: Object.assign({}, msg.facts) }));
                if (out && typeof out.then === 'function') {
                    Promise.resolve(out).then((r) => {
                        if (r && r.ok === false) warn(`${s.name} did not deliver ${msg.stage} for ${msg.type} (${msg.ref}): ${clean(r.reason, 80) || 'no reason'}`);
                    }, (e) => warn(`${s.name} rejected ${msg.stage} for ${msg.type} (${msg.ref}): ${errText(e)}`));
                }
            } catch (e) {
                warn(`${s.name} threw on ${msg.stage} for ${msg.type} (${msg.ref}): ${errText(e)}`);
            }
        }
    }

    /**
     * @param {Array<object>} incidents  ci-dispatch-alerts openIncidents()
     * @returns {Array<{key, stage}>} what was sent this call
     */
    function evaluate(incidents) {
        const out = [];
        try {
            const nowMs = now();
            const live = new Set();
            for (const inc of Array.isArray(incidents) ? incidents : []) {
                if (!inc || !STALL_TYPES.includes(inc.type) || !Number.isFinite(inc.openedAt)) continue;
                const key = keyOf(inc);
                live.add(key);
                if (inc.clearSince !== null && inc.clearSince !== undefined) continue;   // clearing: say nothing more
                const elapsed = nowMs - inc.openedAt;
                let due = -1;
                for (let i = 0; i < schedule.length; i++) if (elapsed >= schedule[i]) due = i;
                const prev = sent.has(key) ? sent.get(key) : -1;
                if (due <= prev) continue;
                sent.set(key, due);   // attempted = sent (see MISSED STAGES)
                const msg = describe(inc, due);
                deliver(msg);
                out.push({ key, stage: msg.stage });
            }
            for (const k of [...sent.keys()]) if (!live.has(k)) sent.delete(k);   // cleared: re-arm
        } catch (e) {
            warn(`evaluate failed (${errText(e)})`);
        }
        return out;
    }

    /** Diagnostics: [{key, stage}] currently tracked. */
    const tracked = () => [...sent].map(([key, i]) => ({ key, stage: STAGE_NAMES[i] || `stage${i}` }));

    return { evaluate, tracked };
}

module.exports = { createStallRouter, describe, formatWait, STALL_TYPES, SCHEDULE_MS, STAGE_NAMES };
