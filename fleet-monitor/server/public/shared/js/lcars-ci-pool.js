//
//  lcars-ci-pool.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

// === XACA-1444-002: per-machine CI pool cards + Enable/Pause/Resume controls ===
//
// window.LCARSCIPool.render(poolBody, containerEl, opts)
//   poolBody : parsed GET /api/ci-pool response (null/missing => renders nothing)
//   opts     : { fetch, document, now } -- all injectable for tests.
//              fetch defaults to window.fleetApiFetch (admin tier; a 401 flows
//              into its unlock dialog). `now` is accepted for contract parity;
//              ages are server-clock only (serverTime - lastPollAt).
//
// Rules this file lives by:
//   1. State is TEXT badge + glyph + token border, never colour alone.
//      draining/resuming use a static glyph -- no looping animation.
//   2. ABSENT != ZERO: null/missing capacity renders an em dash with
//      aria-label="not reported", never 0.
//   3. ESCAPE EVERYTHING from the payload (machine names / reasons are hostile).
//   4. Controls are native <button>s. A control that cannot act stays focusable
//      with aria-disabled="true" + aria-describedby (never the disabled attr).
//   5. Idempotent render: patches cards by machine id, leaves untouched cards
//      alone, and restores focus if the focused control had to be re-rendered.
//   6. Pause is never silent: a real role="dialog" confirm, then (on 409
//      wouldStrand) a second confirm before re-PUTting with confirm:true.
//   7. After a successful write the root dispatches a bubbling
//      `cicd-pool:changed` event; lcars-cicd.js answers with an immediate refresh.

(function(root) {
    'use strict';

    var API = '/api/ci-pool/machines/';
    var DASH = '—';
    var ENABLE_CMD = 'aiteamforge ci enable';
    var STATES = {
        enabled:  { label: 'ENABLED',  glyph: '●' },
        disabled: { label: 'DISABLED', glyph: '○' },
        draining: { label: 'DRAINING', glyph: '◐' },
        paused:   { label: 'PAUSED',   glyph: '❚❚' },
        resuming: { label: 'RESUMING', glyph: '◑' },
        unknown:  { label: 'UNKNOWN',  glyph: '?' }
    };

    function esc(v) {
        return String(v === null || v === undefined ? '' : v)
            .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
            .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    }
    function isNum(v) { return typeof v === 'number' && isFinite(v); }
    function safeId(s) {
        var str = String(s), h = 0, i;
        for (i = 0; i < str.length; i++) h = (h * 31 + str.charCodeAt(i)) | 0;
        return str.replace(/[^A-Za-z0-9_-]/g, '_') + '-' + (h >>> 0).toString(36);
    }
    function dash() { return '<span aria-label="not reported">' + DASH + '</span>'; }
    function gib(b) { return (b / 1073741824).toFixed(1) + ' GiB'; }
    function num2(n) { return (Math.round(n * 100) / 100).toString(); }

    // ---- dispatcher slots (XACA-1579-002/003) ---------------------------------
    // A slot's `busy` only means "runner process launched"; whether a job is bound lives on the joined
    // assignment (slot.assignmentId -> assignments[].id, same /api/ci-pool payload). Every slot lands in
    // exactly ONE bucket so the printed counts always sum to the per-OS total.
    var SLOT_BUCKETS = [
        { k: 'idle', t: 'idle', always: true },
        { k: 'reserved', t: 'reserved', always: true, tip: 'reserved: runner launched for this slot, no job running on it yet' },
        { k: 'running', t: 'running', always: true },
        { k: 'starting', t: 'starting' },
        { k: 'cleaning', t: 'cleaning' },
        { k: 'broken', t: 'broken', warn: true },
        { k: 'busyUnknown', t: 'busy (unknown)', tip: 'busy, but no matching assignment in the payload' },
        { k: 'other', t: 'unrecognized' }
    ];
    function slotBucket(s, byId) {
        var st = s && s.state;
        if (st === 'idle' || st === 'starting' || st === 'cleaning' || st === 'broken') return st;
        if (st !== 'busy') return 'other';
        var a = s.assignmentId !== null && s.assignmentId !== undefined ? byId[s.assignmentId] : null;
        if (!a) return 'busyUnknown';
        if (a.state === 'running' || (a.state === 'started' && a.boundJob)) return 'running';
        if (a.state === 'started' || a.state === 'delivered') return 'reserved';
        return 'busyUnknown';
    }
    function slotRows(slots, assignments) {
        if (!Array.isArray(slots) || !slots.length) return [];
        var byId = Object.create(null), perOs = Object.create(null), order = [];
        (Array.isArray(assignments) ? assignments : []).forEach(function(a) {
            if (a && a.id !== null && a.id !== undefined) byId[a.id] = a;
        });
        slots.forEach(function(s) {
            var os = s && s.os ? String(s.os) : 'Unknown';
            if (!perOs[os]) { perOs[os] = { total: 0, n: {} }; order.push(os); }
            var b = slotBucket(s, byId);
            perOs[os].total++;
            perOs[os].n[b] = (perOs[os].n[b] || 0) + 1;
        });
        order.sort(function(a, b) {   // Linux, then macOS, then anything else alphabetically
            var rank = function(o) { return o === 'Linux' ? 0 : o === 'macOS' ? 1 : 2; };
            return rank(a) - rank(b) || (a < b ? -1 : a > b ? 1 : 0);
        });
        return order.map(function(os) {
            var o = perOs[os], parts = [];
            SLOT_BUCKETS.forEach(function(bk) {
                var n = o.n[bk.k] || 0;
                if (!n && !bk.always) return;
                var txt = esc(n + ' ' + bk.t);
                if (bk.warn) txt = '<span class="cicd-warn">' + txt + '</span>';
                if (bk.tip) txt = '<span title="' + esc(bk.tip) + '">' + txt + '</span>';
                parts.push(txt);
            });
            return [os + ' slots (' + o.total + ')', parts.join(' · '), 'cicd-pool-slot-os'];
        });
    }

    // ---- swap (XACA-2078) ---------------------------------------------------
    // Effective swap-exhaustion limit: config.thresholds.swapUsedRatio when it is a ratio in (0, 1], else the
    // server default (the gate itself never runs without a limit, so neither does the flag).
    // Per-host overrides (machines[id].thresholds) win over the pool config, mirroring the server's
    // effectiveThresholds(); only numeric values override, so a bad override never hides the pool value.
    function effThreshold(m, cfg, key) {
        var mt = m && m.thresholds, ct = cfg && cfg.thresholds;
        if (mt && isNum(mt[key])) return mt[key];
        return ct && isNum(ct[key]) ? ct[key] : null;
    }
    function swapRatioLimit(m, cfg) {
        var r = effThreshold(m, cfg, 'swapUsedRatio');
        return isNum(r) && r > 0 && r <= 1 ? r : DEFAULT_SWAP_USED_RATIO;
    }
    // A LEGACY agent sends no memPressureLevel at all: the server gates it on the absolute swapUsedBytes only
    // (swap-high) and never applies the ratio gate, so the row must describe the gate THIS host is on.
    function isLegacyAgent(m) {
        return !!(m && m.capacity && typeof m.capacity === 'object' && m.capacity.memPressureLevel === undefined);
    }
    function hasReason(m, code) {
        var e = m && m.eligibility, r = e && Array.isArray(e.reasons) ? e.reasons : [];
        return r.indexOf(code) !== -1;
    }
    // "29.9 GiB / 31.1 GiB (96.2%)" when the agent reports a positive swap total, else just the used size.
    // Flagged (amber + visible "nearly exhausted" text, never colour alone) at/over the limit or when the pool
    // gate already refused with swap-exhausted. The limit hint is visible text, never a tooltip; the absolute
    // swapUsedBytes threshold is labelled from config.thresholdNotes so the UI never claims it gates everyone.
    function swapHtml(m, su, st, cfg) {
        if (su === null) return dash();
        var limit = swapRatioLimit(m, cfg), ratio = st !== null && st > 0 ? su / st : null;
        var abs = effThreshold(m, cfg, 'swapUsedBytes'), legacy = isLegacyAgent(m);
        var txt = gib(su) + (ratio === null ? '' : ' / ' + gib(st) + ' (' + fmtPct(ratio) + ')');
        var flag, hint;
        if (legacy) {
            // Server rule: swap-high unless swapUsedBytes < limit.
            flag = (abs !== null && !(su < abs)) || hasReason(m, 'swap-high');
            hint = abs !== null ? 'Refuses at \u2265 ' + gib(abs) + ' swap used (legacy agent: absolute limit)' : 'Legacy agent: absolute swap limit';
        } else {
            flag = (ratio !== null && ratio >= limit) || hasReason(m, 'swap-exhausted');
            hint = 'Refuses at \u2265 ' + fmtPct(limit) + ' of swap used';
            if (abs !== null) {
                var notes = cfg && cfg.thresholdNotes;
                var note = notes && typeof notes.swapUsedBytes === 'string' ? notes.swapUsedBytes : null;
                hint += '; absolute limit ' + gib(abs) +
                    (note === 'legacy-agents-only' ? ' not applied (legacy agents only)' : note ? ' (' + note.replace(/-/g, ' ') + ')' : '');
            }
        }
        var h = flag ? '<span class="cicd-warn cicd-pool-swap-warn" data-cicd-pool-swap-flag>' + esc(txt + ' \u2014 ' + (legacy ? 'over limit' : 'nearly exhausted')) + '</span>'
            : '<span data-cicd-pool-swap>' + esc(txt) + '</span>';
        return h + ' <span class="cicd-pool-swap-limit" data-cicd-pool-swap-limit>' + esc(hint) + '</span>';
    }

    function capacityRows(m, serverTime, assignments, cfg) {
        var c = m.capacity && typeof m.capacity === 'object' ? m.capacity : null;
        var g = function(k) { return c && isNum(c[k]) ? c[k] : null; };
        var rows = [];
        var rec = g('memReclaimableBytes'), free = g('memFreePct');
        rows.push(['Reclaimable memory', rec === null ? dash() :
            esc(gib(rec)) + (free === null ? '' : ' (' + esc(Math.round(free)) + '% free)')]);
        rows.push(['Swap used / total', swapHtml(m, g('swapUsedBytes'), g('swapTotalBytes'), cfg)]);
        var l1 = g('load1'), l5 = g('load5'), l15 = g('load15');
        rows.push(['Load (1m / 5m / 15m)', l1 === null ? dash() :
            esc(num2(l1) + (l5 === null ? '' : ' / ' + num2(l5)) + (l15 === null ? '' : ' / ' + num2(l15)))]);
        var nc = g('ncpu');
        rows.push(['VM CPUs', nc === null ? dash() : esc(nc + ' CPUs')]);
        var mt = g('memTotalBytes');
        rows.push(['VM memory', mt === null ? dash() : esc(gib(mt))]);
        var sr = slotRows(m.slots, assignments);
        // The legend is visible text, not a tooltip: title= never reaches keyboard, touch or most screen readers.
        rows.push(['Dispatcher slots (JIT)', sr.length ? '<span class="cicd-pool-hint">One-job runners the dispatcher starts on demand. ' +
            'Reserved = runner launched, not yet running a job. Persistent runners are listed under PERSISTENT RUNNERS.</span>' : dash(),
            sr.length ? 'cicd-pool-slots-head' : '']);
        sr.forEach(function(r) { rows.push(r); });
        var ageText = DASH;
        var lp = Date.parse(m.lastPollAt), sv = Date.parse(serverTime);
        if (!isNaN(lp) && !isNaN(sv)) {
            var s = Math.max(0, Math.round((sv - lp) / 1000));
            ageText = s < 90 ? s + ' s ago' : Math.round(s / 60) + ' min ago';
        }
        // A bare text span: render() patches it in place so the ticking "N s ago" never rebuilds the card.
        rows.push(['Last poll', '<span data-cicd-pool-age' + (ageText === DASH ? ' aria-label="not reported"' : '') + '>' + esc(ageText) + '</span>']);
        return rows;
    }

    // ---- which control a card gets ---------------------------------------
    function controlFor(id, m) {
        // Controls follow the RAW flags, never the derived state: an enabled, unpaused machine always
        // offers Pause, even while it reads resuming / unknown (PR #1101 round 1).
        if (m.enabled !== true) {
            var c = { action: 'enable', label: 'Enable' };
            if (m.capability === 'dormant') {
                c.block = 'CI capability is dormant on this machine. Run the command below on the machine itself (needs sudo); a browser cannot do it.';
                c.command = ENABLE_CMD;
            }
            return c;
        }
        if (m.paused === true) return { action: 'resume', label: 'Resume' };
        return { action: 'pause', label: 'Pause' };
    }

    // ---- expand state (XACA-1476-004) ---------------------------------------
    // Source of truth for which cards are expanded: machine id -> boolean, IN MEMORY ONLY (never storage).
    // cardHtml() reads it, so a signature-driven card.innerHTML rewrite keeps the card's state. Absent = collapsed.
    var expandState = new Map();
    function isExpanded(id) { return expandState.get(String(id)) === true; }
    function setExpanded(id, on) { expandState.set(String(id), on === true); }
    var CHEV_CLOSED = '\u25B8', CHEV_OPEN = '\u25BE';   // same glyphs as lcars-division-collapse.js

    // ---- XACA-1704-004: REFUSING state (admin says accepting, the pool gate says no) ------------------
    // m.state === 'enabled' only means "admin enabled and not paused". m.eligibility (server, job-independent)
    // says whether the pool would actually place a job here. Missing eligibility (older server) => no change.
    // Frozen: exported by reference as LCARSCIPool.REASON_TEXT and read by lcars-ci-queue.js (XACA-1789).
    // Covers every reason code ci-dispatch-placement.js can emit; a text equal to its code (hyphens as spaces) renders without a suffix.
    var REASON_TEXT = Object.freeze({
        'no-report': 'no health report', 'stale-poll': 'poll is stale', 'swap-high': 'swap use too high',
        'mem-pressure': 'memory pressure high', 'swap-growing': 'swap growing too fast', 'mem-free-low': 'free memory too low',
        'load-high': 'load too high', 'load-malformed': 'load report malformed', 'not-enabled': 'not enabled', 'paused': 'paused',
        'binding-malformed': 'repo binding malformed', 'job-os-unknown': 'job OS unknown',
        'label-mismatch': 'job pinned to another host',
        'load-missing': 'load not reported', 'mem-free-missing': 'free memory not reported',
        'mem-pressure-malformed': 'memory pressure report malformed', 'mem-reclaimable-low': 'reclaimable memory too low',
        'mem-reclaimable-missing': 'reclaimable memory not reported', 'no-clock': 'no clock to judge poll age',
        'no-idle-slot': 'no idle slot', 'no-last-poll': 'poll time missing', 'no-machine-record': 'no machine record',
        'no-slots': 'no slots reported', 'poll-in-future': 'poll time is in the future',
        'repo-not-bound': 'repo not bound to this host', 'repo-reserved': 'repo reserved for another host',
        'swap-growth-malformed': 'swap growth report malformed', 'swap-missing': 'swap not reported',
        'swap-exhausted': 'swap nearly exhausted', 'swap-total-malformed': 'swap total report malformed',
        'vm-not-running': 'VM not running'
    });

    function isRefusing(m) {
        return !!m && m.state === 'enabled' && !!m.eligibility && typeof m.eligibility === 'object' &&
            m.eligibility.eligible === false;
    }
    function fmtBytes(b) {
        if (!isNum(b)) return null;
        return b >= 1073741824 ? (b / 1073741824).toFixed(1) + ' GiB' : (b / 1048576).toFixed(0) + ' MiB';
    }
    function fmtMs(v) {
        if (!isNum(v)) return null;
        return v >= 60000 ? (v / 60000).toFixed(1) + ' min' : (v / 1000).toFixed(1) + ' s';
    }
    function fmtLoad(v) { return isNum(v) ? v.toFixed(2) + '/CPU' : null; }
    // XACA-2078: a used/total swap ratio as a percent, FLOORED to 0.1 so a ratio just under the limit never
    // displays as equal to it (0.8996 -> "89.9%", not "90%"). The epsilon absorbs float noise (0.29 * 1000).
    function fmtPct(r) { return isNum(r) ? (Math.floor(r * 1000 + 1e-6) / 10) + '%' : null; }
    var DEFAULT_SWAP_USED_RATIO = 0.90;   // mirrors DEFAULT_THRESHOLDS.swapUsedRatio (server/lib/ci-pool-store.js)
    function fmtOne(reason, v) {
        var out = null;
        if (reason === 'swap-high') out = fmtBytes(v);
        else if (reason === 'swap-growing') { out = fmtBytes(v); if (out) out += '/h'; }
        else if (reason === 'mem-free-low') out = isNum(v) ? num2(v) + '%' : null;
        else if (reason === 'stale-poll') out = fmtMs(v);
        else if (reason === 'load-high') out = fmtLoad(v);
        else if (reason === 'swap-exhausted') out = fmtPct(v);
        return out === null ? String(v === null || v === undefined ? DASH : v) : out;
    }
    // "5.2 GiB vs limit 2.0 GiB" (no label); the label and code are added by reasonLine().
    function measuredVsLimit(c) {
        var reason = c && c.reason, mv = c ? c.measured : null, meas;
        if (reason === 'load-high' && mv && typeof mv === 'object') {
            meas = '1m ' + fmtOne('load-high', mv.load1PerCpu) +
                (isNum(mv.load5PerCpu) ? ', 5m ' + fmtOne('load-high', mv.load5PerCpu) : '');
        } else meas = fmtOne(reason, mv);
        return meas + ' vs limit ' + fmtOne(reason, c ? c.limit : null);
    }
    // ONE line per reason (XACA-1704-016): "swap use too high: 5.2 GiB vs limit 2.0 GiB (swap-high)". A reason without
    // a check is "text (code)"; an unknown reason shows the raw code only. Plain text; the caller escapes it.
    // XACA-1789-012: a text that just restates its code (case-insensitive, hyphens as spaces) needs no "(code)" suffix.
    // Shared with lcars-ci-queue.js via LCARSCIPool.textIsCode.
    function textIsCode(text, code) {
        var t = String(text).toLowerCase(), c = String(code).toLowerCase();
        return t === c || t === c.replace(/-/g, ' ');
    }
    function reasonLine(reason, check) {
        var known = Object.prototype.hasOwnProperty.call(REASON_TEXT, reason);
        var label = known ? REASON_TEXT[reason] : String(reason);
        return label + (check ? ': ' + measuredVsLimit(check) : '') + (known && !textIsCode(label, reason) ? ' (' + reason + ')' : '');
    }
    function refusalHtml(m) {
        var e = m.eligibility, h = '<div class="cicd-pool-refusal" data-cicd-pool-refusal role="note">' +
            '<p class="cicd-pool-refusal-head">Not accepting jobs: pool gate refuses this machine</p>';
        var reasons = Array.isArray(e.reasons) ? e.reasons : [];
        var checks = Array.isArray(e.checks) ? e.checks.filter(function(c) { return c && typeof c === 'object'; }) : [];
        var used = [];
        var items = '';
        function li(reason, check) {
            return '<li data-cicd-pool-refusal-reason="' + esc(reason) + '"' +
                (check ? ' data-cicd-pool-refusal-check="' + esc(check.reason) + '"' : '') + '>' + esc(reasonLine(reason, check)) + '</li>';
        }
        reasons.forEach(function(r) {
            var c = null;
            checks.forEach(function(k, i) { if (!c && used.indexOf(i) === -1 && k.reason === r) { c = k; used.push(i); } });
            items += li(r, c);
        });
        // A check whose reason is not in reasons[] still shows (never drop evidence).
        checks.forEach(function(k, i) {
            if (used.indexOf(i) === -1) items += li(k.reason, k);
        });
        if (items) h += '<ul class="cicd-pool-refusal-reasons" data-cicd-pool-refusal-reasons>' + items + '</ul>';
        var os = e.os;
        if (os && os.macOS && os.Linux && (os.macOS.eligible !== os.Linux.eligible)) {
            h += '<p class="cicd-pool-refusal-os" data-cicd-pool-refusal-os>macOS ' + (os.macOS.eligible ? 'ok' : 'refusing') +
                ' · Linux ' + (os.Linux.eligible ? 'ok' : 'refusing') + '</p>';
        }
        return h + '</div>';
    }

    function cardHtml(id, m, serverTime, expanded, assignments, cfg) {
        var state = STATES[m.state] ? m.state : 'unknown';
        var st = STATES[state], key = safeId(id), refusing = isRefusing(m);
        if (refusing) st = { label: 'REFUSING', glyph: '⊘' };
        var detailsId = 'cicd-pool-details-' + key;
        var h = '<div class="cicd-pool-header">' +
            '<h4 class="cicd-pool-name" id="cicd-pool-name-' + esc(key) + '">' +
            '<button type="button" class="cicd-pool-head cicd-pool-toggle" data-cicd-pool-toggle="' + esc(id) + '"' +
            ' aria-expanded="' + (expanded ? 'true' : 'false') + '" aria-controls="' + esc(detailsId) + '">' +
            '<span class="cicd-pool-chev" aria-hidden="true" data-cicd-pool-chev>' + (expanded ? CHEV_OPEN : CHEV_CLOSED) + '</span>' +
            '<span class="cicd-pool-name-text">' + esc(id) + '</span>' +
            '<span class="cicd-pool-badge" data-cicd-pool-state="' + esc(state) + '">' +
            '<span aria-hidden="true" class="cicd-pool-glyph">' + st.glyph + '</span> ' + esc(st.label) + '</span></button></h4>';
        if (refusing) h += refusalHtml(m);
        if (m.stateReason) h += '<p class="cicd-pool-reason" data-cicd-pool-reason>' + esc(m.stateReason) + '</p>';
        if (m.paused === true || m.pauseReason) {
            h += '<p class="cicd-pool-pause" data-cicd-pool-pause>Paused' +
                (m.pausedBy ? ' by ' + esc(m.pausedBy) : '') + (m.pauseReason ? ': ' + esc(m.pauseReason) : '') + '</p>';
        }
        if (m.pauseDrift === true) {
            h += '<p class="cicd-pool-drift" data-cicd-pool-drift>Pause marker on the machine disagrees with the server.</p>';
        }
        h += '</div><div class="cicd-pool-details" id="' + esc(detailsId) + '" data-cicd-pool-details' + (expanded ? '' : ' hidden') + '>';
        h += '<dl class="cicd-pool-cap" data-cicd-pool-capacity>';
        capacityRows(m, serverTime, assignments, cfg).forEach(function(r) {
            h += '<div' + (r[2] ? ' class="' + esc(r[2]) + '"' : '') + '><dt>' + esc(r[0]) + '</dt><dd>' + r[1] + '</dd></div>';
        });
        h += '<div><dt>CI capability</dt><dd data-cicd-pool-capability>' + esc(m.capability || 'unknown') + '</dd></div></dl>';
        var c = controlFor(id, m);
        var why = 'cicd-pool-why-' + key + '-' + c.action;
        h += '<div class="cicd-pool-controls">' +
            '<button type="button" class="cicd-pool-btn" data-cicd-pool-action="' + c.action + '" data-cicd-pool-machine="' + esc(id) + '"' +
            ' data-cicd-pool-control="' + esc(id) + ':' + (c.block ? c.action + '-blocked' : c.action) + '"' +
            (c.block ? ' aria-disabled="true" aria-describedby="' + esc(why) + '"' : '') + '>' + esc(c.label) + '</button>';
        if (c.block) h += '<p class="cicd-pool-why" id="' + esc(why) + '" data-cicd-pool-why>' + esc(c.block) + '</p>';
        if (c.command) {
            h += '<p class="cicd-pool-cmd"><code data-cicd-pool-command>' + esc(c.command) + '</code> ' +
                '<button type="button" class="cicd-pool-btn cicd-pool-copy" data-cicd-pool-copy="' + esc(c.command) + '" data-cicd-pool-control="' + esc(id) + ':copy">Copy command</button></p>';
        }
        return h + '</div></div>';
    }

    // Flip one card in place (no innerHTML rewrite, so focus on the toggle survives).
    function toggleCard(card, id) {
        var on = !isExpanded(id);
        setExpanded(id, on);
        var t = card.querySelector('[data-cicd-pool-toggle]');
        var d = card.querySelector('[data-cicd-pool-details]');
        if (t) {
            t.setAttribute('aria-expanded', on ? 'true' : 'false');
            var c = t.querySelector('[data-cicd-pool-chev]');
            if (c) c.textContent = on ? CHEV_OPEN : CHEV_CLOSED;
        }
        if (d) { if (on) d.removeAttribute('hidden'); else d.setAttribute('hidden', ''); }
    }

    // ---- skeleton / lookup ------------------------------------------------
    function ensureRoot(container, doc) {
        var r = container.querySelector('[data-cicd-pool-root]');
        if (r) return r;
        container.innerHTML = '';
        r = doc.createElement('section');
        r.setAttribute('data-cicd-pool-root', '');
        r.setAttribute('aria-labelledby', 'cicd-pool-heading');
        r.className = 'cicd-pool';
        r.innerHTML = '<h3 class="cicd-pool-title" id="cicd-pool-heading">CI POOL MACHINES</h3>' +
            '<ul class="cicd-pool-list" data-cicd-pool-list></ul>' +
            '<div class="cicd-pool-status" role="status" aria-live="polite" data-cicd-pool-status></div>' +
            '<div data-cicd-pool-dialog-host></div>';
        container.appendChild(r);
        r.addEventListener('click', function(e) { onClick(r, e); });
        r.addEventListener('keydown', function(e) { onKey(r, e); });
        return r;
    }

    function announce(r, msg) { var s = r.querySelector('[data-cicd-pool-status]'); if (s) s.textContent = msg; }

    function findCard(list, id) {
        var items = list.children;
        for (var i = 0; i < items.length; i++) {
            if (items[i].getAttribute('data-cicd-pool-machine-card') === id) return items[i];
        }
        return null;
    }
    function findByControl(r, key) {
        var els = r.querySelectorAll('[data-cicd-pool-control]');
        for (var i = 0; i < els.length; i++) {
            if (els[i].getAttribute('data-cicd-pool-control') === key) return els[i];
        }
        return null;
    }
    var AGE_RE = /<span data-cicd-pool-age[^>]*>[^<]*<\/span>/;
    function patchAge(card, html) {
        var m = AGE_RE.exec(html), span = card.querySelector('[data-cicd-pool-age]');
        if (!m || !span) return;
        var t = m[0].replace(/^<[^>]*>/, '').replace(/<\/span>$/, '').replace(/&amp;/g, '&');
        if (span.textContent !== t) span.textContent = t;
        if (t === DASH) span.setAttribute('aria-label', 'not reported'); else span.removeAttribute('aria-label');
    }
    function findControl(r, action, id) {
        var els = r.querySelectorAll('[data-cicd-pool-action]');
        for (var i = 0; i < els.length; i++) {
            if (els[i].getAttribute('data-cicd-pool-action') === action && els[i].getAttribute('data-cicd-pool-machine') === id) return els[i];
        }
        return null;
    }

    function render(body, container, opts) {
        try {
            renderInner(body, container, opts);
        } catch (e) {
            teardown();
            throw e;
        }
    }
    function renderInner(body, container, opts) {
        if (!container) return;
        opts = opts || {};
        var doc = opts.document || container.ownerDocument || root.document;
        if (!body || typeof body !== 'object' || !body.machines || typeof body.machines !== 'object') {
            teardown();
            container.innerHTML = '';
            container.hidden = true;
            return;
        }
        // Belt-and-braces: inert recorded but no dialog open in this container's DOM -> release.
        if (held.length && !container.querySelector('[data-cicd-pool-dialog]')) releaseInert();
        container.hidden = false;
        var r = ensureRoot(container, doc);
        r._ctx = { opts: opts, body: body };
        var list = r.querySelector('[data-cicd-pool-list]');
        var ids = Object.keys(body.machines).sort();
        var active = doc.activeElement, refocus = null, refocusToggle = null, seen = Object.create(null), pos = 0;
        ids.forEach(function(id) {
            var m = body.machines[id];
            if (!m || typeof m !== 'object') return;
            seen[id] = true;
            var open = isExpanded(id);
            var cfg = body.config && typeof body.config === 'object' ? body.config : null;
            var html = cardHtml(id, m, body.serverTime, open, body.assignments, cfg);
            var card = findCard(list, id);
            if (!card) {
                card = doc.createElement('li');
                card.setAttribute('data-cicd-pool-machine-card', id);
                card.className = 'cicd-pool-card';
                card.setAttribute('aria-labelledby', 'cicd-pool-name-' + safeId(id));
            }
            // The signature ignores the expand flag: a toggle is applied in place by toggleCard(), so only a real
            // content change rebuilds the card (and that rebuild re-reads the expand map via cardHtml).
            var sig = (open ? cardHtml(id, m, body.serverTime, false, body.assignments, cfg) : html).replace(AGE_RE, '');
            if (card._sig !== sig) {
                if (active && card.contains(active)) {
                    if (active.hasAttribute('data-cicd-pool-toggle')) refocusToggle = id;
                    else refocus = [active.getAttribute('data-cicd-pool-control'), id];
                }
                card.innerHTML = html;
                card._sig = sig;
            } else {
                patchAge(card, html);   // only the relative poll time moved: no rebuild, focus untouched
            }
            card.setAttribute('data-cicd-pool-state', STATES[m.state] ? m.state : 'unknown');
            if (isRefusing(m)) card.setAttribute('data-cicd-pool-refusing', 'true');
            else card.removeAttribute('data-cicd-pool-refusing');
            if (list.children[pos] !== card) list.insertBefore(card, list.children[pos] || null);
            pos++;
        });
        Array.prototype.slice.call(list.children).forEach(function(c) {
            if (!seen[c.getAttribute('data-cicd-pool-machine-card')]) list.removeChild(c);
        });
        // Prune expand state for machines that are gone: a machine that reappears starts collapsed.
        var stale = [];
        expandState.forEach(function(v, mid) { if (!seen[mid]) stale.push(mid); });
        stale.forEach(function(mid) { expandState.delete(mid); });
        if (refocusToggle !== null) {
            var tc = findCard(list, refocusToggle);
            var te = tc && tc.querySelector('[data-cicd-pool-toggle]');
            if (te && doc.activeElement !== te) te.focus();
        }
        if (refocus && refocus[0]) {
            var el = findByControl(r, refocus[0]);
            if (!el) {   // the control itself changed (e.g. Pause -> Resume): land on the card's first control
                var rc = findCard(list, refocus[1]);
                el = rc && rc.querySelector('[data-cicd-pool-control]');
            }
            if (el && doc.activeElement !== el) el.focus();
        } else if (r._pendingFocus && (!doc.activeElement || doc.activeElement === doc.body)) {
            // The control that opened a dialog was replaced by the refresh that
            // followed a successful write; land on the card's new control.
            var card2 = findCard(list, r._pendingFocus);
            var b = card2 && card2.querySelector('[data-cicd-pool-action]');
            if (b) b.focus();
            r._pendingFocus = null;
        }
    }

    // ---- writes -------------------------------------------------------------
    function put(r, id, body) {
        var o = (r._ctx && r._ctx.opts) || {};
        // Tests inject opts.fetch; production always goes through the admin
        // wrapper (a 401 opens the unlock dialog). Keep the literal
        // window.fleetApiFetch call here: xaca-0398-003 statically scans for it.
        var transport = o.fetch || function(u, i) {
            if (typeof window.fleetApiFetch !== 'function') return Promise.reject(new Error('admin fetch unavailable'));
            return window.fleetApiFetch(u, i);
        };
        return Promise.resolve(transport(API + encodeURIComponent(id), {
            method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body)
        })).then(function(resp) {
            var p = resp && resp.json ? resp.json().catch(function() { return null; }) : null;
            return Promise.resolve(p).then(function(data) {
                return { ok: !!(resp && resp.ok), status: resp ? resp.status : 0, data: data };
            });
        });
    }

    function changed(r) {
        try { r.dispatchEvent(new r.ownerDocument.defaultView.CustomEvent('cicd-pool:changed', { bubbles: true })); } catch (e) { /* ignore */ }
    }

    function finish(r, id, verb, res) {
        r._busy = false;
        if (res.ok) {
            announce(r, id + ': ' + verb + ' applied.');
            changed(r);
        } else if (res.status === 401) {
            announce(r, id + ': ' + verb + ' needs admin unlock (HTTP 401).');
        } else {
            announce(r, id + ': ' + verb + ' failed (HTTP ' + res.status + ')' +
                (res.data && res.data.error ? ': ' + String(res.data.error).slice(0, 200) : '') + '.');
        }
    }
    function fail(r, id, verb, err) {
        r._busy = false;
        announce(r, id + ': ' + verb + ' failed (' + String((err && err.message) || err).slice(0, 120) + ').');
    }

    function simple(r, id, verb, body) {
        if (r._busy) return;
        r._busy = true;
        announce(r, id + ': ' + verb + ' in progress.');
        r._pendingFocus = id;
        put(r, id, body).then(function(res) { finish(r, id, verb, res); }, function(err) { fail(r, id, verb, err); });
    }

    // ---- confirm dialog -----------------------------------------------------
    // Everything outside the dialog host becomes inert (attribute + aria-hidden fallback) while it is open.
    // ONE release function (XACA-1444-022). Every element the module makes inert is recorded here with the
    // aria-hidden value it had BEFORE, so release restores exactly that (a pre-existing aria-hidden survives).
    // Every teardown path funnels into releaseInert(): close, Escape, dialog node removed, render(null/malformed),
    // a throwing render, teardown(), and the start of every render().
    var held = [];
    var observed = null;
    function releaseInert() {
        var list = held;
        held = [];
        list.forEach(function(h) {
            try {
                h.el.removeAttribute('inert');
                if (h.prior === null) h.el.removeAttribute('aria-hidden'); else h.el.setAttribute('aria-hidden', h.prior);
            } catch (e) { /* element gone: nothing to restore */ }
        });
        if (observed) { try { observed.disconnect(); } catch (e) { /* ignore */ } observed = null; }
    }
    function setBackgroundInert(r, host) {
        var doc = r.ownerDocument, node = host;
        releaseInert();
        while (node && node !== doc.documentElement && node.parentNode) {
            Array.prototype.slice.call(node.parentNode.children).forEach(function(sib) {
                if (sib === node || sib.hasAttribute('inert') || sib.tagName === 'SCRIPT' || sib.tagName === 'STYLE') return;
                if (sib.hasAttribute('data-cicd-pool-status')) return;   // the live region must keep announcing
                held.push({ el: sib, prior: sib.hasAttribute('aria-hidden') ? sib.getAttribute('aria-hidden') : null });
                sib.setAttribute('inert', '');
                sib.setAttribute('aria-hidden', 'true');
            });
            node = node.parentNode;
        }
        // The dialog node leaving the DOM for ANY reason (container cleared, tab hid and rebuilt it) releases.
        var View = doc.defaultView, MO = View && View.MutationObserver;
        if (MO) {
            observed = new MO(function() { if (!r.isConnected || !r.querySelector('[data-cicd-pool-dialog]')) releaseInert(); });
            observed.observe(doc.documentElement, { childList: true, subtree: true });
        }
    }

    function closeDialog(r, restore) {
        var host = r.querySelector('[data-cicd-pool-dialog-host]');
        var d = host && host.firstChild, inv = d && d._invoker;
        releaseInert();
        if (host) host.innerHTML = '';
        if (restore && inv) {
            var el = findControl(r, inv[0], inv[1]);
            if (el) el.focus(); else r._pendingFocus = inv[1];
        }
    }
    // Public: the host page calls this before it clears/hides the container.
    function teardown() {
        releaseInert();
        try {
            var hosts = root.document ? root.document.querySelectorAll('[data-cicd-pool-dialog-host]') : [];
            for (var i = 0; i < hosts.length; i++) hosts[i].innerHTML = '';
        } catch (e) { /* best effort */ }
    }
    function openDialog(r, id, invoker) {
        var host = r.querySelector('[data-cicd-pool-dialog-host]');
        host.innerHTML = '';
        var d = r.ownerDocument.createElement('div');
        d.setAttribute('role', 'dialog');
        d.setAttribute('aria-modal', 'true');
        d.setAttribute('aria-labelledby', 'cicd-pool-dlg-title');
        d.setAttribute('aria-describedby', 'cicd-pool-dlg-desc');
        d.setAttribute('data-cicd-pool-dialog', '');
        d.className = 'cicd-pool-dialog';
        d._invoker = [invoker.getAttribute('data-cicd-pool-action'), id];
        d._id = id;
        host.appendChild(d);
        setBackgroundInert(r, host);
        setStep(d, 1);
    }
    function setStep(d, step) {
        var id = d._id, k = esc(safeId(id));
        d._step = step;
        if (step === 1) {
            d.innerHTML = '<h4 id="cicd-pool-dlg-title">Pause ' + esc(id) + '?</h4>' +
                '<p id="cicd-pool-dlg-desc">Jobs in progress finish; none are cancelled. The machine stops accepting new jobs until resumed.</p>' +
                '<label for="cicd-pool-reason-' + k + '">Reason (optional)</label> ' +
                '<input type="text" maxlength="200" id="cicd-pool-reason-' + k + '" data-cicd-pool-reason-input>' +
                '<div class="cicd-pool-dlg-actions">' +
                '<button type="button" class="cicd-pool-btn" data-cicd-pool-dlg="cancel">Cancel</button> ' +
                '<button type="button" class="cicd-pool-btn cicd-pool-btn-caution" data-cicd-pool-dlg="confirm"><span aria-hidden="true">❚❚ </span>Pause ' + esc(id) + '</button></div>';
        } else {
            d.innerHTML = '<h4 id="cicd-pool-dlg-title">' + esc(id) + ' is the last available machine</h4>' +
                '<p id="cicd-pool-dlg-desc">With no CI machine available, queued jobs will wait until one is resumed. Pause anyway?</p>' +
                '<div class="cicd-pool-dlg-actions">' +
                '<button type="button" class="cicd-pool-btn" data-cicd-pool-dlg="cancel">Cancel</button> ' +
                '<button type="button" class="cicd-pool-btn cicd-pool-btn-caution" data-cicd-pool-dlg="strand"><span aria-hidden="true">▲ </span>Pause anyway</button></div>';
        }
        var first = d.querySelector('[data-cicd-pool-dlg="cancel"]');
        if (first) first.focus();
    }

    function dialogConfirm(r, d, confirm) {
        var id = d._id;
        var inp = d.querySelector('[data-cicd-pool-reason-input]');
        if (inp) d._reason = inp.value;
        var body = { paused: true };
        if (d._reason) body.reason = d._reason;
        if (confirm) body.confirm = true;
        if (r._busy) return;
        r._busy = true;
        announce(r, id + ': pause in progress.');
        put(r, id, body).then(function(res) {
            if (res.status === 409 && res.data && res.data.wouldStrand === true && !confirm) {
                r._busy = false;
                announce(r, id + ' is the last available machine; confirm to pause anyway.');
                setStep(d, 2);
                return;
            }
            r._pendingFocus = id;
            closeDialog(r, true);
            finish(r, id, 'pause', res);
        }, function(err) { closeDialog(r, true); fail(r, id, 'pause', err); });
    }

    // ---- delegated events -------------------------------------------------
    function cardToggle(r, e) {
        var tg = e.target && e.target.closest ? e.target.closest('[data-cicd-pool-toggle]') : null;
        if (!tg || !r.contains(tg)) return null;
        if (r.querySelector('[data-cicd-pool-dialog]')) return null;   // modal open: background is inert
        return tg;
    }
    function onClick(r, e) {
        var tg = cardToggle(r, e);
        if (tg) {
            var tcard = tg.closest('[data-cicd-pool-machine-card]');
            if (tcard) toggleCard(tcard, tg.getAttribute('data-cicd-pool-toggle'));
            return;
        }
        var t = e.target && e.target.closest ? e.target.closest('button') : null;
        if (!t || !r.contains(t)) return;
        if (r.querySelector('[data-cicd-pool-dialog]') && !t.closest('[data-cicd-pool-dialog]')) { e.preventDefault(); return; }
        var dlg = t.getAttribute('data-cicd-pool-dlg');
        if (dlg) {
            var d = t.closest('[data-cicd-pool-dialog]');
            if (dlg === 'cancel') closeDialog(r, true);
            else if (dlg === 'confirm') dialogConfirm(r, d, false);
            else if (dlg === 'strand') dialogConfirm(r, d, true);
            return;
        }
        var cmd = t.getAttribute('data-cicd-pool-copy');
        if (cmd) {
            var nav = r.ownerDocument.defaultView.navigator;
            if (nav && nav.clipboard && nav.clipboard.writeText) {
                nav.clipboard.writeText(cmd).then(function() { announce(r, 'Command copied.'); },
                    function() { announce(r, 'Copy failed; select the command text and copy it manually.'); });
            } else {
                announce(r, 'Copy unavailable; select the command text and copy it manually.');
            }
            return;
        }
        var action = t.getAttribute('data-cicd-pool-action');
        if (!action) return;
        if (t.getAttribute('aria-disabled') === 'true') { e.preventDefault(); return; }
        var id = t.getAttribute('data-cicd-pool-machine');
        if (action === 'pause') {
            if (!r.querySelector('[data-cicd-pool-dialog]')) openDialog(r, id, t);
        } else if (action === 'resume') {
            simple(r, id, 'resume', { paused: false });
        } else if (action === 'enable') {
            simple(r, id, 'enable', { enabled: true });
        }
    }

    function onKey(r, e) {
        // The card toggle is a native <button>: Enter/Space activate it as a click, so no key branch here.
        var d = e.target && e.target.closest ? e.target.closest('[data-cicd-pool-dialog]') : null;
        if (!d) return;
        if (e.key === 'Escape') { e.preventDefault(); closeDialog(r, true); return; }
        if (e.key === 'Tab') {
            var f = d.querySelectorAll('button, input');
            if (!f.length) return;
            var first = f[0], last = f[f.length - 1], cur = r.ownerDocument.activeElement;
            if (e.shiftKey && cur === first) { e.preventDefault(); last.focus(); }
            else if (!e.shiftKey && cur === last) { e.preventDefault(); first.focus(); }
        }
    }

    root.LCARSCIPool = { render: render, teardown: teardown, isExpanded: isExpanded, REASON_TEXT: REASON_TEXT, textIsCode: textIsCode };

})(typeof window !== 'undefined' ? window : this);

// === /XACA-1444-002 ===
