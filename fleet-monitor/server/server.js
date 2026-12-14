#!/usr/bin/env node

//
//  server.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

/**
 * Starfleet Operations Monitor - Central Server
 *
 * Receives status updates from distributed dev team machines
 * Serves LCARS-themed monitoring dashboard
 * Tracks session uptime and machine status
 *
 * Built by: Commander Jett Reno, Starfleet Academy Engineering
 */

const express = require('express');
const cors = require('cors');
const path = require('path');
const fs = require('fs');
const { spawn } = require('child_process');

// XACA-0281: AI engines registry store helpers
const enginesStore = require('./lib/engines-store');

// XACA-0537-012: AI engines registry API routes, extracted into a mountable
// module so integration tests exercise the REAL handlers (not an inline copy).
const { registerEnginesRoutes } = require('./lib/engines-routes');

// XACA-0537-004: Secret Vault store helpers + crypto
const vaultStore = require('./lib/vault-store');
const { retireMachineSlug, createRetireAudit, writeTeamsFileAtomic } = require('./lib/registered-teams-retire');
const { ensureReady: vaultEnsureReady } = require('./lib/vault-crypto');

// XACA-0537-012: Secret Vault API routes, extracted into a mountable module so
// integration tests exercise the REAL handlers (not an inline re-implementation).
const { registerVaultRoutes } = require('./lib/vault-routes');
const { registerMsgRelayRoutes } = require('./lib/msg-relay-routes');
const { registerTokenReportsRoutes } = require('./lib/token-reports-routes');
// XACA-1387-003: CI runner telemetry (POST /api/ci-runners-push, GET /api/ci-runners).
const { registerCiRunnersRoutes } = require('./lib/ci-runners-routes');
// XACA-1441-007: Fleet CI Pool dispatcher (dormant unless FLEET_CI_DISPATCHER=1 + GitHub App secrets).
const { wireCiPool } = require('./lib/ci-dispatcher');
const { wireNotifyHub } = require('./lib/notify-routes');
// XACA-1407: fleet-originated notices (machine offline/recovered, accessory on-battery/restored).
const { emitFleetNotice } = require('./lib/fleet-notices');
const { createMachineNoticeTracker, createAccessoryNoticeTracker } = require('./lib/fleet-notice-sources');
const { createTapLockWatcher } = require('./lib/tap-lock-watcher');
// XACA-1392: accessory registry (UPS auto-discovery, attachment, derived power state).
const { createRegistry: createAccessoryRegistry } = require('./lib/accessories');
const { registerAccessoriesRoutes } = require('./lib/accessories-routes');

// XACA-0395-005: shared API-key auth gate (kanban/plans/XACA-0395/
// XACA-0395_auth_contract.md). requireApiKey is mounted as the second
// positional argument on every mutating route below — additive only, no
// handler signature changes (contract §9). logAuthStartupNotice() is called
// once at process start, just before app.listen(), so the ABSENT/BLANK/SET
// posture always reaches an operator's logs (never silently open).
//
// XACA-0398-003: TWO tiers (contract §3.6 / §7 "Tiers"). requireApiKey is the
// FLEET tier (reporters, kanban-helpers.sh) — status, team-register,
// kanban-push, knowledge-push. requireAdminKey is the ADMIN tier (operator
// actions from the LCARS pages) — nickname, credentials x2, dashboards x4,
// epics x3. Adding a mutating route? Pick a tier deliberately, and add it to
// tests/xaca-0398-003-admin-tier.test.js's inventory, which fails otherwise.
const {
    requireApiKey,
    requireAdminKey,
    logAuthStartupNotice,
    getAuthPosture,
} = require('./lib/auth-middleware');
const { registerAuthRoutes } = require('./lib/auth-routes');
// XACA-2016 P4c: crew art and team theme from theme packs (plan D3/D8).
const { createThemePackIndex, normalizeThemeSeries, registerThemePackAvatarRoute } = require('./lib/theme-packs');
const themePackIndex = createThemePackIndex({ serverDir: __dirname });

// ============================================================================
// CONFIGURATION
// ============================================================================

const PORT = process.env.PORT || 3000;
const OFFLINE_THRESHOLD_MS = 180 * 1000; // 180 seconds (3 minutes) - allows for 2 missed heartbeats
const WARNING_THRESHOLD_MS = 120 * 1000; // 120 seconds (2 minutes) - early warning before offline

// XACA-1407: transition detectors feeding emitFleetNotice(). Pure state machines (lib/fleet-notice-sources.js);
// the first observation of a machine is a baseline, so machines already stale at boot emit nothing.
// Offline notices are flap-damped (default 5 min window); see that file's header for the rules.
const machineNotices = createMachineNoticeTracker({ emit: emitFleetNotice, offlineThresholdMs: OFFLINE_THRESHOLD_MS });
const accessoryNotices = createAccessoryNoticeTracker({ emit: emitFleetNotice });
const DATA_FILE = path.join(__dirname, 'data', 'machines.json');
// XACA-1766-002: FLEET_TEAMS_FILE is an ADDITIVE test seam (same precedent as FLEET_VAULT_FILE);
// unset keeps the production path. The retire audit log always sits beside this file.
const TEAMS_FILE = process.env.FLEET_TEAMS_FILE || path.join(__dirname, 'data', 'registered-teams.json');
const RETIRE_AUDIT_FILE = path.join(path.dirname(TEAMS_FILE), 'registered-teams-retire-audit.jsonl');
const appendRetireAudit = createRetireAudit(RETIRE_AUDIT_FILE);
const BOARDS_FILE = path.join(__dirname, 'data', 'pushed-boards.json');
const KNOWLEDGE_FILE = path.join(__dirname, 'data', 'pushed-knowledge.json');
const SAVE_INTERVAL_MS = 30 * 1000; // Save every 30 seconds

// Machine State History Configuration
const HISTORY_DIR = path.join(__dirname, 'data', 'history');
const HISTORY_RETENTION_DAYS = 7;
const HISTORY_PURGE_INTERVAL_MS = 60 * 60 * 1000; // Purge hourly

// XACA-1031-003: latest published AITeamForge tap VERSION, resolved from
// GitHub raw on a cached interval so /api/status and /api/fleet never pay a
// network round-trip inline. The tap's VERSION file moves a few times a
// month (see homebrew-tap/CHANGELOG.md) -- an hour-scale TTL is far tighter
// than that release cadence needs, but still cheap: worst case a machine's
// OUTDATED badge lags a fresh release by up to an hour, which is fine for a
// fleet status dashboard (not a security gate). Repo + branch confirmed from
// homebrew-tap's actual configured remote (.gitmodules + `git remote -v`),
// not guessed: DoubleNode/homebrew-aiteamforge, default branch main.
const TAP_VERSION_URL = 'https://raw.githubusercontent.com/DoubleNode/homebrew-aiteamforge/main/VERSION';
const TAP_VERSION_CACHE_TTL_MS = 60 * 60 * 1000; // 1 hour
const TAP_VERSION_FETCH_TIMEOUT_MS = 5 * 1000; // 5s -- a hung connection must never block a status cycle
// Failure-aware retry floor (XACA-1031-021, code review on PR #818): the
// smallest gap allowed between two CONSECUTIVE-FAILURE retry attempts.
// Doubles per consecutive failure (see _tapVersionRetryBackoffMs below),
// capped at TAP_VERSION_CACHE_TTL_MS so an outage never retries less often
// than a healthy cache would refresh anyway.
const TAP_VERSION_FETCH_MIN_RETRY_MS = 60 * 1000; // 1 minute

// Kanban Board Directories - DEPRECATED (backward compatibility only)
// Teams now register dynamically via POST /api/team-register
// This fallback will be removed once all teams are using push-based registration
const HOME_DIR = process.env.HOME || '/Users/darrenehlers';
const KANBAN_DIRS = [
    path.join(HOME_DIR, 'dev-team', 'kanban'),
    path.join('/Users/Shared/Development/DNSFramework', 'kanban'),
    path.join(HOME_DIR, 'legal', 'coparenting', 'kanban'),
    path.join(HOME_DIR, 'medical', 'general', 'kanban'),
    path.join(HOME_DIR, 'finance', 'personal', 'kanban'),
];

/**
 * Find the board file path for a specific team
 * Uses registered team data first, falls back to KANBAN_DIRS for backward compatibility
 * @param {string} teamId - The team identifier
 * @returns {string|null} - The board file path or null if not found
 */
function findBoardPath(teamId) {
    // PREFERRED: Use registered team data
    const teamData = registeredTeams.get(teamId);
    if (teamData && teamData.kanbanDir) {
        try {
            const boardPath = path.join(teamData.kanbanDir, `${teamId}-board.json`);
            if (fs.existsSync(boardPath)) return boardPath;
        } catch (e) { /* skip */ }
    }

    // FALLBACK: Scan KANBAN_DIRS (backward compatibility during migration)
    for (const kanbanDir of KANBAN_DIRS) {
        try {
            const boardPath = path.join(kanbanDir, `${teamId}-board.json`);
            if (fs.existsSync(boardPath)) return boardPath;
        } catch (e) { /* skip */ }
    }
    return null;
}

/**
 * Get board data for a specific team.
 * Checks pushedBoards Map first (populated by POST /api/kanban-push).
 * Falls back to filesystem reads if no pushed data exists for the team.
 * @param {string} teamId - Team identifier
 * @returns {object|null} - Parsed board object, or null if not found
 */
function getBoardData(teamId) {
    // PRIMARY: Use pushed board data if available
    const pushed = pushedBoards.get(teamId);
    if (pushed && pushed.board) {
        return pushed.board;
    }

    // FALLBACK: Read from filesystem (local dev experience)
    const boardPath = findBoardPath(teamId);
    if (boardPath) {
        try {
            return JSON.parse(fs.readFileSync(boardPath, 'utf8'));
        } catch (e) {
            return null;
        }
    }

    return null;
}

/**
 * Get all team IDs from both pushedBoards and filesystem boards.
 * Pushed board team IDs take priority; filesystem supplements with any
 * teams not yet represented in pushedBoards.
 * @returns {string[]} - Deduplicated array of team IDs
 */
function getAllTeamIds() {
    const seen = new Set();

    // PRIMARY: Teams with pushed board data
    for (const teamId of pushedBoards.keys()) {
        seen.add(teamId);
    }

    // FALLBACK: Teams found on filesystem not already in pushedBoards
    for (const { teamId } of findAllBoardFiles()) {
        seen.add(teamId);
    }

    return Array.from(seen);
}

/**
 * Scan all kanban directories and return board file paths
 * Uses registered team data first, supplements with KANBAN_DIRS scan for backward compatibility
 * @returns {Array<{teamId: string, boardPath: string}>}
 */
function findAllBoardFiles() {
    const boards = [];
    const seen = new Set();

    // PREFERRED: Get boards from registered teams
    for (const [teamId, teamData] of registeredTeams.entries()) {
        if (teamData.kanbanDir) {
            try {
                const boardPath = path.join(teamData.kanbanDir, `${teamId}-board.json`);
                if (fs.existsSync(boardPath)) {
                    boards.push({ teamId, boardPath });
                    seen.add(teamId);
                }
            } catch (e) {
                // Skip boards that can't be accessed
            }
        }
    }

    // FALLBACK: Scan KANBAN_DIRS for boards not yet registered (backward compatibility)
    for (const kanbanDir of KANBAN_DIRS) {
        try {
            if (!fs.existsSync(kanbanDir)) continue;
            const files = fs.readdirSync(kanbanDir).filter(f => f.endsWith('-board.json'));
            for (const file of files) {
                const teamId = file.replace('-board.json', '');
                if (seen.has(teamId)) continue;
                seen.add(teamId);
                boards.push({ teamId, boardPath: path.join(kanbanDir, file) });
            }
        } catch (e) {
            // Skip inaccessible directories
        }
    }
    return boards;
}

// ============================================================================
// DATA STORAGE (In-Memory with File Persistence)
// ============================================================================

// Store machine status data
// Structure: { hostname: { hostname, ip, os, last_seen, status, sessions, session_count } }
const machines = new Map();

// Store registered teams (push-based registration from team terminals)
// Structure: { teamName: { team, teamName, subtitle, ship, series, organization, orgColor, kanbanDir, fleetMonitorUrl, terminals, registeredAt, lastSeen } }
const registeredTeams = new Map();

// Store kanban board data pushed from client terminals
// Structure: { teamId: { teamId, board, pushedAt, pushedBy } }
const pushedBoards = new Map();

// Store knowledge base stats pushed from client terminals
// Structure: { teamId: { teamId, knowledge, pushedAt } }
const pushedKnowledge = new Map();

// Activity log - last 20 status updates for live UI display
const activityLog = [];
const MAX_ACTIVITY_LOG_ENTRIES = 20;

/**
 * Load machine data from file on startup
 */
function loadMachineData() {
    try {
        if (fs.existsSync(DATA_FILE)) {
            const data = JSON.parse(fs.readFileSync(DATA_FILE, 'utf8'));
            for (const [hostname, machineData] of Object.entries(data)) {
                machines.set(hostname, machineData);
            }
            console.log(`✓ Loaded ${machines.size} machines from persistent storage`);
        } else {
            console.log('No persistent data file found, starting fresh');
        }
    } catch (error) {
        console.error('Error loading machine data:', error.message);
    }
}

/**
 * Save machine data to file
 */
function saveMachineData() {
    try {
        // Ensure data directory exists
        const dataDir = path.dirname(DATA_FILE);
        if (!fs.existsSync(dataDir)) {
            fs.mkdirSync(dataDir, { recursive: true });
        }

        // Convert Map to object for JSON serialization
        const data = Object.fromEntries(machines);
        fs.writeFileSync(DATA_FILE, JSON.stringify(data, null, 2));
        console.log(`✓ Saved ${machines.size} machines to persistent storage`);
    } catch (error) {
        console.error('Error saving machine data:', error.message);
    }
}

/**
 * Load registered teams from file on startup
 */
function loadRegisteredTeams() {
    try {
        if (fs.existsSync(TEAMS_FILE)) {
            const data = JSON.parse(fs.readFileSync(TEAMS_FILE, 'utf8'));
            for (const [teamId, teamData] of Object.entries(data)) {
                registeredTeams.set(teamId, teamData);
            }
            console.log(`✓ Loaded ${registeredTeams.size} registered teams from persistent storage`);
        } else {
            console.log('No registered teams file found, starting fresh');
        }
    } catch (error) {
        console.error('Error loading registered teams:', error.message);
    }
}

/**
 * Save registered teams to file.
 * XACA-1766-002: returns true on success, false on a caught error (additive; the
 * pre-existing callers ignore it, only the retire handlers check it).
 * XACA-1766-012: temp + rename, so a failed write never truncates the existing file.
 */
function saveRegisteredTeams() {
    try {
        writeTeamsFileAtomic(TEAMS_FILE, Object.fromEntries(registeredTeams));
        return true;
    } catch (error) {
        console.error('Error saving registered teams:', error.message);
        return false;
    }
}

/**
 * Load pushed boards from file on startup
 */
function loadPushedBoards() {
    try {
        if (fs.existsSync(BOARDS_FILE)) {
            const data = JSON.parse(fs.readFileSync(BOARDS_FILE, 'utf8'));
            for (const [teamId, boardData] of Object.entries(data)) {
                pushedBoards.set(teamId, boardData);
            }
            console.log(`✓ Loaded ${pushedBoards.size} pushed boards from persistent storage`);
        } else {
            console.log('No pushed boards file found, starting fresh');
        }
    } catch (error) {
        console.error('Error loading pushed boards:', error.message);
    }
}

/**
 * Save pushed boards to file
 */
function savePushedBoards() {
    try {
        const dataDir = path.dirname(BOARDS_FILE);
        if (!fs.existsSync(dataDir)) {
            fs.mkdirSync(dataDir, { recursive: true });
        }

        const data = Object.fromEntries(pushedBoards);
        fs.writeFileSync(BOARDS_FILE, JSON.stringify(data, null, 2));
    } catch (error) {
        console.error('Error saving pushed boards:', error.message);
    }
}

/**
 * Load pushed knowledge stats from file on startup
 */
function loadPushedKnowledge() {
    try {
        if (fs.existsSync(KNOWLEDGE_FILE)) {
            const data = JSON.parse(fs.readFileSync(KNOWLEDGE_FILE, 'utf8'));
            for (const [teamId, knowledgeData] of Object.entries(data)) {
                pushedKnowledge.set(teamId, knowledgeData);
            }
            console.log(`✓ Loaded ${pushedKnowledge.size} pushed knowledge stats from persistent storage`);
        } else {
            console.log('No pushed knowledge file found, starting fresh');
        }
    } catch (error) {
        console.error('Error loading pushed knowledge:', error.message);
    }
}

/**
 * Save pushed knowledge stats to file
 */
function savePushedKnowledge() {
    try {
        const dataDir = path.dirname(KNOWLEDGE_FILE);
        if (!fs.existsSync(dataDir)) {
            fs.mkdirSync(dataDir, { recursive: true });
        }

        const data = Object.fromEntries(pushedKnowledge);
        fs.writeFileSync(KNOWLEDGE_FILE, JSON.stringify(data, null, 2));
    } catch (error) {
        console.error('Error saving pushed knowledge:', error.message);
    }
}

// Load data on startup
loadMachineData();
// XACA-1392-001: accessory registry. FLEET_ACCESSORIES_FILE lets tests/ops redirect it; the
// default is data/accessories.json. A missing or corrupt file loads EMPTY, never crashes boot.
const accessoryRegistry = createAccessoryRegistry({
    file: process.env.FLEET_ACCESSORIES_FILE || undefined,
    log: (m) => console.log(m),
});
accessoryRegistry.load();
loadRegisteredTeams();
loadPushedBoards();
loadPushedKnowledge();

// ============================================================================
// MACHINE STATE HISTORY FUNCTIONS
// ============================================================================

/**
 * Generate a unique ID for history entries
 */
function generateUUID() {
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function(c) {
        const r = Math.random() * 16 | 0;
        const v = c === 'x' ? r : (r & 0x3 | 0x8);
        return v.toString(16);
    });
}

/**
 * Format duration in human-readable form
 */
function formatDuration(ms) {
    if (ms < 1000) return 'just now';
    const seconds = Math.floor(ms / 1000);
    if (seconds < 60) return `${seconds}s`;
    const minutes = Math.floor(seconds / 60);
    if (minutes < 60) return `${minutes}m`;
    const hours = Math.floor(minutes / 60);
    if (hours < 24) return `${hours}h ${minutes % 60}m`;
    const days = Math.floor(hours / 24);
    return `${days}d ${hours % 24}h`;
}

/**
 * Ensure history directory exists
 */
function ensureHistoryDir() {
    if (!fs.existsSync(HISTORY_DIR)) {
        fs.mkdirSync(HISTORY_DIR, { recursive: true });
        console.log('✓ Created history directory:', HISTORY_DIR);
    }
}

/**
 * Load history for a specific machine
 */
function loadMachineHistory(machineId) {
    try {
        const historyFile = path.join(HISTORY_DIR, `${machineId}.json`);
        if (fs.existsSync(historyFile)) {
            return JSON.parse(fs.readFileSync(historyFile, 'utf8'));
        }
    } catch (error) {
        console.error(`Error loading history for ${machineId}:`, error.message);
    }
    return [];
}

/**
 * Save history for a specific machine
 */
function saveMachineHistory(machineId, history) {
    try {
        ensureHistoryDir();
        const historyFile = path.join(HISTORY_DIR, `${machineId}.json`);
        fs.writeFileSync(historyFile, JSON.stringify(history, null, 2));
    } catch (error) {
        console.error(`Error saving history for ${machineId}:`, error.message);
    }
}

/**
 * Log a history entry for a machine
 */
function logHistoryEntry(machineId, eventType, previousValue, newValue, details) {
    const entry = {
        id: generateUUID(),
        timestamp: new Date().toISOString(),
        event_type: eventType,
        previous_value: previousValue,
        new_value: newValue,
        details: details
    };

    const history = loadMachineHistory(machineId);
    history.unshift(entry);  // Add to front (newest first)
    saveMachineHistory(machineId, history);

    console.log(`[HISTORY] ${machineId}: ${eventType} - ${details}`);
    return entry;
}

/**
 * Detect changes between existing machine state and new data
 * Returns array of change objects to log
 */
function detectChanges(existingMachine, newData, newSessions) {
    const changes = [];
    const machineId = newData.machine_id;

    // First-seen detection
    if (!existingMachine) {
        changes.push({
            type: 'first_seen',
            previous: null,
            new: { hostname: newData.hostname, ip: newData.ip },
            details: `First connection from ${newData.hostname} (${newData.ip})`
        });
        return changes;  // No other changes to detect for new machines
    }

    // Status change detection (was offline or warning, now sending heartbeat)
    if (existingMachine.status === 'offline' || existingMachine.status === 'warning') {
        const downDuration = Date.now() - new Date(existingMachine.last_seen).getTime();
        changes.push({
            type: 'status_change',
            previous: existingMachine.status,
            new: 'online',
            details: `Status changed from ${existingMachine.status} to online (back after ${formatDuration(downDuration)})`
        });
    }

    // IP change detection
    if (existingMachine.ip && newData.ip && existingMachine.ip !== newData.ip) {
        changes.push({
            type: 'ip_change',
            previous: existingMachine.ip,
            new: newData.ip,
            details: `IP changed from ${existingMachine.ip} to ${newData.ip}`
        });
    }

    // Hostname change detection (XACA-1688). Records are keyed by machine_id, so a
    // renamed machine keeps its card and history; this entry makes the rename
    // itself visible in that history instead of the name silently changing.
    if (existingMachine.hostname && newData.hostname && existingMachine.hostname !== newData.hostname) {
        changes.push({
            type: 'hostname_change',
            previous: existingMachine.hostname,
            new: newData.hostname,
            details: `Hostname changed from ${existingMachine.hostname} to ${newData.hostname}`
        });
    }

    // Session changes detection
    const existingSessions = new Set((existingMachine.sessions || []).map(s => s.session_name));
    const newSessionSet = new Set((newSessions || []).map(s => s.session_name));

    // Session starts (in new but not in existing)
    for (const sessionName of newSessionSet) {
        if (!existingSessions.has(sessionName)) {
            changes.push({
                type: 'session_start',
                previous: null,
                new: sessionName,
                details: `Session started: ${sessionName}`
            });
        }
    }

    // Session stops (in existing but not in new)
    for (const sessionName of existingSessions) {
        if (!newSessionSet.has(sessionName)) {
            changes.push({
                type: 'session_stop',
                previous: sessionName,
                new: null,
                details: `Session ended: ${sessionName}`
            });
        }
    }

    return changes;
}

/**
 * Purge old history entries (older than HISTORY_RETENTION_DAYS)
 */
function purgeOldHistory() {
    try {
        ensureHistoryDir();
        const cutoff = Date.now() - (HISTORY_RETENTION_DAYS * 24 * 60 * 60 * 1000);
        const files = fs.readdirSync(HISTORY_DIR).filter(f => f.endsWith('.json'));
        let totalPurged = 0;

        for (const file of files) {
            const filePath = path.join(HISTORY_DIR, file);
            const history = JSON.parse(fs.readFileSync(filePath, 'utf8'));
            const originalLength = history.length;

            const filtered = history.filter(entry => {
                return new Date(entry.timestamp).getTime() > cutoff;
            });

            if (filtered.length < originalLength) {
                const purged = originalLength - filtered.length;
                totalPurged += purged;

                if (filtered.length === 0) {
                    // Delete empty history files
                    fs.unlinkSync(filePath);
                } else {
                    fs.writeFileSync(filePath, JSON.stringify(filtered, null, 2));
                }
            }
        }

        if (totalPurged > 0) {
            console.log(`✓ Purged ${totalPurged} old history entries`);
        }
    } catch (error) {
        console.error('Error purging old history:', error.message);
    }
}

// Initialize history directory and run initial purge
ensureHistoryDir();
purgeOldHistory();

// Schedule periodic history purge
setInterval(purgeOldHistory, HISTORY_PURGE_INTERVAL_MS);

// ============================================================================
// EXPRESS APP SETUP
// ============================================================================

const app = express();

// Middleware
//
// XACA-0395 review finding 019 — allowedHeaders is pinned to Content-Type.
// Bare `cors()` REFLECTS whatever the browser asks for in
// Access-Control-Request-Headers, so a cross-origin preflight asking for
// `Authorization` gets approved, and a hostile page could then send a
// credentialed cross-origin mutation to this server. That is the exact twin
// of the LCARS-side do_OPTIONS widening reverted earlier in this ticket, and
// it is pinned here for parity.
//
// Verified before pinning: nothing legitimate sends `Authorization`
// cross-origin to fleet-monitor.
//   * Every Authorization sender is a CLI: fleet-reporter.sh,
//     kanban-reporter.sh, knowledge-reporter.sh, vault-fetch.sh (curl) and
//     client/msg-client.js (Node). CORS is a browser policy — curl and Node
//     never preflight and are entirely unaffected by this option.
//   * The only browser clients are the LCARS pages this server itself serves
//     out of public/, which are SAME-origin (no preflight at all), and none
//     of them send an Authorization header — `grep -rn Authorization
//     fleet-monitor/server/public/` returns nothing.
// So the set of requests this change can break is empty, while the set it
// refuses is exactly the credentialed cross-origin preflight.
//
// XACA-0401 (audit F-05-002): `origin` is now pinned too, not just
// allowedHeaders. Bare `cors()` / an unset `origin` REFLECTS whatever the
// browser sends and answers `Access-Control-Allow-Origin: <that origin>`,
// which is the wildcard defect this ticket removes.
//
// DEFAULT IS "no cross-origin browser client exists" -- verified, not assumed:
//   * fleet-monitor's own pages under server/public/ make 96 fetch() calls and
//     NONE uses an absolute http(s) URL -- every one is relative, i.e. same
//     origin. Same-origin requests never consult CORS at all, so pinning this
//     cannot affect them.
//   * No page in lcars-ui/ or server/public/ fetches this server cross-origin;
//     the only absolute URLs in browser code are a jsDelivr script tag and an
//     appleid.apple.com link, both outbound.
//   * Every Authorization sender is a CLI (fleet-reporter.sh, kanban-reporter.sh,
//     knowledge-reporter.sh, vault-fetch.sh, client/msg-client.js). curl and
//     Node do not preflight and are entirely unaffected by CORS.
// So the set of requests this refuses is exactly the cross-origin browser
// request, and that set is empty in normal operation.
//
// ESCAPE HATCH: set FLEET_MONITOR_ALLOWED_ORIGINS to a comma-separated list of
// exact origins to re-open specific ones without a code change. Unset/blank
// means no origin is allowed. Mirrors AITEAMFORGE_LCARS_ALLOWED_HOSTS.
const FLEET_MONITOR_ALLOWED_ORIGINS = (process.env.FLEET_MONITOR_ALLOWED_ORIGINS || '')
  .split(',')
  .map((o) => o.trim())
  .filter(Boolean);

app.use(cors({
  allowedHeaders: ['Content-Type'],
  // Fail closed: an origin not on the list gets NO Access-Control-Allow-Origin
  // header. `cors` treats `false` as "omit the header", not "send *".
  origin(origin, callback) {
    // `origin` is undefined for same-origin and for non-browser callers
    // (curl, Node) -- both must proceed untouched.
    if (!origin) return callback(null, true);
    return callback(null, FLEET_MONITOR_ALLOWED_ORIGINS.includes(origin));
  },
}));
app.use(express.json({ limit: '10mb' }));

/**
 * Cache-Control header helper for static asset mounts (XACA-0528).
 * - HTML files:       no-cache, must-revalidate  (browser must revalidate; 304 avoids re-download)
 * - JS / CSS files:   no-cache                   (always conditionally GET; prevents stale-cache boot hang)
 * - Everything else:  Express default             (images, fonts, json, webmanifest — heuristic caching fine)
 */
function setStaticCacheHeaders(res, filePath) {
    const ext = path.extname(filePath).toLowerCase();
    if (ext === '.html') {
        res.set('Cache-Control', 'no-cache, must-revalidate');
    } else if (ext === '.js' || ext === '.css') {
        res.set('Cache-Control', 'no-cache');
    }
}

// ============================================================================
// PER-DASHBOARD WEB APP MANIFEST (XACA-1030)
// ============================================================================

// ui=lcars2 filename map. Genuinely irregular per-dashboard filenames (NOT
// derivable programmatically the way the ui=lcars form is -- e.g. academy's
// page is "lcars-index.html", not "lcars-academy.html"). `finance` has no
// lcars2 page yet, so it is intentionally absent here; the route below falls
// back to the ui=lcars form for any dashboard id missing from this map.
const MANIFEST_LCARS2_PATHS = {
    academy: '/lcars2/lcars-index.html',
    doublenode: '/lcars2/lcars-doublenode.html',
    all: '/lcars2/lcars-all.html',
};

const MANIFEST_VALID_UI = new Set(['root', 'lcars', 'lcars2']);
const MANIFEST_DEFAULT_DASHBOARD = 'academy';
const MANIFEST_DEFAULT_UI = 'lcars';
// XACA-0992-016 lesson: iOS truncates a home-screen label at roughly 11-12
// characters; a prior manifest route shipped short_name = name uncapped and
// had to be fixed. All 5 current dashboard names are <= 10 chars, so this
// cap is a no-op today -- it exists so a future long dashboard name can't
// regress into an unusable home-screen label.
const MANIFEST_SHORT_NAME_MAX_LEN = 12;

/**
 * GET /appicons/fleet.webmanifest?dashboard=<id>&ui=<root|lcars|lcars2>
 *
 * Per-dashboard Web App Manifest (XACA-1030). MUST be registered BEFORE the
 * `express.static(public)` mount immediately below -- Express matches
 * middleware/routes in registration order, so a route registered earlier
 * shadows a static file that would otherwise match the same path
 * (public/appicons/fleet.webmanifest). That static file is intentionally
 * left in place as a belt-and-braces fallback: if this route is ever moved
 * below the static mount by accident, requests fall through to a known,
 * correct-for-academy manifest rather than a 404.
 *
 * iOS 16.4+ reads `start_url` from this manifest at Add-to-Home-Screen time.
 * Before this route existed, every dashboard page linked the SAME static
 * manifest with `start_url` hardcoded to Academy, so an Add-to-Home-Screen
 * bookmark created from any other dashboard (e.g. ALL FLEET) silently
 * opened Academy instead. This route computes start_url/name/short_name
 * from validated `dashboard`/`ui` query params so each dashboard's bookmark
 * opens back into that same dashboard.
 *
 * SECURITY: `dashboard` is validated against the live `id` values in
 * data/dashboards.json (via loadDashboardConfig(), so a newly-added
 * dashboard is picked up with no server restart); `ui` is validated against
 * a fixed 3-value set. Neither raw query param is EVER echoed into the
 * response -- only the matching server-side table value is used. A caller
 * value reaching `start_url` unvalidated would let it redirect
 * Add-to-Home-Screen installs to an arbitrary path; validating against an
 * allow-list closes that off entirely rather than merely encoding it.
 */
app.get('/appicons/fleet.webmanifest', (req, res) => {
    const config = loadDashboardConfigOrRespond(res);
    if (!config) return;
    const dashboards = config.dashboards || [];
    const validIds = new Set(dashboards.map((d) => d.id));

    const rawDashboard = typeof req.query.dashboard === 'string' ? req.query.dashboard : '';
    const dashboardId = validIds.has(rawDashboard) ? rawDashboard : MANIFEST_DEFAULT_DASHBOARD;

    const rawUi = typeof req.query.ui === 'string' ? req.query.ui : '';
    const ui = MANIFEST_VALID_UI.has(rawUi) ? rawUi : MANIFEST_DEFAULT_UI;

    let startUrl;
    let name;
    let shortName;

    if (ui === 'root') {
        // `dashboard` is ignored entirely for ui=root.
        startUrl = '/';
        name = 'Fleet Monitor';
        shortName = 'Fleet';
    } else {
        const dashboardEntry = dashboards.find((d) => d.id === dashboardId);
        name = (dashboardEntry && dashboardEntry.name) || 'Academy';

        // XACA-1030-019: hasOwnProperty rather than a bare index. dashboardId is
        // already gated by validIds, but those ids come from dashboards.json --
        // an id of 'constructor' or 'toString' would resolve through
        // Object.prototype and yield a function rather than a path.
        if (ui === 'lcars2' && Object.prototype.hasOwnProperty.call(MANIFEST_LCARS2_PATHS, dashboardId)) {
            startUrl = MANIFEST_LCARS2_PATHS[dashboardId];
        } else {
            // ui=lcars, OR ui=lcars2 for a dashboard with no lcars2 page yet
            // (currently: finance) -- falls back to the ui=lcars form. This
            // is also today's exact pre-existing behavior when no query
            // string is supplied at all (dashboard=academy, ui=lcars).
            startUrl = `/lcars/lcars-dashboard.html?dashboard=${dashboardId}`;
        }

        // XACA-1030-018: trim after slicing — a 13+ char name cut at the cap can
        // land on a space, which renders as a trailing gap in the home-screen label.
        shortName = name.slice(0, MANIFEST_SHORT_NAME_MAX_LEN).trim();
    }

    const manifest = {
        name,
        short_name: shortName,
        start_url: startUrl,
        scope: '/',
        display: 'standalone',
        background_color: '#000000',
        theme_color: '#000000',
        icons: [
            { src: '/appicons/icon-192.png', sizes: '192x192', type: 'image/png' },
            { src: '/appicons/icon-512.png', sizes: '512x512', type: 'image/png' },
            { src: '/appicons/icon-maskable-512.png', sizes: '512x512', type: 'image/png', purpose: 'maskable' },
        ],
    };

    res.set('Content-Type', 'application/manifest+json');
    // Live static file today serves `public, max-age=0` -- deliberately kept
    // this short (not longer-lived): a stale start_url pinned on someone's
    // home screen is the exact failure mode this route exists to fix.
    res.set('Cache-Control', 'public, max-age=0, must-revalidate');
    res.json(manifest);
});


// Disable directory redirect to allow explicit route handlers for /lcars
/**
 * GET /lcars/lcars-dashboard.html?dashboard=<id>
 *
 * XACA-1030-029: server-render this page's manifest link and web-app title.
 *
 * WHY THIS EXISTS, and why the inline head script in the page is not enough.
 * This is the ONE page whose dashboard is chosen at runtime, and it is where
 * nearly every real Add-to-Home-Screen happens -- /lcars/, /lcars/all
 * and /lcars/doublenode all 302 here, and the root and
 * lcars/ redirect stubs land here too.
 *
 * XACA-1030-004 handled it with an inline head script that rewrites
 * link[rel=manifest] and the apple-mobile-web-app-title from location.search.
 * That script is correct and demonstrably works: run the live page in a DOM
 * with ?dashboard=all and both attributes come out as "All Fleet". It still
 * produced the WRONG home-screen icon on a real iPad, which is the only test
 * that could have caught this:
 *
 *   Safari parses the initial HTML, sees href="...?dashboard=academy&ui=lcars"
 *   and fetches THAT manifest during load. Rewriting the href afterwards does
 *   not make Safari re-fetch it. Add-to-Home-Screen then uses the manifest it
 *   already has -- academy -- so a bookmark taken from the ALL FLEET dashboard
 *   was labelled "Academy" and opened Academy. Exactly the defect XACA-1030
 *   exists to fix, surviving in the one place that matters most.
 *
 * The parse-time values are therefore the only ones that count, and only the
 * server can set them before Safari sees them. This route reads the file and
 * substitutes both head elements with literal, allowlist-derived strings --
 * no caller-supplied text is ever interpolated.
 *
 * Registered BEFORE express.static(public) for the same reason the manifest
 * route is: after it, the static file wins and this never runs.
 */
app.get('/lcars/lcars-dashboard.html', (req, res, next) => {
    const PAGE = path.join(__dirname, 'public', 'lcars', 'lcars-dashboard.html');

    let html;
    try {
        html = fs.readFileSync(PAGE, 'utf8');
    } catch (err) {
        // Fall through to express.static rather than 500 -- a missing file is
        // the static layer's problem to report, not this route's.
        return next();
    }

    const config = loadDashboardConfigOrRespond(res);
    if (!config) return;
    const dashboards = config.dashboards || [];
    const validIds = new Set(dashboards.map((d) => d.id));

    const rawDashboard = typeof req.query.dashboard === 'string' ? req.query.dashboard : '';
    const dashboardId = validIds.has(rawDashboard) ? rawDashboard : MANIFEST_DEFAULT_DASHBOARD;

    const entry = dashboards.find((d) => d.id === dashboardId);
    const name = (entry && entry.name) || 'Academy';
    const shortName = name.slice(0, MANIFEST_SHORT_NAME_MAX_LEN).trim();

    // Both replacement values derive from dashboards.json plus a fixed
    // template -- dashboardId has already been gated by validIds, so nothing
    // a caller sent can reach the emitted HTML.
    const manifestHref = `/appicons/fleet.webmanifest?dashboard=${dashboardId}&amp;ui=lcars`;

    const LINK_RE = /<link rel="manifest" href="\/appicons\/fleet\.webmanifest\?dashboard=[a-z0-9-]+&amp;ui=lcars">/;
    const TITLE_RE = /<meta name="apple-mobile-web-app-title" content="[^"]*">/;

    // If either anchor is missing the page has been restructured; serve it
    // unmodified rather than silently shipping a half-substituted head. The
    // regression test asserts both anchors are present, so this cannot rot
    // unnoticed.
    if (!LINK_RE.test(html) || !TITLE_RE.test(html)) {
        res.set('Cache-Control', 'no-cache, must-revalidate');
        res.type('html').send(html);
        return;
    }

    html = html
        .replace(LINK_RE, `<link rel="manifest" href="${manifestHref}">`)
        .replace(TITLE_RE, `<meta name="apple-mobile-web-app-title" content="${shortName}">`);

    // Same no-cache posture as the other HTML routes in this file: a stale
    // head here re-pins the wrong icon identity on someone's home screen.
    res.set('Cache-Control', 'no-cache, must-revalidate');
    res.type('html').send(html);
});

// XACA-2014-023: retired dashboard URLs 301 to the default dashboard instead
// of falling through to Express's bare "Cannot GET". Before the static mount.
require('./lib/retired-routes').registerRetiredRedirects(app);

// XACA-2016 P4c (plan D8): /avatars/<prefix>_<name>_<kind>.png for a crew whose
// art moved into its theme pack is answered from the pack; a miss falls
// through to the static mount below, so crews that have not moved are unchanged.
registerThemePackAvatarRoute(app, themePackIndex, setStaticCacheHeaders);

app.use(express.static(path.join(__dirname, 'public'), { redirect: false, setHeaders: setStaticCacheHeaders }));

// Request logging
app.use((req, res, next) => {
    const timestamp = new Date().toISOString();
    console.log(`[${timestamp}] ${req.method} ${req.path} - ${req.ip}`);
    next();
});

// ============================================================================
// HELPER FUNCTIONS
// ============================================================================

/**
 * Log activity for the live activity log display
 * @param {string} type - 'STATUS' | 'CONNECT' | 'OFFLINE' | 'RECONNECT'
 * @param {string} hostname - Machine hostname
 * @param {string} ip - Machine IP address
 * @param {number} sessionCount - Number of active sessions
 * @param {string} extra - Additional info (optional)
 */
function logActivity(type, hostname, ip, sessionCount, extra = '') {
    const now = new Date();
    const timeStr = now.toLocaleTimeString('en-US', { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });

    // Build compact message for single-line display
    let message = `[${timeStr}] ${type.padEnd(8)} ${hostname}`;
    if (ip && ip !== 'unknown') {
        message += ` (${ip})`;
    }
    if (type === 'STATUS') {
        message += ` ${sessionCount} session${sessionCount !== 1 ? 's' : ''}`;
    }
    if (extra) {
        message += ` ${extra}`;
    }

    // Add to front (newest first)
    activityLog.unshift({
        timestamp: now.toISOString(),
        type,
        hostname,
        ip,
        session_count: sessionCount,
        message
    });

    // Trim to max entries
    while (activityLog.length > MAX_ACTIVITY_LOG_ENTRIES) {
        activityLog.pop();
    }
}

/**
 * Update machine status based on last heartbeat
 * Also tracks offline status in uptime_history for sparkline
 */
function updateMachineStatuses() {
    // XACA-1407-010: lets the notice tracker see a Fleet Monitor stall (host sleep / blocked loop).
    machineNotices.beginSweep();
    const now = Date.now();
    const nowISO = new Date().toISOString();

    for (const [hostname, data] of machines.entries()) {
        const lastSeen = new Date(data.last_seen).getTime();
        const timeSinceLastSeen = now - lastSeen;
        const previousStatus = data.status;

        if (timeSinceLastSeen > OFFLINE_THRESHOLD_MS) {
            data.status = 'offline';
        } else if (timeSinceLastSeen > WARNING_THRESHOLD_MS) {
            data.status = 'warning';
        } else {
            data.status = 'online';
        }

        // If status changed, add to history and log
        if (previousStatus !== data.status) {
            if (!data.uptime_history) data.uptime_history = [];
            data.uptime_history.push({
                timestamp: nowISO,
                status: data.status,
                session_count: data.session_count
            });
            // Keep only the last 48 entries
            while (data.uptime_history.length > 48) {
                data.uptime_history.shift();
            }

            // Log to activity log
            const downtime = Math.floor(timeSinceLastSeen / 1000);
            const downtimeStr = downtime >= 60 ? `${Math.floor(downtime / 60)}m` : `${downtime}s`;
            const activityType = data.status.toUpperCase();
            logActivity(activityType, data.hostname, data.ip, data.session_count, `${previousStatus} → ${data.status} (no heartbeat ${downtimeStr})`);

            // Log status change to history
            logHistoryEntry(
                data.machine_id,
                'status_change',
                previousStatus,
                data.status,
                `Status changed from ${previousStatus} to ${data.status} (no heartbeat for ${downtimeStr})`
            );
        }

        // XACA-1407: observed on EVERY tick (not only on change); the tracker owns transition
        // detection, baselining and flap damping, and never throws.
        machineNotices.observe(hostname, data.status, {
            label: data.nickname || data.system_name || data.hostname || hostname,
            lastSeen: data.last_seen
        });
    }
}

/**
 * Remove machines that don't have a proper GUID
 * These are legacy entries from before the machine_id system
 */
function cleanupLegacyMachines() {
    const toRemove = [];
    for (const [key, machineData] of machines.entries()) {
        // A proper GUID is a UUID format (36 chars with dashes)
        // Legacy entries used hostname as the key and may not have machine_id
        if (!machineData.machine_id || machineData.machine_id.length < 36) {
            toRemove.push(key);
        }
    }
    for (const key of toRemove) {
        machines.delete(key);
        machineNotices.forget(key);
        console.log(`✓ Removed legacy machine entry: ${key}`);
    }
    if (toRemove.length > 0) {
        saveMachineData();
    }
}

// Clean up legacy machines on startup
cleanupLegacyMachines();

// Resolve the (divisionKey, divisionName) pair a session or an
// lcars_services record folds into. Factored out of parseFleetData's
// session loop (XACA-0983) so the freelance-splitting rule has exactly ONE
// implementation shared by both the session path and the lcars_services
// path -- two copies of this is exactly the sibling-heuristic-drift
// antipattern this codebase has repeated datapoints on (see
// k501-sibling-heuristic-drift-pattern in project knowledge): a fix to one
// copy silently not applying to the other.
function resolveDivisionKey(division, project) {
    // For the freelance division, split by project. A freelance project id is
    // "<client>-<project>" (registry key freelance-<client>-<project>); the
    // division drops the CLIENT segment, so "acme-starwords" -> "freelance-starwords",
    // while the project key keeps the full "acme-starwords". A project with no
    // client segment ("starwords") maps to "freelance-starwords" unchanged.
    //
    // XACA-1337-016: this used to strip ONE hardcoded client prefix,
    // which baked a client name into shipped code and treated every other client
    // differently (their client segment leaked into the division key). The rule
    // is now client-agnostic, matching the dashboard client's
    // buildDivisionToTeamMap / getDivisionTitle and lcars-fleet-core's FL- strip
    // (XACA-1337-015). Consequence: two clients with the SAME project name share
    // a division (their projects stay separate buckets inside it).
    if (division === 'freelance' && project) {
        const dash = project.indexOf('-');
        const projectSuffix = dash > 0 && dash < project.length - 1 ? project.slice(dash + 1) : project;
        const divisionKey = `freelance-${projectSuffix}`;
        return { divisionKey, divisionName: divisionKey };
    }
    return { divisionKey: division, divisionName: division };
}

// Ensure divisions[divisionKey].projects[projectKey].teams[team] exists and
// return it. Shared by the session loop and the lcars_services loop so a
// team can be materialized by EITHER a live session or a reported service
// record, in whichever order they're encountered, without either path
// clobbering data the other already wrote.
function ensureTeamBucket(divisions, divisionKey, divisionName, projectKey, projectName, team) {
    if (!divisions[divisionKey]) {
        divisions[divisionKey] = {
            name: divisionName,
            total_sessions: 0,
            projects: {}
        };
    }

    if (!divisions[divisionKey].projects[projectKey]) {
        divisions[divisionKey].projects[projectKey] = {
            name: projectName,
            teams: {}
        };
    }

    if (!divisions[divisionKey].projects[projectKey].teams[team]) {
        divisions[divisionKey].projects[projectKey].teams[team] = {
            name: team,
            sessions: []
        };
    }

    return divisions[divisionKey].projects[projectKey].teams[team];
}

// XACA-1002: invert resolveDivisionKey() -- map a REGISTRY key (the Map key
// under `registeredTeams`, e.g. "freelance-acme-starwords",
// "legal-coparenting", "dns") to the (division, project) pair the LIVE
// payload actually uses. Returning only a division would be wrong: a
// mis-resolved project doesn't produce a missing card, it produces a
// phantom DUPLICATE bucket alongside the real one, which is worse than the
// bug this exists to fix. `project` here is the raw project value (matching
// the `project` field ensureTeamBucket()/the session loop pass through --
// undefined means "_default", never the literal string) so callers can do
// `projectKey = project || '_default'` exactly like the session loop does.
//
// Reuses resolveDivisionKey() for the freelance client-segment stripping rule
// rather than re-implementing it -- see that function's header comment on
// why a second copy of that rule is the sibling-heuristic-drift antipattern
// this codebase has repeated datapoints on.
// `liveDivisions` MUST be a SNAPSHOT of the divisions that existed before any
// idle bucket was materialized -- never the live, still-being-mutated
// `divisions` object. Reading the mutating object makes rule 1 depend on
// `registeredTeams`' Map insertion order: given registry keys "foo-bar" and
// "foo", materializing "foo-bar" first creates division "foo" (project "bar"),
// after which "foo" hits rule 1, finds a sole project "bar", and drops its
// terminals into "foo/bar" -- silently MERGING two registries' terminals and
// losing cards. That is the same invisible-terminal defect this ticket exists
// to close, reintroduced through a different door. With the snapshot, both
// orders resolve identically ("foo" -> foo/_default, "foo-bar" -> foo/bar).
function resolveRegistryKey(registryKey, liveDivisions) {
    // 1. Exact division match -- the registry key already IS a live division key.
    if (liveDivisions[registryKey]) {
        const projects = liveDivisions[registryKey];
        let project; // undefined => projectKey resolves to '_default'
        if (projects.indexOf('_default') !== -1) {
            project = undefined;
        } else {
            project = projects.length === 1 ? projects[0] : undefined;
        }
        return { division: registryKey, project };
    }

    // 2. freelance-<client>-<project> -- e.g. "freelance-acme-starwords".
    // Division drops the client segment (via resolveDivisionKey); project keeps it.
    if (registryKey.startsWith('freelance-')) {
        const rest = registryKey.slice('freelance-'.length);
        const { divisionKey } = resolveDivisionKey('freelance', rest);
        return { division: divisionKey, project: rest };
    }

    // 3. <div>-<project> -- split at the FIRST hyphen (e.g. "legal-coparenting").
    //
    // XACA-1002-015: this first-hyphen split is NOT an assumption invented
    // here -- it is the established fleet-wide team-id convention. lcars-ui/
    // server.py resolves team assets through _split_team_id()/
    // _resolve_base_team(), which splits ANY team id on its first hyphen with
    // no per-team table, and scripts/kb-init-team defaults a new team's
    // ASSET_DIR to that same first segment specifically so provisioning agrees
    // with that resolution by construction. Rule 3 therefore matches the rest
    // of the system rather than diverging from it.
    //
    // THE LIMITATION, recorded rather than papered over: a team whose OWN id
    // legitimately contains a hyphen (a hypothetical "main-event" that is one
    // division, not division "main" + project "event") resolves wrongly here.
    // Rule 1 would catch it, but only once that division is already live --
    // structurally unavailable for the never-yet-started team this function
    // exists to serve. No such team exists today: every hyphenated registry
    // key is genuinely <div>-<project>. Deliberately NOT "fixed" with a
    // liveDivisions existence check on the split half, because that would make
    // an idle team land in its own division and then JUMP to a different
    // division the moment it started -- trading a hypothetical bug for a
    // guaranteed one. The real fix is a canonical division field in the
    // registry rather than string-splitting; that is a schema change, not a
    // guard. See the characterization test pinning this behaviour.
    const hyphenIdx = registryKey.indexOf('-');
    if (hyphenIdx !== -1) {
        const div = registryKey.slice(0, hyphenIdx);
        const proj = registryKey.slice(hyphenIdx + 1);
        const { divisionKey } = resolveDivisionKey(div, proj);
        return { division: divisionKey, project: proj };
    }

    // 4. Bare key -- no hyphen at all (e.g. "dns", "academy").
    return { division: registryKey, project: undefined };
}

// XACA-1002: materialize a card for every REGISTERED terminal that has no
// live tmux session and no lcars_service record -- without this, a
// registered-but-currently-idle terminal simply never enters the ORGS grid
// (it can only be created by the machine/session loop or the lcars_services
// loop above, both of which require a live report). Call AFTER those two
// loops have finished claiming their buckets so the never-overwrite check
// below has something to check against.
//
// Bounded strictly by `registeredTeams`' `terminals` object -- it is
// structurally impossible for this function to invent a team that isn't in
// the registry. Never overwrites an existing bucket (the live path always
// wins) and never touches total_sessions at any level, since an idle team
// contributes zero sessions -- ensureTeamBucket() itself never increments
// total_sessions (only the session loop's explicit `divisions[...].total_
// sessions++` does), so simply not doing that here is sufficient.
function ensureRegisteredTeamBuckets(divisions) {
    // Snapshot the LIVE divisions (division key -> its project keys) BEFORE
    // materializing anything. resolveRegistryKey()'s rule 1 reads this instead
    // of `divisions` so its answer cannot change as this loop mutates
    // `divisions` -- see that function's header comment for the card-losing
    // failure that order-dependence causes.
    const liveDivisions = {};
    for (const divisionKey of Object.getOwnPropertyNames(divisions)) {
        const projects = (divisions[divisionKey] && divisions[divisionKey].projects) || {};
        liveDivisions[divisionKey] = Object.getOwnPropertyNames(projects);
    }

    for (const [registryKey, teamData] of registeredTeams.entries()) {
        // Defensive like the lcars_services loop: skip a malformed registry
        // record rather than aborting the whole report.
        if (!teamData || typeof teamData !== 'object') continue;

        const terminals = teamData.terminals;
        if (!terminals || typeof terminals !== 'object' || Array.isArray(terminals)) continue;

        let division, project;
        try {
            ({ division, project } = resolveRegistryKey(registryKey, liveDivisions));
        } catch (e) {
            // Skipping this registry entry makes its terminals invisible in the
            // ORGS grid -- which is precisely the defect XACA-1002 exists to
            // fix. A silent `continue` here would reintroduce that bug through
            // the error path and leave no trace to diagnose it from, so this
            // stays resilient (one bad entry must not abort the whole report)
            // but is never silent.
            console.error(`[XACA-1002] resolveRegistryKey failed for registry key '${registryKey}' -- its terminals will not be rendered:`, e && e.message);
            continue;
        }
        if (!division) {
            console.error(`[XACA-1002] resolveRegistryKey returned no division for registry key '${registryKey}' -- its terminals will not be rendered.`);
            continue;
        }

        const projectKey = project || '_default';

        for (const terminalName of Object.keys(terminals)) {
            if (!terminalName) continue;

            // Never overwrite -- a live session or lcars_service already
            // claimed this exact (division, project, team) triple.
            const existingProject = divisions[division] && divisions[division].projects
                ? divisions[division].projects[projectKey]
                : null;
            if (existingProject && existingProject.teams && existingProject.teams[terminalName]) {
                continue;
            }

            const teamBucket = ensureTeamBucket(divisions, division, division, projectKey, project, terminalName);
            // Bucket was just freshly created (the never-overwrite check
            // above passed), so it's always safe to mark it idle here.
            teamBucket.idle_registered = {
                team: registryKey,
                teamName: teamData.teamName,
                terminal: terminalName,
                registeredAt: teamData.registeredAt,
                lastSeen: teamData.lastSeen
            };
        }
    }
}

/**
 * Parse sessions into hierarchical structure
 */
function parseFleetData() {
    updateMachineStatuses();
    // XACA-1392-004/005: derive accessory + per-machine power state from the FRESH statuses
    // above (read time, no timer, no cache to drift). Failure must never break /api/fleet.
    const power = deriveAccessoryState();

    const divisions = {};
    let totalSessions = 0;
    let onlineMachines = 0;
    let offlineMachines = 0;

    // Iterate through all machines (only those with valid GUIDs)
    for (const [key, machineData] of machines.entries()) {
        // Skip machines without proper GUID
        if (!machineData.machine_id || machineData.machine_id.length < 36) {
            continue;
        }

        if (machineData.status === 'online') {
            onlineMachines++;
            totalSessions += machineData.session_count;
        } else if (machineData.status === 'offline') {
            offlineMachines++;
        }

        // Only include sessions from online machines in division data
        if (machineData.status !== 'online') {
            continue;
        }

        // Parse each session
        for (const session of machineData.sessions) {
            const { division, project, team, name, windows, attached, created, uptime_seconds, lcars_port, theme_color, tab_order } = session;

            const { divisionKey, divisionName } = resolveDivisionKey(division, project);
            const projectKey = project || '_default';

            const teamBucket = ensureTeamBucket(divisions, divisionKey, divisionName, projectKey, project, team);

            divisions[divisionKey].total_sessions++;

            // Add session to team
            teamBucket.sessions.push({
                name,
                division,
                project,
                team,
                hostname: machineData.hostname,
                machine_status: machineData.status,
                windows,
                attached,
                created,
                uptime_seconds,
                uptime_display: formatUptime(uptime_seconds),
                lcars_port,
                theme_color,
                tab_order
            });
        }

        // ------------------------------------------------------------------
        // XACA-0983 fix (b): fold in lcars_services[] -- a machine-level,
        // tmux-session-INDEPENDENT report of LCARS backends (see
        // fleet-reporter.sh's get_lcars_services()). Without this loop,
        // parseFleetData() could never produce a team with zero sessions:
        // a team whose sole session died (e.g. a health-check self-heal
        // that kills a tmux session without recreating it -- XACA-0983
        // fix (a)) would vanish from the payload entirely even though its
        // server was still answering /api/status.
        //
        // Backward/forward compatibility: `machineData.lcars_services` is
        // undefined for any machine still running a pre-XACA-0983 reporter
        // (the field simply never arrives in POST /api/status's body) --
        // Array.isArray() below treats that identically to an empty array,
        // so this loop is a silent no-op for old reporters. A malformed
        // record (missing team/division/port) is skipped individually
        // rather than aborting the whole report.
        // ------------------------------------------------------------------
        const lcarsServices = Array.isArray(machineData.lcars_services) ? machineData.lcars_services : [];
        for (const svc of lcarsServices) {
            if (!svc || typeof svc !== 'object') continue;
            const { division, project, team, port, reachable, session_name, source } = svc;
            if (!division || !team || !Number.isFinite(Number(port))) continue;

            const { divisionKey, divisionName } = resolveDivisionKey(division, project);
            const projectKey = project || '_default';
            const teamBucket = ensureTeamBucket(divisions, divisionKey, divisionName, projectKey, project, team);

            // Prefer a reachable=true record over a previously-seen
            // reachable=false/null one (e.g. from another machine, or a
            // stale prior poll) rather than blindly last-writer-wins --
            // an unreachable report should not mask a reachable one from
            // the same or another host.
            const existing = teamBucket.lcars_service;
            if (!existing || reachable === true || existing.reachable !== true) {
                teamBucket.lcars_service = {
                    port: Number(port),
                    reachable: reachable === true ? true : (reachable === false ? false : null),
                    session_name: session_name || null,
                    source: source || 'portfile',
                    hostname: machineData.hostname
                };
            }
        }
    }

    // XACA-1002: materialize idle (registered-but-not-live) team cards. Runs
    // AFTER the machine loop above so every live session and lcars_service
    // has already claimed its bucket -- ensureRegisteredTeamBuckets()'s
    // never-overwrite rule depends on that ordering to have anything to
    // check against. Does not affect totalSessions (fleet-level, computed
    // above from machineData.session_count) or any division's total_sessions
    // (see that function's header comment).
    ensureRegisteredTeamBuckets(divisions);

    // Build machine list (only machines with valid GUIDs)
    const machineList = Array.from(machines.values())
        .filter(m => m.machine_id && m.machine_id.length >= 36)
        .map(m => ({
            machine_id: m.machine_id,
            hostname: m.hostname,
            nickname: m.nickname || null,
            // XACA-1687: reporter-supplied system name (null when none).
            system_name: m.system_name || null,
            ip: m.ip,
            os: m.os,
            status: m.status,
            first_seen: m.first_seen,
            last_seen: m.last_seen,
            session_count: m.session_count,
            sessions: m.sessions,
            uptime_history: m.uptime_history || [],
            // XACA-1031-004: this map() is an EXPLICIT ALLOWLIST -- a field
            // stored on the machine record but not listed here silently
            // never reaches /api/fleet even though it is present in server
            // memory (highest-risk step in this ticket -- see
            // kb-backlog show XACA-1031-004). projectSystemBlock() defends
            // against `m.system` itself being undefined (a machines.json
            // record persisted by a pre-XACA-1031 server build, reloaded on
            // restart) as well as computing latest/outdated fresh per read.
            system: projectSystemBlock(m.system),
            // XACA-1392-005: ADDITIVE keys. `status` keeps its heartbeat meaning;
            // display_status applies EPIC-0067 D2 precedence (offline > on_battery >
            // warning > online). power_state is null when no accessory is attached.
            power_state: (power.machines.get(m.machine_id) || {}).power_state || null,
            display_status: (power.machines.get(m.machine_id) || {}).display_status || m.status,
            power_reason: (power.machines.get(m.machine_id) || {}).power_reason || null
        }));

    return {
        fleet: {
            total_machines: onlineMachines + offlineMachines,
            online_machines: onlineMachines,
            offline_machines: offlineMachines,
            total_sessions: totalSessions,
            divisions,
            machines: machineList
        },
        activityLog: activityLog,
        // XACA-1392-005: additive top-level key (sibling of `fleet`, so the fleet shape is unchanged).
        accessories: power.accessories,
        last_update: new Date().toISOString()
    };
}

/**
 * XACA-1392-004: derive accessory state against the current machine statuses. Callers must
 * have run updateMachineStatuses() first (parseFleetData and the accessory routes do).
 * Never throws: on failure the fleet payload simply carries no power data.
 * Transitions are logged to the activity log, and -- when on_battery is involved -- to the
 * history of every attached machine (the "on_battery/ac entry" of the plan).
 */
function deriveAccessoryStateOrThrow() {
    return accessoryRegistry.derive(machines, {
        onTransition(rec, from, to) {
            // XACA-1407: on_battery -> accessory-on-battery; on_battery -> ac -> accessory-restored.
            // 'unknown' (stale/no reading) never notifies; see lib/fleet-notice-sources.js.
            accessoryNotices.transition(rec, from, to);
            const label = rec.nickname || rec.name;
            const msg = `${label}: ${from} → ${to}`;
            const host = machines.get(rec.dataLinkMachineId);
            logActivity('POWER', host ? host.hostname : rec.dataLinkMachineId, host ? host.ip : null, 0, msg);
            if (from === 'on_battery' || to === 'on_battery') {
                for (const mid of rec.attachedMachineIds) {
                    logHistoryEntry(mid, 'power_state_change', from, to, `Accessory ${msg}`);
                }
            }
        }
    });
}

function deriveAccessoryState() {
    try {
        return deriveAccessoryStateOrThrow();
    } catch (error) {
        console.error('Error deriving accessory state:', error);
        return { accessories: [], machines: new Map() };
    }
}

/**
 * Format uptime in human-readable form
 */
function formatUptime(seconds) {
    const days = Math.floor(seconds / 86400);
    const hours = Math.floor((seconds % 86400) / 3600);
    const minutes = Math.floor((seconds % 3600) / 60);

    if (days > 0) {
        return `${days}d ${hours}h ${minutes}m`;
    } else if (hours > 0) {
        return `${hours}h ${minutes}m`;
    } else {
        return `${minutes}m`;
    }
}

// ============================================================================
// TAP VERSION CACHE (XACA-1031-003)
// ============================================================================
//
// Resolves the latest published AITeamForge tap VERSION on a cached interval
// (TAP_VERSION_CACHE_TTL_MS) instead of once per report or once per
// /api/fleet read. MUST fail safe: any network error, timeout, non-200, or
// unparseable body leaves `latestTapVersion` at its previous value (null
// until the first successful resolve) -- never throws, never crashes the
// process, never blocks a POST /api/status or GET /api/fleet caller. A
// failed fetch never poisons the cache: only a successful, well-formed 200
// response ever updates `latestTapVersion`.
let latestTapVersion = null;
let latestTapVersionFetchedAt = 0; // epoch ms of the last SUCCESSFUL resolve

// XACA-1031-021 (code review on PR #818): the cache-freshness clock above
// (`latestTapVersionFetchedAt`) only ever advances on success, by design --
// that is what makes `latest`/`outdated` correctly OMITTED for as long as an
// outage lasts. But `getLatestTapVersion()` used to treat "stale AND nothing
// in flight" as the sole trigger to fire another fetch, with no memory of a
// recent FAILED attempt. During a GitHub raw outage the cache never looks
// fresher, so every single /api/fleet read (there can be many concurrent
// dashboard clients) kicked off its own fresh 5s-timeout network attempt the
// instant the previous one's promise settled -- an unbounded retry storm
// against an external host for the whole outage.
//
// Fix: track WHEN WE LAST TRIED (success or failure) and how many
// CONSECUTIVE failures have piled up, separately from the success-only
// freshness clock, and gate a retry on an exponential backoff of the retry
// floor (TAP_VERSION_FETCH_MIN_RETRY_MS), capped at the steady-state cache
// TTL so a prolonged outage never retries less often than a healthy cache
// would refresh anyway. A recovered upstream is picked up automatically:
// the very next attempt after the (bounded) backoff window elapses succeeds,
// which resets `latestTapVersionFailureCount` to 0 and collapses the backoff
// back to zero -- there is no separate "give up" state to get stuck in, and
// the module-level `setInterval(getLatestTapVersion, TAP_VERSION_CACHE_TTL_MS)`
// below guarantees a retry is attempted at least once an hour even with zero
// dashboard traffic.
let latestTapVersionLastAttemptAt = 0; // epoch ms of the last attempt, success OR failure
let latestTapVersionFailureCount = 0; // consecutive failures since the last success (or process start)
let latestTapVersionFetchInFlight = null; // de-dupes concurrent refreshes

/**
 * Pure backoff formula, extracted so it can be unit-tested without a real
 * clock or network: 0 while there is no failure on record (retry as soon as
 * the cache goes stale, today's behavior), doubling per consecutive failure
 * thereafter, capped at TAP_VERSION_CACHE_TTL_MS.
 */
function _tapVersionRetryBackoffMs(failureCount) {
    if (!Number.isFinite(failureCount) || failureCount <= 0) return 0;
    return Math.min(TAP_VERSION_FETCH_MIN_RETRY_MS * (2 ** (failureCount - 1)), TAP_VERSION_CACHE_TTL_MS);
}

async function fetchLatestTapVersion() {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), TAP_VERSION_FETCH_TIMEOUT_MS);
    try {
        const response = await fetch(TAP_VERSION_URL, { signal: controller.signal });
        if (!response.ok) {
            console.error(`Tap version check: GitHub raw returned HTTP ${response.status}, leaving latest at previous value (${latestTapVersion})`);
            latestTapVersionFailureCount += 1;
            return;
        }
        const body = (await response.text()).trim();
        // Sanity-check the body actually looks like a version string (digits
        // and dots, optional leading 'v') before trusting it -- a redirect to
        // an HTML error page or a truncated response must not poison the cache.
        if (!/^v?\d+(\.\d+)*$/.test(body)) {
            console.error(`Tap version check: unexpected VERSION content ${JSON.stringify(body.slice(0, 40))}, leaving latest at previous value (${latestTapVersion})`);
            latestTapVersionFailureCount += 1;
            return;
        }
        latestTapVersion = body;
        latestTapVersionFetchedAt = Date.now();
        latestTapVersionFailureCount = 0; // upstream recovered (or this is the first-ever success)
    } catch (error) {
        // Network error, timeout/abort, DNS failure, etc. -- fail safe, never
        // throw out of a background refresh, never touch the cached value.
        console.error(`Tap version check failed (${error.message}), leaving latest at previous value (${latestTapVersion})`);
        latestTapVersionFailureCount += 1;
    } finally {
        clearTimeout(timeout);
    }
}

/**
 * Returns the cached latest tap version, kicking off a background refresh
 * (fire-and-forget, never awaited by the caller) if the cache is stale or
 * has never been populated AND the failure-aware backoff window (see
 * _tapVersionRetryBackoffMs above) has elapsed since the last attempt.
 * Callers -- the /api/status handler and parseFleetData -- always get the
 * CURRENT cached value immediately; they never wait on the network.
 */
function getLatestTapVersion() {
    const now = Date.now();
    const isStale = (now - latestTapVersionFetchedAt) > TAP_VERSION_CACHE_TTL_MS;
    const backoffMs = _tapVersionRetryBackoffMs(latestTapVersionFailureCount);
    const readyToRetry = (now - latestTapVersionLastAttemptAt) >= backoffMs;
    if (isStale && readyToRetry && !latestTapVersionFetchInFlight) {
        latestTapVersionLastAttemptAt = now;
        latestTapVersionFetchInFlight = fetchLatestTapVersion().finally(() => {
            latestTapVersionFetchInFlight = null;
        });
    }
    return latestTapVersion;
}

/**
 * Compare two AITeamForge version strings NUMERICALLY, component by
 * component -- never lexicographically. "0.20.3" < "0.9.0" as strings, but
 * 0.20.3 is the newer release, and the tap is at 0.20.3 today, so this is a
 * live bug class, not a hypothetical one. Strips a leading 'v' (matching the
 * existing `sed 's/^v//'` convention elsewhere in this codebase). Unequal
 * component counts are zero-padded on the shorter side (2.0 == 2.0.0). Any
 * non-numeric component, or a missing/empty/non-string input on either side,
 * returns null -- "cannot determine" is a distinct state from "equal" or
 * "newer" and callers must not collapse it into a guess.
 *
 * @returns {boolean|null} true if `current` < `latest` (outdated), false if
 *   current >= latest (current), null if either input is missing/malformed.
 */
function isVersionOutdated(current, latest) {
    if (typeof current !== 'string' || typeof latest !== 'string' || !current.trim() || !latest.trim()) return null;

    const parse = (v) => {
        const stripped = v.trim().replace(/^v/i, '');
        if (!stripped) return null;
        const parts = stripped.split('.');
        const nums = parts.map((p) => (/^\d+$/.test(p) ? Number(p) : NaN));
        if (nums.some((n) => Number.isNaN(n))) return null;
        return nums;
    };

    const currentParts = parse(current);
    const latestParts = parse(latest);
    if (!currentParts || !latestParts) return null;

    const len = Math.max(currentParts.length, latestParts.length);
    for (let i = 0; i < len; i++) {
        const c = currentParts[i] || 0;
        const l = latestParts[i] || 0;
        if (c < l) return true;
        if (c > l) return false;
    }
    return false; // equal versions -- not outdated
}

// XACA-1091-018/019 review: `Number.isFinite` alone admits negatives and
// absurd magnitudes -- `-5` bytes or `percent: 9999` from a hostile or
// buggy reporter would otherwise land straight on the dashboard. These four
// range checks are the ONLY numeric-leaf validation used by
// normalizeSystemBlock()/projectSystemBlock() below; out-of-range values are
// OMITTED, never clamped (clamping would fabricate a plausible-looking
// measurement, which is exactly what the contract forbids -- a wrong number
// is worse than no number). Each uses an explicit `>=`/`<=` comparison,
// never truthiness, so a COLLECTED ZERO (e.g. `swap_used_bytes: 0`,
// `pressure_percent: 0`, `load_average: [0,0,0]`) survives -- `0` is falsy
// but is DATA per contract §3.
function isValidByteCount(n) {
    // A byte count is a whole measurement -- never negative. No upper bound:
    // unlike a percentage, there is no fixed ceiling a byte count must
    // respect (a machine can legitimately have an arbitrarily large disk).
    return Number.isFinite(n) && n >= 0;
}

function isValidPercent(n) {
    // 0-100 inclusive. An out-of-range percentage (e.g. 9999, or negative)
    // is a hostile/buggy reading, not a real measurement.
    return Number.isFinite(n) && n >= 0 && n <= 100;
}

function isValidLoadAverageComponent(n) {
    // A run-queue depth is never negative; unlike a percentage it has no
    // fixed upper bound.
    return Number.isFinite(n) && n >= 0;
}

function isValidPositiveInteger(n) {
    // `cores` (logical CPU count) and `boot_time` (epoch seconds) are both
    // whole, strictly-positive counts -- zero or negative is nonsensical for
    // either (a machine cannot have 0 logical CPUs or have booted at or
    // before the Unix epoch).
    return Number.isInteger(n) && n > 0;
}

// XACA-1391-004: `system.power` (reporter collector _system_collect_power).
// Wire shape: {source: "ac"|"ups"|"battery", ups: null | {name, id, percent,
// charging, minutes_remaining, present}}. Semantics (contract §8):
//   - `power` ABSENT means UNKNOWN (reporter could not read, or an old
//     reporter). It is NEVER synthesized as "ac" here.
//   - Bad `source` drops the WHOLE power leaf (we cannot vouch for it).
//   - A bad `ups` (non-object, or ANY invalid field inside) becomes
//     `ups: null` with `source` retained -- never a half-validated UPS.
//   - `minutes_remaining` null = no estimate; 0 is real data and survives.
//   - Unknown extra keys are stripped (explicit rebuild, no spreading).
const POWER_SOURCES = ['ac', 'ups', 'battery'];
const POWER_UPS_NAME_MAX = 64;
const POWER_UPS_ID_MAX = 32;
const POWER_MINUTES_MAX = 525600; // one year -- beyond this is a bogus estimate, not data
// Same character rules the reporter enforces (XACA-1391-010): ids are
// safe non-negative integers or short [0-9A-Za-z_.:-] tokens, and names carry
// no control characters, so a hand-crafted POST cannot store what the
// reporter would never send.
const POWER_UPS_ID_RE = /^[0-9A-Za-z_.:-]{1,32}$/;
const POWER_UPS_NAME_BAD_RE = /[\u0000-\u001f\u007f]/;
// XACA-1473-003: optional hardware serial (reporter: ioreg SerialNumber). Same
// charset/length rule the reporter enforces. DELIBERATE EXCEPTION to the
// "any invalid field nulls the whole ups" rule above: a bad serial drops ONLY
// the serial key (the UPS still reports); the rule stays for every other field.
// Absent serial -> no key at all (never null).
const POWER_UPS_SERIAL_RE = /^[A-Za-z0-9._-]{1,64}$/;

function sanitizePowerBlock(power) {
    if (!power || typeof power !== 'object' || Array.isArray(power)) return null;
    if (!POWER_SOURCES.includes(power.source)) return null;

    let ups = null;
    const u = power.ups;
    if (u && typeof u === 'object' && !Array.isArray(u)) {
        const nameOk = typeof u.name === 'string' && u.name.length > 0 && u.name.length <= POWER_UPS_NAME_MAX
            && !POWER_UPS_NAME_BAD_RE.test(u.name);
        const idOk = (Number.isSafeInteger(u.id) && u.id >= 0)
            || (typeof u.id === 'string' && u.id.length <= POWER_UPS_ID_MAX && POWER_UPS_ID_RE.test(u.id));
        const percentOk = Number.isInteger(u.percent) && u.percent >= 0 && u.percent <= 100;
        const chargingOk = typeof u.charging === 'boolean';
        const presentOk = typeof u.present === 'boolean';
        const minutesOk = u.minutes_remaining === null
            || (Number.isInteger(u.minutes_remaining) && u.minutes_remaining >= 0 && u.minutes_remaining <= POWER_MINUTES_MAX);
        if (nameOk && idOk && percentOk && chargingOk && presentOk && minutesOk) {
            ups = {
                name: u.name,
                id: u.id,
                percent: u.percent,
                charging: u.charging,
                minutes_remaining: u.minutes_remaining,
                present: u.present
            };
            if (typeof u.serial === 'string' && POWER_UPS_SERIAL_RE.test(u.serial)) {
                ups.serial = u.serial;
            }
        }
    }
    return { source: power.source, ups: ups };
}

/**
 * Normalize an inbound `system` block (POST /api/status body) to a stable
 * STORAGE shape, per the frozen contract at
 * kanban/plans/XACA-1091/CONTRACT-system-block.md §3 (XACA-1091-016,
 * EPIC-0061 Design Decision 8):
 *
 *   1. Whole block absent (old reporter, predates XACA-1031) -- normalize to
 *      `{}`, the XACA-0983 fix (b) `lcars_services` mixed-fleet precedent
 *      applied to this block. Consumers see `{}`, never `undefined`.
 *   2. A leaf field that could not be collected is OMITTED, never `null`
 *      and never `""` -- an absent key IS the "unknown" encoding. This is
 *      why `aiteamforge` is left off `versions` entirely rather than set to
 *      null when the reporter couldn't read its own version.
 *   3. `schema_version` (int, sibling of `versions` inside `system`) is
 *      passed through UNCHANGED when the reporter sent one -- never
 *      invented here if absent, never stripped if present. Still PROPOSED
 *      (not yet ratified) per contract §7; XACA-1031 removes it from both
 *      this function and fleet-reporter.sh if the user rejects it.
 *
 * Deliberately does NOT resolve `latest`/`outdated` here -- see
 * projectSystemBlock() below, which computes those at /api/fleet READ time
 * instead of freezing them into the record at the machine's last report
 * time. That keeps every machine's outdated status current against the
 * tap-version cache on every read, even for a machine that hasn't
 * re-reported since the cache last refreshed.
 *
 * XACA-1091-005: extends the SAME normalize step (EPIC-0061 Design Decision
 * 8 mandates exactly one -- this does not author a second) with the
 * telemetry leaves from CONTRACT-system-block.md §2. Static fields
 * (os_version/os_build/os_name/model/arch/cores/total_ram/boot_time) are
 * simple typed leaves -- OMITTED, never null/""/coerced, when absent or the
 * wrong type. `memory` and `disk` are COLLECTED GROUPS (contract §3 rule 3):
 * the whole nested object is omitted when nothing inside it validated,
 * never left present-but-empty. Every numeric check is existence/type
 * (`Number.isFinite`), NEVER bare truthiness -- a collected `0` (e.g.
 * `swap_used_bytes: 0`, `pressure_percent: 0`) is DATA and must survive; a
 * `if (!value)` guard would drop it as if it were missing (contract §3, the
 * `{}` IS TRUTHY / `0` IS FALSY rule).
 */
function normalizeSystemBlock(system) {
    if (!system || typeof system !== 'object' || Array.isArray(system)) return {}; // whole block absent (an array is not a valid system block, even though typeof [] === 'object')

    const out = {};
    if (Number.isInteger(system.schema_version)) {
        out.schema_version = system.schema_version;
    }

    const inVersions = (system.versions && typeof system.versions === 'object') ? system.versions : {};
    const versions = {};
    if (typeof inVersions.aiteamforge === 'string' && inVersions.aiteamforge) {
        versions.aiteamforge = inVersions.aiteamforge; // omitted entirely otherwise
    }
    out.versions = versions;

    if (typeof system.os_version === 'string' && system.os_version) out.os_version = system.os_version;
    if (typeof system.os_build === 'string' && system.os_build) out.os_build = system.os_build;
    if (typeof system.os_name === 'string' && system.os_name) out.os_name = system.os_name;
    if (typeof system.model === 'string' && system.model) out.model = system.model;
    if (typeof system.arch === 'string' && system.arch) out.arch = system.arch;
    if (isValidPositiveInteger(system.cores)) out.cores = system.cores;
    if (isValidByteCount(system.total_ram)) out.total_ram = system.total_ram;
    if (isValidPositiveInteger(system.boot_time)) out.boot_time = system.boot_time;

    if (system.memory && typeof system.memory === 'object') {
        const memory = {};
        if (isValidByteCount(system.memory.used)) memory.used = system.memory.used;
        if (isValidByteCount(system.memory.total)) memory.total = system.memory.total;
        if (isValidPercent(system.memory.pressure_percent)) memory.pressure_percent = system.memory.pressure_percent;
        if (Object.keys(memory).length > 0) out.memory = memory;
    }

    if (isValidByteCount(system.swap_used_bytes)) out.swap_used_bytes = system.swap_used_bytes;

    if (system.disk && typeof system.disk === 'object') {
        const disk = {};
        if (isValidByteCount(system.disk.used)) disk.used = system.disk.used;
        if (isValidByteCount(system.disk.free)) disk.free = system.disk.free;
        if (isValidPercent(system.disk.percent)) disk.percent = system.disk.percent;
        if (Object.keys(disk).length > 0) out.disk = disk;
    }

    if (Array.isArray(system.load_average) && system.load_average.length === 3 && system.load_average.every((n) => isValidLoadAverageComponent(n))) {
        out.load_average = system.load_average.slice();
    }


    const power = sanitizePowerBlock(system.power);

    if (power) out.power = power; // absent stays absent -- NEVER synthesized as "ac"

    return out;
}

/**
 * Project a stored `system` block into the /api/fleet response shape, per
 * the same frozen contract as normalizeSystemBlock() above:
 *
 *   - `schema_version` passes through unchanged when present in storage.
 *   - `versions` is attached only when the stored record actually carried a
 *     `system` block (i.e. not the whole-block-absent `{}` case) -- an old
 *     reporter's machine keeps `system: {}` in the response, matching
 *     normalizeSystemBlock()'s own "absent, not undefined" contract.
 *   - `aiteamforge` is copied through only when known; if it is unknown,
 *     `latest`/`outdated` are meaningless for THIS machine and are skipped
 *     too, leaving `versions: {}` (contract example: a reporter that sent
 *     `versions: {}` because it could not read its own version stays
 *     `versions: {}` in the response -- `latest` is fleet-wide data, not
 *     per-machine data, and is only useful paired with a known local
 *     version).
 *   - `latest` (the cached tap VERSION, resolved fresh on every call -- not
 *     trusted from, or frozen at, the reporter's last POST, so a tap
 *     release shows up on the very next /api/fleet read for every machine)
 *     is included only when the cache has actually resolved a value; it is
 *     OMITTED, never null, when the last fetch failed.
 *   - `outdated` (numeric semver comparison, see isVersionOutdated) is
 *     included -- explicitly, `true` OR `false` -- only when determinable.
 *     `false` is a COLLECTED FACT ("confirmed up to date") and MUST be
 *     emitted, never treated as an absence. It is OMITTED, never null, only
 *     when undeterminable (missing/malformed input on either side).
 *
 * `storedSystem` is expected to already be in normalizeSystemBlock()'s
 * shape, but this defends against a stale/pre-XACA-1031 record read back
 * from disk (see the machineList allowlist comment at server.js ~1358)
 * where `storedSystem` itself, or `.versions`, could be undefined.
 *
 * XACA-1091-006: extends this SAME projection (one allowlist, per Decision
 * 8) with the telemetry leaves. CRITICAL FIX carried in this change: the
 * pre-existing `if (!hasStoredVersions) return out;` early return sat BEFORE
 * every other field would have been added, so an old-but-post-XACA-1031
 * record with `versions` genuinely absent (not just empty) would have
 * dropped every telemetry key too, even though they have nothing to do with
 * versions. Telemetry projection below is now unconditional on
 * `hasStoredVersions` -- only the `versions` sub-object itself stays gated
 * on it. Same existence/type-check discipline as normalizeSystemBlock(): a
 * collected `0` or `false` ships, a malformed/missing value is omitted, and
 * `memory`/`disk` are omitted wholesale (never present-but-empty) when
 * nothing inside them validated.
 */
function projectSystemBlock(storedSystem) {
    const out = {};
    if (!storedSystem || typeof storedSystem !== 'object' || Array.isArray(storedSystem)) return out; // whole-block-absent / pre-XACA-1031 record / corrupted non-object record

    if (Number.isInteger(storedSystem.schema_version)) {
        out.schema_version = storedSystem.schema_version;
    }

    const hasStoredVersions = !!(storedSystem.versions && typeof storedSystem.versions === 'object');
    if (hasStoredVersions) {
        const storedAiteamforge = (typeof storedSystem.versions.aiteamforge === 'string' && storedSystem.versions.aiteamforge)
            ? storedSystem.versions.aiteamforge
            : null;

        const versions = {};
        if (storedAiteamforge) {
            versions.aiteamforge = storedAiteamforge;
            const latest = getLatestTapVersion(); // string or null; never throws, never blocks
            if (latest) {
                versions.latest = latest;
                const outdated = isVersionOutdated(storedAiteamforge, latest);
                if (outdated !== null) {
                    versions.outdated = outdated; // explicit true/false -- a collected fact, not an absence
                }
            }
        }
        out.versions = versions;
    }

    if (typeof storedSystem.os_version === 'string' && storedSystem.os_version) out.os_version = storedSystem.os_version;
    if (typeof storedSystem.os_build === 'string' && storedSystem.os_build) out.os_build = storedSystem.os_build;
    if (typeof storedSystem.os_name === 'string' && storedSystem.os_name) out.os_name = storedSystem.os_name;
    if (typeof storedSystem.model === 'string' && storedSystem.model) out.model = storedSystem.model;
    if (typeof storedSystem.arch === 'string' && storedSystem.arch) out.arch = storedSystem.arch;
    if (isValidPositiveInteger(storedSystem.cores)) out.cores = storedSystem.cores;
    if (isValidByteCount(storedSystem.total_ram)) out.total_ram = storedSystem.total_ram;
    if (isValidPositiveInteger(storedSystem.boot_time)) out.boot_time = storedSystem.boot_time;

    if (storedSystem.memory && typeof storedSystem.memory === 'object') {
        const memory = {};
        if (isValidByteCount(storedSystem.memory.used)) memory.used = storedSystem.memory.used;
        if (isValidByteCount(storedSystem.memory.total)) memory.total = storedSystem.memory.total;
        if (isValidPercent(storedSystem.memory.pressure_percent)) memory.pressure_percent = storedSystem.memory.pressure_percent;
        if (Object.keys(memory).length > 0) out.memory = memory;
    }

    if (isValidByteCount(storedSystem.swap_used_bytes)) out.swap_used_bytes = storedSystem.swap_used_bytes;

    if (storedSystem.disk && typeof storedSystem.disk === 'object') {
        const disk = {};
        if (isValidByteCount(storedSystem.disk.used)) disk.used = storedSystem.disk.used;
        if (isValidByteCount(storedSystem.disk.free)) disk.free = storedSystem.disk.free;
        if (isValidPercent(storedSystem.disk.percent)) disk.percent = storedSystem.disk.percent;
        if (Object.keys(disk).length > 0) out.disk = disk;
    }

    if (Array.isArray(storedSystem.load_average) && storedSystem.load_average.length === 3 && storedSystem.load_average.every((n) => isValidLoadAverageComponent(n))) {
        out.load_average = storedSystem.load_average.slice();
    }


    const power = sanitizePowerBlock(storedSystem.power);

    if (power) out.power = power; // absent stays absent -- NEVER synthesized as "ac"

    return out;
}

// XACA-1687: reporter-supplied fleet system name (kb-fleet-identity get).
// Untrusted free text from POST /api/status: strip C0/C1 control chars and
// invisible bidi/zero-width format chars,
// trim, cap at SYSTEM_NAME_MAX. Anything that is not a non-empty string after
// that becomes null (= "no system name"). Mirrored verbatim in
// tests/helpers/app-factory.js (drift-guarded by
// tests/xaca-1687-system-name.test.js).
const SYSTEM_NAME_MAX = 64;
function sanitizeSystemName(value) {
    if (typeof value !== 'string') return null;
    // C0/C1 controls, plus invisible format chars that enable label spoofing:
    // zero-width (U+200B-200D, U+2060, U+FEFF), bidi marks/overrides/isolates
    // (U+200E-200F, U+202A-202E, U+2066-2069, U+061C), invisible operators U+2061-2064.
    // Truncate by code point (Array.from) so a surrogate pair is never split.
    const stripped = value.replace(/[\u0000-\u001F\u007F-\u009F\u061C\u200B-\u200F\u202A-\u202E\u2060-\u2069\uFEFF]/g, '').trim();
    const cleaned = Array.from(stripped).slice(0, SYSTEM_NAME_MAX).join('').trim();
    return cleaned || null;
}

// ============================================================================
// API ROUTES
// ============================================================================

/**
 * POST /api/status
 * Receive status update from client machine
 */
app.post('/api/status', requireApiKey, (req, res) => {
    try {
        const { machine, sessions, backup_status, lcars_services, system } = req.body;

        if (!machine || !machine.hostname) {
            return res.status(400).json({ error: 'Missing required field: machine.hostname' });
        }

        // Use machine_id as the unique key (falls back to hostname for backwards compatibility)
        const machineKey = machine.machine_id || machine.hostname;
        const now = machine.timestamp || new Date().toISOString();

        // Get existing machine data (if any) to preserve history
        const existingMachine = machines.get(machineKey);

        // Preserve first_seen from existing data, or set it now
        const firstSeen = existingMachine?.first_seen || now;

        // Build uptime history (keep last 48 entries = 48 hours at 1/hour or 4 hours at 5-min)
        const uptimeHistory = existingMachine?.uptime_history || [];
        uptimeHistory.push({
            timestamp: now,
            status: 'online',
            session_count: (sessions || []).length
        });
        // Keep only the last 48 entries
        while (uptimeHistory.length > 48) {
            uptimeHistory.shift();
        }

        // Determine activity log event type
        const sessionCount = (sessions || []).length;
        let activityType = 'STATUS';
        let activityExtra = '';

        if (!existingMachine) {
            // First time seeing this machine
            activityType = 'CONNECT';
            activityExtra = 'first seen';
        } else if (existingMachine.status === 'offline' || existingMachine.status === 'warning') {
            // Machine was offline/warning, now back online
            activityType = 'RECONNECT';
            activityExtra = `${existingMachine.status} → online`;
        }

        // Preserve existing nickname (if any)
        const existingNickname = existingMachine?.nickname || null;

        // XACA-1687: system_name is reporter-owned. Key PRESENT -> take the
        // sanitized value ("" / junk clears it to null); key ABSENT (old
        // reporter, or no kb-fleet-identity helper on that machine) -> keep
        // whatever was stored. Never touches nickname.
        const systemName = Object.prototype.hasOwnProperty.call(machine, 'system_name')
            ? sanitizeSystemName(machine.system_name)
            : (existingMachine?.system_name || null);

        // Detect and log state changes (before updating machine data)
        const changes = detectChanges(existingMachine, { machine_id: machineKey, hostname: machine.hostname, ip: machine.ip }, sessions);
        for (const change of changes) {
            logHistoryEntry(machineKey, change.type, change.previous, change.new, change.details);
        }

        // Store/update machine data
        machines.set(machineKey, {
            machine_id: machineKey,
            hostname: machine.hostname,
            nickname: existingNickname,
            system_name: systemName,
            ip: machine.ip || 'unknown',
            os: machine.os || 'unknown',
            first_seen: firstSeen,
            last_seen: now,
            status: 'online',
            sessions: sessions || [],
            session_count: sessionCount,
            uptime_history: uptimeHistory,
            backup_status: backup_status || null,
            // XACA-0983 fix (b): old reporters never send this field, so it
            // arrives as `undefined` here -- normalize to [] so downstream
            // consumers (parseFleetData) only ever see an array, never have
            // to re-check, and a mixed fleet of old/new reporters degrades
            // uniformly instead of some machines carrying the key and others
            // not.
            lcars_services: Array.isArray(lcars_services) ? lcars_services : [],
            // XACA-1031-002: same mixed-fleet precedent as lcars_services
            // above, applied to the machine-level `system` block (EPIC-0061
            // Design Decision 8; frozen contract:
            // kanban/plans/XACA-1091/CONTRACT-system-block.md). An old
            // reporter never sends `system` at all -- normalizeSystemBlock()
            // turns that `undefined` into a stable `{}`, so this record
            // never carries `system` as undefined. A leaf that could not be
            // collected (e.g. `versions.aiteamforge`) is OMITTED, not null.
            system: normalizeSystemBlock(system)
        });

        // XACA-1407: a heartbeat flips the machine straight to online WITHOUT passing through
        // updateMachineStatuses(), so the offline -> online edge (machine-recovered) is observed here.
        // lastSeen is the machine's PREVIOUS last_seen (existingMachine is the pre-update record;
        // `now` above is this heartbeat's own timestamp), so machine-recovered reports the real downtime.
        machineNotices.observe(machineKey, 'online', {
            label: existingNickname || systemName || machine.hostname,
            lastSeen: existingMachine ? existingMachine.last_seen : undefined
        });

        // XACA-1392-002: UPS auto-discovery. Uses the SANITIZED power block that was just
        // stored (never the raw body). Absent power / ups:null is a no-op inside
        // upsertFromReport, so an unreadable cycle cannot create, detach or re-state anything.
        try {
            const storedPower = machines.get(machineKey).system.power;
            if (storedPower) accessoryRegistry.upsertFromReport(machineKey, storedPower);
        } catch (accErr) {
            console.error('Accessory upsert failed (status update still accepted):', accErr.message);
        }

        // Log to activity log
        logActivity(activityType, machine.hostname, machine.ip, sessionCount, activityExtra);

        console.log(`✓ Status update from ${machine.hostname} (${machineKey.substring(0, 8)}...): ${sessions.length} sessions`);

        // XACA-1394-001: the machine's own accessories, from server-DERIVED state (D1). Fail
        // closed: if building it throws, the key is OMITTED (never [] and never a 500) so the
        // client leaves its state file untouched, it goes stale, and the power-guard takes no action.
        let statusAccessories;
        try {
            updateMachineStatuses();
            statusAccessories = accessoryRegistry.statusAccessoriesFor(deriveAccessoryStateOrThrow().accessories, machineKey);
        } catch (accErr) {
            console.error('Accessory status build failed (heartbeat still accepted):', accErr.message);
        }

        res.status(200).json({
            success: true,
            message: 'Status received',
            sessions_count: sessions.length,
            ...(statusAccessories ? { accessories: statusAccessories } : {})
        });
    } catch (error) {
        console.error('Error processing status update:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/fleet
 * Return current fleet status
 */
app.get('/api/fleet', (req, res) => {
    try {
        const fleetData = parseFleetData();
        res.json(fleetData);
    } catch (error) {
        console.error('Error getting fleet data:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * PUT /api/machine/:machineId/nickname
 * Set or clear a machine's nickname
 */
app.put('/api/machine/:machineId/nickname', requireAdminKey, (req, res) => {
    try {
        const { machineId } = req.params;
        const { nickname } = req.body;

        // Find the machine
        const machine = machines.get(machineId);
        if (!machine) {
            return res.status(404).json({ error: 'Machine not found' });
        }

        // Update nickname (null or empty string clears it)
        machine.nickname = nickname && nickname.trim() ? nickname.trim() : null;

        console.log(`✓ Nickname ${machine.nickname ? 'set to "' + machine.nickname + '"' : 'cleared'} for ${machine.hostname}`);

        res.json({
            success: true,
            machine_id: machineId,
            nickname: machine.nickname
        });
    } catch (error) {
        console.error('Error setting nickname:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

// XACA-1392-003: accessory routes (GET open like /api/fleet; mutations admin tier).
registerAccessoriesRoutes(app, {
    registry: accessoryRegistry,
    refresh: () => { updateMachineStatuses(); return deriveAccessoryState(); },
    machineExists: (machineId) => machines.has(machineId)
});

/**
 * GET /api/machine/:machineId/history
 * Get state change history for a machine
 */
app.get('/api/machine/:machineId/history', (req, res) => {
    try {
        const { machineId } = req.params;
        const limit = parseInt(req.query.limit) || 50;
        const offset = parseInt(req.query.offset) || 0;

        // Load history for this machine
        const history = loadMachineHistory(machineId);

        // Apply pagination
        const paginatedHistory = history.slice(offset, offset + limit);

        res.json({
            machine_id: machineId,
            total: history.length,
            offset: offset,
            limit: limit,
            entries: paginatedHistory
        });
    } catch (error) {
        console.error('Error fetching history:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/health
 * Health check endpoint
 */
app.get('/api/health', (req, res) => {
    res.json({
        status: 'operational',
        uptime: process.uptime(),
        timestamp: new Date().toISOString(),
        machines_tracked: machines.size,
        registered_teams: registeredTeams.size
    });
});

// XACA-1089-002: matches a UUID string (any version/variant) -- the loose
// bound the identity contract sets for `machineId` (>= 36 chars is really
// "canonical 8-4-4-4-12 hex"). No stricter than that on purpose: `machineId`
// is optional, dashboard-only material (contract §3/Q2), never load-bearing
// for routing, so this just needs to keep non-UUID junk out of storage.
const MACHINE_ID_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * POST /api/team-register
 * Register or update a team's metadata (push-based registration)
 * Teams POST their config when they start up or when board data changes
 * Body: { team, teamName, subtitle, ship, series, organization, orgColor, kanbanDir, fleetMonitorUrl, terminals, machineSlug, machineId }
 *
 * XACA-1089-002: machineSlug/machineId thread a machine identity through
 * registration -- see kanban knowledge doc XACA-1089-001-identity-contract.md
 * (the signed-off design) for the full rationale. Summary of the decisions
 * this handler implements:
 *
 *   Q1/Q2 (identity + fields): `machineSlug` is the VAULT machine slug
 *     (`defaultMachineSlug()` in client/vault-keygen.js), the only namespace
 *     kb-msg/the relay actually consume. `machineId` is an optional GUID for
 *     dashboard use only. Neither is derived from the other, and neither is
 *     derived server-side -- the server's only other candidate material
 *     (machine.hostname on the UNRELATED global `machines` Map below) is
 *     measurably wrong 2 of 3 times on the live fleet (contract §3).
 *
 *   IMPORTANT: this handler's `machineSlug`/`machineId` and the resulting
 *   per-team `machines` map are a COMPLETELY DIFFERENT thing from the
 *   server's global `machines` Map declared near the top of this file
 *   (keyed by `machine.machine_id || machine.hostname`, see POST /api/status
 *   above). Do not conflate the two -- that conflation is exactly the error
 *   the parent ticket inherited from kb-msg-provision's comments (contract
 *   §9.1).
 *
 *   Q3 (trust): the slug is a client assertion, never authenticated (the
 *   fleet API key is shared -- any holder can claim any slug for any team).
 *   The one mitigation this endpoint applies is a vault-registry membership
 *   check (vaultStore.findMachine) -- NOT authentication, just collapsing
 *   the value space to "a machine that has actually run vault-keygen", and
 *   failing loudly (400) instead of silently misrouting mail later.
 *
 *   Q4 (shape): a team carries a SET of machines, `{ [slug]: {machineId,
 *   lastSeen} }`, never a scalar. `registeredTeams` stays keyed by team
 *   alone (unchanged -- a keying change is XACA-1034's call, not this
 *   endpoint's). A scalar would reproduce the exact last-writer-wins flap
 *   this field exists to fix: `_kb_register_team` fires on every terminal
 *   startup, and two machines running the same team would silently steal
 *   each other's mail routing at whatever rate terminals start.
 *
 *   Q5 (back-compat): `machines` is ALWAYS present in storage and in this
 *   response, `{}` when nothing has asserted -- never absent, never null,
 *   never a sentinel string. A record persisted before this change (no
 *   `machines` key at all) normalizes to `{}` on read here, same house
 *   precedent as the XACA-0983 `lcars_services` normalization on POST
 *   /api/status above.
 *
 *   Q7 (verifiability): the POST response always echoes `machines` so a
 *   caller can tell "server not yet deployed" (no `machines` key at all --
 *   fleet-monitor has no auto-deploy) from "server deployed and rejected my
 *   slug" (`machines: {}` after sending one) from "accepted and stored".
 */
app.post('/api/team-register', requireApiKey, (req, res) => {
    try {
        const { team, teamName, subtitle, ship, series, organization, orgColor, kanbanDir, fleetMonitorUrl, terminals, machineSlug, machineId, theme } = req.body;

        // Validate required fields
        if (!team || !organization || !kanbanDir || !terminals) {
            return res.status(400).json({
                error: 'Missing required fields',
                required: ['team', 'organization', 'kanbanDir', 'terminals'],
                received: { team, organization, kanbanDir, terminals: !!terminals }
            });
        }

        // Validate terminals is an object
        if (typeof terminals !== 'object' || Array.isArray(terminals)) {
            return res.status(400).json({
                error: 'Invalid terminals field',
                message: 'terminals must be an object mapping terminal names to metadata'
            });
        }

        // XACA-1089-002: machineSlug/machineId are ADDITIVE and OPTIONAL, so
        // a client that sends neither (every client before this change)
        // registers exactly as before -- these blocks only run when the
        // field is present.
        if (machineSlug !== undefined && machineSlug !== null) {
            // Mandatory per contract §4: validate BEFORE storage, matching
            // vault-store.js's own SLUG_RE + length limit. This endpoint's
            // output feeds innerHTML in five dashboards (XACA-0416/
            // XACA-0989) -- a SLUG_RE-constrained value is non-injectable by
            // construction, so this closes the door before it opens rather
            // than relying on a downstream escape.
            if (
                typeof machineSlug !== 'string' ||
                !vaultStore.SLUG_RE.test(machineSlug) ||
                machineSlug.length > vaultStore.MAX_SLUG_LEN
            ) {
                return res.status(400).json({
                    error: 'Invalid machineSlug',
                    code: 'INVALID_MACHINE_SLUG',
                    message: `machineSlug must match ${vaultStore.SLUG_RE} and be <= ${vaultStore.MAX_SLUG_LEN} characters`
                });
            }

            // Contract §4's one mitigation: reject a slug that never ran
            // vault-keygen / registered a public key. Explicitly NOT
            // authentication -- it doesn't prove the claimant IS that
            // machine, only that the claimed identity exists at all. Turns
            // silent, weeks-later mail misrouting into a loud 400 now.
            if (!vaultStore.findMachine(machineSlug)) {
                return res.status(400).json({
                    error: 'Unknown machineSlug',
                    code: 'MACHINE_NOT_IN_VAULT_REGISTRY',
                    message: `machineSlug '${machineSlug}' has no matching entry in the vault machine registry (run vault-keygen first)`
                });
            }
        }

        if (machineId !== undefined && machineId !== null) {
            if (typeof machineId !== 'string' || !MACHINE_ID_UUID_RE.test(machineId)) {
                return res.status(400).json({
                    error: 'Invalid machineId',
                    code: 'INVALID_MACHINE_ID',
                    message: 'machineId must be a UUID string'
                });
            }
        }

        const now = new Date().toISOString();
        const existingTeam = registeredTeams.get(team);

        // XACA-1089-002 (Q5): normalize to {} for a pre-change record that
        // has no `machines` key at all, same reasoning as the XACA-0983
        // lcars_services precedent -- a mixed fleet of old/new server
        // records must degrade uniformly.
        const existingTeamMachines = (existingTeam && existingTeam.machines) || {};

        // XACA-1089-002 (Q4): a SET, never a scalar -- copy forward every
        // machine that has previously asserted this team, then upsert only
        // the slug (if any) asserted by THIS request. Named `teamMachines`
        // (not `machines`) to avoid any confusion with the unrelated global
        // `machines` Map declared near the top of this file.
        const teamMachines = Object.assign({}, existingTeamMachines);
        if (machineSlug) {
            teamMachines[machineSlug] = {
                machineId: machineId || null,
                // "last asserted THIS pairing" -- deliberately distinct from
                // the team-level `lastSeen` below, which already had to be
                // relabelled "Last Registered" because it measured
                // registration rather than activity (CHANGELOG:674). Do not
                // conflate the two meanings.
                lastSeen: now
            };
        }

        // Build team registration data
        const teamData = {
            team,
            teamName: teamName || team.toUpperCase(),
            subtitle: subtitle || '',
            ship: ship || '',
            series: series || '',
            organization,
            orgColor: orgColor || 'lavender',
            kanbanDir,
            fleetMonitorUrl: fleetMonitorUrl || 'http://localhost:3000',
            terminals,
            registeredAt: existingTeam?.registeredAt || now,
            lastSeen: now,
            machines: teamMachines,
            // XACA-2016 P4c: optional board theme.series ('SNW' or {series}); null when absent/invalid.
            themeSeries: normalizeThemeSeries(theme)
        };

        // Store team data (idempotent - updates if already exists)
        registeredTeams.set(team, teamData);
        saveRegisteredTeams();

        const terminalCount = Object.keys(terminals).length;
        const action = existingTeam ? 'updated' : 'registered';

        console.log(`[REGISTER] Team '${team}' ${action} (org: ${organization}, terminals: ${terminalCount})`);

        res.status(existingTeam ? 200 : 201).json({
            success: true,
            message: `Team '${team}' ${action}`,
            team: teamData.team,
            organization: teamData.organization,
            terminal_count: terminalCount,
            // XACA-1089-002 (Q7): ALWAYS echo `machines`, {} included -- this
            // is the "merged is not shipped" detector across fleet-monitor's
            // manual-deploy gap (contract §8). No key at all in the response
            // means an old, un-deployed server build; `machines: {}` after
            // sending a slug means a new server that rejected the value.
            machines: teamData.machines
        });
    } catch (error) {
        console.error('Error processing team registration:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * DELETE /api/registered-teams/:team/machines/:slug      (E1: one team)
 * DELETE /api/registered-teams/machines/:slug            (E2: every team, decommission)
 *
 * XACA-1766-002 (contract kanban/plans/XACA-1766/retire-contract.md C1-C5). ADMIN tier: team-register
 * is fleet-tier and only ever ADDS slugs, so a stale slug (a renamed or returned machine) had no
 * removal path short of hand-editing the data file on the volume. Plain delete, no tombstone:
 * a retired slug returns if its machine runs team-register again, so unload the machine's
 * reporters first. Decisions (validation, audit-before-mutate, checked persistence with
 * rollback) live in lib/registered-teams-retire.js; this file only wires them to the state.
 * The two paths differ in segment count so they cannot shadow each other.
 */
app.delete('/api/registered-teams/:team/machines/:slug', requireAdminKey, (req, res) => {
    try {
        const result = retireMachineSlug({
            scope: 'team',
            team: req.params.team,
            slug: req.params.slug,
            registeredTeams,
            saveRegisteredTeams,
            appendRetireAudit
        });
        res.status(result.status).json(result.body);
    } catch (error) {
        console.error('Error retiring machine slug:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

app.delete('/api/registered-teams/machines/:slug', requireAdminKey, (req, res) => {
    try {
        const result = retireMachineSlug({
            scope: 'machine',
            slug: req.params.slug,
            registeredTeams,
            saveRegisteredTeams,
            appendRetireAudit
        });
        res.status(result.status).json(result.body);
    } catch (error) {
        console.error('Error retiring machine slug:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * POST /api/kanban-push
 * Receive full kanban board data from a client team
 * Body: { team, ...boardData } — team field identifies the source team
 */
app.post('/api/kanban-push', requireApiKey, (req, res) => {
    try {
        const body = req.body;

        if (!body || !body.team) {
            return res.status(400).json({
                error: 'Missing required field: team',
                required: ['team']
            });
        }

        const teamId = body.team;
        const now = new Date().toISOString();

        // Store board data with metadata
        // Persistence handled by periodic save interval (every 30s)
        pushedBoards.set(teamId, {
            board: body,
            pushedAt: now,
            teamId
        });

        console.log(`[KANBAN-PUSH] Board data received from team '${teamId}'`);

        res.status(200).json({
            success: true,
            team: teamId,
            pushedAt: now
        });
    } catch (error) {
        console.error('Error processing kanban push:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * POST /api/knowledge-push
 * Receive knowledge base stats from a client team
 * Body: { team: "academy", knowledge: { totalEntries, agents, categories, tags, ... } }
 */
app.post('/api/knowledge-push', requireApiKey, (req, res) => {
    try {
        const body = req.body;

        if (!body || !body.team) {
            return res.status(400).json({
                error: 'Missing required field: team',
                required: ['team']
            });
        }

        const teamId = body.team;
        const now = new Date().toISOString();

        // Store knowledge data with metadata
        // Persistence handled by periodic save interval (every 30s)
        pushedKnowledge.set(teamId, {
            knowledge: body.knowledge || {},
            pushedAt: now,
            teamId
        });

        console.log(`[KNOWLEDGE-PUSH] Knowledge stats received from team '${teamId}'`);

        res.status(200).json({
            success: true,
            team: teamId,
            pushedAt: now
        });
    } catch (error) {
        console.error('Error processing knowledge push:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/knowledge-stats
 * Returns aggregated knowledge base statistics for all teams
 */
app.get('/api/knowledge-stats', (req, res) => {
    try {
        const teams = {};
        let totalEntries = 0;
        let totalContributingAgents = 0;
        let teamsWithEntries = 0;
        const allCategories = {};
        const allTags = {};
        const allRecentEntries = [];

        for (const [teamId, data] of pushedKnowledge) {
            const k = data.knowledge || {};
            teams[teamId] = {
                teamId,
                ...k,
                pushedAt: data.pushedAt
            };

            totalEntries += k.totalEntries || 0;
            totalContributingAgents += k.contributingAgents || 0;
            if ((k.totalEntries || 0) > 0) teamsWithEntries++;

            // Merge categories
            if (k.categories) {
                for (const [cat, count] of Object.entries(k.categories)) {
                    allCategories[cat] = (allCategories[cat] || 0) + count;
                }
            }

            // Merge tags
            if (k.tags) {
                for (const [tag, count] of Object.entries(k.tags)) {
                    allTags[tag] = (allTags[tag] || 0) + count;
                }
            }

            // Collect recent entries (with team attribution)
            if (k.recentEntries && Array.isArray(k.recentEntries)) {
                k.recentEntries.forEach(entry => {
                    allRecentEntries.push({ ...entry, teamId });
                });
            }
        }

        // Sort recent entries by date descending, take top 10
        allRecentEntries.sort((a, b) => (b.date || '').localeCompare(a.date || ''));
        const topRecentEntries = allRecentEntries.slice(0, 10);

        // Sort tags by count descending
        const topTags = Object.entries(allTags)
            .sort((a, b) => b[1] - a[1])
            .slice(0, 20)
            .map(([tag, count]) => ({ tag, count }));

        const uniqueCategories = Object.keys(allCategories).length;
        const uniqueTags = Object.keys(allTags).length;

        res.json({
            teams,
            overall: {
                totalEntries,
                teamsWithEntries,
                totalContributingAgents,
                categories: allCategories,
                uniqueCategories,
                topTags,
                uniqueTags,
                recentEntries: topRecentEntries
            },
            timestamp: new Date().toISOString()
        });
    } catch (error) {
        console.error('Error calculating knowledge stats:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * XACA-1089-003: enrich one per-team machine-slug entry (as stored by
 * POST /api/team-register, contract §5/Q4 -- `{ machineId, lastSeen }`)
 * with live status from the server's GLOBAL `machines` Map declared near
 * the top of this file (keyed by `machine.machine_id || machine.hostname`,
 * see POST /api/status above, `cleanupLegacyMachines()` at :985-1003).
 *
 * This is JOIN A from contract §9.2 -- a DASHBOARD ENRICHMENT ONLY ("is
 * this machine online, what does the fleet monitor currently know about
 * it"). It is a completely different thing from JOIN B (slug -> vault/relay
 * registry), which is what actually unblocks cross-machine kb-msg receive
 * and is already served correctly today by GET /api/vault/machines. Do not
 * let a reviewer mistake this for that -- it does nothing for kb-msg.
 *
 * SECURITY (XACA-0416/XACA-0989): this endpoint's JSON is rendered via
 * innerHTML in five dashboard apps. The per-team `machines` slug KEYS are
 * SLUG_RE-constrained and therefore non-injectable by construction, but
 * entries in the global `machines` Map are NOT -- `hostname` is an
 * arbitrary client-supplied FQDN (POST /api/status performs no format
 * check) and `nickname` is user-set free text (PUT
 * /api/machine/:machineId/nickname). Neither is surfaced by this function,
 * deliberately -- surfacing either here would add a twelfth injection site
 * to that inventory. Only type-constrained values are exposed: a boolean,
 * a small server-controlled status enum, an ISO timestamp the server
 * itself generated, and a number. A future change that wants hostname or
 * nickname in this response MUST escape them at this boundary first, not
 * just copy them in.
 *
 * Degrades gracefully -- never throws, never drops the slug entry itself,
 * just omits the `machineInfo` key -- for both asymmetric cases MEASURED
 * LIVE in contract §3.2 (the fleet's global `machines` Map has 4 entries,
 * the vault registry has 3; `jasons-mac-mini` has a GUID and no vault/slug
 * identity at all):
 *   - `entry.machineId` is null (client never sent one on this pairing)
 *   - `entry.machineId` is a GUID absent from the global `machines` Map
 *     (never reported via POST /api/status, or removed by
 *     cleanupLegacyMachines() on startup)
 *
 * @param {{machineId: string|null, lastSeen: string}} entry
 * @returns {object} entry, or entry + a non-enumerable-safe `machineInfo` key
 */
function enrichTeamMachineEntry(entry) {
    if (!entry || !entry.machineId) return entry;
    const globalMachine = machines.get(entry.machineId);
    if (!globalMachine) return entry;
    return Object.assign({}, entry, {
        machineInfo: {
            online: globalMachine.status === 'online',
            status: globalMachine.status,
            lastHeartbeat: globalMachine.last_seen,
            sessionCount: globalMachine.session_count
        }
    });
}

/**
 * GET /api/registered-teams
 * Return all currently registered teams
 *
 * XACA-1089-003: surfaces the per-team `machines` map added by
 * POST /api/team-register (contract §5/Q4) -- always present, `{}` when
 * nothing has asserted this team, same Q5 posture as the write side.
 * A team record persisted before XACA-1089-002 (no `machines` key at all)
 * normalizes to `{}` here rather than `undefined`, same house precedent as
 * the XACA-0983 `lcars_services` normalization on POST /api/status above.
 * Also derives `machineCount` for cheap dashboard use (contract §6), and
 * enriches each slug entry via Join A -- see enrichTeamMachineEntry() above.
 */
app.get('/api/registered-teams', (req, res) => {
    try {
        const teams = Array.from(registeredTeams.values()).map(team => {
            const teamMachines = team.machines || {};
            const enrichedMachines = {};
            for (const [slug, entry] of Object.entries(teamMachines)) {
                enrichedMachines[slug] = enrichTeamMachineEntry(entry);
            }

            return {
                team: team.team,
                teamName: team.teamName,
                subtitle: team.subtitle,
                ship: team.ship,
                series: team.series,
                organization: team.organization,
                orgColor: team.orgColor,
                kanbanDir: team.kanbanDir,
                fleetMonitorUrl: team.fleetMonitorUrl,
                terminalCount: Object.keys(team.terminals).length,
                terminals: team.terminals,
                registeredAt: team.registeredAt,
                lastSeen: team.lastSeen,
                machines: enrichedMachines,
                machineCount: Object.keys(enrichedMachines).length,
                // XACA-2016 P4c: {series, title} or null; additive, old clients ignore it.
                theme: themePackIndex.teamTheme(team.team, team.themeSeries)
            };
        }).sort((a, b) => a.team.localeCompare(b.team));

        res.json({
            teams,
            total: teams.length,
            timestamp: new Date().toISOString()
        });
    } catch (error) {
        console.error('Error listing registered teams:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/backup-status
 * Kanban backup system status - aggregates from reporting machines
 */
app.get('/api/backup-status', (req, res) => {
    // Default status
    let status = {
        status: 'not_configured',
        lastRun: null,
        lastRunStatus: 'unknown',
        totalBackups: 0,
        storageUsed: '0 B',
        boards: {},
        sources: []
    };

    try {
        // Aggregate backup status from all reporting machines
        const machineBackups = [];
        for (const [machineKey, machineData] of machines) {
            if (machineData.backup_status && machineData.backup_status.boards) {
                machineBackups.push({
                    machine_id: machineKey,
                    hostname: machineData.hostname,
                    backup_status: machineData.backup_status,
                    last_seen: machineData.last_seen
                });
            }
        }

        if (machineBackups.length > 0) {
            // Use the most recent backup status (by lastRun timestamp)
            // and merge boards from all machines
            let mostRecentRun = null;
            let mostRecentStatus = null;
            const mergedBoards = {};

            for (const mb of machineBackups) {
                const bs = mb.backup_status;

                // Track source machines
                status.sources.push({
                    hostname: mb.hostname,
                    lastRun: bs.lastRun,
                    boardCount: Object.keys(bs.boards || {}).length
                });

                // Merge boards - use most recent data for each board
                if (bs.boards) {
                    for (const [boardName, boardData] of Object.entries(bs.boards)) {
                        const existing = mergedBoards[boardName];
                        if (!existing || (boardData.lastCheck && (!existing.lastCheck || new Date(boardData.lastCheck) > new Date(existing.lastCheck)))) {
                            mergedBoards[boardName] = boardData;
                        }
                    }
                }

                // Track most recent run
                if (bs.lastRun && (!mostRecentRun || new Date(bs.lastRun) > new Date(mostRecentRun))) {
                    mostRecentRun = bs.lastRun;
                    mostRecentStatus = bs.lastRunStatus;
                }

                // Accumulate totals
                status.totalBackups += bs.totalBackups || 0;
            }

            status.boards = mergedBoards;
            status.lastRun = mostRecentRun;
            status.lastRunStatus = mostRecentStatus || 'unknown';
            status.status = 'configured';

            // Calculate time since last run
            if (mostRecentRun) {
                const lastRun = new Date(mostRecentRun);
                const now = new Date();
                const minutesAgo = Math.floor((now - lastRun) / (1000 * 60));

                if (minutesAgo < 60) {
                    status.lastRunAgo = `${minutesAgo}m ago`;
                } else if (minutesAgo < 1440) {
                    status.lastRunAgo = `${Math.floor(minutesAgo / 60)}h ago`;
                } else {
                    status.lastRunAgo = `${Math.floor(minutesAgo / 1440)}d ago`;
                }

                // Check if backup is stale (no run in 30+ minutes)
                if (minutesAgo > 30) {
                    status.status = 'stale';
                }
            }
        } else {
            // Fallback: try to read from local file (for backwards compatibility)
            const backupStatusFile = path.join(process.env.HOME || '/Users/darrenehlers', 'aiteamforge-backups', 'kanban', 'backup-status.json');
            if (fs.existsSync(backupStatusFile)) {
                const stored = JSON.parse(fs.readFileSync(backupStatusFile, 'utf8'));
                status = { ...status, ...stored, status: 'configured', sources: [{ hostname: 'local', lastRun: stored.lastRun }] };

                // Calculate time since last run
                if (stored.lastRun) {
                    const lastRun = new Date(stored.lastRun);
                    const now = new Date();
                    const minutesAgo = Math.floor((now - lastRun) / (1000 * 60));

                    if (minutesAgo < 60) {
                        status.lastRunAgo = `${minutesAgo}m ago`;
                    } else if (minutesAgo < 1440) {
                        status.lastRunAgo = `${Math.floor(minutesAgo / 60)}h ago`;
                    } else {
                        status.lastRunAgo = `${Math.floor(minutesAgo / 1440)}d ago`;
                    }

                    if (minutesAgo > 30) {
                        status.status = 'stale';
                    }
                }
            }
        }
    } catch (error) {
        status.status = 'error';
        status.error = error.message;
    }

    res.json(status);
});

// ============================================================================
// CREDENTIAL API (Secure Storage Integration)
// ============================================================================

// Path to credential CLI
const CREDENTIAL_CLI = path.join(process.env.HOME || '/Users/darrenehlers', 'dev-team', 'kanban-hooks', 'kanban_credentials', 'credential_cli.py');

/**
 * Execute credential CLI command
 * @param {string} command - Command to execute
 * @param {string|null} integrationId - Integration ID (if required)
 * @param {object|null} inputData - Data to pass via stdin (for set command)
 * @returns {Promise<object>} - Parsed JSON response
 */
function execCredentialCli(command, integrationId = null, inputData = null) {
    return new Promise((resolve, reject) => {
        const args = [CREDENTIAL_CLI, command];
        if (integrationId) {
            args.push(integrationId);
        }

        const proc = spawn('python3', args, {
            stdio: ['pipe', 'pipe', 'pipe']
        });

        let stdout = '';
        let stderr = '';

        proc.stdout.on('data', (data) => {
            stdout += data.toString();
        });

        proc.stderr.on('data', (data) => {
            stderr += data.toString();
        });

        proc.on('close', (code) => {
            try {
                const result = JSON.parse(stdout);
                resolve(result);
            } catch (e) {
                reject(new Error(stderr || stdout || `Process exited with code ${code}`));
            }
        });

        proc.on('error', (err) => {
            reject(err);
        });

        // Send input data if provided
        if (inputData) {
            proc.stdin.write(JSON.stringify(inputData));
        }
        proc.stdin.end();
    });
}

/**
 * POST /api/credentials/:integration
 * Store credential for an integration
 * Body: { type: "jira", endpoint: "...", user: "...", token: "..." }
 * NEVER returns credential values
 */
app.post('/api/credentials/:integration', requireAdminKey, async (req, res) => {
    try {
        const { integration } = req.params;
        const credData = req.body;

        if (!credData.type) {
            return res.status(400).json({ error: 'Missing required field: type' });
        }

        // Validate integration ID format (alphanumeric, 2-20 chars)
        if (!/^[A-Za-z0-9_-]{2,20}$/.test(integration)) {
            return res.status(400).json({ error: 'Invalid integration ID format' });
        }

        const result = await execCredentialCli('set', integration, credData);

        if (result.success) {
            console.log(`✓ Credential stored for integration: ${integration}`);
            res.status(201).json({
                success: true,
                message: `Credential stored for ${integration}`
            });
        } else {
            res.status(500).json({ error: result.error || 'Failed to store credential' });
        }
    } catch (error) {
        console.error('Error storing credential:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * DELETE /api/credentials/:integration
 * Delete credential for an integration
 */
app.delete('/api/credentials/:integration', requireAdminKey, async (req, res) => {
    try {
        const { integration } = req.params;

        const result = await execCredentialCli('delete', integration);

        if (result.success) {
            console.log(`✓ Credential deleted for integration: ${integration}`);
            res.json({
                success: true,
                message: `Credential deleted for ${integration}`
            });
        } else {
            if (result.error && result.error.includes('not found')) {
                res.status(404).json({ error: result.error });
            } else {
                res.status(500).json({ error: result.error || 'Failed to delete credential' });
            }
        }
    } catch (error) {
        console.error('Error deleting credential:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/credentials/:integration/verify
 * Verify credential exists (NEVER returns actual values)
 */
app.get('/api/credentials/:integration/verify', async (req, res) => {
    try {
        const { integration } = req.params;

        const result = await execCredentialCli('verify', integration);

        if (result.success) {
            res.json({
                integration_id: integration,
                exists: result.data.exists
            });
        } else {
            res.status(500).json({ error: result.error || 'Failed to verify credential' });
        }
    } catch (error) {
        console.error('Error verifying credential:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/credentials/:integration/info
 * Get non-sensitive info about credential (type, dates, field presence)
 */
app.get('/api/credentials/:integration/info', async (req, res) => {
    try {
        const { integration } = req.params;

        const result = await execCredentialCli('info', integration);

        if (result.success) {
            res.json({
                integration_id: integration,
                ...result.data
            });
        } else {
            if (result.error && result.error.includes('not found')) {
                res.status(404).json({ error: result.error });
            } else {
                res.status(500).json({ error: result.error || 'Failed to get credential info' });
            }
        }
    } catch (error) {
        console.error('Error getting credential info:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/credentials
 * List all integration IDs (no values)
 */
app.get('/api/credentials', async (req, res) => {
    try {
        const result = await execCredentialCli('list');

        if (result.success) {
            res.json({
                integrations: result.data.integrations
            });
        } else {
            res.status(500).json({ error: result.error || 'Failed to list credentials' });
        }
    } catch (error) {
        console.error('Error listing credentials:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

// ============================================================================
// DASHBOARD CONFIGURATION API (CRUD)
// ============================================================================

const DASHBOARDS_FILE = path.join(__dirname, 'data', 'dashboards.json');
// XACA-1337-016: client-specific divisions live in a per-machine overlay
// (~/.aiteamforge/dashboards.local.json, override $FLEET_DASHBOARDS_LOCAL_FILE),
// never in the shipped data/dashboards.json. See lib/dashboard-overlay.js.
const dashboardOverlay = require('./lib/dashboard-overlay');

function readShippedDashboardConfig() {
    try {
        if (fs.existsSync(DASHBOARDS_FILE)) {
            return JSON.parse(fs.readFileSync(DASHBOARDS_FILE, 'utf8'));
        }
    } catch (error) {
        console.error('Error loading dashboard config:', error.message);
    }
    return { dashboards: [], divisions: [], meta: { version: '1.0.0' } };
}

/**
 * Load dashboard configuration: shipped file merged with the per-machine overlay.
 * A malformed overlay THROWS (DashboardOverlayError) -- callers return 500 --
 * rather than silently rendering dashboards without the divisions it declares.
 * The returned object carries a non-enumerable __overlaySource so that
 * saveDashboardConfig() can split overlay content back out on write.
 */
function loadDashboardConfig() {
    const shippedRaw = readShippedDashboardConfig();
    let overlay;
    try {
        overlay = dashboardOverlay.readOverlay();
    } catch (error) {
        console.error(`[dashboards] ${error.message}`);
        throw error;
    }
    const merged = dashboardOverlay.mergeDashboardConfig(JSON.parse(JSON.stringify(shippedRaw)), overlay);
    Object.defineProperty(merged, '__overlaySource', {
        value: { shippedRaw, overlay },
        enumerable: false,
    });
    return merged;
}

/**
 * loadDashboardConfig() for routes that have NO surrounding try/catch (the
 * webmanifest + dashboard page routes). A malformed overlay must not fall to
 * Express's default error handler: outside production that handler returns the
 * stack trace and the overlay path. Log the detail server-side (loadDashboardConfig
 * already did) and send a generic body. Returns the config, or null after
 * responding -- callers `return` on null. (XACA-1337-023)
 */
function loadDashboardConfigOrRespond(res) {
    try {
        return loadDashboardConfig();
    } catch (error) {
        if (!(error instanceof dashboardOverlay.DashboardOverlayError)) {
            console.error('[dashboards] unexpected error loading dashboard config:', error);
        }
        res.status(500).type('text/plain').send('Dashboard configuration unavailable');
        return null;
    }
}

/**
 * Save dashboard configuration. Overlay-owned content goes back to the overlay
 * file; ONLY shipped content is written to data/dashboards.json (XACA-1337-016:
 * folding the overlay into the shipped file would re-leak client slugs).
 */
function saveDashboardConfig(config) {
    try {
        const dataDir = path.dirname(DASHBOARDS_FILE);
        if (!fs.existsSync(dataDir)) {
            fs.mkdirSync(dataDir, { recursive: true });
        }
        config.meta = config.meta || {};
        config.meta.last_modified = new Date().toISOString();
        const source = config.__overlaySource
            || { shippedRaw: readShippedDashboardConfig(), overlay: dashboardOverlay.readOverlay() };
        const { shipped, overlay } = dashboardOverlay.splitForSave(config, source.shippedRaw, source.overlay);
        fs.writeFileSync(DASHBOARDS_FILE, JSON.stringify(shipped, null, 2));
        if (overlay && JSON.stringify(overlay) !== JSON.stringify(source.overlay)) {
            fs.writeFileSync(dashboardOverlay.overlayPath(), JSON.stringify(overlay, null, 2) + '\n');
        }
        return true;
    } catch (error) {
        console.error('Error saving dashboard config:', error.message);
        return false;
    }
}

/**
 * Generate a URL-safe ID from a name
 */
function generateDashboardId(name) {
    return name.toLowerCase()
        .replace(/[^a-z0-9]+/g, '-')
        .replace(/^-|-$/g, '')
        .substring(0, 30);
}

/**
 * GET /api/dashboards
 * List all dashboard configurations
 */
app.get('/api/dashboards', (req, res) => {
    try {
        const config = loadDashboardConfig();
        const dashboards = config.dashboards.sort((a, b) => (a.sort_order || 999) - (b.sort_order || 999));
        res.json({
            dashboards,
            total: dashboards.length
        });
    } catch (error) {
        console.error('Error listing dashboards:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * PUT /api/dashboards/reorder
 * Reorder dashboards by providing an array of IDs in the desired order
 * NOTE: This route MUST be defined before /api/dashboards/:id to avoid matching "reorder" as an ID
 */
app.put('/api/dashboards/reorder', requireAdminKey, (req, res) => {
    try {
        const { order } = req.body;

        if (!order || !Array.isArray(order)) {
            return res.status(400).json({ error: 'Order must be an array of dashboard IDs' });
        }

        const config = loadDashboardConfig();

        // Validate all IDs exist
        const existingIds = new Set(config.dashboards.map(d => d.id));
        for (const id of order) {
            if (!existingIds.has(id)) {
                return res.status(400).json({ error: `Dashboard "${id}" not found` });
            }
        }

        // Update sort_order for each dashboard
        order.forEach((id, index) => {
            const dashboard = config.dashboards.find(d => d.id === id);
            if (dashboard) {
                dashboard.sort_order = index + 1;
                dashboard.updated_at = new Date().toISOString();
            }
        });

        // Sort dashboards array by new sort_order
        config.dashboards.sort((a, b) => (a.sort_order || 999) - (b.sort_order || 999));

        if (saveDashboardConfig(config)) {
            console.log(`✓ Dashboard order updated: ${order.join(', ')}`);
            res.json({
                success: true,
                order: config.dashboards.map(d => d.id)
            });
        } else {
            res.status(500).json({ error: 'Failed to save dashboard configuration' });
        }
    } catch (error) {
        console.error('Error reordering dashboards:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/dashboards/:id
 * Get a single dashboard by ID
 */
app.get('/api/dashboards/:id', (req, res) => {
    try {
        const { id } = req.params;
        const config = loadDashboardConfig();
        const dashboard = config.dashboards.find(d => d.id === id);

        if (!dashboard) {
            return res.status(404).json({ error: 'Dashboard not found' });
        }

        res.json(dashboard);
    } catch (error) {
        console.error('Error getting dashboard:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * POST /api/dashboards
 * Create a new dashboard configuration
 */
app.post('/api/dashboards', requireAdminKey, (req, res) => {
    try {
        const { name, title, subtitle, description, divisions, machines, org_color } = req.body;

        // Validation
        if (!name || !name.trim()) {
            return res.status(400).json({ error: 'Dashboard name is required' });
        }

        const config = loadDashboardConfig();

        // Generate ID from name
        let id = generateDashboardId(name);

        // Check for duplicate ID
        if (config.dashboards.some(d => d.id === id)) {
            // Add numeric suffix
            let suffix = 2;
            while (config.dashboards.some(d => d.id === `${id}-${suffix}`)) {
                suffix++;
            }
            id = `${id}-${suffix}`;
        }

        // Calculate next sort order
        const maxOrder = Math.max(0, ...config.dashboards.map(d => d.sort_order || 0));

        const now = new Date().toISOString();
        const newDashboard = {
            id,
            name: name.trim(),
            title: (title || name).toUpperCase().trim(),
            subtitle: (subtitle || 'OPERATIONS MONITOR').toUpperCase().trim(),
            description: description || '',
            url_path: `/lcars/${id}`,
            html_file: `lcars-${id}.html`,
            divisions: divisions || [],
            machines: machines || [],
            org_color: org_color || 'lavender',
            system: false,
            sort_order: maxOrder + 1,
            created_at: now,
            updated_at: now
        };

        config.dashboards.push(newDashboard);

        if (saveDashboardConfig(config)) {
            console.log(`✓ Created dashboard: ${newDashboard.name} (${id})`);
            res.status(201).json(newDashboard);
        } else {
            res.status(500).json({ error: 'Failed to save dashboard configuration' });
        }
    } catch (error) {
        console.error('Error creating dashboard:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * PUT /api/dashboards/:id
 * Update an existing dashboard configuration
 */
app.put('/api/dashboards/:id', requireAdminKey, (req, res) => {
    try {
        const { id } = req.params;
        const { name, title, subtitle, description, divisions, machines, org_color, sort_order, show_all_fleet_on, visible_dashboards } = req.body;

        const config = loadDashboardConfig();
        const index = config.dashboards.findIndex(d => d.id === id);

        if (index === -1) {
            return res.status(404).json({ error: 'Dashboard not found' });
        }

        const dashboard = config.dashboards[index];

        // Update fields (preserve system-protected fields)
        if (name && name.trim()) dashboard.name = name.trim();
        if (title) dashboard.title = title.toUpperCase().trim();
        if (subtitle) dashboard.subtitle = subtitle.toUpperCase().trim();
        if (description !== undefined) dashboard.description = description;
        if (divisions !== undefined) dashboard.divisions = divisions;
        if (machines !== undefined) dashboard.machines = machines;
        if (org_color) dashboard.org_color = org_color;
        if (sort_order !== undefined) dashboard.sort_order = sort_order;
        if (show_all_fleet_on !== undefined) dashboard.show_all_fleet_on = show_all_fleet_on;
        if (visible_dashboards !== undefined) dashboard.visible_dashboards = visible_dashboards;
        dashboard.updated_at = new Date().toISOString();

        if (saveDashboardConfig(config)) {
            console.log(`✓ Updated dashboard: ${dashboard.name} (${id})`);
            res.json(dashboard);
        } else {
            res.status(500).json({ error: 'Failed to save dashboard configuration' });
        }
    } catch (error) {
        console.error('Error updating dashboard:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * DELETE /api/dashboards/:id
 * Delete a dashboard configuration (system dashboards cannot be deleted)
 */
app.delete('/api/dashboards/:id', requireAdminKey, (req, res) => {
    try {
        const { id } = req.params;
        const config = loadDashboardConfig();
        const index = config.dashboards.findIndex(d => d.id === id);

        if (index === -1) {
            return res.status(404).json({ error: 'Dashboard not found' });
        }

        const dashboard = config.dashboards[index];

        // Prevent deletion of system dashboards
        if (dashboard.system) {
            return res.status(403).json({
                error: 'Cannot delete system dashboard',
                message: `The "${dashboard.name}" dashboard is a system dashboard and cannot be deleted.`
            });
        }

        // Remove the dashboard
        config.dashboards.splice(index, 1);

        if (saveDashboardConfig(config)) {
            console.log(`✓ Deleted dashboard: ${dashboard.name} (${id})`);
            res.json({
                success: true,
                message: `Dashboard "${dashboard.name}" deleted`,
                deleted_id: id
            });
        } else {
            res.status(500).json({ error: 'Failed to save dashboard configuration' });
        }
    } catch (error) {
        console.error('Error deleting dashboard:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/divisions
 * List all available divisions for dashboard configuration (static from config)
 */
app.get('/api/divisions', (req, res) => {
    try {
        const config = loadDashboardConfig();
        res.json({
            divisions: config.divisions || [],
            total: (config.divisions || []).length
        });
    } catch (error) {
        console.error('Error listing divisions:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/active-divisions
 * List divisions currently active in fleet data (dynamic from live sessions)
 */
app.get('/api/active-divisions', (req, res) => {
    try {
        const fleetData = parseFleetData();
        const activeDivisions = Object.keys(fleetData.fleet.divisions).map(divKey => {
            const divData = fleetData.fleet.divisions[divKey];
            return {
                id: divKey,
                name: divData.name,
                total_sessions: divData.total_sessions
            };
        }).sort((a, b) => a.name.localeCompare(b.name));

        res.json({
            divisions: activeDivisions,
            total: activeDivisions.length,
            source: 'live_fleet_data'
        });
    } catch (error) {
        console.error('Error listing active divisions:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/machines/list
 * List all machines for dashboard filtering
 */
app.get('/api/machines/list', (req, res) => {
    try {
        const fleetData = parseFleetData();
        const machineList = fleetData.fleet.machines.map(m => ({
            machine_id: m.machine_id,
            hostname: m.hostname,
            nickname: m.nickname,
            system_name: m.system_name || null,
            display_name: m.nickname || m.system_name || m.hostname,
            status: m.status,
            // XACA-1392-005: additive power fields (see parseFleetData).
            display_status: m.display_status,
            power_state: m.power_state,
            session_count: m.session_count
        })).sort((a, b) => {
            // Sort: online first, then by display name
            if (a.status !== b.status) {
                return a.status === 'online' ? -1 : 1;
            }
            return a.display_name.localeCompare(b.display_name);
        });

        res.json({
            machines: machineList,
            total: machineList.length,
            online: machineList.filter(m => m.status === 'online').length,
            offline: machineList.filter(m => m.status === 'offline').length
        });
    } catch (error) {
        console.error('Error listing machines:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

// ============================================================================
// XACA-0281: AI ENGINES REGISTRY API
// Generic, multi-engine ready registry (Anthropic today; OpenAI/Ollama/etc. later).
// Accounts carry only metadata — never actual key values.
// ============================================================================

// XACA-0537-012: The engines route handlers (and the validateAccountBody
// helper) live in lib/engines-routes.js as a mountable module so the
// integration tests exercise the SAME code shipped here. registerEnginesRoutes
// mounts them on `app` exactly as if they were defined inline below.
registerEnginesRoutes(app);

// ============================================================================
// SECRET VAULT API (XACA-0537-004)
//
// Implements design doc §7 (fleet-monitor/docs/SECRET-VAULT-DESIGN.md).
//
// HARD RULE: no endpoint returns plaintext. No endpoint calls crypto_box_seal_open.
// The server holds opaque ciphertext sealed to machine public keys; only the
// machine with the matching private key can open it. Routes validate shape and
// length of ciphertext — they intentionally cannot verify content.
//
// Auth caveat: none of these routes are authenticated in A.4.1 (Non-Goals §1,
// Residual Risk R1). EPIC-0019 layers transport auth on top. Routes are shaped
// so auth middleware can wrap them without reshaping the contracts.
//
// XACA-0537-012: The route handlers themselves live in lib/vault-routes.js as a
// mountable module so the integration tests exercise the SAME code shipped here
// (not an inline re-implementation). registerVaultRoutes mounts them on `app`
// exactly as if they were defined inline below.
// ============================================================================

registerVaultRoutes(app);

// ============================================================================
// NOTIFICATION HUB API (XACA-1400 / EPIC-0068)
//
// Mounts /api/notify/status, /connections*, /routes/:team, POST /api/notify and
// /receipts via wireNotifyHub (lib/notify-routes.js): provider registry, encrypted
// connection + route store, receipt log. The hub is DISABLED -- its endpoints answer
// 503 -- until the NOTIFY_STORE_KEY Fly secret is set; the server still starts.
// `team` is the board's team id, the same key /api/team-register stores in registeredTeams.
// ============================================================================

wireNotifyHub(app, { isRegisteredTeam: (teamId) => registeredTeams.has(teamId) });

// ============================================================================
// KB-MSG CROSS-MACHINE RELAY API (XACA-0777)
// ============================================================================
// Store-and-forward of OPAQUE sealed message envelopes for the kb-msg comms
// channel. Like the vault, this relay never decrypts — no /api/msg route ever
// calls crypto_box_seal_open; it stores ciphertext keyed by destination machine
// and validates shape/length only. Bearer-gated (FLEET_AUTH_TOKEN) for relay
// ACCESS; sealing gates READABILITY. Nothing here touches AMB. Handlers live in
// lib/msg-relay-routes.js so the integration tests exercise the shipped code.
// ============================================================================

registerMsgRelayRoutes(app);

// ============================================================================
// FLEET TOKEN TELEMETRY (XACA-1300-003)
// ============================================================================
// Weekly per-machine token aggregates shipped by fleet-reporter.sh (it runs
// scripts/kb-token-report). Durable system of record under data/token-reports/
// — transcripts expire after 30 days, these never do. The live roster is
// passed in so a machine that never reported reads as "missing", never zero.
// Handlers live in lib/token-reports-routes.js.
// ============================================================================

registerTokenReportsRoutes(app, {
    listFleetMachines: () => Array.from(machines.values())
        .map(m => ({ machine_id: m.machine_id, hostname: m.hostname })),
});

// XACA-1441-007: Fleet CI Pool (GET /api/ci-pool, agent poll, operator writes). Routes are always
// registered and answer `enabled:false` while dormant; the queue loop is started from the
// app.listen callback and only runs when FLEET_CI_DISPATCHER=1 and App credentials exist.
// ciPool.save() is flushed by the periodic save + shutdown hooks below.
// Built BEFORE the CI runner routes (XACA-1422): their push gate verifies per-host telemetry
// keys against this pool's store.
// XACA-1993-003: CI stalls (ci-queue-age / ci-no-capacity incidents) are also sent to the ACTIVE RUN
// COORDINATOR as a kb-msg, built from what this server already holds: pushed boards (who coordinates an open
// run), registered teams (which vault machine slugs that team runs on), the vault machine registry (their public
// keys) and the kb-msg relay store (Tier-2 transport). Sealed here to the recipient's PUBLIC key, exactly as
// msg-client.js does; nothing is ever opened server-side.
const { createCoordinatorMessenger } = require('./lib/ci-stall-coordinator');
const { seal: vaultSeal } = require('./lib/vault-crypto');
const { enqueueSealedEnvelope } = require('./lib/msg-relay-routes');
const ciStallCoordinator = createCoordinatorMessenger({
    listBoards: () => pushedBoards.values(),
    getTeam: (team) => registeredTeams.get(team),
    findPublicKey: (slug) => { const m = vaultStore.findMachine(slug); return m ? m.public_key : null; },
    seal: vaultSeal,
    enqueue: enqueueSealedEnvelope,
});
const ciPool = wireCiPool(app, { dataDir: path.join(__dirname, 'data'), coordinatorMessenger: ciStallCoordinator });

// XACA-1387-003: self-hosted CI runner telemetry. Store flushed by the periodic save + shutdown
// hooks below (same pattern as pushed boards). XACA-1422: POST /api/ci-runners-push is gated by
// the pool store's per-host telemetry keys, not the fleet token.
const ciRunnersStore = registerCiRunnersRoutes(app, { poolStore: ciPool.store, fallbackReader: ciPool.fallbackReader });

// ============================================================================
// ADMIN-TIER OPERATOR SESSION (XACA-0398-003)
// ============================================================================
// POST /api/auth/login, POST /api/auth/logout, GET /api/auth/session. The
// LCARS unlock dialog (public/{lcars,lcars2}/js/fleet-api-auth.js) exchanges
// the admin token for an 8-hour HttpOnly __Host- cookie that authenticates
// ADMIN-tier routes only, behind four CSRF rules. Contract §3.6. Handlers live
// in lib/auth-routes.js; the cookie itself in lib/admin-session.js.
// ============================================================================

registerAuthRoutes(app);

// ============================================================================
// TEAM CONFIGURATION API (Auto-Discovery)
// ============================================================================

/**
 * GET /api/team-config
 * Returns comprehensive team configuration including terminal/persona metadata
 * If called without parameters: returns ALL registered teams with full metadata
 * If called with ?team=<teamId>: returns just that team's configuration
 */
app.get('/api/team-config', (req, res) => {
    const { team } = req.query;

    try {
        // If specific team requested, return just that team
        if (team) {
            const teamData = registeredTeams.get(team);
            if (!teamData) {
                return res.status(404).json({ error: `Team '${team}' not found` });
            }

            return res.json({
                team: teamData.team,
                teamName: teamData.teamName,
                subtitle: teamData.subtitle,
                ship: teamData.ship,
                series: teamData.series,
                organization: teamData.organization,
                orgColor: teamData.orgColor,
                terminals: teamData.terminals,
                registeredAt: teamData.registeredAt,
                lastSeen: teamData.lastSeen
            });
        }

        // Return all registered teams with full metadata
        const teams = {};
        const organizations = {};

        for (const [teamId, teamData] of registeredTeams.entries()) {
            teams[teamId] = {
                team: teamData.team,
                teamName: teamData.teamName,
                organization: teamData.organization,
                orgColor: teamData.orgColor,
                ship: teamData.ship,
                series: teamData.series,
                terminals: teamData.terminals,
                registeredAt: teamData.registeredAt,
                lastSeen: teamData.lastSeen
            };

            // Group teams by organization
            if (!organizations[teamData.organization]) {
                organizations[teamData.organization] = {
                    color: teamData.orgColor,
                    teams: []
                };
            }
            organizations[teamData.organization].teams.push(teamId);
        }

        // If no teams are registered yet, return empty but valid structure
        res.json({
            teams,
            organizations,
            timestamp: new Date().toISOString()
        });
    } catch (error) {
        console.error('Error reading team config:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/team-config/:team/terminals
 * Returns terminal-to-persona mapping for a specific team
 * This is what clients use to look up avatar/developer info for a terminal
 */
app.get('/api/team-config/:team/terminals', (req, res) => {
    const { team } = req.params;

    try {
        const teamData = registeredTeams.get(team);
        if (!teamData) {
            return res.status(404).json({ error: `Team '${team}' not found` });
        }

        res.json({
            team: teamData.team,
            terminals: teamData.terminals
        });
    } catch (error) {
        console.error(`Error reading terminals for team ${team}:`, error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

// ============================================================================
// KANBAN WORKING ITEMS API
// ============================================================================

/**
 * GET /api/working-items
 * Current working items from kanban boards
 */
app.get('/api/working-items', (req, res) => {
    const workingItems = {};

    try {
        for (const team of getAllTeamIds()) {
            try {
                const board = getBoardData(team);
                if (!board) continue;

                const backlog = board.backlog || [];

                // Find items in "actively-working" status
                const activeItem = backlog.find(item => item.status === 'actively-working');

                if (activeItem) {
                    // Check for active subitems
                    let activeSubitem = null;
                    if (activeItem.subitems && activeItem.subitems.length > 0) {
                        activeSubitem = activeItem.subitems.find(sub => sub.status === 'in_progress');
                    }

                    workingItems[team] = {
                        id: activeItem.id,
                        title: activeItem.title,
                        status: activeItem.status,
                        subitem: activeSubitem ? {
                            id: activeSubitem.id,
                            title: activeSubitem.title,
                            status: activeSubitem.status
                        } : null
                    };
                }
            } catch (e) {
                // Skip boards that can't be read
            }
        }
    } catch (error) {
        console.error('Error reading kanban boards:', error);
    }

    res.json(workingItems);
});

// ============================================================================
// KANBAN STATS API
// ============================================================================

/**
 * Calculate kanban statistics for a single board
 * @param {string} teamId - Team identifier
 * @param {object} board - Parsed board JSON object
 * @returns {object} - Stats for this team
 */
function calcBoardStats(teamId, board) {
    const backlog = board.backlog || [];
    const epics = board.epics || [];
    const sevenDaysAgo = new Date(Date.now() - 7 * 24 * 60 * 60 * 1000);

    // Count items by status (dynamic - all statuses, not just predefined ones)
    const statusCounts = {};
    let totalCompleted = 0;

    for (const item of backlog) {
        const status = item.status || 'undefined';
        statusCounts[status] = (statusCounts[status] || 0) + 1;
        if (status === 'completed') totalCompleted++;
    }

    const totalItems = backlog.length;
    const completionRate = totalItems > 0
        ? Math.round((totalCompleted / totalItems) * 1000) / 10
        : 0;

    // Epic stats - epics reference items via itemIds array
    const epicStats = epics.map(epic => {
        const itemIds = new Set(epic.itemIds || []);
        const epicItems = backlog.filter(item => itemIds.has(item.id));
        const epicTotal = epicItems.length;
        const epicCompleted = epicItems.filter(i => i.status === 'completed').length;
        const epicProgress = epicTotal > 0
            ? Math.round((epicCompleted / epicTotal) * 1000) / 10
            : 0;

        return {
            id: epic.id,
            name: epic.shortTitle || epic.title || epic.id,
            status: epic.status || 'active',
            totalItems: epicTotal,
            completedItems: epicCompleted,
            progress: epicProgress
        };
    });

    // Subitem stats
    let subTotal = 0;
    let subCompleted = 0;
    for (const item of backlog) {
        const subs = item.subitems || [];
        subTotal += subs.length;
        subCompleted += subs.filter(s => s.status === 'completed').length;
    }

    // Recent activity - items completed or added in last 7 days
    let completedLast7Days = 0;
    let createdLast7Days = 0;
    for (const item of backlog) {
        if (item.completedAt && new Date(item.completedAt) > sevenDaysAgo) {
            completedLast7Days++;
        }
        if (item.addedAt && new Date(item.addedAt) > sevenDaysAgo) {
            createdLast7Days++;
        }
    }

    return {
        teamId,
        displayName: board.teamName || teamId.charAt(0).toUpperCase() + teamId.slice(1),
        statusCounts,
        totalItems,
        completionRate,
        epics: epicStats,
        subitemStats: {
            total: subTotal,
            completed: subCompleted,
            pending: subTotal - subCompleted
        },
        recentActivity: {
            completedLast7Days,
            createdLast7Days
        }
    };
}

/**
 * GET /api/kanban-stats
 * Returns kanban statistics for all teams or a specific team
 * Query params:
 *   team=<teamId> - Filter to a single team (optional)
 */
app.get('/api/kanban-stats', (req, res) => {
    const { team } = req.query;

    try {
        const teamStats = {};
        let teamsToProcess = [];

        if (team) {
            // Single team request — check pushed boards first, then filesystem
            const board = getBoardData(team);
            if (!board) {
                return res.status(404).json({ error: `Team '${team}' not found` });
            }
            teamsToProcess = [team];
        } else {
            // All teams — merge pushed board team IDs with filesystem team IDs
            teamsToProcess = getAllTeamIds();
        }

        // Process each board
        for (const teamId of teamsToProcess) {
            try {
                const board = getBoardData(teamId);
                if (!board) {
                    teamStats[teamId] = {
                        teamId,
                        error: 'Board data not available'
                    };
                    continue;
                }
                teamStats[teamId] = calcBoardStats(teamId, board);
            } catch (e) {
                // Board data unreadable or invalid - report error for this team
                console.error(`[kanban-stats] Could not process board for ${teamId}:`, e.message);
                teamStats[teamId] = {
                    teamId,
                    error: `Could not read board: ${e.message}`
                };
            }
        }

        // Aggregate overall stats across all teams (skip teams with errors)
        const validTeams = Object.values(teamStats).filter(s => !s.error);
        const overallStatusCounts = {};
        let overallTotal = 0;
        let overallCompleted = 0;

        for (const stats of validTeams) {
            overallTotal += stats.totalItems;
            overallCompleted += stats.statusCounts['completed'] || 0;
            for (const [status, count] of Object.entries(stats.statusCounts)) {
                overallStatusCounts[status] = (overallStatusCounts[status] || 0) + count;
            }
        }

        const overallCompletionRate = overallTotal > 0
            ? Math.round((overallCompleted / overallTotal) * 1000) / 10
            : 0;

        const overall = {
            totalTeams: Object.keys(teamStats).length,
            validTeams: validTeams.length,
            totalItems: overallTotal,
            totalCompleted: overallCompleted,
            overallCompletionRate,
            statusCounts: overallStatusCounts
        };

        res.json({
            teams: teamStats,
            overall,
            timestamp: new Date().toISOString()
        });
    } catch (error) {
        console.error('Error calculating kanban stats:', error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /api/epics
 * Get all Epics from all team boards
 * Returns: { team: [ { epic data with calculated progress } ] }
 */
app.get('/api/epics', (req, res) => {
    const allEpics = {};

    try {
        for (const team of getAllTeamIds()) {
            try {
                const board = getBoardData(team);
                if (!board) continue;

                const epics = board.epics || [];
                const backlog = board.backlog || [];

                if (epics.length > 0) {
                    // Calculate progress for each Epic
                    allEpics[team] = epics.map(epic => {
                        const itemIds = epic.itemIds || [];
                        const items = backlog.filter(item => itemIds.includes(item.id));

                        const totalItems = items.length;
                        const completedItems = items.filter(i => i.status === 'completed').length;
                        const cancelledItems = items.filter(i => i.status === 'cancelled').length;
                        const inProgressItems = items.filter(i => i.status === 'in_progress').length;
                        const blockedItems = items.filter(i => i.status === 'blocked').length;
                        const todoItems = items.filter(i => i.status === 'todo').length;
                        const resolvedItems = completedItems + cancelledItems;

                        const percentComplete = totalItems > 0 ? Math.floor((resolvedItems * 100) / totalItems) : 0;

                        return {
                            ...epic,
                            progress: {
                                totalItems,
                                completedItems,
                                cancelledItems,
                                resolvedItems,
                                inProgressItems,
                                blockedItems,
                                todoItems,
                                percentComplete
                            },
                            items: items.map(item => ({
                                id: item.id,
                                title: item.title,
                                status: item.status,
                                priority: item.priority
                            }))
                        };
                    });
                }
            } catch (e) {
                // Skip boards that can't be read
                console.log(`[Epics] Could not read ${team}:`, e.message);
            }
        }
    } catch (error) {
        console.error('Error reading epic data:', error);
    }

    res.json(allEpics);
});

/**
 * GET /api/epics/:team
 * Get Epics for a specific team
 */
app.get('/api/epics/:team', (req, res) => {
    const { team } = req.params;

    try {
        const board = getBoardData(team);
        if (!board) {
            return res.status(404).json({ error: `Team '${team}' not found` });
        }

        const epics = board.epics || [];
        const backlog = board.backlog || [];

        // Calculate progress for each Epic
        const epicsWithProgress = epics.map(epic => {
            const itemIds = epic.itemIds || [];
            const items = backlog.filter(item => itemIds.includes(item.id));

            const totalItems = items.length;
            const completedItems = items.filter(i => i.status === 'completed').length;
            const cancelledItems = items.filter(i => i.status === 'cancelled').length;
            const inProgressItems = items.filter(i => i.status === 'in_progress').length;
            const blockedItems = items.filter(i => i.status === 'blocked').length;
            const todoItems = items.filter(i => i.status === 'todo').length;
            const resolvedItems = completedItems + cancelledItems;

            const percentComplete = totalItems > 0 ? Math.floor((resolvedItems * 100) / totalItems) : 0;

            return {
                ...epic,
                progress: {
                    totalItems,
                    completedItems,
                    cancelledItems,
                    resolvedItems,
                    inProgressItems,
                    blockedItems,
                    todoItems,
                    percentComplete
                },
                items: items.map(item => ({
                    id: item.id,
                    title: item.title,
                    status: item.status,
                    priority: item.priority,
                    subitems: (item.subitems || []).map(sub => ({
                        id: sub.id,
                        title: sub.title,
                        status: sub.status
                    }))
                }))
            };
        });

        res.json({
            team,
            epics: epicsWithProgress,
            total: epicsWithProgress.length
        });
    } catch (error) {
        console.error(`Error reading epics for team ${team}:`, error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * POST /api/epics/:team
 * Create a new Epic for a team
 */
app.post('/api/epics/:team', requireAdminKey, (req, res) => {
    const { team } = req.params;
    const { title, description, priority, category, dueDate } = req.body;
    const boardPath = findBoardPath(team);

    if (!title) {
        return res.status(400).json({ error: 'Title is required' });
    }

    try {
        if (!boardPath) {
            return res.status(404).json({ error: `Team '${team}' not found` });
        }

        const board = JSON.parse(fs.readFileSync(boardPath, 'utf8'));

        // Ensure epics support
        if (!board.epics) board.epics = [];
        if (!board.nextEpicId) board.nextEpicId = 1;

        // Get team code for Epic ID
        const teamCodes = {
            // XACA-2015: ios/android/firebase retired (their slice(0,3) fallback
            // below still yields IOS/AND/FIR for any stale board).
            'academy': 'ACA', 'freelance': 'FRE', 'dns': 'DNS', 'command': 'CMD'
        };
        const teamCode = teamCodes[team.toLowerCase()] || team.slice(0, 3).toUpperCase();
        const epicId = `E${teamCode}-${String(board.nextEpicId).padStart(4, '0')}`;

        const timestamp = new Date().toISOString();
        const newEpic = {
            id: epicId,
            title,
            description: description || '',
            status: 'planning',
            priority: priority || 'medium',
            itemIds: [],
            addedAt: timestamp,
            updatedAt: timestamp,
            tags: [],
            collapsed: false
        };

        if (category) newEpic.category = category;
        if (dueDate) newEpic.dueDate = dueDate;

        board.epics.push(newEpic);
        board.nextEpicId++;
        board.lastUpdated = timestamp;

        fs.writeFileSync(boardPath, JSON.stringify(board, null, 2));

        res.status(201).json({ message: 'Epic created', epic: newEpic });
    } catch (error) {
        console.error(`Error creating epic for team ${team}:`, error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * PUT /api/epics/:team/:epicId
 * Update an existing Epic
 */
app.put('/api/epics/:team/:epicId', requireAdminKey, (req, res) => {
    const { team, epicId } = req.params;
    const updates = req.body;
    const boardPath = findBoardPath(team);

    try {
        if (!boardPath) {
            return res.status(404).json({ error: `Team '${team}' not found` });
        }

        const board = JSON.parse(fs.readFileSync(boardPath, 'utf8'));
        const epicIndex = (board.epics || []).findIndex(e => e.id === epicId);

        if (epicIndex === -1) {
            return res.status(404).json({ error: `Epic '${epicId}' not found` });
        }

        const timestamp = new Date().toISOString();

        // Update allowed fields
        const allowedFields = ['title', 'description', 'status', 'priority', 'category', 'dueDate', 'collapsed'];
        for (const field of allowedFields) {
            if (updates[field] !== undefined) {
                board.epics[epicIndex][field] = updates[field];
            }
        }

        board.epics[epicIndex].updatedAt = timestamp;
        board.lastUpdated = timestamp;

        fs.writeFileSync(boardPath, JSON.stringify(board, null, 2));

        res.json({ message: 'Epic updated', epic: board.epics[epicIndex] });
    } catch (error) {
        console.error(`Error updating epic ${epicId}:`, error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * DELETE /api/epics/:team/:epicId
 * Delete an Epic
 */
app.delete('/api/epics/:team/:epicId', requireAdminKey, (req, res) => {
    const { team, epicId } = req.params;
    const boardPath = findBoardPath(team);

    try {
        if (!boardPath) {
            return res.status(404).json({ error: `Team '${team}' not found` });
        }

        const board = JSON.parse(fs.readFileSync(boardPath, 'utf8'));
        const epicIndex = (board.epics || []).findIndex(e => e.id === epicId);

        if (epicIndex === -1) {
            return res.status(404).json({ error: `Epic '${epicId}' not found` });
        }

        // Get the Epic's itemIds to clear epicId from those items
        const itemIds = board.epics[epicIndex].itemIds || [];

        // Remove epicId from items
        for (const item of board.backlog || []) {
            if (itemIds.includes(item.id)) {
                delete item.epicId;
            }
        }

        // Remove the Epic
        board.epics.splice(epicIndex, 1);
        board.lastUpdated = new Date().toISOString();

        fs.writeFileSync(boardPath, JSON.stringify(board, null, 2));

        res.json({ message: 'Epic deleted', deletedId: epicId });
    } catch (error) {
        console.error(`Error deleting epic ${epicId}:`, error);
        res.status(500).json({ error: 'Internal server error' });
    }
});

/**
 * GET /
 * Serve dashboard
 */
app.get('/', (req, res) => {
    res.set('Cache-Control', 'no-cache, must-revalidate');
    res.sendFile(path.join(__dirname, 'public', 'index.html'));
});

/**
 * GET /all
 * Serve full fleet dashboard (all teams)
 */
app.get('/all', (req, res) => {
    res.set('Cache-Control', 'no-cache, must-revalidate');
    res.sendFile(path.join(__dirname, 'public', 'all.html'));
});

/**
 * GET /doublenode
 * Serve DoubleNode filtered dashboard (includes Academy)
 */
app.get('/doublenode', (req, res) => {
    res.set('Cache-Control', 'no-cache, must-revalidate');
    res.sendFile(path.join(__dirname, 'public', 'doublenode.html'));
});

// ============================================================================
// LCARS DASHBOARD ROUTES
// ============================================================================

/**
 * GET /lcars or /lcars/
 * Redirect to unified dashboard (Academy is the default)
 */
app.get('/lcars', (req, res, next) => {
    if (req.originalUrl === '/lcars') {
        return res.redirect(302, '/lcars/lcars-dashboard.html?dashboard=academy');
    }
    next();
});

app.get('/lcars/', (req, res) => {
    res.redirect(302, '/lcars/lcars-dashboard.html?dashboard=academy');
});

/**
 * GET /lcars/doublenode
 * Redirect to unified DoubleNode dashboard
 */
app.get('/lcars/doublenode', (req, res) => {
    res.redirect(302, '/lcars/lcars-dashboard.html?dashboard=doublenode');
});

/**
 * GET /lcars/all
 * Redirect to unified All Fleet dashboard
 */
app.get('/lcars/all', (req, res) => {
    res.redirect(302, '/lcars/lcars-dashboard.html?dashboard=all');
});

/**
 * Serve LCARS static assets (CSS, JS, images)
 * Must come AFTER explicit routes to prevent directory redirect on /lcars
 */
app.use('/lcars', express.static(path.join(__dirname, 'public/lcars'), { setHeaders: setStaticCacheHeaders }));

// ============================================================================
// BACKGROUND TASKS
// ============================================================================

// Periodically update machine statuses
setInterval(() => {
    updateMachineStatuses();
}, 30 * 1000); // Every 30 seconds

// Periodically save machine data to file
setInterval(() => {
    saveMachineData();
}, SAVE_INTERVAL_MS);

// XACA-1392-001: persist accessory last-readings (dirty flag; no write when unchanged)
setInterval(() => {
    accessoryRegistry.flushIfDirty();
}, SAVE_INTERVAL_MS);

// Periodically save pushed boards to file
setInterval(() => {
    savePushedBoards();
}, SAVE_INTERVAL_MS);

// Periodically save pushed knowledge stats to file
setInterval(() => {
    savePushedKnowledge();
}, SAVE_INTERVAL_MS);

// Periodically save CI runner telemetry (XACA-1387-003). save() writes BOTH
// data/ci-runners.json and data/ci-runner-rollups.json (XACA-1387-020); the
// SIGTERM/SIGINT handlers below make the same single call.
setInterval(() => {
    ciRunnersStore.save();
    ciPool.save();
}, SAVE_INTERVAL_MS);

// XACA-1031-003: resolve the latest published tap VERSION now (fire-and-
// forget -- a slow/failed first fetch must never delay server startup) and
// keep it refreshed on the same cadence in the background. getLatestTapVersion()
// itself is also called lazily from projectSystemBlock() on every /api/fleet
// read, so a machine restarted after a long sleep still gets a fresh value
// on first read rather than waiting a full TTL for this interval to fire.
getLatestTapVersion();
setInterval(getLatestTapVersion, TAP_VERSION_CACHE_TTL_MS);

// XACA-1622-003: read-only stale tap-writer-lock watcher (lib/tap-lock-watcher.js). Auto-disabled where
// scripts/kb-tap-lock.sh is absent (consumer installs); FLEET_TAP_LOCK_WATCH=0/1 overrides. Never breaks the lock.
createTapLockWatcher({ emit: emitFleetNotice }).start();

// ============================================================================
// AUTH GATE STARTUP NOTICE (XACA-0395-005)
// ============================================================================
// Closes wiring gap 1 from kanban/plans/XACA-0395/XACA-0395_api_key_auth_
// mutating_routes.md § "Wiring gaps found during Waves 2": logAuthStartupNotice
// was previously called only from its own test file — dead code that passed
// its own tests. Calling it here, once, before the server starts accepting
// connections, is what makes the ABSENT/BLANK/SET posture actually reach an
// operator's logs (contract §7 — "never silently open").
//
// FLEET_REQUIRE_AUTH (contract §7 "path to fail-closed", wiring gap 2):
// fleet-monitor previously had only doc-comment references to this switch —
// no implementation, no abort path — while lcars-ui/server.py already
// implements the LCARS-side equivalent (AITEAMFORGE_REQUIRE_AUTH,
// resolve_api_key_or_die() at server.py:628, refuse-to-start at :657-675,
// wired into main() just before serve_forever()). This block gives
// fleet-monitor parity, in the same shape: log the posture, then — if
// FLEET_REQUIRE_AUTH=1 and no usable key resolved — refuse to start (non-
// zero exit) rather than run and answer every request with a 401 ("a server
// that answers is a server someone will assume is healthy" — contract §7).
// Default is unset in this ticket; this does not change posture for any
// existing deployment. auth-middleware.js is intentionally NOT modified for
// this — its own doc comment states the startup call site belongs in
// server.js, not in the shared module.
//
// XACA-0398-003 (user decision): FLEET_REQUIRE_AUTH=1 now requires BOTH tiers
// — FLEET_AUTH_TOKEN and FLEET_ADMIN_TOKEN must each resolve to 'set'. The
// admin tier's fallback to the fleet token is a staging posture and is not
// acceptable under the switch. The FATAL lines name WHICH variable is missing,
// never a value.
logAuthStartupNotice();
const _authPosture = getAuthPosture();
if (String(process.env.FLEET_REQUIRE_AUTH || '') === '1' &&
    (_authPosture.fleet !== 'set' || _authPosture.admin !== 'set')) {
    const _missing = [];
    if (_authPosture.fleet !== 'set') _missing.push(`FLEET_AUTH_TOKEN (${_authPosture.fleet})`);
    if (_authPosture.admin !== 'set') _missing.push(`FLEET_ADMIN_TOKEN (${_authPosture.admin})`);
    console.error('');
    console.error('================================================================================');
    console.error('FATAL: FLEET_REQUIRE_AUTH=1 but not every auth tier resolved a key');
    console.error('================================================================================');
    console.error(`  Missing: ${_missing.join(', ')}`);
    console.error('  Refusing to start — FLEET_REQUIRE_AUTH=1 means a server that answers');
    console.error('  requests must never run with state-mutating routes unauthenticated, and');
    console.error('  must not run with the admin tier sharing the fleet token.');
    console.error('');
    console.error('  To resolve:');
    console.error('    1. Set FLEET_AUTH_TOKEN and FLEET_ADMIN_TOKEN to real, DIFFERENT credentials');
    console.error('       (Fly.io secrets in production)');
    console.error('    2. Restart this server');
    console.error('================================================================================');
    process.exit(1);
}
// XACA-0398-013: both tiers set but to the SAME value is the tier split
// silently collapsed — every fleet reporter can act as admin. Under the switch
// that is as unacceptable as the fallback posture above. Never prints a value;
// the comparison happens inside auth-middleware (getAuthPosture().identical).
if (String(process.env.FLEET_REQUIRE_AUTH || '') === '1' && _authPosture.identical) {
    console.error('');
    console.error('================================================================================');
    console.error('FATAL: FLEET_REQUIRE_AUTH=1 but FLEET_ADMIN_TOKEN is identical to FLEET_AUTH_TOKEN');
    console.error('================================================================================');
    console.error('  Refusing to start — with identical tokens the admin tier is not separate:');
    console.error('  every machine holding the fleet token can perform admin actions.');
    console.error('');
    console.error('  To resolve:');
    console.error('    1. Set FLEET_ADMIN_TOKEN to a DIFFERENT credential from FLEET_AUTH_TOKEN');
    console.error('       (Fly.io secrets in production)');
    console.error('    2. Restart this server');
    console.error('================================================================================');
    process.exit(1);
}

// ============================================================================
// START SERVER
// ============================================================================

// XACA-1407-011: observe machine statuses ONCE at boot, after machines are loaded from disk and
// before app.listen() so no heartbeat can be processed first. Stale machines are baselined offline
// (announced, no notice), so a heartbeat in the first 30 s then yields machine-recovered instead of
// being baselined online. The first sweep has no previous sweep, so it is never counted as a stall.
updateMachineStatuses();

app.listen(PORT, () => {
    ciPool.start(); // no-op (logs why) unless FLEET_CI_DISPATCHER=1 and App credentials are set
    console.log('');
    console.log('╔══════════════════════════════════════════════════════════╗');
    console.log('║     STARFLEET OPERATIONS MONITOR - ONLINE                ║');
    console.log('╚══════════════════════════════════════════════════════════╝');
    console.log('');
    console.log(`  🖖  Server running on port ${PORT}`);
    console.log(`  📡  API endpoint: http://localhost:${PORT}/api/status`);
    console.log('');
    console.log('  Classic Dashboards:');
    console.log(`    🎓  Academy (default): http://localhost:${PORT}/`);
    console.log(`    🔷  DoubleNode: http://localhost:${PORT}/doublenode`);
    console.log(`    🌐  All Teams: http://localhost:${PORT}/all`);
    console.log('');
    console.log('  LCARS Unified Dashboard:');
    console.log(`    🖖  Academy: http://localhost:${PORT}/lcars/lcars-dashboard.html?dashboard=academy`);
    console.log(`    🔷  DoubleNode: http://localhost:${PORT}/lcars/lcars-dashboard.html?dashboard=doublenode`);
    console.log(`    🌐  All Fleet: http://localhost:${PORT}/lcars/lcars-dashboard.html?dashboard=all`);
    console.log('');
    console.log('  LCARS Shortcuts (redirect to unified):');
    console.log(`    /lcars → Academy  |  /lcars/doublenode  |  /lcars/all`);
    console.log('');
    console.log('  Configuration:');
    console.log(`    - Offline threshold: ${OFFLINE_THRESHOLD_MS / 1000}s`);
    console.log(`    - Warning threshold: ${WARNING_THRESHOLD_MS / 1000}s`);
    console.log('');
    console.log('  Ready to receive fleet status reports.');
    console.log('');
});

// Graceful shutdown - save data before exiting
process.on('SIGTERM', () => {
    console.log('Received SIGTERM, shutting down gracefully...');
    saveMachineData();
    accessoryRegistry.flushIfDirty();
    savePushedKnowledge();
    ciRunnersStore.save();
    ciPool.stop();
    ciPool.save();
    process.exit(0);
});

process.on('SIGINT', () => {
    console.log('Received SIGINT, shutting down gracefully...');
    saveMachineData();
    accessoryRegistry.flushIfDirty();
    savePushedKnowledge();
    ciRunnersStore.save();
    ciPool.stop();
    ciPool.save();
    process.exit(0);
});
