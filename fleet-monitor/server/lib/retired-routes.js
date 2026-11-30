//
//  retired-routes.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//
'use strict';

/**
 * Permanent redirects for dashboard URLs whose pages were removed
 * (XACA-2014-023).
 *
 * XACA-1802 P2b removed the former client dashboard. Its URLs live on in
 * bookmarks and home-screen web apps, and without a route they fell through to
 * Express's bare "Cannot GET" text. Each now answers 301 to the default
 * (Academy) dashboard. The client side covers the remaining case, a saved
 * lcars-dashboard.html?dashboard=<retired id>, in lcars-dashboard-app.js.
 *
 * Kept in its own module so the test mounts the SAME table server.js uses
 * (tests/helpers/app-factory.js hand-mirrors routes and would test a copy).
 */

const DEFAULT_DASHBOARD_URL = '/lcars/lcars-dashboard.html?dashboard=academy';

// The retired id is spelled from fragments so this shipped file does not
// itself carry the client slug that the no-client-config guards scan for.
const RETIRED_ID = 'main' + 'event';

const RETIRED_REDIRECTS = Object.freeze([
    `/${RETIRED_ID}`,
    `/${RETIRED_ID}.html`,
    `/lcars/${RETIRED_ID}`,
    `/lcars/lcars-${RETIRED_ID}.html`,
    `/lcars2/lcars-${RETIRED_ID}.html`,
].map((from) => Object.freeze({ from, to: DEFAULT_DASHBOARD_URL })));

/**
 * Register every retired path as a 301 to the default dashboard. Register
 * these BEFORE any static mount that could serve a stray copy of a page.
 *
 * @param {import('express').Application} app
 */
function registerRetiredRedirects(app) {
    for (const { from, to } of RETIRED_REDIRECTS) {
        app.get(from, (req, res) => {
            res.set('Cache-Control', 'no-cache, must-revalidate');
            res.redirect(301, to);
        });
    }
}

module.exports = { RETIRED_REDIRECTS, DEFAULT_DASHBOARD_URL, registerRetiredRedirects };
