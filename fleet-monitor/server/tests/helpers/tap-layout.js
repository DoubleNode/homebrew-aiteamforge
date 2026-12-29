//
//  tap-layout.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

'use strict';
/**
 * XACA-2160: this test tree is mirrored into the homebrew-aiteamforge tap, whose
 * checkout differs from dev-team in two ways: some files are deliberately not
 * shipped, and some ship at another path.
 *
 * Rules:
 *  - The tap is recognised by a POSITIVE signal (Formula/aiteamforge.rb at the
 *    checkout root). dev-team has no Formula/, so there every function here is a
 *    pass-through and a missing file still FAILS its test.
 *  - tapSkip() gives a reason only when in the tap AND the file is listed in
 *    NOT_SHIPPED AND it is absent. An unlisted path throws, in both layouts, so
 *    a file the tap merely LOST stays red instead of turning into a skip.
 *  - Where the tap ships the same file elsewhere, use that copy; do not skip.
 */
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const SERVER_DIR = path.join(__dirname, '..', '..');
const REPO_ROOT = path.join(SERVER_DIR, '..', '..');
const IN_TAP = fs.existsSync(path.join(REPO_ROOT, 'Formula', 'aiteamforge.rb'));

const PUBLIC = 'fleet-monitor/server/public/';
const DEBRANDED = 'sync-tap.sh excludes the org-specific lcars-doublenode* files (XACA-0139)';
const NOT_SHIPPED = {
    [PUBLIC + 'lcars2/lcars-doublenode.html']: DEBRANDED,
    'docs/ci-runner-runbook.md': 'the tap docs/ mirrors docs/homebrew-tap/ only',
    'sync-tap.sh': 'the tap is the output of sync-tap.sh and does not carry it',
};

/** false (run the test), or the reason to skip it. For node:test's `skip` option. */
function tapSkip(repoRel) {
    if (!Object.prototype.hasOwnProperty.call(NOT_SHIPPED, repoRel)) {
        throw new Error('tap-layout: ' + repoRel + ' is not listed as unshipped; a missing file must fail, not skip');
    }
    if (!IN_TAP || fs.existsSync(path.join(REPO_ROOT, repoRel))) return false;
    return 'not shipped in the tap: ' + repoRel + ' (' + NOT_SHIPPED[repoRel] + ')';
}

const isListed = (page) => Object.prototype.hasOwnProperty.call(NOT_SHIPPED, PUBLIC + page);

/** tapSkip() for a page given relative to public/. Pages the tap does ship never skip. */
function pageSkip(page) {
    return isListed(page) ? tapSkip(PUBLIC + page) : false;
}

/** `pages` minus those the tap does not ship; prints one line per dropped page via `t`. */
function shippedPages(t, pages) {
    return pages.filter((page) => {
        const reason = pageSkip(page);
        if (reason) t.diagnostic('page not checked, ' + reason);
        return !reason;
    });
}

/** kanban-hooks/ lives under share/ in the tap. */
const KANBAN_HOOKS_DIR = path.join(REPO_ROOT, ...(IN_TAP ? ['share', 'kanban-hooks'] : ['kanban-hooks']));

// fleet-monitor/client/ files -> where the tap ships the identical copy.
const CLIENT_IN_TAP = {
    'msg-client.js': 'share/scripts/msg-client.js',
    'vault-keygen.js': 'share/scripts/vault-keygen.js',
    'imessage-relay.js': 'share/scripts/imessage-relay/client/imessage-relay.js',
};
let clientDir = null;

/**
 * Directory holding the fleet-monitor client modules. In the tap they ship in two
 * directories and only meet at install time (all copied to one scripts/ dir beside
 * node_modules), so that installed layout is rebuilt in a temp dir. A shipped file
 * that has gone missing makes the copy throw: red, not skipped.
 */
function fleetClientDir() {
    if (!IN_TAP) return path.join(REPO_ROOT, 'fleet-monitor', 'client');
    if (clientDir) return clientDir;
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xaca2160-client-'));
    process.on('exit', () => fs.rmSync(dir, { recursive: true, force: true }));
    for (const [name, rel] of Object.entries(CLIENT_IN_TAP)) {
        fs.copyFileSync(path.join(REPO_ROOT, rel), path.join(dir, name));
    }
    fs.symlinkSync(path.join(SERVER_DIR, 'node_modules'), path.join(dir, 'node_modules'), 'dir');
    clientDir = dir;
    return dir;
}

module.exports = { IN_TAP, KANBAN_HOOKS_DIR, tapSkip, pageSkip, shippedPages, fleetClientDir };
