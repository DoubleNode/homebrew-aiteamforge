#!/usr/bin/env zsh
# Finance Team All Terminals Master Startup
# Launches all Finance terminals in separate tabs
# Includes LCARS (Kanban Overview) as first tab
# Usage: ./finance-startup.sh <PROJECTID>
# Example: ./finance-startup.sh latinum1

source "$HOME/dev-team/scripts/lcars-launch-helpers.sh" || { echo "fatal: scripts/lcars-launch-helpers.sh missing or unreadable" >&2; exit 1; }
source "$HOME/dev-team/scripts/kb-init-team-guard.sh" || true
# XACA-0804: startup IS setup intent — opt in unconditionally so
# kb_ensure_team_initialized below can bootstrap-write a missing registry.
export AITEAMFORGE_ALLOW_BOOTSTRAP_WRITE=1

# ============================================================================
# Cleanup orphaned processes from previous crashed sessions
# ============================================================================
cleanup_orphans() {
    # XACA-1755: scoped sweep from scripts/lcars-launch-helpers.sh. It kills only
    # this team's ledgered, orphaned pane shells, never this shell or any ancestor
    # (the old unscoped filter killed a detached startup's own zsh), and logs
    # every kill to ~/.aiteamforge/orphan-sweep/orphan-sweep.log.
    if typeset -f lcars_cleanup_orphans >/dev/null 2>&1; then
        lcars_cleanup_orphans "finance"
    else
        echo "  warn: lcars-launch-helpers.sh predates the scoped orphan sweep; skipping it (nothing killed)" >&2
    fi
}

# Check for required parameters
clear

if [ $# -lt 1 ]; then
    echo "ERROR: Project ID required"
    echo "Usage: $0 <PROJECTID>"
    echo "Example: $0 latinum1"
    exit 1
fi

PROJECTID="$1"
PROJECT_DIR="$HOME/finance/${PROJECTID}"

# Validate directory exists
if [ ! -d "$PROJECT_DIR" ]; then
    echo "ERROR: Project directory does not exist:"
    echo "   $PROJECT_DIR"
    echo ""
    echo "Please verify the PROJECTID is correct."
    exit 1
fi

echo "FINANCE TEAM INFRASTRUCTURE"
echo "   Tower of Commerce - Ferengi Alliance"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "   Project: $PROJECTID"
echo "   Path:    $PROJECT_DIR"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Cleanup orphaned processes from previous crashed sessions
cleanup_orphans

# Use separate tmux server for this team (prevents cross-team crashes)
export TMUX_SOCKET="finance"
echo "   tmux socket: $TMUX_SOCKET"

# XACA-2054: a live tmux server whose socket was unlinked looks like "no
# sessions" to has-session. Recover it (SIGUSR1) before ANY session decision,
# and never start a second server on the path (scripts/lcars-launch-helpers.sh).
lcars_startup_socket_guard "$TMUX_SOCKET" || exit 1

# Window name for iTerm2 (tabs will be created in this named window)
# Includes project name to support multiple finance projects simultaneously
ITERM_WINDOW_NAME="${PROJECTID}: Finance"

# ============================================================================
# CAPTURE: Lock the current window IMMEDIATELY to prevent race conditions
# ============================================================================
ITERM_STARTUP_LOG="/tmp/finance-startup-iterm2-$(date +%Y%m%d-%H%M%S).log"
if has_iterm_gui; then
    echo "  Capturing current window..."
    python3 ~/dev-team/iterm2_window_manager.py \
        --action init-team-window \
        --window-title "$ITERM_WINDOW_NAME" \
        2>>"$ITERM_STARTUP_LOG"
    if [[ $? -ne 0 ]]; then
        echo "  Window capture failed (see $ITERM_STARTUP_LOG)"
    fi
fi

# Create project-specific session names
PROJECT_LOWER=$(echo "$PROJECTID" | tr '[:upper:]' '[:lower:]')
SESSION_PREFIX="finance-${PROJECT_LOWER}"

# Guard: verify kanban board is initialized before any kanban-dependent work.
# XACA-0576: pass the TEMPLATE id ("finance"), not the project-scoped session
# prefix. board-check resolves template→instance via get_board_id() and the
# config lookup tolerates either form. Passing SESSION_PREFIX was masking
# real config issues with a misleading "unknown team" warning.
kb_ensure_team_initialized "finance" "$PROJECT_DIR/kanban" || true

# XACA-0666: deploy this project's personas into $PROJECT_DIR/.claude/agents.
# Shared helper in lcars-launch-helpers.sh (sourced above) — see
# deploy_team_personas for the rationale (nested-git-root project dirs).
deploy_team_personas finance "Finance" "$PROJECT_DIR"

# Resolve LCARS port from the canonical registry (XACA-0590).
# resolve_lcars_port reads team-paths.json via kanban-hooks/lcars_ports.py —
# the same single source of truth used by kb-port-reconcile and lcars-health-check.sh.
# Fall back to the legacy deterministic cksum derivation ONLY for prefixes not yet
# registered, preserving backward-compat for new/unregistered projects.
LCARS_PORT="$(resolve_lcars_port "${SESSION_PREFIX}")" || \
    LCARS_PORT=$((8360 + $(echo "${PROJECT_LOWER}" | cksum | cut -d' ' -f1) % 80))
echo "   LCARS Port: $LCARS_PORT"

# Base terminal names (actual script filenames)
# LCARS is first - provides the kanban overview
base_terminals=(
    "lcars"
    "nagus"
    "bar"
    "vault"
    "fca"
    "workshop"
)

# Terminal definitions with project-specific session names and labels
declare -A terminals=(
    ["${SESSION_PREFIX}-lcars"]="LCARS"
    ["${SESSION_PREFIX}-nagus"]="nagus"
    ["${SESSION_PREFIX}-bar"]="bar"
    ["${SESSION_PREFIX}-vault"]="vault"
    ["${SESSION_PREFIX}-fca"]="fca"
    ["${SESSION_PREFIX}-workshop"]="workshop"
)

# Order of terminals (project-specific session names)
# LCARS is first tab - Kanban overview
terminal_order=(
    "${SESSION_PREFIX}-lcars"
    "${SESSION_PREFIX}-nagus"
    "${SESSION_PREFIX}-bar"
    "${SESSION_PREFIX}-vault"
    "${SESSION_PREFIX}-fca"
    "${SESSION_PREFIX}-workshop"
)

# Create tmux sessions ASYNCHRONOUSLY for faster startup, then verify + retry.
# Use bash (not zsh) since scripts use bash shebang and rely on word splitting.
# NOTE: Earlier versions piped output through `head -3` which could SIGPIPE the
# child mid-setup, silently killing session creation. Output now goes to a log.
STARTUP_LOG="/tmp/finance-startup-sessions-$(date +%Y%m%d-%H%M%S).log"
echo "  Creating tmux sessions (async for speed)..."
echo "  (Session log: $STARTUP_LOG)"
pids=()
for base_name in "${base_terminals[@]}"; do
    script="$HOME/dev-team/finance/scripts/finance-${base_name}-startup.sh"
    session_name="${SESSION_PREFIX}-${base_name}"
    if [ -f "$script" ]; then
        echo "  Initializing $session_name..."
        # Pass LCARS_PORT so the LCARS script can use the project-specific port.
        SKIP_ATTACH=1 SKIP_SERVER_START=1 FINANCE_PROJECTID="$PROJECTID" FINANCE_PROJECT_DIR="$PROJECT_DIR" FINANCE_LCARS_PORT="$LCARS_PORT" \
            bash "$script" >>"$STARTUP_LOG" 2>&1 &
        pids+=($!)
        # Small delay to stagger tmux commands slightly
        sleep 0.3
    else
        echo "  Warning: $script not found"
    fi
done

# Wait for all background processes to complete
echo "  Waiting for sessions to initialize..."
for pid in "${pids[@]}"; do
    wait $pid 2>/dev/null
done

# Verify each expected session exists; retry any missing ones serially.
# Parallel tmux operations on the same socket can race — retry is our safety net.
echo "  Verifying sessions..."
missing=()
for base_name in "${base_terminals[@]}"; do
    session_name="${SESSION_PREFIX}-${base_name}"
    if ! tmux -L "$TMUX_SOCKET" has-session -t "$session_name" 2>/dev/null; then
        missing+=("$base_name")
    fi
done

if [[ ${#missing[@]} -gt 0 ]]; then
    echo "  ⚠️  ${#missing[@]} session(s) failed to create, retrying serially..."
    for base_name in "${missing[@]}"; do
        script="$HOME/dev-team/finance/scripts/finance-${base_name}-startup.sh"
        session_name="${SESSION_PREFIX}-${base_name}"
        echo "    Retrying $session_name..."
        SKIP_ATTACH=1 SKIP_SERVER_START=1 FINANCE_PROJECTID="$PROJECTID" FINANCE_PROJECT_DIR="$PROJECT_DIR" FINANCE_LCARS_PORT="$LCARS_PORT" \
            bash "$script" >>"$STARTUP_LOG" 2>&1
        if tmux -L "$TMUX_SOCKET" has-session -t "$session_name" 2>/dev/null; then
            echo "    ✓ $session_name created on retry"
        else
            echo "    ❌ $session_name still missing (see $STARTUP_LOG)"
        fi
    done
fi

echo ""
echo "All sessions initialized"
sleep 1

echo ""
echo "  Creating terminal tabs..."

# ── LCARS server: ALWAYS start it (GUI and headless) ──
# Headless hosts (SSH/cockpit-host) have no GUI tab to open but MUST serve LCARS
# so <team>-connect.sh can reach http://<host>:<port>/api/status. (XACA-0614)
# start_lcars_server writes the team line to the RUNTIME target file; append
# the session line to the SAME file. XACA-0798: that file is
# ~/.aiteamforge/lcars-target.js (via lcars_runtime_target_file), NOT
# lcars-ui/lcars-target.js — lcars-ui/ is the lcars-watch WatchPaths dir and
# writing there made every startup restart (and SIGTERM) every LCARS server.
# XACA-1648: that file is only a fallback now; a team-launched server answers
# /lcars-target.js from its own LCARS_TEAM/LCARS_SESSION_NAME and ignores it.
echo "  Starting Finance LCARS server on port $LCARS_PORT..."
start_lcars_server "${SESSION_PREFIX}" "$LCARS_PORT" "${SESSION_PREFIX}-lcars" \
    || echo "    ⚠️  Continuing without a confirmed-ready LCARS server (see above)."
echo "window.LCARS_TARGET_SESSION = '${SESSION_PREFIX}-lcars';" >> "$(lcars_runtime_target_file)"

# ── Tabs: only when a GUI is present ──
if has_iterm_gui; then
    # iTerm2 automation using Python API for window management.
    for terminal in "${terminal_order[@]}"; do
        label="${terminals[$terminal]}"
        echo "  Opening tab: $terminal ($label)"

        # Create iTerm2 tab and attach to tmux session using Python API
        if [[ "$label" == "LCARS" ]]; then
            open_lcars_tab "$LCARS_PORT" "$ITERM_WINDOW_NAME" "LCARS" "$TMUX_SOCKET" "${SESSION_PREFIX}-lcars" "$ITERM_STARTUP_LOG" \
                || echo "    ❌ Failed to open LCARS tab (see $ITERM_STARTUP_LOG)"
            sleep 0.3
            continue
        fi

        # Create tab with retry on failure
        tab_created=false
        for attempt in 1 2 3; do
            python3 ~/dev-team/iterm2_window_manager.py \
                --action create-tab \
                --window-title "$ITERM_WINDOW_NAME" \
                --profile "Default" \
                --tab-name "$label" \
                --command "export ITERM_TAB_TITLE='$label' && tmux -L $TMUX_SOCKET attach -t $terminal" \
                2>>"$ITERM_STARTUP_LOG"
            if [[ $? -eq 0 ]]; then
                tab_created=true
                break
            fi
            echo "    Tab creation attempt $attempt failed, retrying..." >&2
            sleep 1
        done
        if [[ "$tab_created" != "true" ]]; then
            echo "    Failed to create tab: $label (see $ITERM_STARTUP_LOG)"
        fi

        sleep 0.3
    done
elif ! is_headless; then
    # Terminal.app automation
    for terminal in "${terminal_order[@]}"; do
        label="${terminals[$terminal]}"
        echo "  Opening tab: $terminal ($label)"

        osascript <<EOF
tell application "Terminal"
    activate
    tell application "System Events"
        tell process "Terminal"
            keystroke "t" using command down
        end tell
    end tell
    delay 0.5
    do script "printf '\\\\033]0;$label\\\\007' && tmux -L $TMUX_SOCKET attach -t $terminal" in front window
end tell
EOF
        sleep 0.5
    done
else
    echo "  Headless host: tmux sessions + LCARS server are up; no GUI tabs created."
    echo "  Connect from a cockpit machine: finance-connect.sh <this-host> ${PROJECTID}"
fi

echo ""

# Add Agent Panel WebView pane to each terminal tab
if has_iterm_gui; then
    echo "  Adding agent panels to terminal tabs..."

    # Wait for iTerm2 Python API to become ready (may lag after launch)
    api_ready=false
    for wait_attempt in 1 2 3 4 5; do
        if python3 ~/dev-team/iterm2_window_manager.py \
            --action select-tab \
            --window-title "$ITERM_WINDOW_NAME" \
            --tab-name "LCARS" \
            2>/dev/null; then
            api_ready=true
            break
        fi
        echo "    ⏳ Waiting for iTerm2 API (attempt $wait_attempt/5)..."
        sleep 2
    done

    if [[ "$api_ready" != "true" ]]; then
        echo "    ⚠️  iTerm2 API not ready after 10s — agent panels may not open"
    fi

    for terminal in "${terminal_order[@]}"; do
        label="${terminals[$terminal]}"
        [[ "$label" == "LCARS" ]] && continue

        panel_created=false
        for attempt in 1 2 3; do
            python3 ~/dev-team/iterm2_window_manager.py \
                --action split-agent-panel \
                --window-title "$ITERM_WINDOW_NAME" \
                --tab-name "$label" \
                --command "~/dev-team/scripts/agent-panel-display.sh $terminal" \
                2>>"$ITERM_STARTUP_LOG"
            if [[ $? -eq 0 ]]; then
                panel_created=true
                break
            fi
            echo "    ⚠️  Panel split attempt $attempt failed for $label, retrying..." >&2
            sleep 1
        done
        if [[ "$panel_created" != "true" ]]; then
            echo "    ❌ Failed to create agent panel: $label (see $ITERM_STARTUP_LOG)"
        fi

        sleep 0.3
    done
fi

echo ""

# Switch to the LCARS tab after all tabs are created
if has_iterm_gui; then
    echo "  Switching to LCARS tab..."
    python3 ~/dev-team/iterm2_window_manager.py \
        --action select-tab \
        --window-title "$ITERM_WINDOW_NAME" \
        --tab-name "LCARS" \
        2>>"$ITERM_STARTUP_LOG"
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "All Finance terminals launched in separate tabs!"
echo ""
echo "Available Sessions:"
tmux -L $TMUX_SOCKET list-sessions 2>/dev/null | grep "^${SESSION_PREFIX}-"
echo ""
echo "Finance Team Roster:"
echo "  * LCARS - Kanban Overview (Port $LCARS_PORT)"
echo "  * Grand Nagus Zek - Lead Financial Strategist"
echo "  * Quark-fin - Budget & Expense Manager"
echo "  * Nog - Investment Analyst"
echo "  * Brunt - Tax & Compliance Auditor"
echo "  * Rom - Finance Automation Engineer"
echo ""
echo "Kanban Commands Available in All Terminals:"
echo "  kb-plan \"task\"   - Start planning a task"
echo "  kb-code          - Move to coding phase"
echo "  kb-test          - Move to testing phase"
echo "  kb-done          - Mark task complete"
echo "  kb-show          - Display kanban board"
echo ""

# Report any iTerm2 errors
if [[ -n "$ITERM_STARTUP_LOG" ]] && [[ -s "$ITERM_STARTUP_LOG" ]]; then
    echo "  iTerm2 errors logged to: $ITERM_STARTUP_LOG"
fi

echo "The 285th Rule of Acquisition: No good deed ever goes unpunished."
echo "Finance Team ready for profit!"

# XACA-1380: run marker (restore what was RUNNING). Missing helper must never break this script.
. "${AITEAMFORGE_DIR:-$HOME/dev-team}/scripts/kb-run-marker.sh" 2>/dev/null \
  || { echo "warn: kb-run-marker.sh missing — this team will not be restored in last-running mode" >&2
       kb_run_marker_write() { :; }; kb_run_marker_clear() { :; }; }
kb_run_marker_write finance "$PROJECTID"

# XACA-1755: record this team's pane pids so the next startup's orphan sweep can
# prove ownership. Missing helper (older install) = no ledger = nothing swept.
if typeset -f lcars_orphan_ledger_record >/dev/null 2>&1; then
    lcars_orphan_ledger_record "finance" || true
fi
