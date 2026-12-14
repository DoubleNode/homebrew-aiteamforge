//
//  ci-stall-coordinator.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';

/**
 * kb-msg to the active run coordinator, sent BY the server (XACA-1993-003).
 *
 * No new transport: this composes the pieces kb-msg Tier 2 already uses, in-process.
 *   1. WHO. Every team's kanban-reporter pushes its full board to POST /api/kanban-push (server.js
 *      pushedBoards). An open orchestration run is releases[].orchestration with activeRunId and no closedAt;
 *      its coordinator is "team:terminal" (or {address}), the same reading as
 *      kanban-hooks/release_orchestrator.py active_run() / coordinator_address(). Batch runs (REL-BATCH-*) are
 *      releases too, so they are covered. SCOPE (PR #1503 review): only a run with a lane whose `current` item
 *      has an open PR (current.prNumber) can be waiting on CI, so a run with no PR in flight is never messaged.
 *      Boards carry no GitHub repo, so the message names the stalled jobs' repos (facts.repos) instead; the
 *      per-PR signal is the run monitor's ITEM_CI_STALLED, which reads the lane's own checks.
 *   2. WHERE. registeredTeams[team].machines is the SET of vault machine slugs that team registered from
 *      (XACA-1089-002) - the namespace kb-msg and the relay consume. The message goes to each (bounded): a
 *      directed record for a terminal that does not live on a machine is an unread inbox row there, never a
 *      misdelivery to someone else.
 *   3. HOW. Seal the kb-msg record (msg-client.js cmdSend's schema) to that machine's registered PUBLIC key
 *      (vault machine registry) and enqueue the opaque envelope in the relay store (msg-relay-routes
 *      enqueueSealedEnvelope). The recipient's fleet-reporter pulls and opens it on its normal cadence
 *      (~30-60 s) into the same inbox a kb-msg send reaches. The server never opens anything.
 *
 * NEVER REJECTS: send() resolves {ok, sent, reason?}; every failure is logged by type, never by value.
 */

const ADDR_RE = /^[a-z0-9][a-z0-9-]*:[a-z0-9][a-z0-9_-]*$/;   // == release_orchestrator.ADDR_RE / bash _kb_orch_addr_valid
const SLUG_RE = /^[a-z][a-z0-9-]*$/;
const MAX_MACHINES_PER_TEAM = 4;
const MAX_COORDINATORS = 8;
const FROM_TEAM = 'fleet-monitor';
const FROM_TERMINAL = 'ci-stall';

function coordinatorAddress(v) {
    const a = v && typeof v === 'object' ? v.address : v;
    return typeof a === 'string' && ADDR_RE.test(a) ? a : null;
}

/** True when a run has a lane whose current item has an open PR (a positive integer prNumber). Pure. */
function hasPrInFlight(orch) {
    const lanes = orch && Array.isArray(orch.lanes) ? orch.lanes : [];
    return lanes.some((l) => {
        const n = l && l.current && typeof l.current === 'object' ? l.current.prNumber : undefined;
        return Number.isInteger(n) && n > 0;
    });
}

/** Open-run coordinator addresses across pushed boards whose run has a PR in flight (unique, bounded). Pure; never throws. */
function activeCoordinators(boards) {
    const out = [];
    try {
        for (const entry of boards || []) {
            const board = entry && entry.board ? entry.board : entry;
            for (const rel of (board && Array.isArray(board.releases)) ? board.releases : []) {
                const orch = rel && rel.orchestration;
                if (!orch || typeof orch !== 'object' || !orch.activeRunId || orch.closedAt || !hasPrInFlight(orch)) continue;
                const addr = coordinatorAddress(orch.coordinator);
                if (addr && !out.some((c) => c.address === addr)) out.push({ address: addr, release: String(rel.id || ''), runId: String(orch.activeRunId) });
                if (out.length >= MAX_COORDINATORS) return out;
            }
        }
    } catch (_) { /* a malformed board never breaks the alert loop */ }
    return out;
}

/** A team's registered vault machine slugs, most recently seen first (bounded). Pure; never throws. */
function machinesOf(teamRecord) {
    try {
        const m = teamRecord && teamRecord.machines;
        if (!m || typeof m !== 'object') return [];
        const ts = (v) => { const t = Date.parse(v && v.lastSeen); return Number.isFinite(t) ? t : 0; };
        return Object.keys(m).filter((s) => SLUG_RE.test(s) && s.length <= 64)
            .sort((a, b) => ts(m[b]) - ts(m[a])).slice(0, MAX_MACHINES_PER_TEAM);
    } catch (_) { return []; }
}

/**
 * @param {object} deps
 * @param {Function} deps.listBoards      () => iterable of pushed-board entries ({board} or a board)
 * @param {Function} deps.getTeam         (team) => registered team record | undefined
 * @param {Function} deps.findPublicKey   (machineSlug) => base64 public key | null
 * @param {Function} deps.seal            async (plaintext, publicKeyB64) => base64 sealed box
 * @param {Function} deps.enqueue         async (envelope) => {ok, error?}
 * @param {Function} [deps.randomId]      () => hex id
 * @param {Function} [deps.now]
 * @param {object}   [deps.logger]
 */
function createCoordinatorMessenger(deps) {
    const d = deps || {};
    const now = typeof d.now === 'function' ? d.now : Date.now;
    const log = d.logger || console;
    const randomId = typeof d.randomId === 'function' ? d.randomId : () => require('crypto').randomBytes(16).toString('hex');
    const say = (m) => { const fn = log.warn || log.log; if (typeof fn === 'function') { try { fn.call(log, `[CI-STALL] ${m}`); } catch (_) { /* never throw */ } } };
    const errType = (e) => (e && e.name) || 'Error';

    async function sendOne(address, machine, text) {
        const [toTeam, toTerminal] = address.split(':');
        const pub = d.findPublicKey(machine);
        if (typeof pub !== 'string' || !pub) return { ok: false, error: 'no-public-key' };
        const createdAt = new Date(now()).toISOString().replace(/\.\d{3}Z$/, 'Z');
        const record = {
            id: randomId(), from_team: FROM_TEAM, from_terminal: FROM_TERMINAL,
            to_team: toTeam, to_terminal: toTerminal, to: address, body: text,
            thread_id: randomId(), origin: 'relay', created_at: createdAt, read_at: null, acked: false,
        };
        const ciphertext = await d.seal(JSON.stringify(record), pub);
        return d.enqueue({
            id: record.id, to_team: toTeam, to_terminal: toTerminal, machine,
            from: `${FROM_TEAM}:${FROM_TERMINAL}`, ciphertext, thread_id: record.thread_id, created_at: createdAt,
        });
    }

    /**
     * @param {{text: string, type: string, ref: string, stage: string}} msg  a ci-stall-router message
     * @returns {Promise<{ok: boolean, sent: number, reason?: string, to?: string[]}>}
     */
    async function send(msg) {
        try {
            const coords = activeCoordinators(d.listBoards());
            if (!coords.length) {
                say(`${msg.type} ${msg.stage} (${msg.ref}): no active orchestration run with a PR in flight, no coordinator to message`);
                return { ok: false, sent: 0, reason: 'no-active-run' };
            }
            let sent = 0;
            const to = [];
            for (const c of coords) {
                const machines = machinesOf(d.getTeam(c.address.split(':')[0]));
                if (!machines.length) { say(`coordinator ${c.address}: team has no registered machine slug; cannot relay`); continue; }
                for (const m of machines) {
                    try {
                        const r = await sendOne(c.address, m, msg.text);
                        if (r && r.ok) { sent++; to.push(`${c.address}@${m}`); } else say(`coordinator ${c.address}@${m}: relay enqueue failed (${(r && r.error) || 'no result'})`);
                    } catch (e) { say(`coordinator ${c.address}@${m}: seal/enqueue threw (${errType(e)})`); }
                }
            }
            if (sent) say(`${msg.type} ${msg.stage} (${msg.ref}) relayed to ${to.join(', ')}`);
            return sent ? { ok: true, sent, to } : { ok: false, sent: 0, reason: 'no-route' };
        } catch (e) {
            say(`coordinator send failed (${errType(e)})`);
            return { ok: false, sent: 0, reason: 'send-failed' };
        }
    }

    return { send };
}

module.exports = { createCoordinatorMessenger, activeCoordinators, hasPrInFlight, machinesOf, coordinatorAddress, FROM_TEAM, FROM_TERMINAL };
