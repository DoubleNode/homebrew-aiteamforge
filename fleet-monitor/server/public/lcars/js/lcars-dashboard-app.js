//
//  lcars-dashboard-app.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
//  Copyright © 2026 - 2025 DoubleNode.com. All rights reserved.
//

/**
 * LCARS Unified Dashboard Application
 * Dynamic dashboard loading from URL parameter
 *
 * Usage: lcars-dashboard.html?dashboard=academy
 * Default: academy (if no parameter)
 */

(function() {
    'use strict';

    // ============================================================================
    // CONFIGURATION
    // ============================================================================

    const CONFIG = {
        apiBase: window.location.origin,
        refreshInterval: 60000,
        stardateOffset: 41000,
        divisions: null,        // Will be set from dashboard config
        machines: null,         // Will be set from dashboard config
        dashboardId: 'academy', // Default dashboard
        dashboardName: 'ACADEMY',
        emptyMessage: 'No active divisions detected'
    };

    // Current dashboard config (loaded from API)
    let dashboardConfig = null;
    let allDashboards = [];  // Cache all dashboards for sidebar

    const LCARS_PORT = 8080;

    // ============================================================================
    // STATE
    // ============================================================================

    let fleetData = null;
    let refreshTimer = null;
    let lastSeenTimer = null;
    let cachedMachineData = null;
    let cachedDivisions = null;
    let expandedMachineId = null;
    let expandedBackupMachineId = null;
    let expandedSystemMachineId = null;  // XACA-1092-005: mirrors expandedBackupMachineId's mechanics for the new SYSTEM disclosure toggle.
    let backupStatus = null;
    let workingItems = null;
    let teamConfig = null;
    let divisionToTeamMap = {};  // Maps fleet division keys to registered team keys

    // XACA-1060: MACHINES filter bar state. Plain object used as a set of
    // DISABLED hostnames (mirrors the object-as-set idiom in getTeamHosts()
    // below). renderDivisions() does `container.innerHTML = ''` on EVERY
    // poll, so this state cannot live in the DOM -- it has to survive here,
    // at module scope, across render passes. Empty object == everything
    // shown: defaulting to "empty means all on" is deliberate, so a machine
    // that appears for the first time between polls is shown by default
    // rather than silently hidden.
    //
    // A hostname disabled here that later drops out of fleet.machines[]
    // (machine goes offline / deregisters) is intentionally left in place
    // rather than pruned -- there's just no nav button to click until that
    // machine reappears, at which point the user's earlier choice is
    // honored again instead of silently reset.
    // XACA-1060: Object.create(null), NOT {} -- `hostname` is copied verbatim
    // from reporter payloads (same untrusted-input class as the `organization`
    // field XACA-0970 had to fix), so a machine legitimately or maliciously
    // named 'toString', 'constructor' or 'valueOf' would hit Object.prototype
    // on a plain-object lookup and read back TRUTHY while never having been
    // toggled -- permanently hiding that machine's cards with no way to
    // un-hide them (the toggle's `delete` on an inherited key is a no-op, so
    // it would latch). A null-prototype map has no inherited keys at all.
    let machineFilterState = Object.create(null);

    // ============================================================================
    // INITIALIZATION
    // ============================================================================

    document.addEventListener('DOMContentLoaded', async function() {
        console.log('[LCARS] Unified Dashboard initializing...');

        // Get dashboard ID from URL parameter (default to 'academy')
        const urlParams = new URLSearchParams(window.location.search);
        CONFIG.dashboardId = urlParams.get('dashboard') || 'academy';

        console.log('[LCARS] Loading dashboard:', CONFIG.dashboardId);

        // Load dashboard configuration FIRST
        await loadDashboardConfig();

        // Initialize Analytics Pages (sub-screen navigation for analytics section)
        if (window.LCARSAnalyticsPages) {
            LCARSAnalyticsPages.init({
                divisions: CONFIG.divisions,
                dashboardId: CONFIG.dashboardId
            });
        }

        // Configure kanban analytics with dashboard division filter
        if (window.LCARSAnalyticsKanban && LCARSAnalyticsKanban.setDivisions) {
            LCARSAnalyticsKanban.setDivisions(CONFIG.divisions);
        }

        // Configure knowledge analytics with dashboard division filter
        if (window.LCARSAnalyticsKnowledge && LCARSAnalyticsKnowledge.setDivisions) {
            LCARSAnalyticsKnowledge.setDivisions(CONFIG.divisions);
        }

        // Initialize LCARS core
        if (window.LCARS_CORE) {
            LCARS_CORE.init({
                candyOptions: { section: 'overview' }
            });
        }

        // Initialize Kiosk Mode (auto-rotation on idle) — gated on the
        // persisted enabled/disabled preference. LCARS_KIOSK.init() already
        // gates internally (XACA-1154-003, the fail-closed choke point),
        // but the check is repeated here for legibility at the call site —
        // defense in depth, not the source of truth.
        if (window.LCARS_KIOSK && LCARS_KIOSK.isEnabled()) {
            LCARS_KIOSK.init();
        }

        // XACA-1154-003: bind the KIOSK MODE preferences toggle
        // (#kiosk-mode-toggle, markup owned by subitem 004's PREFERENCES
        // block). checked === true means kiosk enabled. The element may be
        // absent (markup lands in a separate file not present in every
        // context, e.g. lcars-test.html, deliberately excluded from this
        // ticket) — a missing element or missing LCARS_KIOSK module must be
        // a clean no-op, never a thrown error that aborts dashboard init.
        var kioskModeToggle = document.getElementById('kiosk-mode-toggle');
        if (kioskModeToggle && window.LCARS_KIOSK) {
            kioskModeToggle.checked = LCARS_KIOSK.isEnabled();
            kioskModeToggle.addEventListener('change', function() {
                LCARS_KIOSK.setEnabled(kioskModeToggle.checked);
            });
        }

        // XACA-0989: Expand All / Collapse All control for the divisions
        // section -- wired once; #divisions-container's re-renders don't
        // touch it.
        if (window.LCARS_DIVISIONS) {
            const divisionsContainer = document.getElementById('divisions-container');
            const sectionHeader = divisionsContainer && divisionsContainer.previousElementSibling;
            if (sectionHeader) {
                window.LCARS_DIVISIONS.wireExpandCollapseAll(sectionHeader);
            }
        }

        // Fetch team configuration for avatar/org mapping
        await fetchTeamConfig();

        // Initial data fetch
        fetchFleetData();

        // Load dashboard links dynamically
        loadDashboardLinks();

        // Set up auto-refresh
        startRefreshTimer();

        // Update stardate and UTC clock (single 1 s tick)
        updateStardate();
        updateUtcClock();
        setInterval(function() {
            updateStardate();
            updateUtcClock();
        }, 1000);

        // Start "Last:" timer
        startLastSeenTimer();

        // Listen for refresh events
        document.addEventListener('lcars:refresh', function(ev) {
            lastRefreshPromise = fetchFleetData({ manual: !!(ev && ev.detail && ev.detail.manual) });
        });

        // XACA-1465-013: top-bar REFRESH pill. Dispatches lcars:refresh directly -- NOT
        // LCARS_CORE.sections.refresh(), whose animation step pulls `active` off the section
        // and replays the entry animation (resets CI/CD scroll + focus).
        var refreshPill = document.getElementById('fleet-refresh-pill');
        if (refreshPill) {
            refreshPill.addEventListener('click', activateManualRefresh);
            refreshPill.addEventListener('keydown', function(ev) {
                if (ev.key === 'Enter' || ev.key === ' ' || ev.key === 'Spacebar') {
                    ev.preventDefault();   // Space would otherwise scroll the page
                    activateManualRefresh();
                }
            });
        }

        // Listen for section change events to initialize admin panel
        document.addEventListener('lcars:sectionChange', function(e) {
            if (e.detail && e.detail.section === 'admin') {
                initDashboardsAdmin();
            }
        });

        // Listen for dashboard changes (e.g., reorder) to refresh sidebar links
        document.addEventListener('lcars:dashboardsChanged', function() {
            console.log('[LCARS] Dashboards changed, refreshing sidebar links...');
            loadDashboardLinks();
        });

        console.log('[LCARS] Unified Dashboard initialized');
    });

    // ============================================================================
    // DASHBOARD CONFIGURATION LOADING
    // ============================================================================

    /**
     * Load dashboard configuration from API and apply it to the page
     */
    // XACA-2014-023: a saved link or home-screen app can carry the id of a
    // dashboard that no longer exists. Without this the 404 only warned and the
    // page showed the UNFILTERED fleet under a generic title. Returns the id to
    // fall back to, or null when there is nothing to do.
    const DEFAULT_DASHBOARD_ID = 'academy';
    function dashboardFallbackId(status, dashboardId) {
        if (status !== 404 || dashboardId === DEFAULT_DASHBOARD_ID) return null;
        return DEFAULT_DASHBOARD_ID;
    }

    async function loadDashboardConfig() {
        try {
            const response = await fetch(CONFIG.apiBase + '/api/dashboards/' + CONFIG.dashboardId);
            if (!response.ok) {
                const fallbackId = dashboardFallbackId(response.status, CONFIG.dashboardId);
                if (fallbackId) {
                    console.warn('[LCARS] Dashboard "' + CONFIG.dashboardId +
                        '" no longer exists; showing "' + fallbackId + '"');
                    CONFIG.dashboardId = fallbackId;
                    // Heal the address so a bookmark re-saved from here is valid.
                    try {
                        const url = new URL(window.location.href);
                        url.searchParams.set('dashboard', fallbackId);
                        window.history.replaceState(null, '', url.toString());
                    } catch (e) { /* history unavailable: the fallback still applies */ }
                    return loadDashboardConfig();
                }
                console.warn('[LCARS] Dashboard not found, using defaults');
                return;
            }

            dashboardConfig = await response.json();
            console.log('[LCARS] Dashboard config loaded:', dashboardConfig);

            // Apply configuration
            applyDashboardConfig(dashboardConfig);

        } catch (error) {
            console.error('[LCARS] Failed to load dashboard config:', error);
        }
    }

    /**
     * Apply dashboard configuration to the page
     */
    function applyDashboardConfig(config) {
        // Set CONFIG values
        CONFIG.dashboardName = config.name || 'DASHBOARD';
        CONFIG.divisions = (config.divisions && config.divisions.length > 0) ? config.divisions : null;
        CONFIG.machines = (config.machines && config.machines.length > 0) ? config.machines : null;

        // Apply org color class to body
        const orgColor = config.org_color || 'lavender';
        document.body.className = 'org-color-' + orgColor;

        // Update page title
        document.title = 'LCARS - ' + config.name + ' Operations';

        // Update startup text
        const startupTitle = document.getElementById('startup-title');
        const startupSubtitle = document.getElementById('startup-subtitle');
        if (startupTitle) startupTitle.textContent = config.title || config.name.toUpperCase();
        if (startupSubtitle) startupSubtitle.textContent = config.subtitle || 'OPERATIONS MONITOR';

        // Update group-id
        const groupId = document.getElementById('group-id');
        if (groupId) groupId.textContent = config.name.toUpperCase();

        // Update title elements
        const titleFull = document.getElementById('title-full');
        const titleMedium = document.getElementById('title-medium');
        const titleShort = document.getElementById('title-short');
        if (titleFull) titleFull.textContent = (config.title || config.name.toUpperCase()) + ' OPERATIONS';
        if (titleMedium) titleMedium.textContent = config.name.toUpperCase() + ' OPS';
        if (titleShort) titleShort.textContent = config.name.toUpperCase();

        // Show/hide the ADMIN pill (only for the 'all' dashboard).
        // XACA-0963 moved it from the vertical sidebar into the top utility bar;
        // the ALL-FLEET-only rule is unchanged, only the element moved.
        const adminBtn = document.querySelector('.admin-pill');
        if (adminBtn) {
            adminBtn.style.display = (CONFIG.dashboardId === 'all') ? '' : 'none';
        }
        // No bottom-border transfer here: ENGINES sits below ADMIN, is always
        // visible, and owns the terminating black bar in CSS. Transferring the
        // border to SETTINGS (as this did) drew it in the middle of the stack.

        // If not on 'all' dashboard and ADMIN section would be shown, switch to OVERVIEW
        if (CONFIG.dashboardId !== 'all') {
            // Check if saved section in localStorage is 'admin'
            const savedSection = localStorage.getItem('lcars-section');
            if (savedSection === 'admin') {
                // Clear it so LCARS_CORE doesn't try to load admin
                localStorage.setItem('lcars-section', 'overview');
            }

            // Also switch section if already initialized and on admin
            if (window.LCARS_CORE && LCARS_CORE.sections && LCARS_CORE.state && LCARS_CORE.state.currentSection === 'admin') {
                LCARS_CORE.sections.switchSection('overview');
            }
        }

        // Populate dashboard dropdown in settings
        populateDashboardDropdown();
    }

    /**
     * Populate the dashboard dropdown in settings
     * Filters based on visible_dashboards config (same logic as sidebar)
     */
    function populateDashboardDropdown() {
        const select = document.getElementById('dashboard-select');
        if (!select || allDashboards.length === 0) return;

        // Find current dashboard and ALL FLEET dashboard for visibility settings
        const currentDashboard = allDashboards.find(d => d.id === CONFIG.dashboardId);
        const allFleetDashboard = allDashboards.find(d => d.id === 'all');
        const showAllFleetOn = allFleetDashboard ? (allFleetDashboard.show_all_fleet_on || []) : [];
        const visibleDashboards = currentDashboard ? currentDashboard.visible_dashboards : null;

        // Filter dashboards to show (same logic as sidebar)
        const dashboardsToShow = allDashboards.filter(function(d) {
            // Always show the current dashboard
            if (d.id === CONFIG.dashboardId) return true;

            // If current dashboard has visible_dashboards defined, use it
            if (visibleDashboards && Array.isArray(visibleDashboards)) {
                return visibleDashboards.includes(d.id);
            }

            // Default behavior: handle 'all' dashboard visibility via show_all_fleet_on
            if (d.id === 'all') {
                return CONFIG.dashboardId === 'all' || showAllFleetOn.includes(CONFIG.dashboardId);
            }

            // Show all other dashboards by default
            return true;
        });

        select.innerHTML = dashboardsToShow.map(function(d) {
            const selected = d.id === CONFIG.dashboardId ? ' selected' : '';
            // XACA-0416 (review finding 1): d.id and d.name come from
            // POST /api/dashboards, which sits on the SAME requireApiKey tier as
            // /api/team-register and stores these with presence-only validation --
            // so they are exactly as untrusted as the session.* fields this ticket
            // already escapes. d.id lands in a QUOTED ATTRIBUTE that is also a URL
            // query parameter: encodeURIComponent first (correct for the URL layer,
            // and the identity function for the slug-shaped ids in use), then
            // escapeAttr for the attribute layer -- escapeHtml would be a false fix
            // here because it leaves `"` untouched. d.name is ELEMENT CONTENT ->
            // escapeHtml. String(d.name || '') because .toUpperCase() on a missing
            // name would throw and blank the whole dropdown.
            return '<option value="lcars-dashboard.html?dashboard=' + escapeAttr(encodeURIComponent(d.id)) + '"' + selected + '>' + escapeHtml(String(d.name || '').toUpperCase()) + '</option>';
        }).join('');

        select.onchange = function() {
            window.location.href = this.value;
        };
    }

    // ============================================================================
    // DATA FETCHING
    // ============================================================================

    // Single owner of the automatic-refresh interval: clear-then-set, so a restart can
    // never leave two intervals running.
    function startRefreshTimer() {
        if (refreshTimer) clearInterval(refreshTimer);
        refreshTimer = setInterval(function() { fetchFleetData(); }, CONFIG.refreshInterval);
    }

    let manualRefreshBusy = false;
    let refreshConfirmTimer = null;
    // XACA-1465-020: brief visible result on the pill. aria-label stays "Refresh now" (stable);
    // no extra live region is added (the page has none for this, and the 60 s tick must stay quiet).
    function setRefreshPillText(text) {
        const pill = document.getElementById('fleet-refresh-pill');
        if (pill) pill.textContent = text;
    }
    function cancelRefreshConfirm() {
        if (refreshConfirmTimer) { clearTimeout(refreshConfirmTimer); refreshConfirmTimer = null; }
        setRefreshPillText('REFRESH');
    }
    async function activateManualRefresh() {
        if (manualRefreshBusy) return;   // double-activation while in flight is ignored
        manualRefreshBusy = true;
        cancelRefreshConfirm();          // a click during the confirmation starts fresh
        const pill = document.getElementById('fleet-refresh-pill');
        if (pill) {
            pill.setAttribute('aria-busy', 'true');
            pill.setAttribute('aria-disabled', 'true');
        }
        let ok = false;
        try {
            // The lcars:refresh listener forwards detail.manual into fetchFleetData({ manual })
            // and records its promise in lastRefreshPromise (dispatch is synchronous).
            lastRefreshPromise = null;
            document.dispatchEvent(new CustomEvent('lcars:refresh', { detail: { manual: true } }));
            if (lastRefreshPromise) ok = (await lastRefreshPromise.catch(function() { return false; })) === true;
        } finally {
            manualRefreshBusy = false;
            if (pill) {
                pill.removeAttribute('aria-busy');
                pill.removeAttribute('aria-disabled');
                setRefreshPillText(ok ? 'REFRESHED' : 'REFRESH FAILED');
                refreshConfirmTimer = setTimeout(function() {
                    refreshConfirmTimer = null;
                    setRefreshPillText('REFRESH');
                }, 1500);
            }
            startRefreshTimer();   // next automatic tick is a full interval away
        }
    }
    let lastRefreshPromise = null;

    async function fetchFleetData(opts) {
        const manual = !!(opts && opts.manual === true);
        // XACA-1388: CI/CD section refreshes on this cycle ONLY while it is the visible
        // section. Kept outside the try so a /api/fleet failure doesn't freeze CI data.
        // LCARSCICD.refresh() never throws or rejects; it is not awaited on purpose.
        if (window.LCARSCICD && window.LCARS_CORE && LCARS_CORE.sections &&
            LCARS_CORE.sections.active === 'cicd') {
            window.LCARSCICD.refresh(manual ? { force: true } : undefined);
        }
        try {
            const response = await fetch(CONFIG.apiBase + '/api/fleet');
            if (!response.ok) {
                throw new Error('HTTP ' + response.status + ': ' + response.statusText);
            }
            fleetData = await response.json();
            // XACA-1393-004: accessories[] rides on the same payload; render is
            // never-throw and independent of the team/machine filter.
            if (window.LCARSAccessories) window.LCARSAccessories.render(fleetData);
            await Promise.all([fetchBackupStatus(), fetchWorkingItems()]);
            const filteredData = filterData(fleetData);
            renderDashboard(filteredData);
            updateConnectionStatus(true);

            // Refresh analytics charts when analytics section is active.
            // The analytics modules self-initialize on section switch but have no
            // internal timer — so the main refresh cycle is responsible for keeping
            // them current. Only call refresh() when analytics is visible to avoid
            // unnecessary API calls on other sections.
            const activeSection = window.LCARS_CORE && LCARS_CORE.sections && LCARS_CORE.sections.active;
            if (activeSection === 'analytics') {
                if (typeof LCARSAnalyticsKanban !== 'undefined') {
                    LCARSAnalyticsKanban.refresh();
                }
                if (typeof LCARSAnalyticsFleet !== 'undefined') {
                    LCARSAnalyticsFleet.refresh();
                }
                if (typeof LCARSAnalyticsKnowledge !== 'undefined') {
                    LCARSAnalyticsKnowledge.refresh();
                }
            }
            return true;
        } catch (error) {
            console.error('[LCARS] Failed to fetch fleet data:', error);
            updateConnectionStatus(false);
            return false;   // XACA-1465-020: lets the REFRESH pill report the outcome
        }
    }

    async function fetchBackupStatus() {
        try {
            const response = await fetch(CONFIG.apiBase + '/api/backup-status');
            if (response.ok) {
                backupStatus = await response.json();
            }
        } catch (error) {
            console.log('[LCARS] Could not fetch backup status:', error);
            backupStatus = null;
        }
    }

    async function fetchWorkingItems() {
        try {
            const response = await fetch(CONFIG.apiBase + '/api/working-items');
            if (response.ok) {
                workingItems = await response.json();
            }
        } catch (error) {
            console.log('[LCARS] Could not fetch working items:', error);
            workingItems = null;
        }
    }

    /**
     * Fetch team configuration for dynamic organization mapping
     * Teams are auto-discovered from kanban board files
     */
    async function fetchTeamConfig() {
        try {
            const response = await fetch(CONFIG.apiBase + '/api/team-config');
            if (response.ok) {
                teamConfig = await response.json();
                console.log('[LCARS] Team config loaded:', Object.keys(teamConfig.teams).length, 'teams');
                buildDivisionToTeamMap();
            }
        } catch (error) {
            console.warn('[LCARS] Could not fetch team config, using defaults:', error.message);
        }
    }

    /**
     * Build mapping from fleet division keys to registered team keys.
     * Handles naming mismatches:
     *   fleet "freelance-app" → registered "freelance-acme-app"
     *   fleet "legal" → registered "legal-coparenting"
     *   fleet "medical" → registered "medical-general"
     */
    function buildDivisionToTeamMap() {
        divisionToTeamMap = {};
        if (!teamConfig || !teamConfig.teams) return;

        for (var teamId in teamConfig.teams) {
            // Direct mapping: teamId IS the division key for simple cases
            divisionToTeamMap[teamId] = teamId;

            // freelance-<client>-<project> → also map freelance-<project>
            // (never shadows a registered team id of the same name)
            if (/^freelance-[^-]+-.+/.test(teamId)) {
                var aliasKey = 'freelance-' + teamId.split('-').slice(2).join('-');
                if (!teamConfig.teams[aliasKey]) {
                    divisionToTeamMap[aliasKey] = teamId;
                }
            }
            // legal-X → also map "legal" (single project)
            else if (teamId.indexOf('legal-') === 0) {
                divisionToTeamMap['legal'] = teamId;
            }
            // medical-X → also map "medical" (single project)
            else if (teamId.indexOf('medical-') === 0) {
                divisionToTeamMap['medical'] = teamId;
            }
        }
        console.log('[LCARS] Division-to-team map built:', Object.keys(divisionToTeamMap).length, 'mappings');
    }

    function filterData(data) {
        if (!data || !data.fleet) return data;

        // If no division filter AND no machine filter, return data as-is
        if (!CONFIG.divisions && !CONFIG.machines) {
            return data;
        }

        const fleet = data.fleet;
        const filteredDivisions = {};
        let filteredTotalSessions = 0;

        // Filter by divisions if configured
        for (const divisionName in fleet.divisions || {}) {
            // If divisions filter is set, check if this division is included
            if (CONFIG.divisions && !CONFIG.divisions.includes(divisionName.toLowerCase())) {
                continue;
            }
            filteredDivisions[divisionName] = fleet.divisions[divisionName];
            filteredTotalSessions += fleet.divisions[divisionName].total_sessions || 0;
        }

        // Filter machines
        let filteredMachines = (fleet.machines || []).map(function(machine) {
            let filteredSessions = machine.sessions || [];

            // Filter sessions by division if configured
            if (CONFIG.divisions) {
                filteredSessions = filteredSessions.filter(function(session) {
                    return CONFIG.divisions.includes((session.division || '').toLowerCase());
                });
            }

            return Object.assign({}, machine, {
                sessions: filteredSessions,
                session_count: filteredSessions.length
            });
        });

        // Filter by machine IDs if configured
        if (CONFIG.machines) {
            filteredMachines = filteredMachines.filter(function(machine) {
                return CONFIG.machines.includes(machine.machine_id);
            });
        }

        // Remove machines with no sessions (after filtering)
        filteredMachines = filteredMachines.filter(function(machine) {
            return machine.session_count > 0;
        });

        const onlineMachines = filteredMachines.filter(function(m) { return m.status === 'online'; }).length;
        const offlineMachines = filteredMachines.filter(function(m) { return m.status === 'offline'; }).length;

        return {
            fleet: {
                total_machines: filteredMachines.length,
                online_machines: onlineMachines,
                offline_machines: offlineMachines,
                total_sessions: filteredTotalSessions,
                divisions: filteredDivisions,
                machines: filteredMachines
            },
            last_update: data.last_update,
            activityLog: data.activityLog
        };
    }

    // ============================================================================
    // RENDERING
    // ============================================================================

    function renderDashboard(data) {
        if (!data || !data.fleet) {
            console.warn('[LCARS] No fleet data to render');
            return;
        }

        const fleet = data.fleet;
        const lastUpdate = data.last_update;

        // Update summary cards
        updateElement('total-machines', fleet.total_machines || 0);
        updateElement('online-machines', fleet.online_machines || 0);
        updateElement('offline-machines', fleet.offline_machines || 0);
        updateElement('total-sessions', fleet.total_sessions || 0);
        updateElement('last-update', formatTimestamp(lastUpdate));

        // Update LCARS candy pills
        if (window.LCARS_CORE && LCARS_CORE.candy) {
            LCARS_CORE.candy.updateData({
                totalMachines: fleet.total_machines || 0,
                onlineMachines: fleet.online_machines || 0,
                offlineMachines: fleet.offline_machines || 0,
                totalSessions: fleet.total_sessions || 0
            });
        }

        // Cache machine data
        cachedMachineData = fleet.machines || [];
        cachedDivisions = fleet.divisions;

        // Render each section independently so one failure doesn't block others
        try { renderDivisions(fleet.divisions); }
        catch (e) { console.error('[LCARS] renderDivisions error:', e); }

        try { renderMachines(fleet.machines); }
        catch (e) { console.error('[LCARS] renderMachines error:', e); }

        try { renderActivityLog(data.activityLog || []); }
        catch (e) { console.error('[LCARS] renderActivityLog error:', e); }
    }

    function renderOrganizationNav(sortedOrgs, organizationGroups) {
        const navContainer = document.getElementById('organization-nav');
        if (!navContainer) return;

        navContainer.innerHTML = '';

        sortedOrgs.forEach(function(orgName) {
            const divisionCount = organizationGroups[orgName].length;
            const totalSessions = organizationGroups[orgName].reduce(function(sum, item) {
                return sum + item[1].total_sessions;
            }, 0);

            const navButton = document.createElement('button');
            navButton.className = 'org-nav-button ' + getGroupColor(orgName);
            // textContent, not innerHTML: orgName arrives from the `organization`
            // field of /api/team-register's body, validated for presence only, so
            // innerHTML made this an injection sink for any API-key holder.
            // (XACA-0970, review gate.)
            const navName = document.createElement('span');
            navName.className = 'org-nav-name';
            navName.textContent = orgName;
            navButton.appendChild(navName);

            const navStats = document.createElement('span');
            navStats.className = 'org-nav-stats';
            navStats.textContent = divisionCount + ' Divisions • ' + totalSessions + ' Sessions';
            navButton.appendChild(navStats);

            navButton.onclick = function() {
                if (window.LCARS_CORE && LCARS_CORE.sections) {
                    LCARS_CORE.sections.switchSection('organizations');
                }
                setTimeout(function() {
                    const targetId = 'org-' + orgName.toLowerCase().replace(/\s+/g, '-');
                    const targetElement = document.getElementById(targetId);
                    if (targetElement) {
                        targetElement.scrollIntoView({ behavior: 'smooth', block: 'start' });
                    }
                }, 150);
            };

            navContainer.appendChild(navButton);
        });
    }

    // XACA-1062: given a machine's last-reported `status`, returns the
    // human-readable status word used in both the stat line and the
    // aria-label. 'warning' is a real third status (a machine that IS
    // still reporting but flagged degraded) and must never collapse into
    // 'offline' -- see the XACA-1062 plan doc's "warning is not offline"
    // design note. Any status this build doesn't recognize falls back to
    // 'Offline' (fail toward "treat the count as stale", not toward
    // "assume the machine is fine").
    function machineStatusLabel(status) {
        switch (status) {
            case 'online': return 'Online';
            case 'warning': return 'Warning';
            default: return 'Offline';
        }
    }

    // XACA-1062: single source of truth for the MACHINES nav button's stat
    // text, called from BOTH renderMachineFilterNav() (first paint) and
    // updateMachineNavStats() (every applyMachineFilter() pass) so the two
    // sites can never disagree. `cardCount` is the number of rendered
    // '.team-card[data-machine-host]' nodes for this host -- meaningful
    // only for an ONLINE machine, since the server excludes non-online
    // machines' sessions from the `divisions` tree entirely, so a
    // non-online machine's cardCount is always 0 regardless of how many
    // sessions it actually has (that's the bug this ticket fixes -- see
    // plan doc Summary). For a non-online machine we show the LAST-KNOWN
    // session_count instead, but always paired with the status word:
    // session_count on the machine record is what that machine last
    // reported, not what's currently on screen, and showing it bare would
    // just trade one misleading number ("0 Teams") for another (a stale
    // count presented as if it were live).
    function machineNavStatText(status, sessionCount, cardCount) {
        if (status === 'online') {
            return cardCount + (cardCount === 1 ? ' Team' : ' Teams');
        }
        const count = sessionCount || 0;
        return machineStatusLabel(status).toUpperCase() + ' · ' + count;
    }

    // XACA-1062: aria-label text for the MACHINES nav button. Sighted users
    // get the status from the stat line's text/colour (see XACA-1062-002
    // for the styling); without this, assistive tech only ever heard
    // "Toggle team cards for <name>" with no way to learn the machine is
    // offline (or warning) -- requirement 3 of the XACA-1062 plan doc.
    function machineNavAriaLabel(displayName, status, sessionCount) {
        const statusWord = machineStatusLabel(status);
        if (status === 'online') {
            return 'Toggle team cards for ' + displayName + ' (' + statusWord + ')';
        }
        const count = sessionCount || 0;
        return 'Toggle team cards for ' + displayName + ' (' + statusWord + ', last known ' +
            count + (count === 1 ? ' session' : ' sessions') + ')';
    }

    // XACA-1060: MACHINES filter bar. One multi-select toggle button per
    // fleet.machines[] entry, independent of the ORGANIZATIONS nav above
    // (that one is single-target scroll-to; this one show/hides team cards
    // in place). Built fresh every render pass -- like renderOrganizationNav,
    // it does not try to diff against the previous pass's buttons.
    function renderMachineFilterNav(machines) {
        const navContainer = document.getElementById('machine-nav');
        if (!navContainer) return;

        navContainer.innerHTML = '';

        const sortedMachines = (machines || []).slice().sort(function(a, b) {
            const nameA = (a.nickname || a.system_name || a.hostname || '').toLowerCase();
            const nameB = (b.nickname || b.system_name || b.hostname || '').toLowerCase();
            return nameA.localeCompare(nameB);
        });

        sortedMachines.forEach(function(machine) {
            const host = machine.hostname;
            if (!host) return; // nothing on a card could ever match this button

            const displayName = machine.nickname || machine.system_name || machine.hostname;
            const isDisabled = !!machineFilterState[host];
            const status = machine.status || 'offline';
            // XACA-1062-012: Number(...) || 0 here MIRRORS the identical
            // coercion updateMachineNavStats() applies when reading the value
            // back off the dataset. The two sites agree today regardless,
            // because the server derives session_count as (sessions||[]).length
            // and it is therefore always a number -- but that is a property of
            // server.js, not of this file. Coercing at BOTH ends makes the
            // "these two call sites cannot disagree" claim structural rather
            // than contingent on a provenance this module does not control.
            const sessionCount = Number(machine.session_count) || 0;

            const navButton = document.createElement('button');
            navButton.type = 'button';
            navButton.className = 'machine-nav-button status-' + status + (isDisabled ? ' disabled' : '');
            navButton.dataset.machineHost = host;
            // XACA-1062: status/session_count are carried on the button so
            // updateMachineNavStats() can recompute the identical stat text
            // and aria-label without re-deriving them.
            //
            // XACA-1062-011: to be accurate about the alternative -- the
            // module-scoped `cachedMachineData` (declared at the top of this
            // IIFE, assigned from fleet.machines before renderDivisions runs,
            // and already used for hostname lookups elsewhere in this file) IS
            // in scope there. The choice was NOT "dataset vs. a cache that
            // doesn't exist"; it was "dataset vs. re-finding this record in
            // the cache". Dataset wins on two counts: it is O(1) per button
            // instead of an O(machines) .find() per button per refresh, and it
            // binds each button to the EXACT record that built it rather than
            // to whatever currently matches its hostname -- so a mid-flight
            // poll that replaces cachedMachineData cannot make a button's
            // stat disagree with the name rendered beside it.
            //
            // The ceiling is worth knowing: dataset values are strings, so
            // anything richer than a primitive (or anything needing the whole
            // record) should read cachedMachineData rather than widen this.
            navButton.dataset.machineStatus = status;
            navButton.dataset.machineSessionCount = String(sessionCount);
            navButton.setAttribute('aria-pressed', isDisabled ? 'false' : 'true');
            // setAttribute (not innerHTML) -- not a markup sink, so this is safe
            // even though displayName is untrusted (see textContent note below).
            navButton.setAttribute('aria-label', machineNavAriaLabel(displayName, status, sessionCount));

            // textContent, not innerHTML: hostname/nickname arrive from reporter
            // payloads, same untrusted-input class as the `organization` field
            // XACA-0970 had to fix in renderOrganizationNav above -- an
            // injection sink here would be the exact same bug in a new spot.
            const navName = document.createElement('span');
            navName.className = 'machine-nav-name';
            navName.textContent = displayName;
            navButton.appendChild(navName);

            const navStats = document.createElement('span');
            navStats.className = 'machine-nav-stats';
            // XACA-1060/XACA-1062: cardCount is always 0 here, not the real
            // number -- team cards for this poll haven't been created yet at
            // this call site (renderDivisions calls this BEFORE building
            // division panels, mirroring renderOrganizationNav's call site).
            // applyMachineFilter(), wired at the tail of renderDivisions
            // inside the SAME synchronous render pass (see endRenderPass()
            // below), calls updateMachineNavStats() to fill in the real
            // count before the browser ever gets a chance to paint this.
            // Routing through machineNavStatText() even at this placeholder
            // stage means a non-online machine's FIRST paint already reads
            // e.g. "OFFLINE · 44" instead of a "0 Teams" placeholder that
            // updateMachineNavStats() would otherwise have to overwrite a
            // moment later -- there is no placeholder text for that case.
            navStats.textContent = machineNavStatText(status, sessionCount, 0);
            navButton.appendChild(navStats);

            navButton.onclick = function() {
                toggleMachineFilter(host);
            };

            navContainer.appendChild(navButton);
        });
    }

    // XACA-1060: flips one host's membership in the disabled set and
    // re-applies the filter immediately -- no full renderDivisions() re-run,
    // since the cards/chips/panels already exist and only need hidden
    // toggled + stats recomputed.
    function toggleMachineFilter(hostname) {
        if (!hostname) return;
        if (machineFilterState[hostname]) {
            delete machineFilterState[hostname];
        } else {
            machineFilterState[hostname] = true;
        }
        applyMachineFilter();
    }

    // XACA-1060: refreshes each MACHINES nav button's disabled class,
    // aria-pressed, and live team-card count. The count is the TOTAL number
    // of team cards rendered for that host, independent of that host's own
    // filter state (so a filtered-off machine still shows an honest count of
    // what enabling it would reveal) -- but it does live under
    // #divisions-container, so it's still 0 for a poll where nothing has
    // rendered yet.
    function updateMachineNavStats() {
        const navContainer = document.getElementById('machine-nav');
        if (!navContainer) return;
        const divisionsContainer = document.getElementById('divisions-container');

        const buttons = navContainer.querySelectorAll('.machine-nav-button[data-machine-host]');
        for (let i = 0; i < buttons.length; i++) {
            const btn = buttons[i];
            const host = btn.dataset.machineHost;
            let count = 0;
            if (divisionsContainer) {
                const cards = divisionsContainer.querySelectorAll('.team-card[data-machine-host]');
                for (let c = 0; c < cards.length; c++) {
                    if (cards[c].dataset.machineHost === host) count++;
                }
            }
            // XACA-1062: status/session_count ride along on the button's own
            // dataset, stashed there by renderMachineFilterNav() at first
            // paint (see the comment on that dataset assignment for why the
            // dataset is preferred over re-finding the record in the
            // module-scoped cachedMachineData, which IS reachable from here --
            // XACA-1062-011 corrected an earlier claim that it was not).
            // Reading them back here is what keeps these two call sites from
            // ever disagreeing: both derive from one write, not from two
            // independent lookups that could drift apart between polls.
            const status = btn.dataset.machineStatus || 'offline';
            const sessionCount = Number(btn.dataset.machineSessionCount) || 0;

            const statsEl = btn.querySelector('.machine-nav-stats');
            if (statsEl) {
                statsEl.textContent = machineNavStatText(status, sessionCount, count);
            }

            // aria-label refreshed alongside aria-pressed below -- same
            // reasoning as XACA-1060's existing aria-pressed refresh: this
            // function runs on every applyMachineFilter() pass, so a stale
            // aria-label from first paint would otherwise never update.
            const nameEl = btn.querySelector('.machine-nav-name');
            const displayName = nameEl ? nameEl.textContent : host;
            btn.setAttribute('aria-label', machineNavAriaLabel(displayName, status, sessionCount));

            const isDisabled = !!machineFilterState[host];
            btn.classList.toggle('disabled', isDisabled);
            btn.setAttribute('aria-pressed', isDisabled ? 'false' : 'true');
        }
    }

    // XACA-1060: applies machineFilterState to the already-rendered DOM.
    // Uses the `hidden` ATTRIBUTE, never style.display and never an ad-hoc
    // class -- wireDivisionToggle() in shared/js/lcars-division-collapse.js
    // (XACA-0989) already owns style.display on '.chip-row' and
    // '.teams-grid' themselves (the CONTAINERS), so this only ever sets
    // `hidden` on the individual CHILDREN of those containers (cards, chips,
    // avatar thumbs) plus the division/organization panels one level up.
    // Two different mechanisms on two different levels of the tree -- they
    // don't fight because neither one touches the element the other owns.
    function applyMachineFilter() {
        const divisionsContainer = document.getElementById('divisions-container');
        if (!divisionsContainer) return;

        // 1. Expanded-view team cards.
        const cards = divisionsContainer.querySelectorAll('.team-card[data-machine-host]');
        for (let i = 0; i < cards.length; i++) {
            cards[i].hidden = !!machineFilterState[cards[i].dataset.machineHost];
        }

        // 2. Collapsed-view chips -- same rule, so the chip row filters
        // identically to the expanded grid it stands in for.
        const chips = divisionsContainer.querySelectorAll('.chip-row > *[data-machine-host]');
        for (let j = 0; j < chips.length; j++) {
            chips[j].hidden = !!machineFilterState[chips[j].dataset.machineHost];
        }

        // 2b. Division avatar-grid thumbnails (XACA-1060-006) -- tagged with
        // the same per-host granularity as the card/chip split.
        const avatars = divisionsContainer.querySelectorAll('.org-avatar-thumb[data-machine-host]');
        for (let k = 0; k < avatars.length; k++) {
            avatars[k].hidden = !!machineFilterState[avatars[k].dataset.machineHost];
        }

        // 3. Division panels, hidden when their visible card count is zero --
        // and their filtered session-count stat recomputed to match. This is
        // a literal "zero visible cards -> hidden" rule: it also hides a
        // division whose only teams were hostless (already dropped from the
        // DOM entirely up in createDivisionPanel/splitTeamByHost) regardless
        // of whether the MACHINES filter is what caused it -- there's nothing
        // useful to show either way.
        const panels = divisionsContainer.querySelectorAll('.division-container');
        for (let p = 0; p < panels.length; p++) {
            const panel = panels[p];
            const panelCards = panel.querySelectorAll('.team-card[data-machine-host]');
            let visibleCardCount = 0;
            let visibleSessionCount = 0;
            for (let c2 = 0; c2 < panelCards.length; c2++) {
                if (!panelCards[c2].hidden) {
                    visibleCardCount++;
                    visibleSessionCount += parseInt(panelCards[c2].dataset.sessionCount, 10) || 0;
                }
            }
            panel.hidden = (visibleCardCount === 0);

            // Preserve '.division-toggle-icon': wireDivisionToggle() (XACA-0989)
            // requires that span to exist and writes the chevron glyph into it
            // every render pass. Rewrite only the dedicated
            // '.division-stats-count' text span added in createDivisionPanel
            // for exactly this purpose -- never '.division-stats.textContent',
            // which would delete the icon span and silently kill collapse.
            const statsCountEl = panel.querySelector('.division-stats-count');
            if (statsCountEl) {
                statsCountEl.textContent = visibleSessionCount + (visibleSessionCount === 1 ? ' Session' : ' Sessions');
            }
        }

        // 4. Organization panels, hidden when every division inside them is
        // hidden; count re-summed from the divisions' own (already-updated)
        // filtered stat above rather than re-walking data.projects.
        const orgPanels = divisionsContainer.querySelectorAll('.organization-panel');
        let visibleOrgPanelCount = 0;
        for (let o = 0; o < orgPanels.length; o++) {
            const orgPanel = orgPanels[o];
            const orgDivisions = orgPanel.querySelectorAll('.division-container');
            let visibleDivisionCount = 0;
            let orgVisibleSessions = 0;
            for (let d2 = 0; d2 < orgDivisions.length; d2++) {
                if (!orgDivisions[d2].hidden) {
                    visibleDivisionCount++;
                    const dCountEl = orgDivisions[d2].querySelector('.division-stats-count');
                    if (dCountEl) {
                        orgVisibleSessions += parseInt(dCountEl.textContent, 10) || 0;
                    }
                }
            }
            orgPanel.hidden = (visibleDivisionCount === 0);
            if (!orgPanel.hidden) visibleOrgPanelCount++;

            const orgCountEl = orgPanel.querySelector('.organization-count');
            if (orgCountEl) {
                orgCountEl.textContent = orgVisibleSessions + ' Sessions';
            }
        }

        // 4b. XACA-1060-017: when the MACHINES filter hides every org panel,
        // the container would otherwise go visually blank -- indistinguishable
        // from a broken page. This is deliberately a SEPARATE element/class
        // from CONFIG.emptyMessage's '.empty-message' (the "server sent zero
        // divisions" case in renderDivisions, which returns before this
        // function's body even runs and rebuilds no org panels at all) so the
        // two states are never confusable and never collide in the DOM.
        // Only relevant when there WERE org panels to filter -- an org-less
        // poll is already handled by renderDivisions' own empty-message path.
        // Re-derived every call (both the poll re-render tail call and the
        // per-click toggleMachineFilter() call), so it survives
        // renderDivisions() wiping '#divisions-container' each pass and never
        // leaves a stale message once a panel becomes visible again.
        let filterEmptyMessageEl = divisionsContainer.querySelector('.machine-filter-empty-message');
        if (orgPanels.length > 0 && visibleOrgPanelCount === 0) {
            if (!filterEmptyMessageEl) {
                filterEmptyMessageEl = document.createElement('p');
                filterEmptyMessageEl.className = 'empty-message machine-filter-empty-message';
                divisionsContainer.appendChild(filterEmptyMessageEl);
            }
            filterEmptyMessageEl.textContent = 'All machines filtered out — re-enable a machine above to see teams';
        } else if (filterEmptyMessageEl) {
            filterEmptyMessageEl.remove();
        }

        // 5. Nav button disabled class / aria-pressed / live team count.
        updateMachineNavStats();
    }

    function renderDivisions(divisions) {
        const container = document.getElementById('divisions-container');
        // XACA-0989-019: beginRenderPass()/endRenderPass() must bracket the
        // ENTIRE render pass, including this early "no container" exit --
        // not just the body below it. Before this fix, a missing container
        // returned before beginRenderPass() ever ran, so the PREVIOUS pass's
        // controllers array was left in place, still registered against
        // whatever nodes it pointed at (now potentially detached, since a
        // container going missing usually means the DOM around it changed).
        // A later notifyStateChange() (e.g. from a toggle click elsewhere)
        // would then call applyState() against those stale controllers.
        if (window.LCARS_DIVISIONS) window.LCARS_DIVISIONS.beginRenderPass();
        if (!container) {
            if (window.LCARS_DIVISIONS) window.LCARS_DIVISIONS.endRenderPass();
            return;
        }

        container.innerHTML = '';

        if (!divisions || Object.keys(divisions).length === 0) {
            container.innerHTML = '<p class="empty-message">' + CONFIG.emptyMessage + '</p>';
            if (window.LCARS_DIVISIONS) window.LCARS_DIVISIONS.endRenderPass();
            return;
        }

        const organizationGroups = {};

        for (const divisionName in divisions) {
            const orgGroup = getOrganizationGroup(divisionName);
            if (!organizationGroups[orgGroup]) {
                organizationGroups[orgGroup] = [];
            }
            organizationGroups[orgGroup].push([divisionName, divisions[divisionName]]);
        }

        const sortedOrgs = Object.keys(organizationGroups).sort();
        renderOrganizationNav(sortedOrgs, organizationGroups);
        // XACA-1060: builds the MACHINES nav buttons themselves; their live
        // team counts are placeholders here (cards don't exist yet this
        // pass) and get filled in by applyMachineFilter() below, inside the
        // same synchronous pass, before this ever paints.
        renderMachineFilterNav(cachedMachineData);

        sortedOrgs.forEach(function(orgName) {
            const orgContainer = document.createElement('div');
            orgContainer.className = 'organization-panel ' + getGroupColor(orgName);
            orgContainer.id = 'org-' + orgName.toLowerCase().replace(/\s+/g, '-');

            const totalSessions = organizationGroups[orgName].reduce(function(sum, item) {
                return sum + item[1].total_sessions;
            }, 0);

            const orgHeader = document.createElement('div');
            orgHeader.className = 'organization-header';
            // textContent, not innerHTML -- same untrusted `organization` field as the
            // nav button above. (XACA-0970, review gate.)
            const orgTitle = document.createElement('span');
            orgTitle.className = 'organization-title';
            orgTitle.textContent = orgName;
            orgHeader.appendChild(orgTitle);

            const orgCount = document.createElement('span');
            orgCount.className = 'organization-count';
            orgCount.textContent = totalSessions + ' Sessions';
            orgHeader.appendChild(orgCount);
            // XACA-0970-012: the UNKNOWN heading carries its own remediation.
            // All of the policy lives in the shared module -- see decorateHeading().
            if (window.LCARS_ORG && window.LCARS_ORG.decorateHeading) {
                window.LCARS_ORG.decorateHeading(orgHeader, orgName);
            }
            orgContainer.appendChild(orgHeader);

            const sortedDivisions = organizationGroups[orgName].sort(function(a, b) {
                const priorityA = getDivisionPriority(a[0]);
                const priorityB = getDivisionPriority(b[0]);
                if (priorityA !== priorityB) return priorityA - priorityB;
                return getDivisionTitle(a[0]).localeCompare(getDivisionTitle(b[0]));
            });

            sortedDivisions.forEach(function(item) {
                const divisionPanel = createDivisionPanel(item[0], item[1]);
                orgContainer.appendChild(divisionPanel);
            });

            container.appendChild(orgContainer);
        });

        // XACA-1060: re-apply the MACHINES filter now that this pass's cards,
        // chips, and avatar thumbs all exist -- must run BEFORE endRenderPass()
        // reads the controllers array (division/organization panel `hidden`
        // state and the nav buttons' live counts all need to be correct
        // before that pass is considered final), but stays INSIDE the
        // beginRenderPass()/endRenderPass() bracket per XACA-0989-019: that
        // bracket must span the entire pass, not just the parts unrelated to
        // this feature.
        applyMachineFilter();

        // XACA-0989: refresh the Expand All / Collapse All label now that
        // this pass's division set (and each panel's initial paint) is final.
        if (window.LCARS_DIVISIONS) window.LCARS_DIVISIONS.endRenderPass();
    }

    // XACA-1060: a team bucket is keyed server-side on (division, project,
    // team) -- machine is NOT part of that identity, so a team running on
    // two machines (e.g. an LCARS terminal migrated m3pro -> m4-mini mid-
    // flight, or genuinely dual-homed) collapses into one misleading card
    // that can only show one machine's data. Machine attribution IS present
    // client-side on data.sessions[].hostname and data.lcars_service.hostname
    // -- these two helpers pull that attribution out and use it to fan a
    // single bucket into one card per machine. Pure/DOM-free by design so
    // they're independently testable against a saved /api/fleet payload.
    function getTeamHosts(teamData) {
        const hosts = {};
        if (teamData) {
            const sessions = teamData.sessions;
            if (sessions) {
                for (let i = 0; i < sessions.length; i++) {
                    const h = sessions[i] && sessions[i].hostname;
                    if (h) hosts[h] = true;
                }
            }
            const svc = teamData.lcars_service;
            if (svc && svc.hostname) {
                hosts[svc.hostname] = true;
            }
        }
        return Object.keys(hosts).sort();
    }

    // XACA-1060: returns [[hostname, narrowedTeamData], ...] sorted by
    // hostname, one entry per host from getTeamHosts(). A bucket with no
    // host attribution at all -- e.g. XACA-1002's idle_registered synthetic
    // bucket, which has no sessions and no lcars_service -- returns [],
    // which the createDivisionPanel call site below treats as "drop this
    // team" (see XACA-1060 comment there). Each narrowedTeamData is a
    // shallow copy; teamData itself is never mutated.
    function splitTeamByHost(teamData) {
        const hosts = getTeamHosts(teamData);
        return hosts.map(function(host) {
            const narrowed = Object.assign({}, teamData);
            narrowed.sessions = (teamData.sessions || []).filter(function(s) {
                return s && s.hostname === host;
            });
            if (teamData.lcars_service && teamData.lcars_service.hostname === host) {
                narrowed.lcars_service = teamData.lcars_service;
            } else {
                delete narrowed.lcars_service;
            }
            return [host, narrowed];
        });
    }

    function createDivisionPanel(name, data) {
        const panel = document.createElement('div');
        panel.className = 'division-container ' + getDivisionColorClass(name);
        panel.id = 'div-' + name.toLowerCase().replace(/\s+/g, '-');

        const header = document.createElement('div');
        header.className = 'division-header';
        // XACA-0989: '.division-toggle-icon' is filled in by
        // LCARS_DIVISIONS.wireDivisionToggle() below -- empty here.
        // XACA-0416-004: getDivisionTitle() falls through to `code.toUpperCase()`
        // for ANY unrecognised division code, and `division` is copied verbatim
        // from the reporter's POSTed session payload (server.js parseFleetData ->
        // resolveDivisionKey), so an unknown code arrives here as attacker-
        // influenced text, not a fixed-set label. Element content -> escapeHtml.
        // data.total_sessions is a server-side integer counter
        // (divisions[key].total_sessions++), never interpolated input -> unwrapped.
        // XACA-1060: '.division-stats-count' wraps just the count text so
        // applyMachineFilter() can rewrite it after filtering WITHOUT
        // touching '.division-toggle-icon' -- wireDivisionToggle() (XACA-0989)
        // requires that sibling span to exist and writes the chevron glyph
        // into it every pass; rewriting '.division-stats.textContent'
        // directly would silently delete it and kill collapse/expand.
        header.innerHTML = escapeHtml(getDivisionTitle(name)) +
            '<span class="division-stats"><span class="division-stats-count">' + data.total_sessions + ' Sessions</span>' +
            '<span class="division-toggle-icon" aria-hidden="true"></span></span>';
        panel.appendChild(header);

        // Add avatar grid showing active agents in this division. This is a
        // division-level roster summary, independent of the collapse state
        // (XACA-0989 scope is the per-team cards/chips only) -- it stays
        // visible in both the collapsed and expanded views.
        const avatarGrid = createDivisionAvatarGrid(name, data);
        if (avatarGrid) {
            panel.appendChild(avatarGrid);
        }

        const content = document.createElement('div');
        content.className = 'teams-grid';

        // XACA-0989: collected alongside the (unchanged) expanded cards so
        // the collapsed chip view never has to re-walk data.projects.
        const chipEntries = [];
        // XACA-1060: parallel array, index-aligned with chipEntries, recording
        // which machine each chip belongs to -- used to tag the chip row's
        // DOM children after buildChipRow() builds them (see below).
        const chipHosts = [];

        for (const projectKey in data.projects) {
            const projectData = data.projects[projectKey];
            // XACA-1002-014: LCARS terminals first, then live before
            // idle-registered, then tab_order (this skin only -- the four
            // lcars2 skins never had that tier), then alphabetical.
            // Extracted to the shared module; useTabOrder preserves this
            // skin's extra tier exactly rather than silently collapsing it
            // to lcars2's ordering.
            const teamNames = Object.keys(projectData.teams).sort(
                LCARS_TERMINAL_CARD.createTeamNameComparator(projectData.teams, { useTabOrder: true })
            );
            teamNames.forEach(function(teamName) {
                // XACA-1060: a bucket is keyed on (division, project, team) --
                // machine is not part of that identity server-side, so fan
                // this one team out into one card per machine it actually
                // has attribution for (splitTeamByHost, above).
                //
                // A team with ZERO host attribution (no sessions, no
                // lcars_service) is dropped here rather than rendered.
                // Concretely today that's XACA-1002's idle_registered
                // synthetic bucket -- registered in the team registry but
                // with no live process anywhere. This deliberately REVERSES
                // the visible ORGS effect of XACA-1002 (which added a card
                // for exactly that bucket, on purpose): that rationale is
                // superseded, not overlooked. An idle team has no host, so
                // no machine button on this new filter bar could honestly
                // claim it -- there is nothing to route the click to. Gate
                // is on the EMPTY HOST SET, never on data.idle_registered
                // directly, so a malformed hostless bucket (no sessions, no
                // lcars_service, no idle marker either) is excluded the same
                // way instead of falling through to a misleading card.
                const hostEntries = splitTeamByHost(projectData.teams[teamName]);
                if (hostEntries.length === 0) {
                    return;
                }
                hostEntries.forEach(function(hostEntry) {
                    const host = hostEntry[0];
                    const narrowedTeamData = hostEntry[1];
                    const teamCard = createTeamCard(teamName, narrowedTeamData);
                    teamCard.dataset.machineHost = host;
                    // XACA-1060-006: this host's slice of the session count,
                    // read back by applyMachineFilter() to recompute the
                    // division's '.division-stats-count' from only the
                    // currently-visible cards, without re-walking data.projects.
                    teamCard.dataset.sessionCount = String((narrowedTeamData.sessions || []).length);
                    content.appendChild(teamCard);
                    chipEntries.push([teamName, narrowedTeamData]);
                    chipHosts.push(host);
                });
            });
        }

        panel.appendChild(content);

        // XACA-0989: collapsed-by-default chip view, single shared renderer
        // (shared/js/lcars-division-collapse.js). This skin's createTeamCard
        // is richer (avatar stack) than lcars2's -- the chip renderer stays
        // agnostic to that and only needs isLcarsTerminal/getLcarsUrl.
        // Fails safe to the pre-XACA-0989 always-expanded behavior if the
        // module didn't load.
        if (window.LCARS_DIVISIONS) {
            const chipRow = window.LCARS_DIVISIONS.buildChipRow(chipEntries, {
                isLcarsTerminal: isLcarsTerminal,
                getLcarsUrl: getLcarsUrl,
                // XACA-0989-022: lcars-skin-ONLY -- this skin's createTeamCard
                // is the one that renders the Backup: row (via backupStatus,
                // fetched only in this file); lcars2's card has no such row,
                // so lcars2's call sites deliberately do NOT inject this
                // helper (see those files' buildChipRow calls, unchanged).
                getBackupAction: getBackupAction
            });
            // XACA-1060: buildChipRow() appends exactly one child per
            // chipEntries entry, in input order (see buildChipRow in
            // shared/js/lcars-division-collapse.js) -- so chipRow.children[i]
            // corresponds to chipHosts[i]. Guard the length match rather than
            // trusting that invariant blindly: a future change to
            // buildChipRow that skips or merges entries would otherwise
            // silently mis-tag chips with the wrong machine.
            if (chipRow.children.length === chipHosts.length) {
                for (let ci = 0; ci < chipRow.children.length; ci++) {
                    chipRow.children[ci].dataset.machineHost = chipHosts[ci];
                }
            }
            panel.insertBefore(chipRow, content);
            window.LCARS_DIVISIONS.wireDivisionToggle(panel, header, chipRow, content);
        }

        return panel;
    }

    function getTerminalLogoUrl(teamName, division) {
        const teamLower = teamName.toLowerCase();
        const divLower = division ? division.toLowerCase() : 'unknown';

        // Handle special filename mappings where team name differs from logo filename
        const logoNameOverrides = {
            'ios': { 'stellar': 'stellar_cartography' },
            'legal': { 'crane': 'chambers', 'shore': 'mediation', 'schmidt': 'timeline', 'chase': 'filings', 'sack': 'research', 'espenson': 'discovery' }
        };

        // Get the base division for sub-divisions
        const baseDivision = divLower.startsWith('freelance') ? 'freelance'
            : divLower.startsWith('legal') ? 'legal'
            : divLower.startsWith('medical') ? 'medical'
            : divLower;

        const logoName = (logoNameOverrides[baseDivision] && logoNameOverrides[baseDivision][teamLower])
            || teamLower;

        return '/avatars/' + baseDivision + '_' + logoName + '_logo.png';
    }

    /**
     * Get human-readable terminal display name for an agent
     */
    function getTerminalDisplayName(teamName, division) {
        const teamLower = teamName.toLowerCase();
        const divLower = division ? division.toLowerCase() : '';

        const terminalNames = {
            'academy': {
                'reno': 'Engineering Lab', 'thok': 'Training Center',
                'nahla': 'Chancellor\'s Office', 'emh': 'Medical Bay'
            },
            'ios': {
                'captain': 'Bridge', 'doctor': 'Sickbay', 'seven': 'Observation Lounge',
                'torres': 'Engineering', 'wesley': 'Holodeck', 'counselor': 'Stellar Cartography',
                'worf': 'Tactical'
            },
            'android': {
                'kirk': 'Bridge', 'mccoy': 'Sickbay', 'spock': 'Science Lab',
                'scotty': 'Engineering', 'uhura': 'Communications', 'chekov': 'Navigation',
                'sulu': 'Helm'
            },
            'firebase': {
                'sisko': 'Ops Center', 'kira': 'Sickbay', 'dax': 'Stellar Cartography',
                'obrien': 'Engineering', 'odo': 'Observation', 'bashir': 'Promenade',
                'quark': 'Holodeck'
            },
            'freelance': {
                'archer': 'Command', 'phlox': 'Sickbay', 'tpol': 'Science Lab',
                'reed': 'Tactical', 'tucker': 'Engineering', 'sato': 'Communications',
                'mayweather': 'Helm'
            },
            'command': {
                'vance': 'Admiral\'s Office', 'janeway': 'Strategic Ops',
                'ross': 'Operations Center', 'nechayev': 'Intelligence',
                'paris': 'Communications'
            },
            'dns-framework': {
                'mariner': 'Command', 'boimler': 'API Design Lab', 'tendi': 'Refactoring Bay',
                'rutherford': 'Build Lab', 'shaxs': 'Testing Range', 'ransom': 'Docs Center',
                'tana': 'Bug Bay'
            },
            'legal': {
                'crane': 'Lead Counsel', 'shore': 'Mediation Suite',
                'schmidt': 'Case Management', 'chase': 'Filing Office',
                'sack': 'Law Library', 'espenson': 'Discovery Lab'
            },
            'medical': {
                'diagnostics': 'Diagnostic Medicine', 'oncology': 'Oncology',
                'immunology': 'Immunology', 'surgery': 'Surgery',
                'neurology': 'Neurology', 'emergency': 'Emergency Medicine'
            }
        };

        const baseDivision = divLower.startsWith('freelance') ? 'freelance'
            : divLower.startsWith('legal') ? 'legal'
            : divLower.startsWith('medical') ? 'medical'
            : divLower;

        if (terminalNames[baseDivision] && terminalNames[baseDivision][teamLower]) {
            return terminalNames[baseDivision][teamLower];
        }

        // Fallback: title-case the team name
        return teamLower.charAt(0).toUpperCase() + teamLower.slice(1) + ' Terminal';
    }

    function createDivisionAvatarGrid(divisionName, divisionData) {
        const container = document.createElement('div');
        container.className = 'org-avatars';

        const activeAgents = [];

        // Collect all unique team names and their status from this division.
        // XACA-1060: one avatar per HOST a team is attributed to, via the
        // same splitTeamByHost() used to fan team cards out above -- a
        // dual-homed team needs the same per-machine granularity here as on
        // the cards/chips, or the MACHINES filter would either strand a
        // stale avatar for a now-hidden host, or hide the only avatar for a
        // team that's still live on the host that's still shown.
        for (const projectKey in divisionData.projects) {
            const projectData = divisionData.projects[projectKey];
            for (const teamName in projectData.teams) {
                const teamData = projectData.teams[teamName];
                const hostEntries = splitTeamByHost(teamData);
                hostEntries.forEach(function(hostEntry) {
                    const host = hostEntry[0];
                    const narrowedTeamData = hostEntry[1];
                    const session = narrowedTeamData.sessions && narrowedTeamData.sessions[0];
                    // Service-only host entry (lcars_service, no session on
                    // this host) -- no session means no status to badge an
                    // avatar with, same as the pre-XACA-1060 single-session
                    // behavior this mirrors.
                    if (!session) return;
                    const avatarInfo = getTeamAvatarUrl(teamName, divisionName);
                    if (avatarInfo) {
                        const status = session.machine_status || 'offline';
                        activeAgents.push({
                            name: teamName,
                            host: host,
                            avatarUrl: avatarInfo.url,
                            terminalLogoUrl: getTerminalLogoUrl(teamName, divisionName),
                            persona: avatarInfo.persona,
                            status: status,
                            isOnline: status === 'online'
                        });
                    }
                });
            }
        }

        // If no avatars found, return null
        if (activeAgents.length === 0) {
            return null;
        }

        // Add team logo as first item (circular)
        const divLower = divisionName.toLowerCase();
        const teamLogoDiv = divLower.startsWith('freelance') ? 'freelance'
            : divLower.startsWith('legal') ? 'legal'
            : divLower.startsWith('medical') ? 'medical'
            : divLower === 'dns-framework' ? 'dns'
            : divLower;
        const teamLogo = document.createElement('img');
        teamLogo.src = '/avatars/' + teamLogoDiv + '_logo.png';
        teamLogo.alt = divisionName + ' Team';
        teamLogo.className = 'org-team-logo';
        teamLogo.onerror = function() { this.style.display = 'none'; };
        container.appendChild(teamLogo);

        // Render avatar thumbnails
        activeAgents.forEach(function(agent) {
            const img = document.createElement('img');
            img.src = agent.avatarUrl;
            img.alt = agent.name;
            img.className = 'org-avatar-thumb lcars-avatar' + (agent.isOnline ? '' : ' offline');
            img.title = agent.name + ' (' + agent.status + ')';
            img.dataset.persona = agent.persona;
            // XACA-1060-006: toggled by applyMachineFilter() alongside the
            // team cards/chips this agent's slice belongs to.
            img.dataset.machineHost = agent.host;
            img.onerror = function() {
                this.style.display = 'none';
            };
            container.appendChild(img);
        });

        return container;
    }

    /**
     * Get team avatar URL from API team config (API-driven)
     * Uses team config data when available, returns null if not found
     */
    function getTeamAvatarUrl(teamName, division) {
        if (!teamName) return null;

        var divLower = division ? division.toLowerCase() : 'unknown';

        if (!teamConfig || !teamConfig.teams) return null;

        // Determine base division for avatar file path
        var baseDivision = divLower;
        if (divLower.indexOf('freelance') === 0) {
            baseDivision = 'freelance';
        } else if (divLower.indexOf('legal') === 0) {
            baseDivision = 'legal';
        } else if (divLower.indexOf('medical') === 0) {
            baseDivision = 'medical';
        }

        // Look up the correct registered team for this division
        var registeredTeamId = divisionToTeamMap[divLower];
        if (registeredTeamId) {
            var teamData = teamConfig.teams[registeredTeamId];
            if (teamData && teamData.terminals && teamData.terminals[teamName]) {
                var terminal = teamData.terminals[teamName];
                if (terminal.avatar) {
                    return {
                        url: '/avatars/' + baseDivision + '_' + terminal.avatar + '_avatar_thumb.png',
                        persona: terminal.avatar
                    };
                }
            }
        }

        // No match found — do NOT fall back to searching all teams
        // (cross-team contamination produces wrong avatars and 404 URLs)
        return null;
    }

    // XACA-0983 fix (b), third render state: a team can be a KNOWN LCARS
    // service (data.lcars_service, from server.js's parseFleetData -- see
    // fleet-reporter.sh's get_lcars_services()) with NO live tmux session.
    // Before this, createTeamCard returned an EMPTY card for every
    // session-less team, so a genuinely-down (or simply session-less-but-
    // healthy) LCARS terminal rendered identically to "not an LCARS
    // terminal at all" -- the same silent-absence bug this ticket exists to
    // fix, just moved one layer up. This function is called ONLY when
    // isLcarsTerminal(data) is true AND there is no session, so a team that
    // was never an LCARS terminal is unaffected and still gets the original
    // empty card below. Deliberately kept minimal (no avatar/backup/working-
    // item panels the session-based card below builds) -- this is a
    // degraded state, not the primary path, and this file's normal card is
    // already the richest of the five; matching that complexity here would
    // multiply the surface with no session data to actually back it.
    // XACA-0990: extracted to shared/js/lcars-terminal-card.js. This shim
    // preserves the local call site verbatim; escapeHtml (still defined in
    // this file, it has other callers) is injected as the module has no
    // access to this scope.
    function createServiceOnlyLcarsCard(name, svc) {
        return LCARS_TERMINAL_CARD.createServiceOnlyLcarsCard(name, svc, escapeHtml);
    }

    // XACA-1002: a team can be REGISTERED (present in the team registry /
    // port map) with no live session and no lcars_service -- server.js's
    // parseFleetData synthesizes a session-less "idle" bucket for it
    // (data.idle_registered). This shim preserves the local call site
    // pattern established by createServiceOnlyLcarsCard above; escapeHtml
    // (still defined in this file, it has other callers) is injected as
    // the module has no access to this scope.
    function createIdleTeamCard(name, idle) {
        return LCARS_TERMINAL_CARD.createIdleTeamCard(name, idle, escapeHtml);
    }

    function createTeamCard(name, data) {
        const card = document.createElement('div');
        const isLcars = isLcarsTerminal(data);
        card.className = isLcars ? 'team-card lcars-terminal' : 'team-card';

        const session = data.sessions && data.sessions[0];
        if (!session) {
            if (isLcars && data.lcars_service) {
                return createServiceOnlyLcarsCard(name, data.lcars_service);
            }
            // XACA-1002: gate on the idle_registered marker specifically --
            // never call the idle renderer unconditionally, or a genuinely
            // malformed bucket (no sessions, no lcars_service, no marker)
            // would render a misleading "idle" card instead of the original
            // empty fallback below.
            if (data.idle_registered) {
                return createIdleTeamCard(name, data.idle_registered);
            }
            return card;
        }

        const status = session.machine_status || 'offline';
        const isOnline = status === 'online';

        var machineDisplayName = session.hostname;
        if (cachedMachineData) {
            var machineInfo = cachedMachineData.find(function(m) { return m.hostname === session.hostname; });
            // XACA-1687: nickname > system_name > hostname.
            if (machineInfo && (machineInfo.nickname || machineInfo.system_name)) {
                machineDisplayName = machineInfo.nickname || machineInfo.system_name;
            }
        }

        var backupHtml = '';
        if (isLcars) {
            var backupStatusText = '--';
            var backupStatusClass = '';
            if (backupStatus && backupStatus.boards && session.division) {
                var teamBackup = backupStatus.boards[session.division.toLowerCase()];
                if (teamBackup) {
                    var action = teamBackup.lastAction;
                    if (action === 'backed_up') {
                        backupStatusText = 'BACKED UP';
                        backupStatusClass = 'text-online';
                    } else if (action === 'skipped') {
                        backupStatusText = 'NO CHANGES';
                        backupStatusClass = 'text-online';
                    } else if (action === 'auto-restore') {
                        backupStatusText = 'RESTORED';
                        backupStatusClass = 'text-warning';
                    } else if (action === 'error') {
                        backupStatusText = 'ERROR';
                        backupStatusClass = 'text-offline';
                    }
                }
            }
            // XACA-0416-004: SAFE, no escaping needed -- backupStatusClass and
            // backupStatusText are both fixed-set literals assigned by the
            // if/else ladder above ('BACKED UP'/'NO CHANGES'/'RESTORED'/'ERROR'
            // and the matching text-* class). Nothing from teamBackup reaches
            // this string; only `action` is read, and only to pick a branch.
            backupHtml = '<div class="session-detail"><span class="session-label">Backup:</span><span class="session-value ' + backupStatusClass + '">' + backupStatusText + '</span></div>';
        }

        var workingItemHtml = '';
        if (!isLcars && workingItems) {
            var teamWork = workingItems[name.toLowerCase()];
            if (teamWork) {
                // XACA-0416-004: workTitle/subTitle are kanban item + subitem
                // titles served by GET /api/working-items, which returns
                // activeItem.title straight off the board with no sanitising.
                // Operator-authored rather than reporter-POSTed, so lower severity
                // than the session fields -- but still free-form text reaching a
                // sink, so it gets escaped. ELEMENT CONTENT -> escapeHtml.
                //
                // ORDER MATTERS: truncate the RAW value first and escape at the
                // point of interpolation. Escaping before .substring() would let
                // the cut land inside an entity and emit broken markup like
                // '&am'. workSubitem is a pre-built fragment by the time it is
                // concatenated below, so it is NOT escaped again.
                //
                // XACA-0416 (UX finding): the cut is made by truncateChars(), not
                // .substring(). See that helper for why -- .substring() splits
                // surrogate pairs and emits U+FFFD mid-title.
                var workTitle = truncateChars(teamWork.title || teamWork.id, 30);
                var workSubitem = '';
                if (teamWork.subitem) {
                    var subTitle = truncateChars(teamWork.subitem.title || teamWork.subitem.id, 25);
                    workSubitem = ' <span class="work-subitem">(' + escapeHtml(subTitle) + ')</span>';
                }
                workingItemHtml = '<div class="session-detail working-item"><span class="session-label">Working:</span><span class="session-value text-online">' + escapeHtml(workTitle) + workSubitem + '</span></div>';
            }
        }

        // Build division key that includes project for multi-project divisions
        var divisionForAvatar = session.division;
        if (session.division === 'freelance' && session.project) {
            // XACA-1337: drop the client segment of "<client>-<project>", matching
            // server.js resolveDivisionKey (client-agnostic; no hardcoded client).
            var fpDash = session.project.indexOf('-');
            divisionForAvatar = 'freelance-' + (fpDash > 0 && fpDash < session.project.length - 1 ? session.project.slice(fpDash + 1) : session.project);
        } else if (session.project && (session.division === 'legal' || session.division === 'medical')) {
            divisionForAvatar = session.division + '-' + session.project;
        }

        // Get avatar URL for this team - use FULL SIZE, not thumbnail
        var avatarInfo = getTeamAvatarUrl(name, divisionForAvatar);
        var avatarUrl = null;
        var avatarPersona = null;
        if (avatarInfo) {
            avatarUrl = avatarInfo.url.replace('_avatar_thumb.png', '_avatar.png');
            avatarPersona = avatarInfo.persona;
        }

        // Build stacked terminal logo + avatar display
        var avatarHtml = '';
        var terminalLogoUrl = getTerminalLogoUrl(name, session.division);
        var divisionClass = session.division ? 'div-' + session.division.toLowerCase() : '';
        var divDisplay = session.division ? session.division.toUpperCase() : '';
        var terminalDisplayName = getTerminalDisplayName(name, session.division);
        var avatarTooltip = avatarPersona
            ? avatarPersona.charAt(0).toUpperCase() + avatarPersona.slice(1) + ' — ' + name + ' (' + divDisplay + ')'
            : name + ' (' + divDisplay + ')';
        // XACA-0416-003: every interpolation below lands inside a QUOTED ATTRIBUTE
        // value (src=, alt=, class=, title=, data-*), so all of them use
        // escapeAttr(), never escapeHtml() -- escapeHtml leaves quotes untouched
        // and would let a value like '" onmouseover=alert(1) x="' break out of the
        // attribute. avatarTooltip is escaped here at the sink rather than where it
        // is built above, so the escaping is visible at the point of interpolation.
        avatarHtml = '<div class="team-avatar-stack">' +
            '<img src="' + escapeAttr(terminalLogoUrl) + '" alt="' + escapeAttr(name) + ' terminal" class="team-terminal-logo ' + escapeAttr(divisionClass) + '" data-terminal-name="' + escapeAttr(terminalDisplayName) + '" data-terminal-division="' + escapeAttr(divDisplay) + '" data-terminal-agent="' + escapeAttr(name) + '" onerror="this.style.display=\'none\'">' +
            (avatarUrl
                ? '<img src="' + escapeAttr(avatarUrl) + '" alt="' + escapeAttr(name) + '" title="' + escapeAttr(avatarTooltip) + '" class="team-avatar lcars-avatar ' + escapeAttr(divisionClass) + '" data-persona="' + escapeAttr(avatarPersona) + '" onerror="this.style.display=\'none\'">'
                : '') +
            '</div>';

        // XACA-0416-003: this one statement mixes BOTH output contexts, so the
        // escaper is chosen per interpolation, not per statement:
        //   element content        -> escapeHtml()
        //   quoted attribute value -> escapeAttr()
        // session.hostname appears in BOTH -- as the title="..." attribute value
        // (escapeAttr) and, via machineDisplayName, as element content
        // (escapeHtml). Using escapeHtml for the title= value would be a false
        // fix: it leaves quotes untouched, so the value would still break out.
        // `status` is left unwrapped deliberately -- it is derived
        // (session.machine_status || 'offline'), not interpolated raw; triaged
        // separately under XACA-0416-004. backupHtml and workingItemHtml are
        // pre-built HTML fragments and must NOT be escaped here (that would
        // double-escape their real markup); their own inputs are triaged in 004.
        card.innerHTML =
            '<div class="team-header">' +
                '<div class="team-name">' + escapeHtml(name) + (isLcars ? '<span class="lcars-badge">LCARS</span>' : '') + '</div>' +
                '<span class="status-indicator ' + status + '"></span>' +
            '</div>' +
            '<div class="session-info-with-avatar">' +
                avatarHtml +
                '<div class="session-info">' +
                    '<div class="session-detail"><span class="session-label">Session:</span><span class="session-value">' + escapeHtml(session.name) + '</span></div>' +
                    '<div class="session-detail"><span class="session-label">Machine:</span><span class="session-value" title="' + escapeAttr(session.hostname) + '">' + escapeHtml(machineDisplayName) + '</span></div>' +
                    // XACA-0416 UX gate: FIXED. The earlier note here claimed a
                    // numeric 0 was unreachable because "a tmux window count is >= 1
                    // for any live session". That reasoned about tmux, not about the
                    // reporter. fleet-reporter.sh:452 ends the window-count pipeline
                    // with `|| echo 0`, and line 517 emits `"windows":$windows`
                    // UNQUOTED -- so under the script's `set -o pipefail` a line that
                    // does not match `N windows` produces the JSON NUMBER 0, not a
                    // string. escapeHtml() opens with `if (!text) return ''`, which
                    // swallows numeric zero, so that case rendered a BLANK cell where
                    // the pre-XACA-0416 raw concatenation had coerced it to "0".
                    //
                    // The fix coerces at the CALL SITE rather than relaxing
                    // escapeHtml's falsy guard -- escapeHtml's body is pinned by the
                    // XACA-0990 characterization baseline in
                    // tests/xaca-0990-001-lcars-terminal-card-baseline.json and has
                    // other callers. `String(undefined)` is "undefined", which renders
                    // WORSE than blank, so null/undefined are mapped to '' explicitly
                    // and keep rendering blank; only a real 0 becomes "0".
                    '<div class="session-detail"><span class="session-label">Windows:</span><span class="session-value">' + escapeHtml(session.windows == null ? '' : String(session.windows)) + '</span></div>' +
                    '<div class="session-detail"><span class="session-label">Uptime:</span><span class="session-value">' + escapeHtml(session.uptime_display) + '</span></div>' +
                    '<div class="session-detail"><span class="session-label">Status:</span><span class="session-value text-' + status + '">' + status.toUpperCase() + '</span></div>' +
                    backupHtml +
                    workingItemHtml +
                '</div>' +
            '</div>';

        // XACA-0416: validate BEFORE either style sink, and gate the whole block
        // on the VALIDATED value -- an unrecognised theme_color renders exactly
        // like no theme_color at all.
        var themeColor = safeCssColor(session.theme_color);
        if (themeColor && !isLcars) {
            card.style.borderLeft = '4px solid ' + themeColor;
            var teamNameEl = card.querySelector('.team-name');
            if (teamNameEl) {
                // Single-property write instead of cssText: cssText replaces the
                // ENTIRE declaration block, and setProperty is the narrower sink.
                // Behaviour-preserving here -- teamNameEl is built fresh from this
                // card's innerHTML and carries no other inline declaration -- and
                // setProperty keeps the `!important` that a plain
                // `style.color = ...` assignment cannot express.
                teamNameEl.style.setProperty('color', themeColor, 'important');
            }
        }

        if (isLcars) {
            const lcarsUrl = getLcarsUrl(data);
            if (lcarsUrl && isOnline) {
                card.classList.add('lcars-clickable');
                card.title = 'Click to open LCARS terminal: ' + lcarsUrl;
                // XACA-0983-014: same keyboard-activation support as the
                // service-only card above -- see createServiceOnlyLcarsCard.
                card.setAttribute('tabindex', '0');
                card.setAttribute('role', 'button');
                card.addEventListener('click', function() {
                    window.open(lcarsUrl, '_blank');
                });
                card.addEventListener('keydown', function(evt) {
                    if (evt.key === 'Enter' || evt.key === ' ' || evt.key === 'Spacebar' || evt.keyCode === 13 || evt.keyCode === 32) {
                        evt.preventDefault();
                        window.open(lcarsUrl, '_blank');
                    }
                });
            } else if (lcarsUrl && !isOnline) {
                // XACA-0979: match the flat dashboards' offline treatment so one
                // team's card behaves identically in every dashboard view.
                card.classList.add('lcars-offline');
                card.title = 'LCARS terminal unavailable - machine is ' + status;
            } else {
                // XACA-0979: no hostname reported for this session - never leave
                // the card looking actionable without saying why.
                card.classList.add('lcars-offline');
                card.title = 'LCARS terminal misconfigured - no hostname reported for this session';
            }
        }

        return card;
    }

    function renderMachines(machines) {
        const container = document.getElementById('machines-list');
        if (!container) return;

        container.innerHTML = '';

        if (!machines || machines.length === 0) {
            container.innerHTML = '<p class="empty-message">No machines detected</p>';
            return;
        }

        try {
            const sortedMachines = machines.sort(function(a, b) {
                if (a.status !== b.status) {
                    return a.status === 'online' ? -1 : 1;
                }
                return a.hostname.localeCompare(b.hostname);
            });

            sortedMachines.forEach(function(machine) {
                const item = createMachineItem(machine);
                container.appendChild(item);
            });
        } catch (error) {
            console.error('[LCARS] renderMachines error:', error);
            // XACA-0416-004: error.message is engine-generated, but V8 embeds
            // offending values in several message templates, so it is not a fixed
            // string. Element content -> escapeHtml.
            container.innerHTML = '<p class="empty-message" style="color: #ff6666;">RENDER ERROR: ' + escapeHtml(error.message) + '</p>';
        }
    }

    // ============================================================================
    // XACA-1092-004/-005: MACHINE SYSTEM TELEMETRY -- see the lcars2 copy of
    // this same block (public/lcars2/js/lcars-*-app.js) for the shared
    // rationale; duplicated here per XACA-1091-016 Design Decision 6
    // ("superseded in part" -- no shared helper extraction across the 5
    // createMachineItem copies). Group container class is
    // `.machine-system-group` here (lcars2 uses `.status-row-system-group`)
    // per UX spec §3's explicit per-tree naming; row/label/value classes are
    // shared vocabulary between the two trees.
    // ============================================================================

    const SYSTEM_BYTES_PER_GB = 1024 * 1024 * 1024;

    // Wire adapter (XACA-1092-005): maps the frozen system{} contract onto
    // the normalized primitives deriveMachineHealth() expects. ALL wire-
    // format coupling lives here -- if the contract is revised, this is the
    // one place in this file that needs to change.
    //
    // Guards on the LEAF, never the container ('percent' in disk, not
    // `if (system.disk)`) -- system{}/disk{}/memory{}/versions{} all ship
    // as `{}` (truthy) rather than omitted when unresolvable (contract §3),
    // so a container-level truthiness check would treat every unresolved
    // machine as having real data. See XACA-1092-002 ADDENDUM.
    function machineSystemToHealthInput(system) {
        const sys = system || {};
        const disk = sys.disk || {};
        return {
            diskPercentUsed: ('percent' in disk) ? disk.percent : undefined,
            swapUsedBytes: ('swap_used_bytes' in sys) ? sys.swap_used_bytes : undefined,
            loadAvg1: (Array.isArray(sys.load_average) && sys.load_average.length > 0) ? sys.load_average[0] : undefined,
            coreCount: ('cores' in sys) ? sys.cores : undefined
        };
    }

    // Byte formatter -- a COLLECTED ZERO IS DATA (contract §3): renders as
    // the plain, non-italic "0 B", never "0.0 GB". Any non-finite-number
    // input (missing, null, or a hostile non-numeric value -- see the
    // HostileDefensive fixture case) returns null so the caller can render
    // the same "not reported" treatment absence gets, rather than a literal
    // "NaN GB" ever reaching the DOM. One decimal of precision (UX spec
    // §3): a rounded/lossy figure is what hid the real state in the
    // swap-percentage postmortem this spec cites.
    function formatSystemBytes(value) {
        if (typeof value !== 'number' || !isFinite(value)) {
            return null;
        }
        if (value === 0) {
            return '0 B';
        }
        return (value / SYSTEM_BYTES_PER_GB).toFixed(1) + ' GB';
    }

    function systemRowValue(label, valueHtml) {
        return '<div class="machine-system-row"><span class="machine-system-row-label">' + label + '</span>' +
            '<span class="machine-system-row-value">' + valueHtml + '</span></div>';
    }

    // UX spec §5: an omitted/unreportable leaf renders as a full muted word,
    // never a bare dash -- "a lone dash on a small row, sitting next to
    // numerals, is exactly the kind of subtle mark ... misread as part of a
    // number at a glance."
    function systemRowAbsent(label) {
        return '<div class="machine-system-row"><span class="machine-system-row-label">' + label + '</span>' +
            '<span class="machine-system-row-value machine-system-row-value-empty">not reported</span></div>';
    }

    function systemGroupHasAny(obj, keys) {
        const source = obj || {};
        for (let i = 0; i < keys.length; i++) {
            if (keys[i] in source) {
                return true;
            }
        }
        return false;
    }

    // PLATFORM group -- os_name/os_version/os_build combine into one OS row
    // per UX spec §3's worked example ("OS  macOS 27.0 (26A5388g)").
    // Reporter-supplied strings -> escapeHtml (element content), matching
    // this file's existing XACA-0416-004 convention for machine.hostname.
    function buildSystemOsRow(system) {
        const hasName = 'os_name' in system;
        const hasVersion = 'os_version' in system;
        const hasBuild = 'os_build' in system;
        if (!hasName && !hasVersion && !hasBuild) {
            return systemRowAbsent('OS');
        }
        let text = hasName ? escapeHtml(String(system.os_name)) : 'Unknown';
        if (hasVersion) {
            text += ' ' + escapeHtml(String(system.os_version));
        }
        if (hasBuild) {
            text += ' (' + escapeHtml(String(system.os_build)) + ')';
        }
        return systemRowValue('OS', text);
    }

    function buildPlatformGroupHtml(system) {
        if (!systemGroupHasAny(system, ['os_name', 'os_version', 'os_build', 'model', 'arch', 'cores'])) {
            return '';
        }
        let rows = buildSystemOsRow(system);
        rows += ('model' in system) ? systemRowValue('MODEL', escapeHtml(String(system.model))) : systemRowAbsent('MODEL');
        rows += ('arch' in system) ? systemRowValue('ARCH', escapeHtml(String(system.arch))) : systemRowAbsent('ARCH');
        // XACA-1092-017: system.cores is normally a number, but the reporter
        // contract does not enforce that at the wire boundary, so escapeHtml()
        // stays here as defense-in-depth rather than relying on typeof --
        // same reasoning applies to memory.pressure_percent and disk.percent
        // below.
        rows += ('cores' in system) ? systemRowValue('CORES', escapeHtml(String(system.cores))) : systemRowAbsent('CORES');
        return '<div class="machine-system-group"><div class="machine-system-group-label">PLATFORM</div>' + rows + '</div>';
    }

    // MEMORY & SWAP group. memory.used/total combine into one MEMORY row;
    // swap_used_bytes (sibling of `memory`, NOT nested in it -- contract §1)
    // is its own row. NEVER a percentage -- see lcars-machine-health.js
    // module header ("DISK vs SWAP -- INVERSE RULES").
    function buildMemorySwapGroupHtml(system) {
        const memory = system.memory || {};
        const hasMemory = systemGroupHasAny(memory, ['used', 'total', 'pressure_percent']);
        const hasSwap = 'swap_used_bytes' in system;
        if (!hasMemory && !hasSwap) {
            return '';
        }

        let memoryRowHtml;
        if (!hasMemory) {
            memoryRowHtml = systemRowAbsent('MEMORY');
        } else {
            const usedStr = formatSystemBytes(memory.used);
            const totalStr = formatSystemBytes(memory.total);
            let text = (usedStr !== null ? usedStr : 'not reported') + ' / ' + (totalStr !== null ? totalStr : 'not reported');
            if ('pressure_percent' in memory) {
                // XACA-1092-017: normally numeric, escaped defensively --
                // see the comment on CORES in buildPlatformGroupHtml().
                text += '&nbsp;&nbsp;(' + escapeHtml(String(memory.pressure_percent)) + '% pressure)';
            }
            memoryRowHtml = systemRowValue('MEMORY', text);
        }

        let swapRowHtml;
        if (!hasSwap) {
            swapRowHtml = systemRowAbsent('SWAP');
        } else {
            const swapStr = formatSystemBytes(system.swap_used_bytes);
            swapRowHtml = systemRowValue('SWAP', swapStr !== null ? swapStr : 'not reported');
        }

        return '<div class="machine-system-group"><div class="machine-system-group-label">MEMORY &amp; SWAP</div>' + memoryRowHtml + swapRowHtml + '</div>';
    }

    // DISK group. `disk.percent` is rendered EXACTLY as sent -- NEVER
    // recomputed from used/free (contract §5a: APFS df total is not
    // used+free; see lcars-machine-health.js module header for the ~20x
    // under-report this would otherwise silently produce).
    function buildDiskGroupHtml(system) {
        const disk = system.disk || {};
        if (!systemGroupHasAny(disk, ['used', 'free', 'percent'])) {
            return '';
        }
        const usedStr = formatSystemBytes(disk.used);
        const usedRow = systemRowValue('USED', usedStr !== null ? usedStr : 'not reported');

        const freeStr = formatSystemBytes(disk.free);
        let freeText = freeStr !== null ? freeStr : 'not reported';
        if ('percent' in disk) {
            // XACA-1092-017: normally numeric, escaped defensively -- see
            // the comment on CORES in buildPlatformGroupHtml().
            freeText += '&nbsp;&nbsp;(' + escapeHtml(String(disk.percent)) + '%)';
        }
        const freeRow = systemRowValue('FREE', freeText);

        return '<div class="machine-system-group"><div class="machine-system-group-label">DISK</div>' + usedRow + freeRow + '</div>';
    }

    // LOAD group. Shows the raw triple AND the 1-minute figure normalized
    // per core (UX spec §3: showing only the raw number "reads as a wildly
    // overloaded box" without the per-core context). Never applies a
    // threshold itself -- XACA-1092-003 owns that, and its two constants
    // are under user review; this function only formats whatever
    // load_average/cores the reporter sent.
    function buildLoadGroupHtml(system) {
        const load = system.load_average;
        if (!Array.isArray(load) || load.length === 0) {
            return '';
        }
        function fmtEntry(v) {
            return (typeof v === 'number' && isFinite(v)) ? v.toFixed(2) : '?';
        }
        const triple = fmtEntry(load[0]) + ' / ' + fmtEntry(load[1]) + ' / ' + fmtEntry(load[2]);

        let suffix = '';
        const cores = system.cores;
        if (typeof load[0] === 'number' && isFinite(load[0]) && typeof cores === 'number' && isFinite(cores) && cores > 0) {
            suffix = '&nbsp;&nbsp;(' + (load[0] / cores).toFixed(2) + '× per core)';
        }
        return '<div class="machine-system-group"><div class="machine-system-group-label">LOAD</div>' +
            systemRowValue('1 / 5 / 15 MIN', triple + suffix) + '</div>';
    }

    // Version line (UX spec §6) -- ALWAYS visible when the reporter has told
    // us the installed version at all, independent of whether any health
    // group has data (this is what makes the VersionsOnlyDayOne fixture
    // case show a version line with zero SYSTEM groups). Three states, keyed
    // off strict comparison against true/false, never off the truthiness of
    // `outdated` itself -- `false` (confirmed current) must render
    // differently from omitted (unknown), and a hostile non-boolean value
    // (e.g. the string "yes") must fall safely into the "unknown" bucket
    // rather than matching either branch.

    // HEALTH badge (UX spec §4 + ADDENDUM): shown ONLY for 'at_risk' --
    // 'healthy' and 'unknown' both render as NO badge (not the same fact,
    // but the same silence -- see the ADDENDUM's "why not show unknown").
    // deriveMachineHealth()'s overall state collapses warning+critical into
    // a single 'at_risk', so the CRITICAL/AT RISK text choice is this
    // renderer's own aggregation across the per-metric states, per the
    // spec's explicit precedence rule ("if any metric is CRITICAL, show
    // CRITICAL; else if any is WARNING, show AT RISK").
    // Returns null when no badge should render, else {className, text}.
    // XACA-1092-024 ([UX] SHOULD-FIX): was buildHealthBadgeHtml(), an HTML
    // string baked into item.innerHTML's `.machine-row-header` block --
    // that placed the badge far from XACA-1031's version indicator
    // (separated by the nickname/GUID rows), unlike lcars2, which appends
    // its badge right alongside the version text. Converted to a SPEC,
    // mirroring lcars2/js/lcars-*-app.js's healthBadgeSpec() exactly, so
    // this renderer can build and position the badge with the DOM API too
    // -- see the insertion site right after the version-row block below,
    // which is the ONLY thing that moved; XACA-1031's version row/indicator
    // itself is untouched.
    function healthBadgeSpec(healthResult) {
        if (!healthResult || healthResult.state !== 'at_risk') {
            return null;
        }
        const metrics = healthResult.metrics || {};
        const anyCritical = ['disk', 'swap', 'load'].some(function (key) {
            return metrics[key] && metrics[key].state === 'critical';
        });
        return anyCritical
            ? { className: 'status-badge health-critical', text: 'CRITICAL' }
            : { className: 'status-badge health-warning', text: 'AT RISK' };
    }

    // VERSION badge -- shown ONLY for outdated === true (UX spec §4): never
    // for false (confirmed current) or omitted (unknown), both of which are
    // non-actionable at a glance and are differentiated instead on the
    // always-visible version line.

    // SYSTEM disclosure toggle + panel, or the static NO DATA line, or
    // nothing -- UX spec §5's "two-tier presence signal":
    //   - no `schema_version` at all (whole block absent, pre-XACA-1031
    //     reporter) -> '' (nothing new, matches today's card exactly)
    //   - `schema_version` present but zero health groups have any field
    //     (the VersionsOnlyDayOne/NonMacOSHostVersionsOnly shape -- the
    //     default production state for the entire window between XACA-1031
    //     merging and XACA-1091 shipping, per XACA-1091-016's fixture note
    //     "why case 9 is the most important one, not a rare edge") -> the
    //     static "SYSTEM: NO DATA REPORTED" line, no chevron
    //   - at least one group has at least one field -> the real interactive
    //     toggle + panel, mirroring the existing backup toggle's mechanics
    //     (QUOTED ATTRIBUTE -> escapeAttr, same as machine-backup-container's
    //     own data-machine-id, per this file's XACA-0416-004 convention).
    function buildSystemSectionHtml(machine, system, isExpanded) {
        const groupsHtml = buildPlatformGroupHtml(system) + buildMemorySwapGroupHtml(system) +
            buildDiskGroupHtml(system) + buildLoadGroupHtml(system);

        if (groupsHtml !== '') {
            return (
                '<div class="machine-system-container" data-machine-id="' + escapeAttr(machine.machine_id) + '">' +
                    '<div class="machine-system-status clickable">' +
                        '<span class="system-expand-indicator' + (isExpanded ? ' expanded' : '') + '">▶</span>' +
                        '<span class="system-label">SYSTEM</span>' +
                    '</div>' +
                    '<div class="machine-system-details-panel' + (isExpanded ? ' expanded' : '') + '">' + groupsHtml + '</div>' +
                '</div>'
            );
        }

        if ('schema_version' in system) {
            return '<div class="machine-system-no-data">SYSTEM: NO DATA REPORTED</div>';
        }

        return '';
    }

    function createMachineItem(machine) {
        const container = document.createElement('div');
        container.className = 'machine-item-container';
        container.setAttribute('data-machine-id', machine.machine_id);

        // XACA-1092-004/-005: machine.system is always an object per the
        // frozen contract (§3) -- `|| {}` here is belt-and-suspenders for
        // any caller that predates that guarantee, not a sign the contract
        // is doubted.
        const system = machine.system || {};
        const healthResult = (window.LCARS_MACHINE_HEALTH && window.LCARS_MACHINE_HEALTH.deriveMachineHealth)
            ? window.LCARS_MACHINE_HEALTH.deriveMachineHealth(machineSystemToHealthInput(system))
            : { state: 'unknown', metrics: {} };

        const item = document.createElement('div');
        // XACA-1393-004 (D2): colour from the server-derived display_status, falling
        // back to the heartbeat status. on_battery gets its own class so it can never
        // be mistaken for the heartbeat-late `.warning`. Closed set: no server string
        // reaches a class name.
        const displayStatus = machineDisplayStatus(machine);
        item.className = 'machine-row ' + displayStatus.cls;

        const machineGuid = machine.machine_id || 'N/A';
        const lastSeenRelative = formatRelativeTime(machine.last_seen);
        const firstSeenDate = machine.first_seen ? formatShortDate(machine.first_seen) : 'Unknown';
        const sparklineHtml = buildSparkline(machine.uptime_history || []);

        const machineDivisions = [];
        if (machine.sessions && machine.sessions.length > 0) {
            machine.sessions.forEach(function(session) {
                if (session.division && machineDivisions.indexOf(session.division) === -1) {
                    machineDivisions.push(session.division);
                }
            });
        }

        let backupHtml = '';
        const isBackupExpanded = expandedBackupMachineId === machine.machine_id;
        if (machineDivisions.length > 0 && backupStatus && backupStatus.boards) {
            const backupStatuses = [];
            const backupDetails = [];
            const processedBoards = [];

            function processBackupBoard(boardName, teamBackup) {
                if (processedBoards.indexOf(boardName) !== -1) return;
                processedBoards.push(boardName);

                const action = teamBackup.lastAction;
                let statusClass = 'text-offline';
                let statusText = 'ERR';
                let statusLabel = 'Error';
                if (action === 'backed_up') {
                    statusClass = 'text-online';
                    statusText = 'OK';
                    statusLabel = 'Backed Up';
                } else if (action === 'skipped') {
                    statusClass = 'text-online';
                    statusText = 'OK';
                    statusLabel = 'No Changes';
                } else if (action === 'auto-restore' || action === 'restored') {
                    statusClass = 'text-warning';
                    statusText = 'RST';
                    statusLabel = 'Restored';
                }

                const displayName = (window.LCARS_CORE && LCARS_CORE.formatBackupDisplayName) ? LCARS_CORE.formatBackupDisplayName(boardName) : boardName.toUpperCase();
                // XACA-0416-004: boardName (and therefore displayName) is a KEY of
                // the reporter-POSTed backup_status.boards object, and
                // formatBackupDisplayName() is a pass-through uppercase/prefix
                // rewrite that sanitises nothing. Element content -> escapeHtml.
                // statusClass/statusText/statusLabel are fixed-set literals chosen
                // by the if/else ladder above -> unwrapped.
                backupStatuses.push('<span class="backup-team-status"><span class="backup-team-name">' + escapeHtml(displayName) + ':</span><span class="' + statusClass + '">' + statusText + '</span></span>');

                const lastCheck = teamBackup.lastCheck ? formatBackupTime(teamBackup.lastCheck) : '--';
                const lastBackup = teamBackup.lastBackup ? formatBackupTime(teamBackup.lastBackup) : '--';
                backupDetails.push(
                    '<div class="backup-detail-row">' +
                        '<span class="backup-detail-division">' + escapeHtml(displayName) + '</span>' +
                        '<span class="backup-detail-time">' + lastBackup + '</span>' +
                        '<span class="backup-detail-check-group">' +
                            '<span class="backup-detail-status ' + statusClass + '">' + statusLabel + '</span>' +
                            '<span class="backup-detail-time">' + lastCheck + '</span>' +
                        '</span>' +
                    '</div>'
                );
            }

            machineDivisions.forEach(function(division) {
                const divLower = division.toLowerCase();
                if (backupStatus.boards[divLower]) {
                    processBackupBoard(divLower, backupStatus.boards[divLower]);
                }
                Object.keys(backupStatus.boards).forEach(function(boardName) {
                    if (boardName.startsWith(divLower + '-')) {
                        processBackupBoard(boardName, backupStatus.boards[boardName]);
                    }
                });
            });
            if (backupStatuses.length > 0) {
                backupHtml =
                    // XACA-0416-004: QUOTED ATTRIBUTE -> escapeAttr. machine_id is
                    // the reporter's own machine.machine_id from POST /api/status.
                    '<div class="machine-backup-container" data-machine-id="' + escapeAttr(machine.machine_id) + '">' +
                        '<div class="machine-backup-status clickable">' +
                            '<span class="backup-expand-indicator' + (isBackupExpanded ? ' expanded' : '') + '">▶</span>' +
                            '<span class="backup-label">BACKUP:</span>' +
                            '<span class="backup-team-grid">' + backupStatuses.join('') + '</span>' +
                        '</div>' +
                        '<div class="backup-details-panel' + (isBackupExpanded ? ' expanded' : '') + '">' +
                            '<div class="backup-details-header">' +
                                '<span class="backup-details-col">Division</span>' +
                                '<span class="backup-details-col">Last Backup</span>' +
                                '<span class="backup-details-col backup-check-group-header">Last Check</span>' +
                            '</div>' +
                            backupDetails.join('') +
                        '</div>' +
                    '</div>';
            }
        }

        // XACA-1031-005 (EPIC-0061 Decision 8): version info lives at
        // machine.system.versions.*, not machine.versions.*. An OLD reporter
        // that predates this feature sends no `system` key at all (that is
        // most of the fleet today, including this very machine) -- guard
        // with optional chaining and render NO version row for that case
        // rather than an "undefined" row.
        //
        // XACA-1031-005 BUGFIX: the frozen contract has the reporter ALWAYS
        // emit the `versions` container, sending `versions: {}` when the
        // version itself is unresolvable -- `{}` is truthy, so gating the
        // whole row on `sysVersions` alone renders "Unknown" + an amber
        // UNKNOWN badge on every card fleet-wide right now (this machine
        // included). "no version reported" and "version known, staleness
        // undetermined" are different facts and must render differently, so
        // the row itself is now gated on `aiteamforge` PRESENCE, not on
        // `sysVersions` truthiness -- see hasInstalledVersion below.
        const sysVersions = machine.system && machine.system.versions;
        const hasInstalledVersion = !!sysVersions && sysVersions.aiteamforge !== undefined && sysVersions.aiteamforge !== null;
        let installedVersionText, versionColorStyle, versionBadgeType, outdated;
        if (hasInstalledVersion) {
            installedVersionText = String(sysVersions.aiteamforge);
            // 'outdated' is an EXISTENCE check, not a null check: the key is
            // OMITTED (not set to null) when the server could not determine
            // it (version known, but its own latest-version fetch failed).
            // A null-check here would silently render "unknown" as
            // "confirmed current" -- the exact failure this ticket exists
            // to prevent.
            const hasOutdatedKey = Object.prototype.hasOwnProperty.call(sysVersions, 'outdated');
            outdated = hasOutdatedKey ? sysVersions.outdated : undefined;

            if (outdated === true) {
                versionColorStyle = 'color: var(--lcars-alert-red);';
                versionBadgeType = 'outdated';
                // XACA-1031-017 (SHOULD-FIX): give OUTDATED a card-level cue
                // (border-left tint, see lcars-fleet-theme.css
                // .machine-row.machine-row-outdated) so it scans on a wall
                // of cards, not only from the small badge built above.
                item.classList.add('machine-row-outdated');
            } else if (outdated === false) {
                versionColorStyle = 'color: var(--lcars-green);';
            } else {
                // Key absent (or a non-boolean value slipped through) -- genuinely
                // undetermined, and meaningful precisely BECAUSE we know what
                // version is installed and simply couldn't determine staleness.
                // Must NOT read as "confirmed current": render visibly distinct
                // (amber + an explicit UNKNOWN badge).
                versionColorStyle = 'color: var(--lcars-amber);';
                versionBadgeType = 'unknown';
            }
            // XACA-1031-005/-018: installedVersionText comes from
            // machine.system.versions.aiteamforge, the reporter's own
            // self-reported version string POSTed to /api/status --
            // untrusted, same trust class as machine.hostname/
            // machine.nickname above. It is NOT interpolated into the
            // innerHTML template below any more -- the version row is built
            // with document.createElement()/textContent/setAttribute() and
            // spliced into the DOM AFTER the item.innerHTML assignment (see
            // the "hasInstalledVersion" insertBefore block further down),
            // because innerHTML REPLACES all children and would destroy an
            // element created before that assignment ran. textContent/
            // setAttribute cannot be made to emit markup -- the browser
            // handles the escaping structurally -- so there is deliberately
            // no escapeHtml() call on installedVersionText anywhere any
            // more, including for the new aria-label built alongside it.
            // Reverting to a string-interpolated innerHTML row reintroduces
            // that escaping obligation -- re-add escapeHtml() at every
            // interpolation point if you do.
        }

        const displayName = machine.nickname || machine.system_name || machine.hostname;
        const hasNickname = !!machine.nickname;
        // XACA-1687: the reporter-supplied fleet system name is the card's
        // primary label, with the technical hostname as a secondary line when
        // they differ. Both are untrusted reporter input -> escapeHtml() below.
        // No system_name -> markup is byte-identical to the pre-XACA-1687 card.
        // XACA-1687-026: case-insensitive, same rule as the statusline and tmux.
        const hasSystemName = !!machine.system_name &&
            String(machine.system_name).toLowerCase() !== String(machine.hostname || '').toLowerCase();
        const hostnameHtml = hasSystemName
            ? escapeHtml(machine.system_name) +
              // XACA-1687-022: screen readers otherwise run the two names
              // together ("Solai-sol"); the separator is visually hidden.
              '<span class="visually-hidden"> \u00b7 </span>' +
              '<span class="machine-hostname-secondary">' + escapeHtml(machine.hostname) + '</span>'
            : escapeHtml(machine.hostname);
        const isExpanded = expandedMachineId === machine.machine_id;

        // XACA-0416-004: this statement mixes BOTH output contexts, so the escaper
        // is chosen per interpolation, not per statement:
        //   element content        -> escapeHtml()
        //   quoted attribute value -> escapeAttr()
        // Untrusted here means "supplied by whatever POSTed /api/status or PUT the
        // nickname endpoint" -- the server stores machine.hostname, machine_id and
        // machine.timestamp verbatim. machine.status and machine.session_count are
        // server-DERIVED (updateMachineStatuses() writes only 'online'/'offline'/
        // 'warning'; session_count is a computed integer) and stay unwrapped.
        // backupHtml and sparklineHtml are pre-built markup fragments whose own
        // inputs are escaped at the point they were built -- escaping them here
        // would double-escape their real tags. lastSeenRelative/firstSeenDate come
        // out of formatRelativeTime()/formatShortDate(), which emit only digits and
        // fixed words, so they carry nothing from the input string.
        // XACA-1092-004/-005: the SYSTEM section (systemSectionHtml, below)
        // is new. Its own interpolations are escaped inside the builder
        // functions above; healthResult-derived class names/text are
        // fixed-set literals chosen by this file's own logic, matching
        // machine.status/session_count's existing unwrapped treatment. The
        // HEALTH badge is also new but is no longer part of this
        // innerHTML template -- XACA-1092-024 moved it to a DOM-API
        // insertion alongside the version row, below.
        const isSystemExpanded = expandedSystemMachineId === machine.machine_id;
        const systemSectionHtml = buildSystemSectionHtml(machine, system, isSystemExpanded);

        item.innerHTML =
            '<div class="machine-row-header">' +
                '<span class="machine-expand-indicator' + (isExpanded ? ' expanded' : '') + '">▶</span>' +
                '<span class="status-indicator ' + displayStatus.cls + '"></span>' +
                '<span class="machine-hostname">' + hostnameHtml + '</span>' +
                displayStatus.labelHtml +
                '<span class="machine-sessions">' + machine.session_count + ' sessions</span>' +
            '</div>' +
            '<div class="machine-nickname-row">' +
                '<span class="machine-nickname-label">Nickname:</span>' +
                '<span class="machine-nickname-value' + (hasNickname ? '' : ' empty') + '" data-machine-id="' + escapeAttr(machine.machine_id) + '">' +
                    (hasNickname ? escapeHtml(machine.nickname) : 'Not set') +
                '</span>' +
                // data-current= was previously escapeHtml() -- a FALSE FIX: escapeHtml
                // is textContent->innerHTML, which per the WHATWG fragment-
                // serialization spec leaves quote characters untouched, so a nickname
                // of '" onmouseover=alert(1) x="' still broke out of the attribute.
                '<button class="nickname-edit-btn" data-machine-id="' + escapeAttr(machine.machine_id) + '" data-current="' + escapeAttr(machine.nickname || '') + '" title="Edit nickname">✎</button>' +
            '</div>' +
            '<div class="machine-guid">GUID: ' + escapeHtml(machineGuid) + '</div>' +
            backupHtml +
            systemSectionHtml +
            '<div class="machine-row-footer">' +
                '<div class="machine-meta">' +
                    '<div class="machine-meta-item">' +
                        '<span class="machine-meta-label">Last:</span>' +
                        // machine.last_seen is `machine.timestamp || now` from the
                        // POST /api/status body -- reporter-supplied, and this is a
                        // QUOTED ATTRIBUTE, so escapeAttr, not escapeHtml.
                        '<span class="machine-meta-value last-seen-value" data-timestamp="' + escapeAttr(machine.last_seen || '') + '">' + lastSeenRelative + '</span>' +
                    '</div>' +
                    '<div class="machine-meta-item">' +
                        '<span class="machine-meta-label">Since:</span>' +
                        '<span class="machine-meta-value">' + firstSeenDate + '</span>' +
                    '</div>' +
                '</div>' +
                '<div class="uptime-sparkline">' + sparklineHtml + '</div>' +
            '</div>';

        // XACA-1031-018 ([UX] NICE-TO-HAVE): the version row is built via
        // the DOM API (see the block above) rather than string-interpolated
        // into item.innerHTML, so it must be spliced in AFTER the
        // assignment above -- innerHTML replaces all children, and would
        // have destroyed it had it been built earlier. Insert it right
        // after the GUID row (its position before this fix), anchored on
        // whatever element currently follows .machine-guid -- either the
        // backup panel or the footer -- rather than a hardcoded index, so
        // this stays correct regardless of whether backupHtml rendered.
        // Do not reorder: XACA-1031-015/-017 both depend on this row
        // staying exactly here.
        if (hasInstalledVersion) {
            var guidDiv = item.querySelector('.machine-guid');
            var versionAnchor = guidDiv ? guidDiv.nextElementSibling : null;

            var versionRow = document.createElement('div');
            versionRow.className = 'machine-version-row';

            var versionLabel = document.createElement('span');
            versionLabel.className = 'machine-version-label';
            versionLabel.textContent = 'Version:';
            versionRow.appendChild(versionLabel);

            var versionValue = document.createElement('span');
            versionValue.className = 'machine-version-value';
            versionValue.setAttribute('style', versionColorStyle);
            versionValue.textContent = installedVersionText;
            // XACA-1031-018: mirrors the FULL visible text (version + its
            // outdated/up-to-date/unknown state) in the SAME phrasing used
            // by lcars2/js/lcars-*-app.js's createMachineItem(), so the two
            // surfaces announce consistently. No title= here -- unlike
            // lcars2's compact span, this labelled row never carried one.
            var versionStateText = outdated === true ? 'outdated' : outdated === false ? 'up to date' : 'update status unknown';
            versionValue.setAttribute('aria-label', 'AITeamForge version ' + installedVersionText + ', ' + versionStateText);
            versionRow.appendChild(versionValue);

            if (versionBadgeType) {
                var versionBadge = document.createElement('span');
                versionBadge.className = 'version-badge version-badge-' + versionBadgeType;
                versionBadge.setAttribute('style', 'margin-left: 8px; padding: 1px 6px; border-radius: 3px; background: ' + (versionBadgeType === 'outdated' ? 'var(--lcars-alert-red)' : 'var(--lcars-amber)') + '; color: #000; font-weight: bold; font-size: 0.75em; letter-spacing: 0.05em;');
                versionBadge.textContent = versionBadgeType === 'outdated' ? 'OUTDATED' : 'UNKNOWN';
                versionRow.appendChild(versionBadge);
            }

            if (versionAnchor) {
                item.insertBefore(versionRow, versionAnchor);
            } else {
                item.appendChild(versionRow);
            }
        }

        // XACA-1092-024 ([UX] SHOULD-FIX): HEALTH badge insertion -- moved
        // out of the item.innerHTML template above (where it lived inside
        // .machine-row-header, separated from XACA-1031's version row by
        // the nickname/GUID rows) so it renders adjacent to the version
        // row instead, mirroring lcars2/js/lcars-*-app.js's placement
        // (version text immediately followed by the health badge, in the
        // same row). Built via the DOM API for the same reason versionRow
        // above is: the insertion point must be computed AFTER the
        // item.innerHTML assignment, or a later innerHTML write would
        // destroy it. Only this badge moved -- XACA-1031's version row/
        // indicator built above is untouched, per this subitem's
        // constraint (only XACA-1092's own element may move).
        var healthBadge = healthBadgeSpec(healthResult);
        if (healthBadge) {
            var healthBadgeEl = document.createElement('span');
            healthBadgeEl.className = healthBadge.className;
            healthBadgeEl.textContent = healthBadge.text;
            healthBadgeEl.setAttribute('aria-label', 'machine health: ' + healthBadge.text);

            if (typeof versionRow !== 'undefined' && versionRow) {
                // Sits immediately after the version row -- same relative
                // placement as lcars2's version-then-badge ordering.
                if (versionRow.nextSibling) {
                    item.insertBefore(healthBadgeEl, versionRow.nextSibling);
                } else {
                    item.appendChild(healthBadgeEl);
                }
            } else {
                // No version row rendered (machine has no installed-version
                // data) -- anchor on the same position the version row
                // would have occupied, directly after the GUID row, so the
                // badge still lands in one stable, predictable place
                // regardless of whether version data happens to be present.
                var guidDivForBadge = item.querySelector('.machine-guid');
                var badgeAnchor = guidDivForBadge ? guidDivForBadge.nextElementSibling : null;
                if (badgeAnchor) {
                    item.insertBefore(healthBadgeEl, badgeAnchor);
                } else {
                    item.appendChild(healthBadgeEl);
                }
            }
        }

        var editBtn = item.querySelector('.nickname-edit-btn');
        if (editBtn) {
            editBtn.addEventListener('click', function(e) {
                e.stopPropagation();
                openNicknameEditor(machine.machine_id, machine.nickname || '', machine.hostname);
            });
        }

        var backupContainer = item.querySelector('.machine-backup-container');
        if (backupContainer) {
            backupContainer.addEventListener('click', function(e) {
                e.stopPropagation();
                toggleBackupPanel(machine.machine_id, backupContainer);
            });
        }

        // XACA-1092-005: own click handler, stopPropagation-guarded exactly
        // like backupContainer above, so it does not collide with the row's
        // history-panel click or the backup container's own click.
        var systemContainer = item.querySelector('.machine-system-container');
        if (systemContainer) {
            // toggleSystemPanel() is called with `item` (not the narrower
            // systemContainer) as its `container` argument -- querySelector()
            // finds the same descendant either way in a real DOM, and this
            // is the scope toggleSystemPanel()'s own panel/indicator/toggle
            // lookups use below, so the two must agree.
            systemContainer.addEventListener('click', function(e) {
                e.stopPropagation();
                toggleSystemPanel(machine.machine_id, item);
            });

            // XACA-1092-021 (WCAG 2.1.1): the visible toggle heading, not the
            // whole container (which also wraps the details panel), gets the
            // keyboard treatment -- same tabindex/role/keydown shape as the
            // LCARS-terminal card above (see the card.setAttribute('tabindex',
            // '0') / keydown block near XACA-0983-014). aria-expanded is
            // initialized to the real current state here and kept in sync by
            // toggleSystemPanel() on every subsequent transition, including
            // when a DIFFERENT machine's panel is closed as a side effect of
            // opening this one. Queried from `item` rather than
            // systemContainer for the same reason as the click handler above.
            var systemToggle = item.querySelector('.machine-system-status');
            if (systemToggle) {
                systemToggle.setAttribute('tabindex', '0');
                systemToggle.setAttribute('role', 'button');
                systemToggle.setAttribute('aria-expanded', isSystemExpanded ? 'true' : 'false');
                systemToggle.addEventListener('keydown', function(e) {
                    // Enter and Space both activate, matching the
                    // LCARS-terminal card's keydown handler above. Space must
                    // be preventDefault()'d or the page scrolls -- the
                    // browser's default action for Space on a
                    // non-native-button element with a keydown listener is to
                    // scroll the viewport.
                    if (e.key === 'Enter' || e.key === ' ' || e.key === 'Spacebar' || e.keyCode === 13 || e.keyCode === 32) {
                        // No stopPropagation() here, matching the
                        // LCARS-terminal card's own keydown handler
                        // precedent (XACA-0983-014) -- only the CLICK
                        // handler above needs it (to stop a click from
                        // also reaching item's own history-panel click
                        // handler); no parent keydown listener exists in
                        // this file for Enter/Space to conflict with.
                        e.preventDefault();
                        toggleSystemPanel(machine.machine_id, item);
                    }
                });
            }
        }

        item.addEventListener('click', function(e) {
            if (e.target.closest('button') || e.target.closest('input') || e.target.closest('.machine-backup-container') || e.target.closest('.machine-system-container')) return;
            toggleHistoryPanel(machine.machine_id, container);
        });

        container.appendChild(item);

        var historyPanel = document.createElement('div');
        historyPanel.className = 'machine-history-panel' + (isExpanded ? ' expanded' : '');
        historyPanel.innerHTML = '<div class="history-loading">Loading history...</div>';
        container.appendChild(historyPanel);

        if (isExpanded) {
            fetchAndRenderHistory(machine.machine_id, historyPanel);
        }

        return container;
    }

    // XACA-0416 (review finding 2): machineId / expandedMachineId are
    // interpolated into ATTRIBUTE SELECTORS below. This is NOT an XSS sink --
    // querySelector parses CSS, it does not create markup -- it is a
    // CORRECTNESS bug. `machine_id` comes verbatim from the reporter's POSTed
    // payload (server.js applies presence-only validation), so a value holding
    // a `"` closes the selector's quoted string early and querySelector throws
    // SyntaxError, taking out the nickname editor and the expand/collapse of
    // the history and backup panels. CSS.escape() is the standard fix and its
    // output is valid inside a quoted attribute-selector string. Used bare, no
    // polyfill: lcars-ui/js/lcars.js already calls CSS.escape() unguarded in
    // five places, and this repo ships no browserslist, no transpile step and
    // no polyfill of any kind -- a speculative guard here would be the only one
    // in the codebase.
    function toggleHistoryPanel(machineId, container) {
        var panel = container.querySelector('.machine-history-panel');
        var indicator = container.querySelector('.machine-expand-indicator');

        if (expandedMachineId === machineId) {
            expandedMachineId = null;
            panel.classList.remove('expanded');
            if (indicator) indicator.classList.remove('expanded');
        } else {
            if (expandedMachineId) {
                var prevContainer = document.querySelector('.machine-item-container[data-machine-id="' + CSS.escape(expandedMachineId) + '"]');
                if (prevContainer) {
                    var prevPanel = prevContainer.querySelector('.machine-history-panel');
                    var prevIndicator = prevContainer.querySelector('.machine-expand-indicator');
                    if (prevPanel) prevPanel.classList.remove('expanded');
                    if (prevIndicator) prevIndicator.classList.remove('expanded');
                }
            }

            expandedMachineId = machineId;
            panel.classList.add('expanded');
            if (indicator) indicator.classList.add('expanded');

            fetchAndRenderHistory(machineId, panel);
        }
    }

    function toggleBackupPanel(machineId, container) {
        var panel = container.querySelector('.backup-details-panel');
        var indicator = container.querySelector('.backup-expand-indicator');

        if (expandedBackupMachineId === machineId) {
            expandedBackupMachineId = null;
            if (panel) panel.classList.remove('expanded');
            if (indicator) indicator.classList.remove('expanded');
        } else {
            if (expandedBackupMachineId) {
                var prevContainer = document.querySelector('.machine-backup-container[data-machine-id="' + CSS.escape(expandedBackupMachineId) + '"]');
                if (prevContainer) {
                    var prevPanel = prevContainer.querySelector('.backup-details-panel');
                    var prevIndicator = prevContainer.querySelector('.backup-expand-indicator');
                    if (prevPanel) prevPanel.classList.remove('expanded');
                    if (prevIndicator) prevIndicator.classList.remove('expanded');
                }
            }

            expandedBackupMachineId = machineId;
            if (panel) panel.classList.add('expanded');
            if (indicator) indicator.classList.add('expanded');
        }
    }

    // XACA-1092-005: mirrors toggleBackupPanel() above exactly -- same
    // single-expansion-across-the-fleet mechanics, same CSS.escape() usage
    // (see the XACA-0416 review-finding-2 comment on toggleHistoryPanel for
    // why that call is required, not optional).
    function toggleSystemPanel(machineId, container) {
        var panel = container.querySelector('.machine-system-details-panel');
        var indicator = container.querySelector('.system-expand-indicator');
        // XACA-1092-021 (WCAG 2.1.1): aria-expanded must track the SAME state
        // transitions as the `.expanded` class above -- both the "close
        // myself" branch AND the "close whatever else was open" side-effect
        // branch -- or a stale aria-expanded becomes worse than none (a
        // screen reader announcing "collapsed" on a panel that is visibly
        // open, or vice versa).
        var toggle = container.querySelector('.machine-system-status');

        if (expandedSystemMachineId === machineId) {
            expandedSystemMachineId = null;
            if (panel) panel.classList.remove('expanded');
            if (indicator) indicator.classList.remove('expanded');
            if (toggle) toggle.setAttribute('aria-expanded', 'false');
        } else {
            if (expandedSystemMachineId) {
                var prevContainer = document.querySelector('.machine-system-container[data-machine-id="' + CSS.escape(expandedSystemMachineId) + '"]');
                if (prevContainer) {
                    var prevPanel = prevContainer.querySelector('.machine-system-details-panel');
                    var prevIndicator = prevContainer.querySelector('.system-expand-indicator');
                    var prevToggle = prevContainer.querySelector('.machine-system-status');
                    if (prevPanel) prevPanel.classList.remove('expanded');
                    if (prevIndicator) prevIndicator.classList.remove('expanded');
                    if (prevToggle) prevToggle.setAttribute('aria-expanded', 'false');
                }
            }

            expandedSystemMachineId = machineId;
            if (panel) panel.classList.add('expanded');
            if (indicator) indicator.classList.add('expanded');
            if (toggle) toggle.setAttribute('aria-expanded', 'true');
        }
    }

    function formatBackupTime(isoString) {
        if (!isoString) return '--';
        const date = new Date(isoString);
        const now = new Date();
        const diffMs = now - date;
        const diffMin = Math.floor(diffMs / (1000 * 60));
        const diffHour = Math.floor(diffMin / 60);

        if (diffMin < 1) return 'Just now';
        if (diffMin < 60) return diffMin + 'm ago';
        if (diffHour < 24) return diffHour + 'h ago';

        const month = (date.getMonth() + 1).toString().padStart(2, '0');
        const day = date.getDate().toString().padStart(2, '0');
        const hour = date.getHours().toString().padStart(2, '0');
        const min = date.getMinutes().toString().padStart(2, '0');
        return month + '/' + day + ' ' + hour + ':' + min;
    }

    function fetchAndRenderHistory(machineId, panel) {
        panel.innerHTML = '<div class="history-loading">Loading history...</div>';

        fetch(CONFIG.apiBase + '/api/machine/' + machineId + '/history?limit=50')
            .then(function(response) {
                if (!response.ok) throw new Error('Failed to fetch history');
                return response.json();
            })
            .then(function(data) {
                renderHistoryTimeline(data.entries, panel);
            })
            .catch(function(error) {
                console.error('[LCARS] Failed to fetch history:', error);
                panel.innerHTML = '<div class="history-error">Failed to load history</div>';
            });
    }

    function renderHistoryTimeline(entries, panel) {
        if (!entries || entries.length === 0) {
            panel.innerHTML = '<div class="history-empty">No state changes recorded yet</div>';
            return;
        }

        var html = '<div class="history-timeline">';

        var groupedEntries = groupEntriesByDate(entries);

        for (var date in groupedEntries) {
            html += '<div class="history-date-group">';
            html += '<div class="history-date-header">' + date + '</div>';

            groupedEntries[date].forEach(function(entry) {
                html += renderHistoryEntry(entry);
            });

            html += '</div>';
        }

        html += '</div>';
        panel.innerHTML = html;
    }

    function groupEntriesByDate(entries) {
        var groups = {};

        entries.forEach(function(entry) {
            var date = new Date(entry.timestamp);
            var dateKey = date.toLocaleDateString('en-US', { weekday: 'short', month: 'short', day: 'numeric' });

            if (!groups[dateKey]) {
                groups[dateKey] = [];
            }
            groups[dateKey].push(entry);
        });

        return groups;
    }

    function renderHistoryEntry(entry) {
        var time = new Date(entry.timestamp).toLocaleTimeString('en-US', { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });

        var icon = getEventIcon(entry.event_type);
        var colorClass = getEventColorClass(entry.event_type);

        return '<div class="history-entry ' + colorClass + '">' +
            '<span class="history-icon">' + icon + '</span>' +
            '<span class="history-time">' + time + '</span>' +
            '<span class="history-details">' + escapeHtml(entry.details) + '</span>' +
        '</div>';
    }

    function getEventIcon(eventType) {
        switch (eventType) {
            case 'status_change': return '●';
            case 'session_start': return '▶';
            case 'session_stop': return '■';
            case 'ip_change': return '⟲';
            case 'first_seen': return '★';
            case 'reconnect': return '↻';
            default: return '•';
        }
    }

    function getEventColorClass(eventType) {
        switch (eventType) {
            case 'status_change': return 'event-status';
            case 'session_start': return 'event-session-start';
            case 'session_stop': return 'event-session-stop';
            case 'ip_change': return 'event-ip-change';
            case 'first_seen': return 'event-first-seen';
            case 'reconnect': return 'event-reconnect';
            default: return 'event-default';
        }
    }

    function formatRelativeTime(isoString) {
        if (!isoString) return 'Never';
        const date = new Date(isoString);
        const now = new Date();
        const diffMs = now - date;
        const diffSec = Math.floor(diffMs / 1000);
        const diffMin = Math.floor(diffSec / 60);
        const diffHour = Math.floor(diffMin / 60);
        const diffDay = Math.floor(diffHour / 24);

        if (diffSec < 60) return diffSec + 's ago';
        if (diffMin < 60) return diffMin + 'm ago';
        if (diffHour < 24) return diffHour + 'h ago';
        return diffDay + 'd ago';
    }

    function updateLastSeenValues() {
        const elements = document.querySelectorAll('.last-seen-value');
        elements.forEach(function(el) {
            const timestamp = el.getAttribute('data-timestamp');
            if (timestamp) {
                el.textContent = formatRelativeTime(timestamp);
            }
        });
    }

    function startLastSeenTimer() {
        if (lastSeenTimer) {
            clearInterval(lastSeenTimer);
        }
        lastSeenTimer = setInterval(updateLastSeenValues, 1000);
    }

    function formatShortDate(isoString) {
        if (!isoString) return 'Unknown';
        const date = new Date(isoString);
        const month = (date.getMonth() + 1).toString().padStart(2, '0');
        const day = date.getDate().toString().padStart(2, '0');
        const hour = date.getHours().toString().padStart(2, '0');
        const min = date.getMinutes().toString().padStart(2, '0');
        return month + '/' + day + ' ' + hour + ':' + min;
    }

    function buildSparkline(history) {
        const entries = history.slice(-48);
        if (entries.length === 0) {
            return '<span class="machine-meta-label" style="font-size: 9px;">No history</span>';
        }

        let html = '';
        entries.forEach(function(entry) {
            const status = entry.status || 'online';
            const height = Math.max(4, Math.min(16, 4 + (entry.session_count || 0) / 5));
            html += '<div class="sparkline-bar ' + status + '" style="height: ' + height + 'px;"></div>';
        });
        return html;
    }

    function renderActivityLog(entries) {
        const container = document.getElementById('activity-log');
        if (!container) return;

        if (!entries || entries.length === 0) {
            container.innerHTML = '<div class="log-entry empty">No activity recorded yet</div>';
            return;
        }

        let html = '';
        entries.forEach(function(entry) {
            const typeClass = entry.type ? entry.type.toLowerCase() : 'status';
            html += '<div class="log-entry ' + typeClass + '">' + escapeHtml(entry.message) + '</div>';
        });

        container.innerHTML = html;
    }

    // XACA-0416: escaping contract for the two output contexts used by this file.
    // escapeHtml() is for ELEMENT CONTENT only — it round-trips through
    // textContent -> innerHTML, which per the WHATWG HTML fragment-serialization
    // spec escapes '&', U+00A0, '<' and '>', and DELIBERATELY LEAVES QUOTES ALONE
    // (quotes are only special inside an attribute value, not element content).
    // escapeAttr() is for QUOTED ATTRIBUTE VALUES (e.g. title="...", alt="...").
    // Using escapeHtml() on an attribute value is a FALSE FIX: a value like
    // '" onmouseover=alert(1) x="' still breaks out of the attribute because no
    // quote character was touched. Do not use these interchangeably.
    function escapeHtml(text) {
        if (!text) return '';
        const div = document.createElement('div');
        div.textContent = text;
        return div.innerHTML;
    }

    // XACA-1393-004: display_status (server, D2 precedence offline > on_battery >
    // warning > online) -> row class + mandatory on-battery label. D1: never
    // re-derive on_battery here; absent/unknown display_status falls back to status.
    function machineDisplayStatus(machine) {
        const raw = machine.display_status || machine.status;
        if (raw === 'on_battery') {
            const r = machine.power_reason || {};
            const parts = ['ON UPS BATTERY'];
            if (typeof r.percent === 'number' && isFinite(r.percent)) parts.push(Math.round(r.percent) + '%');
            if (typeof r.minutes_remaining === 'number' && isFinite(r.minutes_remaining)) parts.push('~' + Math.round(r.minutes_remaining) + ' MIN');
            return {
                cls: 'on-battery',
                labelHtml: '<span class="machine-power-label">' + escapeHtml(parts.join(' \u00b7 ')) + '</span>'
            };
        }
        // Allowlist both steps: no server string can become a class name.
        const okCls = function(v) { return (v === 'online' || v === 'offline' || v === 'warning') ? v : null; };
        const cls = okCls(raw) || okCls(machine.status) || 'offline';
        return { cls: cls, labelHtml: '' };
    }

    function escapeAttr(text) {
        if (!text) return '';
        return String(text)
            .replace(/&/g, '&amp;')
            .replace(/</g, '&lt;')
            .replace(/>/g, '&gt;')
            .replace(/"/g, '&quot;')
            .replace(/'/g, '&#39;');
    }

    // XACA-0416 (review finding 1): org_color is NOT an HTML problem, and no
    // HTML escaper fixes it. It is interpolated into a CSS custom-property
    // reference -- `var(--lcars-<org_color>)` -- inside a style="..." attribute.
    // escapeAttr() stops the value breaking OUT of the attribute, but it touches
    // none of `)`, `;` or `:`, so a perfectly attribute-escaped org_color of
    // `red); background-image: url(https://attacker.example/x` still closes the
    // var() and appends attacker-chosen CSS declarations. A CSS context needs an
    // ALLOWLIST, not an escaper. A custom-property suffix is a CSS identifier, so
    // accept only identifier characters and fall back to the existing default for
    // anything else. escapeAttr() is still applied to the finished style string
    // on top of this -- that layer guards the HTML attribute, this one guards the
    // CSS inside it.
    function safeCssIdent(value, fallback) {
        var s = (value === null || value === undefined) ? '' : String(value);
        return /^[A-Za-z0-9_-]+$/.test(s) ? s : fallback;
    }

    // XACA-0416 (review finding: safeCssIdent validates SYNTAX, not EXISTENCE).
    // safeCssIdent() accepts any /^[A-Za-z0-9_-]+$/ identifier, which is the
    // right security answer -- it is what stops `red); background-image: url(...`
    // -- but it says nothing about whether `--lcars-<ident>` is a property this
    // theme actually DEFINES. A syntactically perfect but UNDEFINED token still
    // emits a declaration the browser cannot resolve, and `background:
    // var(--lcars-nosuch)` renders as no background at all.
    //
    // MEASURED, not hypothetical: data/dashboards.json gives the `finance`
    // dashboard org_color=gold, and `--lcars-gold` has NO definition in either
    // shipped theme (public/lcars/css/lcars-fleet-theme.css or
    // public/lcars2/css/lcars-fleet-theme.css) -- verified against the working
    // control `--lcars-lavender`, which IS defined in both at line 50. So that
    // sidebar link ships with an invisible background today.
    //
    // The fix is a RUNTIME EXISTENCE CHECK rather than either single-case repair
    // available (adding a --lcars-gold definition, or editing dashboards.json to
    // say `amber`): both of those fix `finance` and leave the next undefined
    // token to fail exactly the same silent way. getComputedStyle() on the root
    // element returns '' for a custom property that resolves to nothing, so one
    // lookup answers the general question.
    //
    // FAILS SAFE. If getComputedStyle is unavailable (a non-browser host, an
    // older embedded webview, the unit-test DOM stub) or throws, this returns
    // true -- i.e. keeps the CURRENT behaviour of accepting the syntactically
    // valid ident. A missing capability must never silently repaint the fleet's
    // dashboards to the fallback colour.
    //
    // Cached per ident: the sidebar renders one link per dashboard, and the
    // answer cannot change without a stylesheet reload, which reloads the page.
    var _cssTokenDefinedCache = {};

    function cssTokenIsDefined(ident) {
        if (Object.prototype.hasOwnProperty.call(_cssTokenDefinedCache, ident)) {
            return _cssTokenDefinedCache[ident];
        }
        var defined = true;
        try {
            var gcs = (typeof getComputedStyle === 'function')
                ? getComputedStyle
                : (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function'
                    ? window.getComputedStyle
                    : null);
            var root = (typeof document !== 'undefined') ? document.documentElement : null;
            if (gcs && root) {
                var resolved = gcs(root).getPropertyValue('--lcars-' + ident);
                defined = String(resolved === null || resolved === undefined ? '' : resolved).trim() !== '';
            }
        } catch (e) {
            defined = true;
        }
        _cssTokenDefinedCache[ident] = defined;
        return defined;
    }

    // Two layers, in this order, because they answer different questions:
    // safeCssIdent() answers "is this SAFE to interpolate into CSS?" and
    // cssTokenIsDefined() answers "does it RESOLVE to anything?". A value that
    // fails the first never reaches the second.
    function safeOrgColorIdent(value, fallback) {
        var ident = safeCssIdent(value, fallback);
        if (ident === fallback) return ident;
        return cssTokenIsDefined(ident) ? ident : fallback;
    }

    // Extracted from the sidebar-link map callback so the emitted declaration
    // can be asserted by rendering the SHIPPED function, rather than by a test
    // re-implementing the concatenation and then proving something about its
    // own copy. Returns the style attribute VALUE; the caller still escapeAttr()s
    // it, because this is the CSS layer and that is the HTML-attribute layer.
    function dashboardLinkStyle(orgColorValue, isActive) {
        var orgColor = safeOrgColorIdent(orgColorValue, 'lavender');
        if (isActive) {
            return 'background: var(--lcars-black); color: var(--lcars-' + orgColor + ');';
        }
        return 'background: var(--lcars-' + orgColor + '); color: var(--lcars-black);';
    }

    // XACA-0416 (UX/Test finding): session.theme_color is a CSS context, not an
    // HTML one -- the same class safeCssIdent() exists for, but a colour is not
    // an identifier, so it needs its own allowlist rather than that one.
    //
    // server.js stores theme_color VERBATIM from the reporter's POST (the
    // endpoint validates presence, not shape) and it was assigned straight into
    // `teamNameEl.style.cssText`. cssText REPLACES the whole declaration block,
    // so a value like `red; position:fixed; font-size:900px; z-index:9999` is a
    // genuine style injection on every operator's dashboard, not a cosmetic
    // glitch. No HTML escaper closes it: `;` and `:` are not HTML-special, so
    // escapeAttr() hands that payload back byte-for-byte intact.
    //
    // ACCEPTED: #RGB, #RGBA, #RRGGBB, #RRGGBBAA, plus a conservative set of CSS
    // named colours. Every theme file the fleet actually ships is #RRGGBB
    // (fleet-reporter.sh's get_theme_color() cats lcars-ports/<session>.theme),
    // so the hex branch covers production and the named set is slack for a
    // hand-edited file. rgb()/rgba() are deliberately NOT accepted: admitting
    // them means validating three or four numeric components and their
    // separators, and nothing in the fleet emits them, so that parser would be
    // untested surface bought for no caller.
    //
    // REJECTION TAKES THE NO-THEME PATH: it returns '' and the caller skips the
    // whole styling block, which is byte-identical to what already happens when
    // theme_color is absent. It does not substitute a colour of its own.
    var CSS_NAMED_COLORS = {
        aqua: 1, black: 1, blue: 1, cyan: 1, fuchsia: 1, gold: 1, gray: 1,
        green: 1, grey: 1, indigo: 1, lavender: 1, lime: 1, magenta: 1,
        maroon: 1, navy: 1, olive: 1, orange: 1, orchid: 1, pink: 1, purple: 1,
        red: 1, salmon: 1, silver: 1, tan: 1, teal: 1, tomato: 1, turquoise: 1,
        violet: 1, white: 1, yellow: 1
    };

    var _warnedCssColors = Object.create(null);

    function safeCssColor(value) {
        var s = (value === null || value === undefined) ? '' : String(value).trim();
        if (/^#(?:[0-9A-Fa-f]{8}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{4}|[0-9A-Fa-f]{3})$/.test(s)) {
            return s;
        }
        if (Object.prototype.hasOwnProperty.call(CSS_NAMED_COLORS, s.toLowerCase())) {
            return s;
        }
        // XACA-0416-025 (PR #784 UX gate): rejecting SILENTLY makes a mistyped or
        // unsupported theme indistinguishable from no theme at all -- the card
        // simply renders unstyled and nobody learns why. Warn once per distinct
        // value (not per render: createTeamCard runs on every poll, so an
        // unthrottled warn would flood the console). Measured zero live impact
        // today -- all 86 shipped .theme files are 6-digit hex -- so this is
        // diagnosability for hand-edited values, not a live fix.
        if (s && !_warnedCssColors[s]) {
            _warnedCssColors[s] = true;
            if (typeof console !== 'undefined' && console.warn) {
                console.warn('[LCARS] theme_color rejected, rendering untinted: ' + s +
                    ' (accepted: #RGB/#RGBA/#RRGGBB/#RRGGBBAA or a supported colour name)');
            }
        }
        return '';
    }

    // XACA-0416 (UX finding): String.prototype.substring() cuts by UTF-16 code
    // UNIT. Any astral character -- every emoji above U+FFFF included -- occupies
    // TWO units, so a title whose 30th unit lands between the halves of a
    // surrogate pair is cut mid-character and emits a LONE SURROGATE, which the
    // browser renders as the U+FFFD replacement glyph. Reproduced at 29 ASCII
    // characters followed by one emoji. Array.from() iterates by code POINT, so
    // a pair is never split.
    //
    // SCOPE, so a pass is not read as more than it is: this makes the cut
    // CODE-POINT safe, not fully grapheme-cluster safe. A ZWJ sequence
    // (family emoji) or a combining mark can still be separated from its base at
    // the boundary; that degrades to two valid glyphs, not to a replacement
    // glyph, and full segmentation would mean Intl.Segmenter. The reported defect
    // is the replacement glyph, and this removes it.
    //
    // The length TEST moves to code points too, deliberately: comparing a
    // code-unit length against a code-point slice would truncate strings that the
    // slice then leaves untouched, appending a bare '...' to a complete title.
    //
    // ORDERING IS UNCHANGED AND LOAD-BEARING -- callers still truncate the RAW
    // value and escape at the point of interpolation. Escaping first would let
    // the cut land inside a character entity and emit '&am'.
    function truncateChars(text, limit) {
        var s = (text === null || text === undefined) ? '' : String(text);
        var chars = Array.from(s);
        return chars.length > limit ? chars.slice(0, limit).join('') + '...' : s;
    }

    // ============================================================================
    // NICKNAME EDITOR
    // ============================================================================

    function openNicknameEditor(machineId, currentNickname, hostname) {
        closeNicknameEditor();

        var valueEl = document.querySelector('.machine-nickname-value[data-machine-id="' + CSS.escape(machineId) + '"]');
        if (!valueEl) return;

        var row = valueEl.closest('.machine-nickname-row');
        if (!row) return;

        valueEl.style.display = 'none';
        var editBtn = row.querySelector('.nickname-edit-btn');
        if (editBtn) editBtn.style.display = 'none';

        var editor = document.createElement('div');
        editor.className = 'nickname-editor';
        // XACA-0416-004: value= and placeholder= are QUOTED ATTRIBUTES. Both were
        // previously escapeHtml() -- a FALSE FIX, since escapeHtml leaves quotes
        // alone. currentNickname comes from the nickname endpoint and hostname from
        // the reporter's POST /api/status payload; both are untrusted.
        editor.innerHTML =
            // XACA-0416 (UX finding, WCAG 2.1 AA 4.1.2 Name/Role/Value): the input
            // had no accessible name but its placeholder, which is the LAST resort
            // in the accessible-name computation and, worse, disappears the moment
            // the operator types -- so the field goes nameless exactly while it is
            // being edited. The two buttons carried a glyph and a title= only;
            // title is also a last-resort source and is not announced by every
            // AT/browser pairing. aria-label is authoritative for all three.
            //
            // These three aria-label values are STATIC LITERALS, so they get no
            // escaper -- adding one here would be noise that implies an untrusted
            // source that does not exist. value= and placeholder= interpolate
            // untrusted data and keep their escapeAttr().
            '<input type="text" class="nickname-input" aria-label="Machine nickname" value="' + escapeAttr(currentNickname) + '" placeholder="' + escapeAttr(hostname) + '" maxlength="32">' +
            '<button class="nickname-save-btn" title="Save" aria-label="Save machine nickname">✓</button>' +
            '<button class="nickname-cancel-btn" title="Cancel" aria-label="Cancel machine nickname edit">✗</button>';

        row.appendChild(editor);

        var input = editor.querySelector('.nickname-input');
        input.focus();
        input.select();

        var saveBtn = editor.querySelector('.nickname-save-btn');
        saveBtn.addEventListener('click', function() {
            saveNickname(machineId, input.value.trim());
        });

        var cancelBtn = editor.querySelector('.nickname-cancel-btn');
        cancelBtn.addEventListener('click', closeNicknameEditor);

        input.addEventListener('keydown', function(e) {
            if (e.key === 'Enter') {
                saveNickname(machineId, input.value.trim());
            } else if (e.key === 'Escape') {
                closeNicknameEditor();
            }
        });
    }

    function closeNicknameEditor() {
        var editor = document.querySelector('.nickname-editor');
        if (editor) {
            var row = editor.closest('.machine-nickname-row');
            editor.remove();

            if (row) {
                var valueEl = row.querySelector('.machine-nickname-value');
                var editBtn = row.querySelector('.nickname-edit-btn');
                if (valueEl) valueEl.style.display = '';
                if (editBtn) editBtn.style.display = '';
            }
        }
    }

    function saveNickname(machineId, nickname) {
        window.fleetApiFetch(CONFIG.apiBase + '/api/machine/' + machineId + '/nickname', {
            method: 'PUT',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ nickname: nickname || null })
        })
        .then(function(response) {
            if (!response.ok) throw new Error('Failed to save nickname');
            return response.json();
        })
        .then(function(data) {
            console.log('[LCARS] Nickname saved:', data);

            var valueEl = document.querySelector('.machine-nickname-value[data-machine-id="' + CSS.escape(machineId) + '"]');
            if (valueEl) {
                if (data.nickname) {
                    valueEl.textContent = data.nickname;
                    valueEl.classList.remove('empty');
                } else {
                    valueEl.textContent = 'Not set';
                    valueEl.classList.add('empty');
                }
            }

            var editBtn = document.querySelector('.nickname-edit-btn[data-machine-id="' + CSS.escape(machineId) + '"]');
            if (editBtn) {
                editBtn.setAttribute('data-current', data.nickname || '');
            }

            if (cachedMachineData) {
                var machine = cachedMachineData.find(function(m) { return m.machine_id === machineId; });
                if (machine) {
                    machine.nickname = data.nickname;
                }
            }

            if (cachedDivisions) {
                renderDivisions(cachedDivisions);
            }

            closeNicknameEditor();
        })
        .catch(function(error) {
            console.error('[LCARS] Failed to save nickname:', error);
            closeNicknameEditor();
        });
    }

    // ============================================================================
    // DIVISION MAPPINGS
    // ============================================================================

    function getDivisionTitle(divisionCode) {
        const code = divisionCode.toLowerCase();
        const titles = {
            'academy': 'STARFLEET ACADEMY',
            'android': 'ANDROID - STAR TREK: TOS',
            'command': 'STARFLEET COMMAND',
            'dns': 'DNS FRAMEWORK - STAR TREK: LOWER DECKS',
            'firebase': 'FIREBASE - STAR TREK: DS9',
            'freelance': 'FREELANCE - STAR TREK: ENT',
            'ios': 'IOS - STAR TREK: TNG',
            'legal': 'COPARENTING',
            'legal-coparenting': 'COPARENTING',
            'medical': 'MEDICAL - HOUSE MD',
            'medical-general': 'MEDICAL - HOUSE MD',
            'snw': 'SNW - STAR TREK: STRANGE NEW WORLDS',
            'spacedock': 'STARFLEET SPACE DOCK'
        };
        if (!titles[code] && code.startsWith('freelance')) {
            // freelance-<client>-<project> shows the project; freelance-<project> too
            const parts = code.split('-');
            const suffix = (parts.length >= 3 ? parts.slice(2) : parts.slice(1)).join('-').toUpperCase();
            return suffix + ' - STAR TREK: ENT';
        }
        // Fallback for any legal-* variant
        if (!titles[code] && code.startsWith('legal')) {
            const suffix = code.replace('legal-', '').toUpperCase();
            return suffix || 'LEGAL';
        }
        // Fallback for any medical-* variant
        if (!titles[code] && code.startsWith('medical')) {
            return 'MEDICAL - HOUSE MD';
        }
        return titles[code] || code.toUpperCase();
    }

    function getOrganizationGroup(divisionCode) {
        // Delegates to THE single implementation (XACA-0970):
        //   shared/js/lcars-org-resolution.js
        //
        // Do NOT reintroduce a local copy. This function previously existed in
        // FOURTEEN files across multiple variants -- and the only copy that handled
        // `finance` lived in a file no page loaded, so the bug looked fixed and
        // never ran. Add teams in the shared module, nowhere else.
        if (!window.LCARS_ORG) {
            // Loud on purpose: a missing module must not masquerade as a team
            // with no organization, which is the exact silent failure this
            // ticket exists to remove. Check script order in the page.
            console.error('[LCARS][org] shared/js/lcars-org-resolution.js is not '
                + 'loaded -- it must appear BEFORE this script. Falling back to UNKNOWN.');
            return 'UNKNOWN';
        }
        var cfg = (typeof teamConfig !== 'undefined') ? teamConfig : null;
        return window.LCARS_ORG.resolve(divisionCode, cfg);
    }

    function getGroupColor(group) {
        // Delegates to the shared module (XACA-0970), same as
        // getOrganizationGroup above. FINANCE was missing from every one of
        // the 14 copies of this map, so the org this ticket exists to surface
        // would have rendered with a fallback colour instead of its own.
        if (!window.LCARS_ORG) {
            console.error('[LCARS][org] shared/js/lcars-org-resolution.js is not '
                + 'loaded -- it must appear BEFORE this script.');
            return 'org-academy';
        }
        return window.LCARS_ORG.resolveColor(group);
    }

    function getDivisionPriority(divisionCode) {
        const code = divisionCode.toLowerCase();
        if (code.startsWith('freelance')) {
            return 100;
        }
        const priorities = {
            'command': 1,
            'android': 2,
            'firebase': 3,
            'ios': 4,
            'academy': 100,
            'dns': 100
        };
        return priorities[code] || 100;
    }

    function getDivisionColorClass(divisionCode) {
        const code = divisionCode.toLowerCase();
        const colors = {
            'ios': 'div-ios',
            'android': 'div-android',
            'firebase': 'div-firebase',
            'command': 'div-command',
            'dns': 'div-dns',
            'freelance': 'div-freelance',
            'academy': 'div-academy',
            'medical': 'div-medical',
            'medical-general': 'div-medical',
            'snw': 'div-snw',
            'spacedock': 'div-spacedock'
        };
        if (!colors[code] && code.startsWith('freelance')) {
            return 'div-freelance';
        }
        if (!colors[code] && code.startsWith('medical')) {
            return 'div-medical';
        }
        return colors[code] || '';
    }

    // ============================================================================
    // UTILITY FUNCTIONS
    // ============================================================================

    // XACA-0990: extracted to shared/js/lcars-terminal-card.js. This shim
    // preserves the local call site verbatim. Unlike createServiceOnlyLcarsCard
    // below, isLcarsTerminal takes no injected dependencies -- it has no
    // escapeHtml (or any other) callback to thread through.
    function isLcarsTerminal(teamData) {
        return LCARS_TERMINAL_CARD.isLcarsTerminal(teamData);
    }

    function getLcarsUrl(teamData) {
        if (!teamData) {
            return null;
        }

        const lcarsSession = teamData.sessions && teamData.sessions.find(function(session) {
            return session.name && session.name.toLowerCase().includes('lcars');
        });

        if (lcarsSession) {
            const localPort = lcarsSession.lcars_port || LCARS_PORT;

            if (!lcarsSession.hostname) {
                console.warn('No hostname reported for LCARS session on port ' + localPort);
                return null;
            }

            return 'http://' + lcarsSession.hostname + ':' + localPort;
        }

        // No session -- fall back to the reported service record directly
        // (XACA-0983 fix (b)).
        if (teamData.lcars_service && teamData.lcars_service.hostname) {
            return 'http://' + teamData.lcars_service.hostname + ':' + teamData.lcars_service.port;
        }

        return null;
    }

    // XACA-0989-022: mirrors createTeamCard's Backup: row derivation
    // EXACTLY (same `backupStatus.boards[session.division.toLowerCase()]`
    // lookup, same `lastAction` field, same "missing = unknown, not
    // failed" fallback) so the chip's backup-health signal can never
    // disagree with the card's for the same team -- the same class of fix
    // XACA-0989-018 made for the reachability wording, applied here to
    // avoid inventing a second derivation for the same underlying data.
    // `backupStatus` is this file's module-scoped cache (populated by its
    // own separate fetch -- see its declaration near the top of this
    // file); this is a per-file closure over it, exactly like
    // getLcarsUrl/isLcarsTerminal above, not a field read off `teamData`
    // itself. Returns the raw `lastAction` value ('backed_up' / 'skipped'
    // / 'auto-restore' / 'error'), or null when there is nothing to report
    // -- the shared module decides what (if anything) to render from that,
    // so this stays a pure data lookup, not a rendering decision.
    function getBackupAction(teamData) {
        const session = teamData && teamData.sessions && teamData.sessions[0];
        if (!backupStatus || !backupStatus.boards || !session || !session.division) {
            return null;
        }
        const teamBackup = backupStatus.boards[session.division.toLowerCase()];
        return (teamBackup && teamBackup.lastAction) ? teamBackup.lastAction : null;
    }

    function updateElement(id, value) {
        const el = document.getElementById(id);
        if (el) el.textContent = value;
    }

    function updateStardate() {
        const now = new Date();
        const year = now.getFullYear();
        const start = new Date(year, 0, 0);
        const diff = now - start;
        const oneDay = 1000 * 60 * 60 * 24;
        const dayOfYear = Math.floor(diff / oneDay);

        const stardate = CONFIG.stardateOffset + (year - 2024) * 1000 + (dayOfYear / 365 * 1000);
        updateElement('stardate', stardate.toFixed(1));
    }

    function updateUtcClock() {
        const el = document.getElementById('utc-clock');
        if (!el) return;
        // Write ONLY the value span: the <time> also holds a visually-hidden
        // "UTC time: " prefix (its accessible name) that textContent would wipe.
        const val = document.getElementById('utc-clock-value');
        if (!val) return;
        const iso = new Date().toISOString();
        val.textContent = iso.slice(11, 19) + ' UTC';
        el.setAttribute('datetime', iso);
    }

    function formatTimestamp(timestamp) {
        if (!timestamp) return '--:--:--';

        const date = new Date(timestamp);
        const hours = String(date.getHours()).padStart(2, '0');
        const minutes = String(date.getMinutes()).padStart(2, '0');
        const seconds = String(date.getSeconds()).padStart(2, '0');

        return hours + ':' + minutes + ':' + seconds;
    }

    function updateConnectionStatus(connected) {
        const statusText = document.getElementById('connection-status');
        const statusIndicator = document.getElementById('connection-indicator');

        if (connected) {
            if (statusText) statusText.textContent = 'MONITORING ACTIVE';
            if (statusIndicator) statusIndicator.className = 'status-indicator online';
        } else {
            if (statusText) statusText.textContent = 'CONNECTION LOST';
            if (statusIndicator) statusIndicator.className = 'status-indicator offline';
        }
    }

    // ============================================================================
    // DASHBOARD ADMIN INTEGRATION
    // ============================================================================

    let dashboardsAdminInitialized = false;

    function initDashboardsAdmin() {
        if (dashboardsAdminInitialized) {
            console.log('[LCARS] Dashboard admin already initialized');
            return;
        }

        if (window.DASHBOARDS_UI) {
            console.log('[LCARS] Initializing dashboard admin panel...');
            DASHBOARDS_UI.init();
            dashboardsAdminInitialized = true;
        } else {
            console.warn('[LCARS] DASHBOARDS_UI not loaded');
        }
    }

    /**
     * Load dashboard links dynamically into the sidebar
     * Respects ALL FLEET visibility settings
     */
    async function loadDashboardLinks() {
        try {
            const response = await fetch(CONFIG.apiBase + '/api/dashboards');
            if (!response.ok) {
                throw new Error('HTTP ' + response.status);
            }

            const data = await response.json();
            allDashboards = data.dashboards || [];

            const container = document.querySelector('.sidebar-dashboard-links');
            if (!container) {
                console.warn('[LCARS] Sidebar dashboard links container not found');
                return;
            }

            // Find current dashboard and ALL FLEET dashboard for visibility settings
            const currentDashboard = allDashboards.find(d => d.id === CONFIG.dashboardId);
            const allFleetDashboard = allDashboards.find(d => d.id === 'all');
            const showAllFleetOn = allFleetDashboard ? (allFleetDashboard.show_all_fleet_on || []) : [];
            const visibleDashboards = currentDashboard ? currentDashboard.visible_dashboards : null;

            // Filter dashboards to show
            // Priority: visible_dashboards (if defined) > show_all_fleet_on logic > show all
            const dashboardsToShow = allDashboards.filter(function(d) {
                // Always show the current dashboard
                if (d.id === CONFIG.dashboardId) return true;

                // If current dashboard has visible_dashboards defined, use it
                if (visibleDashboards && Array.isArray(visibleDashboards)) {
                    return visibleDashboards.includes(d.id);
                }

                // Default behavior: handle 'all' dashboard visibility via show_all_fleet_on
                if (d.id === 'all') {
                    // Show if we're on 'all' dashboard OR current dashboard is in show_all_fleet_on
                    return CONFIG.dashboardId === 'all' || showAllFleetOn.includes(CONFIG.dashboardId);
                }

                // Show all other dashboards by default
                return true;
            });

            // Build links HTML with org colors
            const linksHtml = dashboardsToShow.map(function(d) {
                const isActive = d.id === CONFIG.dashboardId;
                // XACA-0416 (review finding 1): org_color reaches a CSS context,
                // not an HTML one -- see safeCssIdent()'s note. Allowlist it here;
                // escapeAttr on the finished style string below is the second layer.
                // safeOrgColorIdent() adds the third: an ident that is valid but
                // names no defined --lcars-* property falls back rather than
                // emitting an unresolvable var() (see cssTokenIsDefined()).
                const linkUrl = 'lcars-dashboard.html?dashboard=' + encodeURIComponent(d.id);
                var colorStyle = dashboardLinkStyle(d.org_color, isActive);
                // href and style are QUOTED ATTRIBUTES -> escapeAttr (escapeHtml
                // leaves quotes alone and would be a false fix). The link text is
                // ELEMENT CONTENT -> escapeHtml.
                return '<a href="' + escapeAttr(linkUrl) + '" class="sidebar-link' + (isActive ? ' active' : '') +
                       '" style="' + escapeAttr(colorStyle) + '">' + escapeHtml(String(d.name || '').toUpperCase()) + '</a>';
            }).join('');

            container.innerHTML = linksHtml;
            console.log('[LCARS] Loaded ' + dashboardsToShow.length + ' dashboard links');

            // Also populate dropdown
            populateDashboardDropdown();

        } catch (error) {
            console.warn('[LCARS] Could not load dashboard links:', error);
        }
    }

    // ============================================================================
    // CLEANUP
    // ============================================================================

    window.addEventListener('beforeunload', function() {
        if (refreshTimer) {
            clearInterval(refreshTimer);
        }
    });

})();
