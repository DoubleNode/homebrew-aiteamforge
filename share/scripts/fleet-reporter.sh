#!/usr/bin/env bash

#
#  fleet-reporter.sh
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
#  Copyright (c) 2026 - 2025 DoubleNode.com. All rights reserved.
#

# Fleet Status Reporter
# Collects tmux session data and reports to central monitoring server
# Run every 60 seconds from a LaunchAgent (a login-session job).
#   - tap consumers: com.aiteamforge.fleet-reporter (install-fleet-monitor.sh)
#   - the M3Pro dev box: com.devteam.fleet-reporter (scripts/generate-launchagents.py)
# Do NOT schedule it from cron on macOS (XACA-1098): cron has no user security
# session, so the login Keychain is not in its search list and the cross-machine
# kb-msg pull goes deaf (`security` exits 44 for an item that is present).
# Linux hosts have no Keychain and may still use cron:
#   * * * * * ~/dev-team/fleet-monitor/client/fleet-reporter.sh

# Ensure PATH includes common locations (cron has minimal PATH)
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

set -euo pipefail

# ============================================================================
# CONFIGURATION
# ============================================================================

# Configuration file locations
# Primary: written by install-fleet-monitor.sh to $HOME/.aiteamforge/
# Fallback: legacy path $HOME/.dev-team/ for pre-existing installs
if [ -f "$HOME/.aiteamforge/fleet-config.json" ]; then
    FLEET_CONFIG_FILE="$HOME/.aiteamforge/fleet-config.json"
elif [ -f "$HOME/.dev-team/fleet-config.json" ]; then
    FLEET_CONFIG_FILE="$HOME/.dev-team/fleet-config.json"
else
    FLEET_CONFIG_FILE="$HOME/.aiteamforge/fleet-config.json"
fi

if [ -f "$HOME/.aiteamforge/machine.json" ]; then
    MACHINE_CONFIG_FILE="$HOME/.aiteamforge/machine.json"
else
    MACHINE_CONFIG_FILE="$HOME/.dev-team/machine.json"
fi

# Machine GUID - persistent unique identifier for this machine
# Primary source: machine-identity.json written by installer
# Fallback: ~/.fleet-machine-id created on first run
MACHINE_IDENTITY_FILE="${AITEAMFORGE_DIR:-$HOME/aiteamforge}/config/machine-identity.json"
MACHINE_ID_FILE="$HOME/.fleet-machine-id"

# ============================================================================
# NEW CONFIG SYSTEM (XACA-0024)
# ============================================================================

# Read value from JSON config file using jq
read_config() {
    local file="$1"
    local path="$2"
    local default="$3"

    if [ -f "$file" ] && command -v jq &> /dev/null; then
        local value
        value=$(jq -r "$path // empty" "$file" 2>/dev/null)
        if [ -n "$value" ] && [ "$value" != "null" ]; then
            echo "$value"
            return
        fi
    fi
    echo "$default"
}

# Load configuration from new config system or fall back to environment
load_config() {
    # Fleet mode: client, standalone, or hybrid
    if [ -f "$FLEET_CONFIG_FILE" ]; then
        FLEET_MODE=$(read_config "$FLEET_CONFIG_FILE" ".mode" "client")
        CENTRAL_ENABLED=$(read_config "$FLEET_CONFIG_FILE" ".centralServer.enabled" "true")
        CENTRAL_API=$(read_config "$FLEET_CONFIG_FILE" ".centralServer.apiEndpoint" "")
        CENTRAL_AUTH_TOKEN=$(read_config "$FLEET_CONFIG_FILE" ".centralServer.authToken" "")
        LOCAL_ENABLED=$(read_config "$FLEET_CONFIG_FILE" ".localServer.enabled" "false")
        LOCAL_PORT=$(read_config "$FLEET_CONFIG_FILE" ".localServer.port" "3000")
        REPORT_INTERVAL=$(read_config "$FLEET_CONFIG_FILE" ".reporting.interval" "60")
        DASHBOARD_GROUP=$(read_config "$FLEET_CONFIG_FILE" ".dashboardGroup" "")
    else
        # Fall back to environment variables (legacy support)
        FLEET_MODE="${FLEET_MODE:-client}"
        CENTRAL_API="${FLEET_MONITOR_API:-http://localhost:3000/api/status}"
        CENTRAL_AUTH_TOKEN="${FLEET_AUTH_TOKEN:-}"
        LOCAL_PORT="${FLEET_LOCAL_PORT:-3000}"
        DASHBOARD_GROUP="${FLEET_DASHBOARD_GROUP:-}"
    fi

    # Load machine config if available
    if [ -f "$MACHINE_CONFIG_FILE" ]; then
        CONFIG_MACHINE_NAME=$(read_config "$MACHINE_CONFIG_FILE" ".machineName" "")
        CONFIG_DASHBOARD_GROUP=$(read_config "$MACHINE_CONFIG_FILE" ".dashboardGroup" "")
        # Use machine config dashboard group if not set in fleet config
        [ -z "$DASHBOARD_GROUP" ] && DASHBOARD_GROUP="$CONFIG_DASHBOARD_GROUP"
    fi

    # Build API endpoints based on mode
    case "$FLEET_MODE" in
        "client")
            API_ENDPOINTS=("${CENTRAL_API:-http://localhost:3000/api/status}")
            ;;
        "standalone")
            API_ENDPOINTS=("http://localhost:${LOCAL_PORT}/api/status")
            ;;
        "hybrid")
            API_ENDPOINTS=()
            # Add local endpoint first
            API_ENDPOINTS+=("http://localhost:${LOCAL_PORT}/api/status")
            # Add central endpoint if configured
            if [ -n "$CENTRAL_API" ]; then
                API_ENDPOINTS+=("$CENTRAL_API")
            fi
            ;;
        *)
            # Default to legacy behavior
            API_ENDPOINTS=("${FLEET_MONITOR_API:-http://localhost:3000/api/status}")
            ;;
    esac
}

# XACA-1225-002 (review round 2 self-fix): capture whether any of the
# env-var fallback's own inputs were ORIGINALLY set, BEFORE load_config()
# runs and overwrites FLEET_MODE/CENTRAL_API/CENTRAL_AUTH_TOKEN/LOCAL_PORT/
# DASHBOARD_GROUP with their defaults (FLEET_MODE="${FLEET_MODE:-client}"
# unconditionally sets the global FLEET_MODE, even when the original env var
# was unset). _fleet_status_configured() runs inside main(), long after
# load_config() has already executed at top level below — checking the
# live vars there would see load_config()'s OWN defaults and read as
# "configured" unconditionally, on every machine, defeating the check
# entirely (measured while fixing this: a completely clean env with no
# fleet-config.json/machine-identity.json/FLEET_* vars still reported
# Fleet Mode: client and attempted a report). Snapshot the pre-load_config
# answer once, here, into a var _fleet_status_configured() reads instead.
_XACA1225_FLEET_ENV_CONFIGURED=false
if [ -n "${FLEET_MODE:-}" ] || [ -n "${FLEET_MONITOR_API:-}" ] \
    || [ -n "${FLEET_AUTH_TOKEN:-}" ] || [ -n "${FLEET_LOCAL_PORT:-}" ] \
    || [ -n "${FLEET_DASHBOARD_GROUP:-}" ]; then
    _XACA1225_FLEET_ENV_CONFIGURED=true
fi

# Load configuration
load_config

# Legacy compatibility: single endpoint for non-hybrid mode
API_ENDPOINT="${API_ENDPOINTS[0]:-http://localhost:3000/api/status}"

get_machine_id() {
    # Priority 1: machine-identity.json written by installer (authoritative ID)
    if [ -f "$MACHINE_IDENTITY_FILE" ] && command -v jq &>/dev/null; then
        local id_from_identity
        id_from_identity=$(jq -r '.machineId // empty' "$MACHINE_IDENTITY_FILE" 2>/dev/null)
        if [ -n "$id_from_identity" ] && [ "$id_from_identity" != "null" ]; then
            # Mirror into the simple ID file so legacy tools stay consistent
            echo "$id_from_identity" > "$MACHINE_ID_FILE"
            echo "$id_from_identity"
            return
        fi
    fi

    # Priority 2: simple ID file from a prior reporter run
    if [ -f "$MACHINE_ID_FILE" ]; then
        cat "$MACHINE_ID_FILE"
        return
    fi

    # Priority 3: generate new UUID and save it (first run, no installer)
    local new_id
    if command -v uuidgen &> /dev/null; then
        new_id=$(uuidgen | tr '[:upper:]' '[:lower:]')
    else
        # Fallback: generate pseudo-UUID from hostname + timestamp + random
        new_id=$(echo "$(hostname)-$(date +%s)-$RANDOM" | shasum | cut -c1-36)
    fi
    echo "$new_id" > "$MACHINE_ID_FILE"
    echo "$new_id"
}

MACHINE_ID=$(get_machine_id)

# Machine identification
# Priority: FLEET_MACHINE_NAME env var > Tailscale hostname > local hostname
get_hostname() {
    # First check for explicit override
    if [ -n "${FLEET_MACHINE_NAME:-}" ]; then
        echo "$FLEET_MACHINE_NAME"
        return
    fi

    # Try to get Tailscale MagicDNS hostname (for remote access)
    local tailscale_name=""
    local tailscale_json=""
    if [ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]; then
        tailscale_json=$(/Applications/Tailscale.app/Contents/MacOS/Tailscale status --self --json 2>/dev/null)
    elif command -v tailscale &> /dev/null; then
        tailscale_json=$(tailscale status --self --json 2>/dev/null)
    fi

    if [ -n "$tailscale_json" ]; then
        # Extract the first DNSName (which is Self) and remove trailing dot
        # XACA-0782: `|| true` guards the same set -e/pipefail abort class as the
        # session-count line — grep exits 1 if the JSON has no DNSName; empty name
        # is fine, the caller falls back to hostname below.
        tailscale_name=$(echo "$tailscale_json" | grep '"DNSName"' | head -1 | sed 's/.*"DNSName": *"\([^"]*\)".*/\1/' | sed 's/\.$//') || true
    fi

    if [ -n "$tailscale_name" ]; then
        echo "$tailscale_name"
    else
        # Fallback to local hostname
        hostname
    fi
}

HOSTNAME=$(get_hostname)
# XACA-0782: `|| true` prevents a whole-script abort here (top-level, under set
# -euo pipefail). On a loopback-only host, `grep -v '127.0.0.1'` filters every
# line and exits 1; pipefail + set -e would kill the reporter before it POSTs.
# Empty IP is acceptable in the payload; aborting is not.
IP_ADDRESS=$(/sbin/ifconfig | grep 'inet ' | grep -v '127.0.0.1' | awk '{print $2}' | head -1) || true
OS_TYPE=$(uname -s)
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")

# LCARS port files directory
LCARS_PORTS_DIR="${AITEAMFORGE_DIR:-$HOME/dev-team}/lcars-ports"

# Backup status file location
BACKUP_STATUS_FILE="$HOME/aiteamforge-backups/kanban/backup-status.json"


# ============================================================================
# FUNCTIONS
# ============================================================================

# ---------------------------------------------------------------------------
# LCARS port resolution (XACA-0998)
#
# AUTHORITY MODEL -- decided in XACA-0998-002 (Q1, "Option A-prime"), signed
# off 2026-08-29. Resolution precedence, in this exact order:
#
#   1. LIVE PROCESS    -- the port the running LCARS server was launched on,
#                         joined on its exported LCARS_SESSION_NAME. Ground truth.
#   2. team-paths.json -- the canonical registry (.teams.<id>.lcars_port).
#   3. ""              -- empty string; the call site OMITS the field.
#
# <session>.port files are NEVER read on any reporting path. That is the entire
# point of the ticket. A .port file records "what some launcher wrote here
# once", not "what a dashboard link will actually reach" -- and 6 of 11 teams
# write it from a hardcoded literal that never touches the registry. The
# registry is canonical but demonstrably lossy (six damaged snapshots on this
# machine 2026-04 -> 2026-08; a restore from a stale backup on 2026-08-29
# reverted three freelance teams to pre-XACA-0838 ports while their servers
# were running on the corrected ones). Putting the live process ABOVE the
# registry means neither a stale file nor a stale registry can render a dead
# link: we report what is actually true instead of arbitrating between two
# artifacts, neither of which is ground truth.
#
# ACCEPTED TRADE-OFF (explicitly signed off): the field's semantics change from
# *configured port* to *currently-bound port*. Tier 2 covers the down/
# restarting case with the configured value, so the field disappears only when
# a team is unknown to BOTH the process table and the registry.
#
# FAIL CLOSED HERE MEANS WITHHOLD, NOT ALARM. This is a reporting path:
# unresolvable must yield "" so the caller omits lcars_port entirely. A missing
# link is safe; a wrong link is not. The *detection* path (XACA-0998-005) fails
# closed in the opposite shape -- by alarming, because silence is its failure
# mode. Different subsystem, different consumer: do not let the checker's rule
# leak into this emit path.
#
# DEPENDENCIES: tier 1 is parser-free (pgrep + ps, i.e. /usr/bin/pgrep and
# /bin/ps -- both unconditionally on the LaunchAgent plist's fixed PATH). Tier
# 2 uses jq, then python3, each behind its own `command -v` guard, mirroring
# the jq-or-degrade pattern in json_escape() below. Nothing here adds a new
# UNCONDITIONAL dependency to the reporter's core collection path, and every
# optional dependency degrades into tier 3 rather than into a wrong value.
# ---------------------------------------------------------------------------

# One-shot sweep of live LCARS servers, cached for the whole reporter run.
#
# PERFORMANCE: `ps eww` output is far larger than the single `cat` this
# replaced, and the reporter runs on a ~60s launchd cadence. Sweep ONCE and
# answer every lookup from the cached map -- never once per session.
#
# WHERE THE SWEEP MUST BE TRIGGERED FROM, AND WHY (XACA-0998-019/023).
# The cache is a plain global, so it is only shared by shells that DESCEND from
# the one that built it. get_lcars_port() is invoked as `$(get_lcars_port ...)`
# from inside get_tmux_sessions()'s per-session loop, and a command
# substitution is a SUBSHELL: a map built lazily down there dies with that
# subshell and _LCARS_LIVE_MAP_BUILT never flips in the caller, so the sweep
# re-ran once per LCARS session (measured on the review PR: 3 sweeps for 3
# sessions, ~0.118s each with 12 pids) -- exactly what the paragraph above
# promises does not happen. The fix is not in this function: every entry point
# that will resolve ports calls _lcars_build_live_map in ITS OWN scope, BEFORE
# any command substitution -- build_payload() (so one sweep covers the whole
# payload), get_tmux_sessions() and get_lcars_services() (so each stays correct
# when a test or a future caller drives it directly). The guard below makes the
# extra calls free. tests/test-xaca-0998-020-live-map-sweep-count.sh counts the
# sweeps and fails if any of those calls is removed.
#
# Map format: one record per line, "<session_name> <port> <team>". A
# newline-delimited string rather than an associative array because this script
# must run under bash 3.2 (macOS /bin/bash), which has no `declare -A`.
_LCARS_LIVE_MAP=""
_LCARS_LIVE_MAP_BUILT=false

_lcars_build_live_map() {
    if [ "$_LCARS_LIVE_MAP_BUILT" = true ]; then
        return 0
    fi
    _LCARS_LIVE_MAP_BUILT=true
    _LCARS_LIVE_MAP=""

    command -v pgrep >/dev/null 2>&1 || return 0
    command -v ps >/dev/null 2>&1 || return 0

    # pgrep exits 1 with empty output when nothing matches; `|| true` keeps
    # `set -e` from aborting the reporter when no LCARS server is running.
    local pids
    pids="$(pgrep -f 'server\.py' 2>/dev/null || true)"
    if [ -z "$pids" ]; then
        return 0
    fi

    # `while IFS= read -r` over a HERE-DOC, not `for pid in $pids` (XACA-0998-022).
    # This file is bash-only today, but the identical sweep in
    # scripts/lcars-launch-helpers.sh (_lcars_guard_live_bound_port) is sourced
    # under zsh as well, and zsh does NOT word-split an unquoted parameter
    # expansion -- the `for` form there would iterate exactly once over the
    # whole newline-joined blob and every extraction below would run on
    # garbage. The two readers are kept in the same shape deliberately so the
    # bash-only one cannot become the template someone copies into a zsh file.
    # A here-doc REDIRECT (not a pipe) keeps the loop in the current shell, so
    # accumulation into _LCARS_LIVE_MAP survives. All locals are declared
    # BEFORE the loop (zsh local-in-loop).
    local pid args session team port
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        args="$(ps eww -o args= -p "$pid" 2>/dev/null || true)"
        [ -z "$args" ] && continue

        # Only an LCARS server carries LCARS_SESSION_NAME in its environment,
        # so this doubles as the "is this actually an LCARS server" filter.
        #
        # LCARS_SESSION_NAME is the normative join key (XACA-0998-002 Q3):
        # verified across 8 live servers, every exported value is an EXACT
        # match for the reporter's own session_name -- including the multi-part
        # names (finance-personal-lcars, legal-coparenting-lcars) where a naive
        # "-lcars" strip is ambiguous. Equality join, no parsing, no inference.
        # parse_session_name() is disqualified for this: it takes the LAST
        # hyphen-part as `team`, so it returns team=lcars for every LCARS
        # session name and can never produce a registry team id.
        case "$args" in
            *" LCARS_SESSION_NAME="*) ;;
            *) continue ;;
        esac
        session="${args##* LCARS_SESSION_NAME=}"
        session="${session%%[[:space:]]*}"
        [ -z "$session" ] && continue

        team=""
        case "$args" in
            *" LCARS_TEAM="*)
                team="${args##* LCARS_TEAM=}"
                team="${team%%[[:space:]]*}"
                ;;
        esac

        # Bound port = the first integer token immediately after "server.py ".
        # Same extraction aiteamforge-doctor.sh::check_lcars_port_drift() uses
        # (the one live-process read already proven in this codebase). If
        # "server.py " is absent the expansion is a no-op and the digit trim
        # yields "", so the record is skipped rather than guessed at.
        port="${args#*server.py }"
        port="${port%%[![:digit:]]*}"
        case "$port" in
            ''|*[!0-9]*) continue ;;
            0*) continue ;;
        esac

        _LCARS_LIVE_MAP="${_LCARS_LIVE_MAP}${session} ${port} ${team}
"
    done <<_LBLM_EOF
$pids
_LBLM_EOF

    return 0
}

# Tier 1 lookup: exact-equality join of $1 against a live server's
# LCARS_SESSION_NAME. Prints every DISTINCT bound port for that session name,
# space-separated, or nothing at all. Always exits 0.
#
# WHY IT REPORTS ALL OF THEM RATHER THAN THE FIRST (XACA-0998-024).
# Normally there is exactly one. Two servers can claim one session name --
# a genuine split-brain -- and this used to resolve it with
# `awk '{print $2; exit}'`, i.e. by picking whichever pgrep listed first.
# That is a coin flip presented to the dashboard as a fact. Enumerating
# instead lets get_lcars_port() see the ambiguity and WITHHOLD, per the
# fail-closed shape this reporting path is signed off on: a missing link is
# safe, a wrong link is not.
#
# This deliberately mirrors _lcars_guard_live_bound_port() in
# scripts/lcars-launch-helpers.sh, which also returns all of them. The two
# readers now SEE the same thing and differ only in what they DO with it --
# the guard surfaces the split-brain to a human at startup, this one omits
# the field. That inversion is intentional and is the whole reason both
# functions enumerate rather than guess.
#
# Distinctness matters: two PIDs of one process group report the same port and
# must not read as a conflict, so the count is over distinct VALUES, not rows.
_lcars_live_ports_for_session() {
    local session_name="$1"
    [ -n "$session_name" ] || return 0
    _lcars_build_live_map
    [ -n "$_LCARS_LIVE_MAP" ] || return 0
    printf '%s' "$_LCARS_LIVE_MAP" | awk -v want="$session_name" '
        $1 == want && $2 != "" && !seen[$2]++ { out = (out == "" ? $2 : out " " $2) }
        END { if (out != "") print out }
    '
}

# Tier 2 lookup: the canonical registry, .teams.<team_id>.lcars_port.
#
# The session -> team-id bridge here is the naive "-lcars" suffix strip, and it
# is BEST-EFFORT by design -- documented rather than hidden. Two known-invalid
# classes: (a) the three legal orphan sessions (legal-lcars,
# legal-personal-lcars, legal-coparent-lcars) strip to ids that do not exist in
# the registry, which holds only legal-coparenting; (b) five of mainevent's six
# registry entries have no session of their own at all -- there is only ever
# one mainevent-lcars session for the whole team -- so the strip is
# structurally inapplicable to them. Both classes simply miss and fall through
# to tier 3, which is the correct outcome: no entry, no link.
#
# Tier 1 needs no mapping whatsoever; that is precisely why LCARS_SESSION_NAME
# is normative and this strip survives only down here on the fallback branch.
_lcars_registry_port_for_team() {
    local team_id="$1"
    [ -n "$team_id" ] || return 0

    # Same resolution aiteamforge_paths.py uses: $AITEAMFORGE_CONFIG wins,
    # otherwise the well-known dotdir path.
    local registry="${AITEAMFORGE_CONFIG:-$HOME/.aiteamforge/team-paths.json}"
    [ -f "$registry" ] || return 0

    local port=""
    if command -v jq >/dev/null 2>&1; then
        port="$(jq -r --arg t "$team_id" '.teams[$t].lcars_port // empty' "$registry" 2>/dev/null | head -1 || true)"
    elif command -v python3 >/dev/null 2>&1; then
        port="$(REGISTRY="$registry" TEAM_ID="$team_id" python3 -c '
import json, sys
from os import environ
try:
    with open(environ["REGISTRY"]) as fh:
        data = json.load(fh)
except Exception:
    sys.exit(0)
teams = data.get("teams") if isinstance(data, dict) else None
if not isinstance(teams, dict):
    sys.exit(0)
entry = teams.get(environ["TEAM_ID"])
if not isinstance(entry, dict):
    sys.exit(0)
value = entry.get("lcars_port")
if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
    sys.exit(0)
print(value)
' 2>/dev/null || true)"
    fi

    # Reject null / non-integer / <= 0 / leading-zero values rather than emit a
    # malformed JSON number. A bad registry entry degrades to tier 3 (no field),
    # never to a wrong link. "0" and "007" are both caught by the 0* arm.
    case "$port" in
        ''|*[!0-9]*) return 0 ;;
        0*) return 0 ;;
    esac

    printf '%s' "$port"
}

# Get LCARS port for a session (if available).
#
# CONTRACT (unchanged, and load-bearing): prints a bare integer on success or
# an EMPTY string when unresolvable, and always exits 0. The call site in
# get_tmux_sessions() gates on `[ -n "$lcars_port" ]` before appending the
# `,"lcars_port":<n>` JSON fragment, so an empty return omits the field
# cleanly. Never print diagnostics to stdout here and never exit non-zero --
# the first lands inside the payload, the second aborts the reporter under
# `set -e`.
get_lcars_port() {
    local session_name="$1"
    local port=""

    # Tier 1 -- live process. Ground truth.
    #
    # An AMBIGUOUS tier-1 answer (two live servers exporting the same
    # LCARS_SESSION_NAME on different ports) is not a tier-1 miss and must not
    # fall through to tier 2: the registry records intent, and under a
    # split-brain "intent" is just a third opinion about which of two running
    # servers a dashboard link should open. Withhold outright (XACA-0998-024).
    # This is the ONE place the tier chain short-circuits to tier 3 without
    # consulting tier 2, and it does so in the safe direction -- no field
    # rather than a coin-flip field.
    port="$(_lcars_live_ports_for_session "$session_name")"
    case "$port" in
        '')
            ;;
        *' '*)
            echo ""
            return 0
            ;;
        *)
            printf '%s\n' "$port"
            return 0
            ;;
    esac

    # Tier 2 -- canonical registry, via the best-effort session -> team strip.
    port="$(_lcars_registry_port_for_team "${session_name%-lcars}")"
    if [ -n "$port" ]; then
        printf '%s\n' "$port"
        return 0
    fi

    # Tier 3 -- withhold. $LCARS_PORTS_DIR/<session>.port is deliberately NOT
    # consulted, on this or any other reporting path.
    echo ""
    return 0
}

# Get theme color for a session (if available)
# Looks for theme file at ~/dev-team/lcars-ports/{session_name}.theme
get_theme_color() {
    local session_name="$1"
    local theme_file="$LCARS_PORTS_DIR/${session_name}.theme"

    if [ -f "$theme_file" ]; then
        cat "$theme_file"
    else
        echo ""
    fi
}

# Get tab order for a session (if available)
# Looks for order file at ~/dev-team/lcars-ports/{session_name}.order
get_tab_order() {
    local session_name="$1"
    local order_file="$LCARS_PORTS_DIR/${session_name}.order"

    if [ -f "$order_file" ]; then
        cat "$order_file"
    else
        echo ""
    fi
}

# Check if session is an LCARS terminal
is_lcars_session() {
    local session_name="$1"
    # Case-insensitive check for "lcars" in session name
    grep -qi "lcars" <<<"$session_name" && return 0 || return 1
}

# Get backup status JSON (if available)
# Returns the backup_status object or empty string if not available
get_backup_status() {
    if [ -f "$BACKUP_STATUS_FILE" ]; then
        # Read and return the backup status JSON
        cat "$BACKUP_STATUS_FILE" 2>/dev/null || echo ""
    else
        echo ""
    fi
}

# Escape a string for safe inclusion in a JSON string value.
# Handles: backslash, double-quote, newline, carriage return, tab,
# and other ASCII control characters (U+0000–U+001F).
# Prefers jq (handles full Unicode and all control chars correctly);
# falls back to a sed+awk pipeline when jq is unavailable.
json_escape() {
    local input="$1"
    if command -v jq &>/dev/null; then
        # jq @json produces a quoted JSON string; strip the outer quotes
        # to return just the escaped content for interpolation.
        jq -rn --arg v "$input" '$v | @json' | sed 's/^"\(.*\)"$/\1/'
    else
        # Fallback: sed pipeline — order is critical:
        # 1. Backslashes first (must precede all other substitutions)
        # 2. Double-quotes
        # 3. Tab, carriage return
        # 4. Newlines via awk (BSD sed lacks multi-line GNU extensions)
        printf '%s' "$input" \
            | sed 's/\\/\\\\/g' \
            | sed 's/"/\\"/g' \
            | sed $'s/\t/\\\\t/g' \
            | sed $'s/\r/\\\\r/g' \
            | awk '{if(NR>1) printf "\\n"; printf "%s", $0} END{printf "\n"}'
    fi
}

# Parse tmux session name into components
parse_session_name() {
    local session_name="$1"
    local division=""
    local project=""
    local team=""

    # Split by hyphens
    IFS='-' read -ra PARTS <<< "$session_name"

    # Determine structure based on number of parts
    if [ ${#PARTS[@]} -eq 2 ]; then
        # Simple format: division-team (e.g., ios-bridge)
        division="${PARTS[0]}"
        team="${PARTS[1]}"
    elif [ ${#PARTS[@]} -ge 3 ]; then
        # Check if this is a multi-project format
        # We need to determine where project ends and team begins
        # For now, assume: division-project-team or division-group-project-team
        division="${PARTS[0]}"

        # If 3 parts: division-project-team
        if [ ${#PARTS[@]} -eq 3 ]; then
            project="${PARTS[1]}"
            team="${PARTS[2]}"
        else
            # If 4+ parts: division-group-project-team (e.g., freelance-acme-workstats-command)
            # Join middle parts as project name
            project="${PARTS[1]}"
            last_index=$((${#PARTS[@]} - 1))
            for ((i=2; i<last_index; i++)); do
                project="${project}-${PARTS[i]}"
            done
            team="${PARTS[$last_index]}"
        fi
    else
        # Unknown format, treat whole thing as division
        division="$session_name"
        team="unknown"
    fi

    echo "$division|$project|$team"
}

# Auto-discover team names from available sources.
# Priority order:
#   1. .aiteamforge-config team_paths keys (authoritative for this install)
#   2. Directories under $AITEAMFORGE_DIR/ that contain a kanban board
#   3. Hardcoded fallback list (covers pre-config and legacy installs)
discover_team_names() {
    local teams=()
    local config_file="${AITEAMFORGE_DIR:-$HOME/aiteamforge}/.aiteamforge-config"

    # Strategy 1: read team_paths keys from .aiteamforge-config
    if [ -f "$config_file" ] && command -v jq &>/dev/null; then
        while IFS= read -r team; do
            [ -n "$team" ] && teams+=("$team")
        done < <(jq -r '.team_paths // {} | keys[]' "$config_file" 2>/dev/null)
    fi

    # Strategy 2: scan AITEAMFORGE_DIR subdirectories for kanban boards
    if [ ${#teams[@]} -eq 0 ]; then
        local forge_dir="${AITEAMFORGE_DIR:-$HOME/aiteamforge}"
        if [ -d "$forge_dir" ]; then
            for dir in "$forge_dir"/*/; do
                [ -d "$dir" ] || continue
                local team_name
                team_name=$(basename "$dir")
                # Skip known non-team directories
                case "$team_name" in
                    config|logs|backups|tmp|cache|crews|Formula|libexec|tests) continue ;;
                esac
                # Presence of a kanban board is a strong signal this is a team dir
                if [ -f "${dir}kanban/kanban-board.json" ] || [ -f "${dir}kanban-board.json" ]; then
                    teams+=("$team_name")
                fi
            done
        fi
    fi

    # Strategy 3: hardcoded fallback — used when config and dir scan both come up empty
    if [ ${#teams[@]} -eq 0 ]; then
        teams=(academy android command dns firebase freelance ios legal mainevent medical)
    fi

    printf '%s\n' "${teams[@]}"
}

# Find all tmux sockets (team-specific sockets in /tmp/)
find_tmux_sockets() {
    local sockets=()

    # Discover team names dynamically; fall back to hardcoded list if needed
    local team_names
    team_names=$(discover_team_names)

    # Check for team-specific sockets directly in /tmp/
    # These are socket files (type 's') owned by current user
    while IFS= read -r team; do
        [ -n "$team" ] || continue
        local socket="/tmp/${team}"
        if [ -S "$socket" ]; then
            sockets+=("$socket")
        fi
    done <<< "$team_names"

    # Also check standard tmux socket directory. XACA-2054: computed exactly the
    # way tmux computes it (${TMUX_TMPDIR:-/tmp}, empty = unset), so sockets
    # moved out of /tmp are still enumerated.
    local uid tmux_sock_dir
    uid=$(id -u)
    tmux_sock_dir="${TMUX_TMPDIR:-/tmp}"
    tmux_sock_dir="${tmux_sock_dir%/}/tmux-${uid}"
    if [ -d "$tmux_sock_dir" ]; then
        for socket in "$tmux_sock_dir"/*; do
            if [ -S "$socket" ]; then
                sockets+=("$socket")
            fi
        done
    fi

    # Return sockets, one per line
    printf '%s\n' "${sockets[@]}"
}

# Get tmux session information from all sockets
get_tmux_sessions() {
    if ! command -v tmux &> /dev/null; then
        echo "[]"
        return
    fi

    local sessions="[]"
    local first=true
    local found_any=false

    # Find all tmux sockets
    local sockets
    sockets=$(find_tmux_sockets)

    if [ -z "$sockets" ]; then
        echo "[]"
        return
    fi

    # XACA-0998-019/023: build the live-process map HERE, in this function's
    # own shell, BEFORE the loop -- exactly as get_lcars_services() already
    # does. get_lcars_port() below is called as `$(get_lcars_port ...)`, and a
    # command substitution is a subshell: left to build the map lazily, it
    # rebuilt it once per LCARS session and threw it away each time. Priming it
    # in this scope means every one of those subshells inherits a map that is
    # already built, so the `ps eww` sweep happens once for this whole call.
    # See the "WHERE THE SWEEP MUST BE TRIGGERED FROM" note above
    # _LCARS_LIVE_MAP; the call is idempotent via _LCARS_LIVE_MAP_BUILT.
    _lcars_build_live_map

    # Iterate through each socket
    while IFS= read -r socket; do
        [ -z "$socket" ] && continue

        # Get sessions from this socket
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            found_any=true

            # Parse tmux list-sessions output
            # Format: session_name: X windows (created DATE) [attached]

            session_name=$(echo "$line" | awk -F: '{print $1}')
            # XACA-0782: `|| echo 0` keeps windows numeric AND guards the set -e/
            # pipefail abort class (grep -o exits 1 if the line has no "N windows").
            windows=$(echo "$line" | grep -o '[0-9]* windows' | awk '{print $1}' || echo 0)
            attached=$(grep -q 'attached' <<<"$line" && echo "true" || echo "false")

            # Extract creation date
            created_str=$(echo "$line" | sed -n 's/.*created \(.*\)) .*/\1/p')

            # Convert to ISO 8601 timestamp (approximation)
            if [ -n "$created_str" ]; then
                created_timestamp=$(date -j -f "%a %b %d %H:%M:%S %Y" "$created_str" "+%Y-%m-%dT%H:%M:%S.000Z" 2>/dev/null || echo "$TIMESTAMP")
            else
                created_timestamp="$TIMESTAMP"
            fi

            # Calculate uptime in seconds
            created_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%S.000Z" "$created_timestamp" "+%s" 2>/dev/null || date "+%s")
            current_epoch=$(date "+%s")
            uptime_seconds=$((current_epoch - created_epoch))

            # Parse session name
            IFS='|' read -r division project team <<< "$(parse_session_name "$session_name")"

            # Escape user-controllable string values before JSON interpolation
            local session_name_esc division_esc team_esc
            session_name_esc=$(json_escape "$session_name")
            division_esc=$(json_escape "$division")
            team_esc=$(json_escape "$team")

            # Build JSON object for this session
            if [ "$first" = true ]; then
                first=false
                sessions="["
            else
                sessions="${sessions},"
            fi

            # Handle project field (null if empty, quoted string if present)
            if [ -z "$project" ]; then
                project_json="null"
            else
                project_json="\"$(json_escape "$project")\""
            fi

            # Check for LCARS port (for LCARS terminals)
            lcars_port_json=""
            if grep -qi "lcars" <<<"$session_name"; then
                lcars_port=$(get_lcars_port "$session_name")
                if [ -n "$lcars_port" ]; then
                    lcars_port_json=",\"lcars_port\":$lcars_port"
                fi
            fi

            # Check for theme color (any terminal can have one)
            theme_color_json=""
            theme_color=$(get_theme_color "$session_name")
            if [ -n "$theme_color" ]; then
                theme_color_json=",\"theme_color\":\"$(json_escape "$theme_color")\""
            fi

            # Check for tab order (for sorting in Fleet Monitor)
            tab_order_json=""
            tab_order=$(get_tab_order "$session_name")
            if [ -n "$tab_order" ]; then
                tab_order_json=",\"tab_order\":$tab_order"
            fi

            sessions="${sessions}{\"name\":\"$session_name_esc\",\"division\":\"$division_esc\",\"project\":$project_json,\"team\":\"$team_esc\",\"windows\":$windows,\"attached\":$attached,\"created\":\"$created_timestamp\",\"uptime_seconds\":$uptime_seconds${lcars_port_json}${theme_color_json}${tab_order_json}}"

        done < <(tmux -S "$socket" list-sessions 2>/dev/null || true)
    done <<< "$sockets"

    if [ "$first" = false ]; then
        sessions="${sessions}]"
    fi

    echo "$sessions"
}

# Get LCARS service records independent of tmux session enumeration (XACA-0983).
#
# WHY THIS EXISTS: get_lcars_port() is only ever CALLED from inside
# get_tmux_sessions()'s loop over live tmux sessions (see "Check for LCARS
# port" above). When a team's <team>-lcars tmux session dies (e.g. a
# health-check self-heal that kills-without-recreating -- see
# lcars-health-check.sh's _hc_heal_noncanonical_port, XACA-0983 fix (a)), that
# loop never iterates for the team and the reporter emits NOTHING for it, even
# though its server may still be answering.
#
# This is a MACHINE-LEVEL array, deliberately NOT nested under sessions[] --
# nesting it there would recreate the exact bug it fixes: a session-less team
# would still be structurally absent from the payload.
#
# ---- XACA-0998: THE ENUMERATION SOURCE CHANGED ---------------------------
# This function used to glob $LCARS_PORTS_DIR/*-lcars.port for its catalog. It
# no longer reads .port files at all -- the signed-off authority model (see the
# block above get_lcars_port()) removes them from EVERY reporting path, and
# this was the file's second, independent .port reader. Leaving it would have
# made the fix merely look done while the service catalog kept publishing stale
# ports and curl-probing the wrong ones.
#
# Enumeration is now the live-process sweep (_lcars_build_live_map), and each
# record's port goes through get_lcars_port() -- the SAME precedence chain
# sessions[] uses, so the two can never disagree about a team.
#
# WHY NOT ALSO ENUMERATE REGISTRY-KNOWN TEAMS as known-but-not-running entries:
# because team-paths.json carries no machine attribution. Every one of its
# entries (25 on this machine) looks identical whether the team is hosted here
# or on another machine in the fleet, so seeding this array from the registry
# would fabricate machine-level service records on EVERY host for teams that
# live elsewhere -- lighting up phantom LCARS cards fleet-wide. lcars_services[]
# is by definition a report about THIS machine; a fleet-wide registry cannot
# scope it. The live process table can, and does.
#
# Coverage after the change -- the XACA-0983 gap stays closed:
#   session alive + server alive  -> sessions[] AND lcars_services[]
#   session DEAD  + server alive  -> lcars_services[]   <- the XACA-0983 case
#   session alive + server DEAD   -> sessions[] (name-based LCARS gate still
#                                   fires; the port field is omitted, which is
#                                   the accepted semantic change)
#   session DEAD  + server DEAD   -> nothing. Previously a stale .port file
#                                   produced a phantom entry with
#                                   reachable=false; under the signed-off model
#                                   that record correctly disappears.
#
# Forward/backward compatibility: an old server ignores this unknown top-level
# key; this reporter still emits sessions[] unchanged, so an old server sees
# no behavior change. See server.js parseFleetData() for the other half of the
# contract -- it requires a non-empty division and team plus a finite numeric
# port on every record, and passes `source` straight through.
get_lcars_services() {
    local have_curl=false
    command -v curl &>/dev/null && have_curl=true

    # Pass 1: collect (session_name, division, project, team, port) tuples from
    # the live-process sweep. Cheap and synchronous -- no network I/O here, and
    # the `ps` sweep itself is cached across the whole reporter run.
    #
    # division/project/team are still derived with the SAME parse_session_name()
    # used for sessions[] above -- deliberately unchanged, so a server-side
    # consumer (parseFleetData in server.js) can key a service record into the
    # exact same divisionKey/projectKey/teamKey a live session for that same
    # LCARS terminal would produce, instead of inventing a second, incompatible
    # naming scheme it would have to reconcile. parse_session_name() is
    # disqualified for PORT resolution (it yields team=lcars for every LCARS
    # session name), not for the display hierarchy it was written for.
    _lcars_build_live_map

    local -a session_names=() divisions=() projects=() teams=() ports=()
    # live_port/live_team are deliberately read-and-discarded: they name fields
    # 2 and 3 of the live-map record so the read below stays self-documenting,
    # but the port is re-resolved through get_lcars_port() (see the comment in
    # the loop) rather than trusted from the map. Keeping the descriptive names
    # is worth one suppression; renaming them to _ would hide the record shape.
    local session_name live_port live_team division project team port

    # shellcheck disable=SC2034
    while read -r session_name live_port live_team; do
        [ -n "$session_name" ] || continue

        # Resolve through the shared precedence chain rather than trusting the
        # map's own port directly, so this catalog and sessions[] can never
        # report different ports for the same terminal.
        port="$(get_lcars_port "$session_name")"
        case "$port" in
            ''|*[!0-9]*) continue ;;
        esac

        IFS='|' read -r division project team <<< "$(parse_session_name "$session_name")"

        # server.js drops any record with an empty division or team; skip it
        # here rather than emit one that is silently discarded downstream.
        [ -n "$division" ] || continue
        [ -n "$team" ] || continue

        session_names+=("$session_name")
        divisions+=("$division")
        projects+=("$project")
        teams+=("$team")
        ports+=("$port")
    done <<< "$_LCARS_LIVE_MAP"

    if [ ${#session_names[@]} -eq 0 ]; then
        echo "[]"
        return
    fi

    # Pass 2: probe reachability IN PARALLEL, not serially. This reporter runs
    # on a ~30-60s cron/LaunchAgent cadence; probing N teams serially at up to
    # --max-time each would multiply wall time by N and risk the reporter
    # overrunning its own cadence (flagged explicitly in the XACA-0983 decision
    # doc section 4.1). Each probe writes its verdict to a scratch file; we wait
    # for all of them, then assemble JSON synchronously with no I/O left to do.
    #
    # The probe is NOT redundant now that enumeration is live-process-based: a
    # server can be bound and still not answering (wedged, mid-startup, or
    # bound to an interface this probe cannot reach), which is exactly what
    # reachable=false is for.
    local tmp_dir=""
    if [ "$have_curl" = true ]; then
        tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/fleet-lcars-probe.XXXXXX" 2>/dev/null || echo "")
    fi
    if [ -n "$tmp_dir" ]; then
        trap 'command rm -rf "$tmp_dir"' RETURN

        local i
        for i in "${!ports[@]}"; do
            (
                if curl -s --connect-timeout 1 --max-time 2 "http://localhost:${ports[$i]}/api/status" > /dev/null 2>&1; then
                    echo "true" > "$tmp_dir/$i"
                else
                    echo "false" > "$tmp_dir/$i"
                fi
            ) &
        done
        wait
    fi

    local -a entries=()
    local reachable_json session_esc division_esc project_json team_esc i
    for i in "${!ports[@]}"; do
        reachable_json="null"
        if [ -n "$tmp_dir" ] && [ -f "$tmp_dir/$i" ]; then
            reachable_json=$(cat "$tmp_dir/$i")
        fi
        session_esc=$(json_escape "${session_names[$i]}")
        division_esc=$(json_escape "${divisions[$i]}")
        team_esc=$(json_escape "${teams[$i]}")
        if [ -z "${projects[$i]}" ]; then
            project_json="null"
        else
            project_json="\"$(json_escape "${projects[$i]}")\""
        fi
        entries+=("{\"session_name\":\"$session_esc\",\"division\":\"$division_esc\",\"project\":$project_json,\"team\":\"$team_esc\",\"port\":${ports[$i]},\"reachable\":$reachable_json,\"source\":\"live-process\"}")
    done

    local joined
    joined=$(IFS=,; echo "${entries[*]}")
    echo "[$joined]"
}

# ----------------------------------------------------------------------------
# Machine-level "system" container (XACA-1031-001, EPIC-0061 Design Decision 8)
#
# Cached with a plain global + "_BUILT" guard flag, same shape as
# _lcars_build_live_map above -- bash 3.2 (macOS /bin/bash) has no
# associative arrays. NOTE: unlike _lcars_build_live_map, this guard buys
# nothing ACROSS reporter invocations -- this script is a one-shot process
# re-exec'd by cron/launchd every ~60s, so the global is reset to "" every
# run regardless. It is kept anyway because (a) it matches the established
# precedent so a future reader isn't left wondering why this one omits it,
# and (b) it protects any future caller that invokes the getter more than
# once WITHIN a single run, same as the live-map guard does for its sweep.
#
# Scope: this reports the WORKING-DIR installed AITeamForge version --
# homebrew-tap's aiteamforge-doctor.sh calls this exact concept "working-dir
# installed version" (its check_version_drift() function) and resolves it
# from its sources in priority order, none of which invoke `brew` as a
# subprocess (a `brew --prefix`/`brew list` fork means a Ruby VM startup
# every ~60s on every consumer machine, forever -- ruled out deliberately):
#
#   1. `.installed-version` stamp -- post-upgrade truth: what
#      aiteamforge-upgrade.sh actually wrote to the working dir the last
#      time `aiteamforge upgrade` ran. Most accurate when present.
#   2. Homebrew Cellar directory, read as a plain filesystem path (see
#      _get_aiteamforge_cellar_version below) -- what brew installed. This
#      is the ONLY source with a real answer on a machine that has
#      installed AITeamForge but never once run `aiteamforge upgrade`:
#      the stamp above was historically written ONLY by the upgrade flow, so a
#      machine provisioned before XACA-1102 may lack it. Those
#      machines are exactly the most-drifted, least-monitored ones --
#      the case this ticket exists to catch -- so skipping this source
#      would make the feature blind on precisely the hosts it targets.
#      (The legacy `.aiteamforge-config` "version" field was retired as a source
#      by XACA-1102: it is install-time only and goes stale. It now survives only
#      as the one-time seed that writes the stamp -- aitf_backfill_installed_version
#      in homebrew-tap's libexec/lib/installed-version.sh -- so source 1 is
#      populated on every installed box once any `aiteamforge` command runs.)
#   3. Neither resolves -- omit the "aiteamforge" key entirely.
#
# All reads are local files under $AITEAMFORGE_DIR (default ~/aiteamforge)
# or the Cellar path -- no network, no `brew` invocation of any kind.
#
# On this dev machine (M3Pro) the AITeamForge tap must NEVER be installed
# (see CLAUDE.md), so both sources are expected to be absent here --
# that is the correct, common case, not a bug. Absence must still produce
# a valid "system" container -- "system" and "system.versions" are ALWAYS
# present -- but the "aiteamforge" LEAF is OMITTED (not null, not empty
# string) when it can't be read, per the single "uncollectable field is
# omitted" convention XACA-1091 froze for every key in this shared block.
# See build_payload() for where $_AITEAMFORGE_VERSION becomes `{}` vs
# `{"aiteamforge":"..."}`.
_AITEAMFORGE_VERSION=""
_AITEAMFORGE_VERSION_BUILT=false

# Compare two dot-separated version strings NUMERICALLY, component by
# component. Returns 0 (true, shell success) if $1 > $2, 1 otherwise.
#
# Why this exists at all: brew keeps old kegs around, so
# Cellar/aiteamforge/ can hold more than one version directory, and a
# lexicographic pick is WRONG -- "0.20.3" sorts BEFORE "0.9.0" as a string
# (the character '2' < '9'), which would silently report a downgrade at
# the current live version. Comparing each dot-separated field as an
# integer avoids that trap entirely.
#
# Bash 3.2 safe: indexed arrays (not associative), `read -ra`, and a
# C-style `for` loop are all supported since bash 2.x.
_version_gt() {
    local a="$1" b="$2"
    local -a a_parts b_parts
    IFS='.' read -ra a_parts <<< "$a"
    IFS='.' read -ra b_parts <<< "$b"

    local len=${#a_parts[@]}
    if [ ${#b_parts[@]} -gt "$len" ]; then
        len=${#b_parts[@]}
    fi

    local i ai bi
    for ((i = 0; i < len; i++)); do
        ai="${a_parts[i]:-0}"
        bi="${b_parts[i]:-0}"
        # Strip any trailing non-digit content (brew revision suffixes like
        # "3_1", pre-release tags) so the arithmetic comparison below never
        # sees a non-numeric operand; an empty result after stripping (a
        # component that was non-numeric start-to-finish) counts as 0.
        ai="${ai%%[!0-9]*}"; [ -z "$ai" ] && ai=0
        bi="${bi%%[!0-9]*}"; [ -z "$bi" ] && bi=0
        if [ "$ai" -gt "$bi" ]; then
            return 0
        elif [ "$ai" -lt "$bi" ]; then
            return 1
        fi
        # Equal in this component -- fall through to compare the next one.
    done
    return 1
}

# Normalize a Homebrew Cellar keg DIRECTORY NAME into the clean, dotted
# numeric string the frozen contract requires for `versions.aiteamforge`
# (kanban/plans/XACA-1091/CONTRACT-system-block.md: "semver, no leading v").
#
# Why this exists (XACA-1031-019, code review on PR #818): brew keg dirs are
# not always a clean semver token. A revision bump names the dir
# "0.20.3_1" (trailing "_1" is NOT part of the version), and a HEAD/
# pre-release build can carry its own non-numeric suffix. _version_gt()
# above ALREADY strips exactly this shape for ITS OWN numeric comparison
# (`ai="${ai%%[!0-9]*}"`) -- the SELECTION of which keg is "best" was never
# wrong. What was wrong is that the raw, unnormalized directory name was
# then sent VERBATIM over the wire: the server's isVersionOutdated() does a
# strict per-component digit parse and rejects a non-numeric component
# (`3_1`) as unparseable, returning null -- which surfaces as a permanent
# amber UNKNOWN badge for a machine whose version is perfectly well known.
#
# DECISION: normalize HERE, at the reporter, not server-side. The frozen
# contract's ownership table lists `versions.aiteamforge` as an XACA-1031
# (reporter-owned) field, with `latest`/`outdated` explicitly carved out as
# the only SERVER-INJECTED leaves in this block -- i.e. the contract already
# draws the line at "producer owns the raw field, server owns derived
# fields". Stripping it server-side instead would blur that boundary and
# require every current AND future producer of this field to duplicate the
# same tolerance logic. A machine running an already-deployed, un-upgraded
# reporter binary keeps sending the raw string until its reporter script is
# refreshed -- exactly the same propagation path every other reporter-side
# fix in this file takes (including the `local v` fix in this same PR); it
# is not a gap unique to this fix.
#
# Applies _version_gt's own per-component rule -- strip from the first
# non-digit character to the end of that dot-separated component, defaulting
# a component that is non-numeric start-to-finish to "0" -- so the reported
# string can never disagree with what the selection logic upstream already
# treated it as. A HEAD/pre-release build's non-numeric leading token (e.g.
# "abc1234") therefore collapses to "0"; this function does not invent a
# richer answer than _version_gt's own comparator already gives that case.
#
# Bash 3.2 safe (same primitives as _version_gt: indexed arrays, `read -ra`,
# a C-style `for` loop, `${var%%pattern}`).
_normalize_aiteamforge_version() {
    local raw="$1"
    [ -n "$raw" ] || { printf ''; return 0; }

    # Strip a leading "v" BEFORE component parsing. The contract specifies
    # "semver, no leading v", and aiteamforge-doctor.sh:663 does `sed 's/^v//'`
    # on this same stamp -- so a "v0.20.3" stamp is a real shape in this fleet,
    # not a hypothetical. Without this, the leading-component check below sees
    # "v0" -> strips to empty -> returns empty, turning a perfectly readable
    # version into an omitted field. That would be a NEW false-UNKNOWN of
    # exactly the class XACA-1031-019/023 exist to remove.
    raw="${raw#v}"

    local -a parts
    IFS='.' read -ra parts <<< "$raw"

    local out="" i part clean
    for ((i = 0; i < ${#parts[@]}; i++)); do
        part="${parts[i]}"
        clean="${part%%[!0-9]*}"

        # XACA-1031-024: a LEADING component that strips to nothing means the
        # token is not a version at all (a HEAD keg like "HEAD-abc1234").
        # Returning "0" for it would be a confident lie: isVersionOutdated("0",
        # "0.20.4") is TRUE, so the card renders "v0 OUTDATED" and tells the
        # operator to upgrade a machine that is AHEAD of the release. Return
        # empty instead -- empty flows into the existing omit path and the card
        # renders an honest UNKNOWN, per this file's omit-don't-invent rule.
        # Note "0" itself is a legitimate numeric component and is preserved:
        # only an EMPTY strip result is rejected, not a zero one.
        if [ -z "$clean" ]; then
            if [ "$i" -eq 0 ]; then
                printf ''
                return 0
            fi
            clean=0
        fi

        if [ -z "$out" ]; then
            out="$clean"
        else
            out="${out}.${clean}"
        fi
    done

    printf '%s' "$out"
}

# Resolve the installed AITeamForge version from the Homebrew Cellar
# directory as a plain filesystem read -- NEVER via `brew --prefix` or
# `brew list`, both of which fork a Ruby VM (see the container-level
# comment above for why that cost is unacceptable on a 60s cadence).
#
# Homebrew's install prefix is one of exactly two well-known locations
# depending on CPU architecture (Apple Silicon vs Intel); a machine only
# ever has ONE of these active, so probing both and stopping at the first
# one containing a Cellar/aiteamforge directory is sufficient -- there is
# no scenario where checking further would change the answer.
#
# AITEAMFORGE_CELLAR_PREFIXES (space-separated list) overrides the default
# probe list -- this is the "overridable variable" tests point the probe
# at a synthetic Cellar under a scratch directory with, instead of ever
# touching a real /opt/homebrew or /usr/local.
#
# Prints the resolved version token on stdout, NORMALIZED per
# _normalize_aiteamforge_version() above (XACA-1031-019) -- or nothing if no
# Cellar directory was found on any probed prefix, or it was found but empty.
# Only the final selected "best" is normalized; the internal tie-break loop
# still compares raw directory names through _version_gt(), which already
# tolerates the same suffixes on both operands and is left untouched.
_get_aiteamforge_cellar_version() {
    local prefixes prefix cellar_dir best d dname
    prefixes="${AITEAMFORGE_CELLAR_PREFIXES:-/opt/homebrew /usr/local}"
    best=""

    for prefix in $prefixes; do
        cellar_dir="${prefix}/Cellar/aiteamforge"
        [ -d "$cellar_dir" ] || continue

        # Unquoted glob is intentional and safe here: no nullglob in bash
        # 3.2, so a no-match leaves the literal pattern, and `[ -d ... ]`
        # below simply rejects it (mirrors the existing pgrep/ps `|| true`
        # empty-result handling elsewhere in this file).
        for d in "$cellar_dir"/*/; do
            [ -d "$d" ] || continue
            dname="$(basename "$d")"
            [ -z "$dname" ] && continue
            if [ -z "$best" ]; then
                best="$dname"
            elif _version_gt "$dname" "$best"; then
                best="$dname"
            fi
        done

        # Found a Cellar dir for aiteamforge on this prefix -- brew only
        # ever installs to one prefix per machine, so this IS the answer
        # (even an empty Cellar/aiteamforge/ means "found the prefix, no
        # version kegs in it" -- checking the other prefix cannot help).
        break
    done

    [ -z "$best" ] && return 0
    # Return the RAW keg name; normalization happens once for all three
    # sources at the end of _get_aiteamforge_version() (XACA-1031-023).
    printf '%s' "$best"
}

_get_aiteamforge_version() {
    if [ "$_AITEAMFORGE_VERSION_BUILT" = true ]; then
        return 0
    fi
    _AITEAMFORGE_VERSION_BUILT=true
    _AITEAMFORGE_VERSION=""

    # v MUST be initialized, not merely declared: `local v` leaves it UNSET, and
    # under this file's `set -u` the `[ -z "$v" ]` fallthrough below aborts
    # build_payload() mid-emit when no stamp file exists -- producing truncated,
    # invalid JSON. macOS /bin/bash 3.2 tolerates the bare declaration; bash 5.x
    # (CI, and any host invoking this under a newer bash) does not, so the dev
    # machine cannot reproduce it. Caught by CI on XACA-1031 (PR #818).
    local working_dir stamp_file
    local v=""
    working_dir="${AITEAMFORGE_DIR:-$HOME/aiteamforge}"
    stamp_file="${working_dir}/.installed-version"

    # Source 1: .installed-version stamp -- see container-level comment.
    if [ -f "$stamp_file" ]; then
        # `|| true` -- tr/read can fail on an unreadable file; `set -e` must
        # not abort the reporter over a version string it can't get.
        v="$(tr -d '[:space:]' < "$stamp_file" 2>/dev/null || true)"
    fi

    # Source 2: Homebrew Cellar directory -- the only source with a real
    # answer on a never-upgraded machine. See container-level comment.
    if [ -z "$v" ]; then
        v="$(_get_aiteamforge_cellar_version)"
    fi

    # Source 3 (implicit): nothing resolved -- $v stays empty, and
    # build_payload() omits the "aiteamforge" key entirely on an empty
    # _AITEAMFORGE_VERSION, per the XACA-1091 "omit, don't null" convention.
    # XACA-1031-023: normalize HERE, on the single shared exit path, so it
    # covers BOTH sources. It previously sat on the last line of
    # _get_aiteamforge_cellar_version() -- source 2 of 3 -- leaving the
    # .installed-version stamp (source 1, the HIGHEST priority, present on
    # every machine that has ever run `aiteamforge upgrade`) emitting raw brew
    # keg names like "0.20.3_1". aiteamforge-upgrade.sh writes that stamp from
    # `brew list --versions` verbatim, so the suffixed form is the NORMAL
    # content of the dominant source, and isVersionOutdated("0.20.3_1", ...)
    # returns null -- a permanent amber UNKNOWN, i.e. exactly the defect
    # XACA-1031-019 was filed to remove, surviving on the path that matters most.
    _AITEAMFORGE_VERSION="$(_normalize_aiteamforge_version "$v")"
}

# ---------------------------------------------------------------------------
# System telemetry collectors (XACA-1091-002 / XACA-1091-003)
#
# Frozen field contract: kanban/plans/XACA-1091/CONTRACT-system-block.md
# Measured cost budget:  kanban/plans/XACA-1091/FINDINGS-001-cost-budget.md
#
# COLLECTOR FUNCTIONS ONLY. Nothing in this file calls them yet -- wiring
# them into build_payload()'s "system" block is XACA-1091-004, deliberately
# deferred: XACA-1031 (PR #818) is landing its own change to build_payload()
# at the same time, and touching that function here would create a needless
# merge conflict with a PR already in flight. Do not "helpfully" wire these
# in early.
#
# THE BASH 3.2 / 5.x TRAP THAT MOTIVATES THE STYLE BELOW.
# This script's shebang is `#!/usr/bin/env bash` (PATH bash, 5.3.3 measured
# on this host) but it is actually RUN by launchd/cron under `/bin/bash`
# (macOS's shipped 3.2.57). Under `set -euo pipefail` (top of file), a bare
# `local v` is empty-but-set on 3.2 and flat-out UNSET on 5.x -- so the exact
# same line is silent under one shell and an "unbound variable" abort under
# the other. XACA-1031 shipped this defect hours before this subitem was
# written and it deleted the host from Fleet Monitor entirely (build_payload
# aborted before emitting anything). EVERY `local` below therefore carries an
# explicit initializer, with no exceptions, and every external command is
# guarded by `command -v ... || return 0` so a missing binary degrades the
# collector to "nothing collected" instead of aborting the reporter.
#
# No `declare -A` anywhere (bash 3.2 has none) -- both maps below are
# newline-delimited "key=value" strings, following the _LCARS_LIVE_MAP
# precedent above.
#
# ABSENCE CONVENTION (contract §3): a value that cannot be collected is
# OMITTED by the getters below (they print nothing and return 0) -- never
# `null`, `""` as a sentinel, or `-1`. A collected zero (e.g. swap_used_bytes
# 0 meaning "not swapping") is real data and IS returned normally; only a
# failed parse/missing command yields the omitted (empty-string) shape. The
# emit step (XACA-1091-004) is responsible for turning "getter printed
# nothing" into "key absent from the JSON".

# Trim leading/trailing whitespace without spawning a subprocess. Portable
# parameter-expansion idiom -- no extglob, works on bash 3.2 and 5.x alike.
_system_trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# STATIC tier (XACA-1091-002): os_version, os_build, os_name, model, arch,
# cores, total_ram, boot_time. Facts that cannot change without a reboot --
# collected ONCE per reporter run and cached, mirroring the
# _lcars_build_live_map guard shape (module-level global + a _BUILT boolean
# so repeat calls are free). Measured ~18ms one-time per FINDINGS-001; not
# part of the recurring per-cycle budget by construction.
_SYSTEM_STATIC_MAP=""
_SYSTEM_STATIC_BUILT=false

_system_build_static_map() {
    if [ "$_SYSTEM_STATIC_BUILT" = true ]; then
        return 0
    fi
    _SYSTEM_STATIC_BUILT=true
    _SYSTEM_STATIC_MAP=""

    # sw_vers: os_name, os_version, os_build. Bare `sw_vers` returns all three
    # in ONE call; per FINDINGS-001 a single-field form (`-productVersion`
    # etc.) costs the same per call as the bare 3-field form, so three calls
    # would triple the static-tier cost for zero benefit.
    if command -v sw_vers >/dev/null 2>&1; then
        local sw_out="" sw_line="" sw_val=""
        sw_out="$(sw_vers 2>/dev/null || true)"
        if [ -n "$sw_out" ]; then
            while IFS= read -r sw_line; do
                case "$sw_line" in
                    ProductName:*)
                        sw_val="$(_system_trim "${sw_line#ProductName:}")"
                        [ -n "$sw_val" ] && _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}os_name=${sw_val}
"
                        ;;
                    ProductVersion:*)
                        sw_val="$(_system_trim "${sw_line#ProductVersion:}")"
                        [ -n "$sw_val" ] && _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}os_version=${sw_val}
"
                        ;;
                    BuildVersion:*)
                        sw_val="$(_system_trim "${sw_line#BuildVersion:}")"
                        [ -n "$sw_val" ] && _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}os_build=${sw_val}
"
                        ;;
                esac
            done <<_SYSTEM_SWVERS_EOF
$sw_out
_SYSTEM_SWVERS_EOF
        fi
    fi

    # arch
    if command -v uname >/dev/null 2>&1; then
        local arch_val=""
        arch_val="$(uname -m 2>/dev/null || true)"
        if [ -n "$arch_val" ]; then
            _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}arch=${arch_val}
"
        fi
    fi

    # model, cores (LOGICAL -- hw.logicalcpu, not hw.physicalcpu; contract §5b:
    # vm.loadavg is a run-queue depth comparable to logical CPUs), total_ram
    # (bytes, hw.memsize already bytes), boot_time (epoch seconds).
    #
    # ONE combined call per FINDINGS-001, not four separate forks -- but
    # (XACA-1091-016) bound by KEY LABEL, not by line position. `sysctl -n`
    # prints ONLY bare values, one per line, in request order -- if any one
    # key is unavailable on a given host, `-n` silently emits ONE FEWER line
    # and every value after it shifts up a slot (e.g. hw.memsize missing
    # would make the logicalcpu value land in total_ram's slot: a wrong
    # number that still looks like a plausible byte count, exactly the
    # failure the contract forbids). Dropping `-n` makes sysctl print
    # "key: value" pairs instead, so each value is parsed by its own label
    # below -- a missing key just produces no matching line, and nothing
    # after it moves. Measured (30-run local sample, this host): combined
    # `-n` ~3.5ms, four separate `-n` calls ~14.7ms (4x, one fork per key),
    # this labeled combined form ~8.6ms -- still ONE fork, so the label-safe
    # form is preferred over both: correct AND cheaper than the
    # per-key-call alternative. Affordable regardless because this is the
    # STATIC tier, collected once per reporter run behind
    # _SYSTEM_STATIC_BUILT, never per 60s cycle.
    if command -v sysctl >/dev/null 2>&1; then
        local sc_out="" sc_model="" sc_mem="" sc_cpu="" sc_boot_raw="" sc_line=""
        sc_out="$(sysctl hw.model hw.memsize hw.logicalcpu kern.boottime 2>/dev/null || true)"
        if [ -n "$sc_out" ]; then
            # Each line is "key: value" (kern.boottime's value itself
            # contains a literal ": " inside its timestamp tail, e.g.
            # "09:23:13" -- stripping only the fixed "kern.boottime:"
            # prefix, never splitting generically on the first colon,
            # keeps that intact).
            while IFS= read -r sc_line; do
                case "$sc_line" in
                    hw.model:*)
                        sc_model="$(_system_trim "${sc_line#hw.model:}")"
                        ;;
                    hw.memsize:*)
                        sc_mem="$(_system_trim "${sc_line#hw.memsize:}")"
                        ;;
                    hw.logicalcpu:*)
                        sc_cpu="$(_system_trim "${sc_line#hw.logicalcpu:}")"
                        ;;
                    kern.boottime:*)
                        sc_boot_raw="${sc_boot_raw}${sc_line#kern.boottime:}
" ;;
                esac
            done <<_SYSTEM_SYSCTL_EOF
$sc_out
_SYSTEM_SYSCTL_EOF

            [ -n "$sc_model" ] && _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}model=${sc_model}
"

            case "$sc_mem" in
                ''|*[!0-9]*) ;;
                *) _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}total_ram=${sc_mem}
" ;;
            esac

            case "$sc_cpu" in
                ''|*[!0-9]*) ;;
                *) _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}cores=${sc_cpu}
" ;;
            esac

            # kern.boottime prints as: { sec = 1787581393, usec = 123456 } <date>
            # Extract ONLY the sec value -- contract requires epoch SECONDS.
            if [ -n "$sc_boot_raw" ]; then
                local sc_boot_sec=""
                sc_boot_sec="${sc_boot_raw#*sec = }"
                sc_boot_sec="${sc_boot_sec%%,*}"
                sc_boot_sec="$(_system_trim "$sc_boot_sec")"
                case "$sc_boot_sec" in
                    ''|*[!0-9]*) ;;
                    *) _SYSTEM_STATIC_MAP="${_SYSTEM_STATIC_MAP}boot_time=${sc_boot_sec}
" ;;
                esac
            fi
        fi
    fi

    return 0
}

# Looks up one "key=value" record from _SYSTEM_STATIC_MAP. Prints the value,
# or nothing at all if the key was never collected (absence convention --
# caller/emit-step treats empty output as "omit this key", never as "0").
# Always exits 0.
_system_static_get() {
    local key="$1"
    [ -n "$key" ] || return 0
    _system_build_static_map
    [ -n "$_SYSTEM_STATIC_MAP" ] || return 0
    # First match only, without awk `exit` (an early exit SIGPIPEs printf under pipefail+set -e).
    printf '%s' "$_SYSTEM_STATIC_MAP" | awk -F'=' -v want="$key" '!d && $1 == want { print $2; d = 1 }'
    return 0
}

# ---------------------------------------------------------------------------
# VOLATILE tier (XACA-1091-003): memory (used/total/pressure_percent),
# swap_used_bytes, disk (used/free/percent), load_average. Sampled every
# reporter cycle (60s). Per FINDINGS-001 the affordable set is ONE combined
# `sysctl -n vm.swapusage vm.loadavg` call, plus `vm_stat`, plus `df -k /` --
# measured ~9-12ms per cycle, about 0.02% of the 60s window. `uptime` and
# `memory_pressure` are deliberately excluded (redundant / fragile prose
# output -- see FINDINGS-001 "Commands recommended AGAINST").
#
# UNLIKE the static map, this is rebuilt EVERY call -- no _BUILT guard -- so
# each 60s cycle gets a fresh sample. It still batches all three commands
# into ONE pass per invocation so a single collection cycle forks each
# command exactly once, however many of the getters below get called.
_SYSTEM_VOLATILE_MAP=""

_system_collect_volatile() {
    _SYSTEM_VOLATILE_MAP=""

    # --- swap + load average: one combined sysctl call -----------------
    if command -v sysctl >/dev/null 2>&1; then
        local vs_out="" vs_swap_line="" vs_load_line="" vs_n=0 vs_line=""
        vs_out="$(sysctl -n vm.swapusage vm.loadavg 2>/dev/null || true)"
        if [ -n "$vs_out" ]; then
            while IFS= read -r vs_line; do
                vs_n=$((vs_n + 1))
                case "$vs_n" in
                    1) vs_swap_line="$vs_line" ;;
                    2) vs_load_line="$vs_line" ;;
                esac
            done <<_SYSTEM_VMSC_EOF
$vs_out
_SYSTEM_VMSC_EOF

            # swap_used_bytes -- ABSOLUTE BYTES, never a percentage (contract
            # §4, non-negotiable: macOS grows the swapfile on demand, so
            # `total` is not a cap and a percentage against it reads
            # 72-97% on a healthy machine). Parse the "used = N<unit>" token;
            # `vm.swapusage` may append trailing annotations (e.g.
            # "(encrypted)") which this extraction ignores.
            if [ -n "$vs_swap_line" ]; then
                case "$vs_swap_line" in
                    *used\ =*)
                        local vs_used_tok="" vs_num="" vs_suffix="" vs_mult=1 vs_bytes=""
                        vs_used_tok="${vs_swap_line#*used = }"
                        vs_used_tok="${vs_used_tok%% *}"
                        case "$vs_used_tok" in
                            *[GgMmKk])
                                vs_suffix="${vs_used_tok: -1}"
                                vs_num="${vs_used_tok%?}"
                                ;;
                            *)
                                vs_suffix=""
                                vs_num="$vs_used_tok"
                                ;;
                        esac
                        case "$vs_suffix" in
                            [Kk]) vs_mult=1024 ;;
                            [Mm]) vs_mult=1048576 ;;
                            [Gg]) vs_mult=1073741824 ;;
                            *) vs_mult=1 ;;
                        esac
                        case "$vs_num" in
                            ''|*[!0-9.]*) ;;
                            *)
                                vs_bytes="$(awk -v n="$vs_num" -v m="$vs_mult" 'BEGIN{printf "%.0f", n*m}' 2>/dev/null || true)"
                                case "$vs_bytes" in
                                    ''|*[!0-9]*) ;;
                                    *) _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}swap_used_bytes=${vs_bytes}
" ;;
                                esac
                                ;;
                        esac
                        ;;
                esac
            fi

            # load_average -- 3-element float array (1m, 5m, 15m). Strip the
            # `{ ... }` braces; stored as one space-separated record (the
            # newline-delimited map splits on '=', not on whitespace, so
            # embedded spaces in the value are safe).
            if [ -n "$vs_load_line" ]; then
                local vs_load_raw="" vs_l1="" vs_l2="" vs_l3="" vs_load_ok=true
                vs_load_raw="${vs_load_line#\{}"
                vs_load_raw="${vs_load_raw%\}}"
                vs_load_raw="$(_system_trim "$vs_load_raw")"
                read -r vs_l1 vs_l2 vs_l3 <<_SYSTEM_LOAD_EOF
$vs_load_raw
_SYSTEM_LOAD_EOF
                # Validate each token is a plain decimal number BEFORE it is
                # stored (XACA-1091-017) -- this is the only numeric leaf
                # that lacked the guard every other field already has (same
                # `*[!0-9.]*` char-class check as the swap "used" token
                # above). load_average is emitted as a bare JSON array with
                # no per-element quoting, so an unexpected sysctl output
                # here would interpolate raw, unvalidated text straight into
                # the payload -- and because build_payload emits ONE JSON
                # document, that corrupts the WHOLE payload for this
                # machine, not just this field. `read` folding a 4th
                # (unexpected) token onto vs_l3 is also caught here: the
                # embedded space between the two tokens fails the
                # no-whitespace char class, so an over-long line is
                # rejected the same as a non-numeric one. A collected
                # 0.0 is valid data (contract §3) and passes this check --
                # it rejects unexpected CHARACTERS, never the value zero.
                case "$vs_l1" in ''|*[!0-9.]*) vs_load_ok=false ;; esac
                case "$vs_l2" in ''|*[!0-9.]*) vs_load_ok=false ;; esac
                case "$vs_l3" in ''|*[!0-9.]*) vs_load_ok=false ;; esac
                if [ "$vs_load_ok" = true ]; then
                    _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}load_average=${vs_l1} ${vs_l2} ${vs_l3}
"
                fi
            fi
        fi
    fi

    # --- memory: vm_stat, page counts x page size -----------------------
    # used = active + wired + compressed pages (per XACA-1091-003 spec).
    # "compressed" is Pages-occupied-by-compressor (physical pages the
    # compressor pool actually holds), not Pages-stored-in-compressor (the
    # pre-compression logical-page-equivalent count, which is far larger and
    # would overstate real memory use).
    if command -v vm_stat >/dev/null 2>&1; then
        local vm_out="" vm_line="" vm_page_size=0 vm_active=0 vm_wired=0 vm_compressed=0
        local vm_have_size=false vm_have_active=false vm_have_wired=false vm_have_compressed=false
        vm_out="$(vm_stat 2>/dev/null || true)"
        if [ -n "$vm_out" ]; then
            while IFS= read -r vm_line; do
                case "$vm_line" in
                    Mach\ Virtual\ Memory\ Statistics:*)
                        local vm_ps=""
                        vm_ps="${vm_line#*page size of }"
                        vm_ps="${vm_ps%% bytes*}"
                        case "$vm_ps" in
                            ''|*[!0-9]*) ;;
                            *) vm_page_size="$vm_ps"; vm_have_size=true ;;
                        esac
                        ;;
                    "Pages active:"*)
                        local vm_v=""
                        vm_v="$(_system_trim "${vm_line#Pages active:}")"
                        vm_v="${vm_v%.}"
                        case "$vm_v" in
                            ''|*[!0-9]*) ;;
                            *) vm_active="$vm_v"; vm_have_active=true ;;
                        esac
                        ;;
                    "Pages wired down:"*)
                        local vm_v2=""
                        vm_v2="$(_system_trim "${vm_line#Pages wired down:}")"
                        vm_v2="${vm_v2%.}"
                        case "$vm_v2" in
                            ''|*[!0-9]*) ;;
                            *) vm_wired="$vm_v2"; vm_have_wired=true ;;
                        esac
                        ;;
                    "Pages occupied by compressor:"*)
                        local vm_v3=""
                        vm_v3="$(_system_trim "${vm_line#Pages occupied by compressor:}")"
                        vm_v3="${vm_v3%.}"
                        case "$vm_v3" in
                            ''|*[!0-9]*) ;;
                            *) vm_compressed="$vm_v3"; vm_have_compressed=true ;;
                        esac
                        ;;
                esac
            done <<_SYSTEM_VMSTAT_EOF
$vm_out
_SYSTEM_VMSTAT_EOF

            if [ "$vm_have_size" = true ] && [ "$vm_have_active" = true ] && \
               [ "$vm_have_wired" = true ] && [ "$vm_have_compressed" = true ]; then
                local vm_used_bytes=""
                vm_used_bytes=$(( (vm_active + vm_wired + vm_compressed) * vm_page_size ))
                _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}memory_used=${vm_used_bytes}
"

                # memory.total mirrors total_ram (contract §2). Reuse the
                # cached static value instead of re-forking sysctl for it --
                # the static builder's own _BUILT guard makes this call free
                # if -002's collector already ran this process lifetime.
                local vm_total_ram=""
                vm_total_ram="$(_system_static_get total_ram)"
                case "$vm_total_ram" in
                    ''|*[!0-9]*) ;;
                    *)
                        _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}memory_total=${vm_total_ram}
"
                        # pressure_percent: used bytes as a percentage of
                        # total physical RAM, 0-100. Simple and bounded by
                        # construction (used <= total), and reuses numbers
                        # already computed above rather than a second,
                        # separately-sourced "pressure" metric.
                        local vm_pct=""
                        vm_pct="$(awk -v u="$vm_used_bytes" -v t="$vm_total_ram" 'BEGIN{ if (t > 0) printf "%.0f", (u * 100.0) / t }' 2>/dev/null || true)"
                        case "$vm_pct" in
                            ''|*[!0-9]*) ;;
                            *) _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}memory_pressure_percent=${vm_pct}
" ;;
                        esac
                        ;;
                esac
            fi
        fi
    fi

    # --- disk: df -k / ---------------------------------------------------
    # APFS gotcha (contract §5a): `df`'s TOTAL column is the shared container
    # size, NOT used+free -- `used / total` under-reports by ~20x on this
    # host's own measurement. disk.percent is therefore computed as
    # used / (used + free), matching df's OWN capacity column, and NEVER as
    # used / total.
    if command -v df >/dev/null 2>&1; then
        local df_out="" df_used_kb="" df_avail_kb="" df_fields=""
        df_out="$(df -k / 2>/dev/null || true)"
        if [ -n "$df_out" ]; then
            # Row 2 (row 1 is the header): Filesystem 1024-blocks Used
            # Available Capacity iused ifree %iused Mounted-on. Used is
            # field 3, Available is field 4. ONE awk call for both fields
            # (not two) -- this function already forks 3 processes per
            # cycle for sysctl/vm_stat/df; no reason to make it 4 for a
            # single-line extraction that fits in one call.
            df_fields="$(printf '%s\n' "$df_out" | awk 'NR==2{print $3, $4}')"
            df_used_kb="${df_fields%% *}"
            df_avail_kb="${df_fields#* }"
            case "$df_used_kb" in
                ''|*[!0-9]*) ;;
                *)
                    case "$df_avail_kb" in
                        ''|*[!0-9]*) ;;
                        *)
                            local df_used_bytes="" df_free_bytes="" df_pct=""
                            df_used_bytes=$(( df_used_kb * 1024 ))
                            df_free_bytes=$(( df_avail_kb * 1024 ))
                            _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}disk_used=${df_used_bytes}
disk_free=${df_free_bytes}
"
                            df_pct="$(awk -v u="$df_used_bytes" -v f="$df_free_bytes" 'BEGIN{ t = u + f; if (t > 0) printf "%.0f", (u * 100.0) / t }' 2>/dev/null || true)"
                            case "$df_pct" in
                                ''|*[!0-9]*) ;;
                                *) _SYSTEM_VOLATILE_MAP="${_SYSTEM_VOLATILE_MAP}disk_percent=${df_pct}
" ;;
                            esac
                            ;;
                    esac
                    ;;
            esac
        fi
    fi

    return 0
}

# Looks up one "key=value" record from _SYSTEM_VOLATILE_MAP. Prints the
# value, or nothing if that key could not be collected this cycle (absence
# convention -- see header comment). Does NOT trigger collection itself --
# callers must call _system_collect_volatile() once per cycle first, so N
# getter calls cost one collection pass, not N. Always exits 0.
_system_volatile_get() {
    local key="$1"
    [ -n "$key" ] || return 0
    [ -n "$_SYSTEM_VOLATILE_MAP" ] || return 0
    printf '%s' "$_SYSTEM_VOLATILE_MAP" | awk -F'=' -v want="$key" '!d && $1 == want { print $2; d = 1 }'
    return 0
}

# ---------------------------------------------------------------------------
# POWER tier (XACA-1391-002): system.power -- power source plus, when a UPS is
# visible to pmset, its charge state. ONE `pmset -g ps` call per cycle.
#
#   {"source":"ac"|"ups"|"battery",
#    "ups": {"name","id","percent","charging","minutes_remaining","present"} | null}
#
# ABSENT vs NULL (CONTRACT-system-block.md, D7a): the whole `power` block is
# OMITTED (cache left empty) whenever pmset is missing, exits nonzero, times
# out, or prints a source string we do not recognise. "Could not read" must
# NEVER look like "on AC", so an unknown source is NOT defaulted to "ac".
# `ups: null` is a successful read that found no UPS (no device line, or only
# a laptop InternalBattery-*, which is not a UPS). A malformed UPS line drops
# the ups object to null rather than emitting garbage; the source stays valid.
#
# `pmset -g ups` has no live status line and is deliberately NOT used.
# A collected zero (minutes_remaining 0 on a charged battery) is data, not
# null; null means pmset printed no estimate.
#
# Like the other collectors this sets a MODULE-LEVEL cache; call it as a plain
# statement (not inside $( )) and read it back with _system_power_get.
_SYSTEM_POWER_JSON=""

# XACA-1473-002 / -013: UPS hardware serial (optional enrichment, never required).
#
# Called only when pmset already built a ups object, with the RAW id of the UPS
# line that parser selected (the `id=` value) and the number of non-internal
# device lines `pmset -g ps` printed. The serial must be CORRELATED to that
# line: on a 2-UPS host, pairing "the first pmset UPS" with "the first ioreg
# UPS" attaches readings to whichever serial enumerates first, and an
# enumeration-order flip (reboot/replug) silently swaps them (XACA-1473-013).
#
# 1. PRIMARY: ONE `pmset -g ps -xml` call (undocumented flag; exit 0 and
#    instant on M1Mini/M3Pro, measured 2026-10-12). It prints a plist dict per
#    power source whose "Power Source ID" equals the `id=` value of the text
#    output and whose "Accessory Identifier" is the hardware serial (the same
#    value as the ioreg SerialNumber). The awk selects the record whose
#    "Power Source ID" == the selected id AND whose "Type" == "UPS", so the
#    pairing is by id, not by order. Parsed defensively: records are dicts at
#    plist depth 1, whether the output is one plist, several concatenated
#    plist documents, or an <array> of dicts (multi-UPS shape is UNKNOWN, no
#    hardware to capture it). Nested dicts (laptop BatteryPacks) are skipped.
#    Two matching records = ambiguous = no serial. When this path yields a
#    valid serial, ioreg is never called.
# 2. FALLBACK: ONE `ioreg -r -c IOHIDDevice -l` call, used ONLY when the xml
#    path yielded no correlated serial AND pmset listed exactly ONE
#    non-internal device AND ioreg has exactly ONE top-level device block with
#    "PrimaryUsagePage" = 132 (USB HID Power Device page). One UPS on both
#    sides is unambiguous; two or more 132 blocks = no serial (the server then
#    falls back to machine+name). PARSER TRAP: the dump carries other HID
#    devices (a Magic Trackpad's serial appears on a dozen lines), so the
#    awk scopes to top-level "+-o" blocks (column 0) and reads the first
#    SerialNumber inside the 132 block only.
#
# Both calls are bounded by _system_bounded_run (3s ceiling, SIGKILL, no
# `wait` on a hung child), so a wedged pmset/ioreg can never stall the
# reporter. Worst case per cycle: pmset text + xml + ioreg = ~9s.
#
# Validation: ^[A-Za-z0-9._-]{1,64}$ -- the server sanitizer (XACA-1473-003)
# MUST use exactly this rule. Anything else (empty, too long, spaces, quotes,
# XML entities, control chars) is dropped: the serial is OMITTED, never "",
# null, or a placeholder. Sets the module-level _SYSTEM_UPS_SERIAL (empty =
# absent); call it as a plain statement, not inside $( ). Always returns 0.
_SYSTEM_UPS_SERIAL=""

# _system_bounded_run <outfile> <cmd> [args...]: run cmd with stdout to
# outfile under a 3s ceiling (30 x 0.1s). Returns 0 only if cmd finished in
# time AND exited 0. A hung child is SIGKILLed and disowned, never waited on.
_system_bounded_run() {
    local br_out="$1" br_pid="" br_i=0 br_rc=0
    shift
    "$@" >"$br_out" 2>/dev/null &
    br_pid=$!
    while kill -0 "$br_pid" 2>/dev/null; do
        if [ "$br_i" -ge 30 ]; then
            # SIGKILL + disown, no `wait` (see _system_collect_power).
            disown "$br_pid" 2>/dev/null || true
            kill -9 "$br_pid" 2>/dev/null || true
            return 1
        fi
        sleep 0.1
        br_i=$((br_i + 1))
    done
    wait "$br_pid" 2>/dev/null || br_rc=$?
    [ "$br_rc" -eq 0 ]
}

# _system_ups_serial_valid <value>: 0 iff value matches ^[A-Za-z0-9._-]{1,64}$
_system_ups_serial_valid() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 64 ]
}

# _system_collect_ups_serial <pmset-id> <pmset-device-line-count>
_system_collect_ups_serial() {
    _SYSTEM_UPS_SERIAL=""
    local us_id="${1:-}" us_devs="${2:-0}" us_tmp="" us_val=""
    [ -n "$us_id" ] || return 0

    # --- 1. pmset -g ps -xml, correlated by Power Source ID ---------------
    if command -v pmset >/dev/null 2>&1; then
        us_tmp="$(mktemp "${TMPDIR:-/tmp}/fleet-upsxml.XXXXXX" 2>/dev/null)" || return 0
        if _system_bounded_run "$us_tmp" pmset -g ps -xml; then
            us_val="$(awk -v want="$us_id" '
                function inner(s) {
                    sub(/^[ \t]*<[A-Za-z]+>/, "", s)
                    sub(/<\/[A-Za-z]+>[ \t]*$/, "", s)
                    return s
                }
                /<dict>/ {
                    depth++
                    if (depth == 1) { psid = ""; typ = ""; acc = ""; nid = 0; ntyp = 0; nacc = 0 }
                    key = ""; next
                }
                /<\/dict>/ {
                    if (depth == 1 && nid == 1 && ntyp == 1 && psid == want && typ == "UPS") {
                        hits++; hitacc = (nacc == 1) ? acc : ""
                    }
                    if (depth > 0) depth--
                    key = ""; next
                }
                depth != 1 { key = ""; next }
                /^[ \t]*<key>[^<]*<\/key>[ \t]*$/ { key = inner($0); next }
                /^[ \t]*<(string|integer)>[^<]*<\/(string|integer)>[ \t]*$/ {
                    if (key == "Power Source ID") { psid = inner($0); nid++ }
                    else if (key == "Type") { typ = inner($0); ntyp++ }
                    else if (key == "Accessory Identifier") { acc = inner($0); nacc++ }
                    key = ""; next
                }
                { key = "" }
                END { if (hits == 1 && hitacc != "") print hitacc }
            ' "$us_tmp" 2>/dev/null || true)"
        fi
        rm "$us_tmp" 2>/dev/null || true
        if _system_ups_serial_valid "$us_val"; then
            _SYSTEM_UPS_SERIAL="$us_val"
            return 0
        fi
        us_val=""
    fi

    # --- 2. ioreg fallback: single-UPS hosts only -------------------------
    [ "$us_devs" = "1" ] || return 0
    command -v ioreg >/dev/null 2>&1 || return 0
    us_tmp="$(mktemp "${TMPDIR:-/tmp}/fleet-upsser.XXXXXX" 2>/dev/null)" || return 0
    if _system_bounded_run "$us_tmp" ioreg -r -c IOHIDDevice -l; then
        us_val="$(awk '
            function close_blk() { if (in132) { n132++; if (got) ser132 = ser } }
            /^\+-o / { close_blk(); in132 = 0; ser = ""; got = 0; next }
            /"PrimaryUsagePage" = 132[ \t]*$/ { in132 = 1; next }
            /^[ |]*"SerialNumber" = "/ {
                if (!got) {
                    v = $0
                    sub(/^[ |]*"SerialNumber" = "/, "", v)
                    sub(/"[ \t]*$/, "", v)
                    ser = v; got = 1
                }
            }
            END { close_blk(); if (n132 == 1) print ser132 }
        ' "$us_tmp" 2>/dev/null || true)"
    fi
    rm "$us_tmp" 2>/dev/null || true

    _system_ups_serial_valid "$us_val" || return 0
    _SYSTEM_UPS_SERIAL="$us_val"
    return 0
}

_system_collect_power() {
    _SYSTEM_POWER_JSON=""
    command -v pmset >/dev/null 2>&1 || return 0

    local pw_tmp="" pw_pid="" pw_i=0 pw_rc=0 pw_out=""
    pw_tmp="$(mktemp "${TMPDIR:-/tmp}/fleet-power.XXXXXX" 2>/dev/null)" || return 0
    pmset -g ps >"$pw_tmp" 2>/dev/null &
    pw_pid=$!
    # 3s ceiling (30 x 0.1s). pmset normally returns in ~10ms, so the loop
    # body almost never runs. No `timeout(1)` on stock macOS.
    while kill -0 "$pw_pid" 2>/dev/null; do
        if [ "$pw_i" -ge 30 ]; then
            # SIGKILL, and no `wait`: a pmset that ignores TERM (or sits in
            # an uninterruptible IOKit call) would otherwise block the whole
            # reporter for as long as pmset runs. bash reaps the child itself.
            # disown first so bash prints no "Killed: 9" job notice.
            disown "$pw_pid" 2>/dev/null || true
            kill -9 "$pw_pid" 2>/dev/null || true
            rm "$pw_tmp" 2>/dev/null || true
            return 0
        fi
        sleep 0.1
        pw_i=$((pw_i + 1))
    done
    wait "$pw_pid" 2>/dev/null || pw_rc=$?
    pw_out="$(cat "$pw_tmp" 2>/dev/null || true)"
    rm "$pw_tmp" 2>/dev/null || true
    [ "$pw_rc" -eq 0 ] || return 0
    [ -n "$pw_out" ] || return 0

    local pw_source="" pw_ups="null" pw_line="" pw_tok="" pw_dev_seen=false
    local pw_raw_id="" pw_dev_count=0
    while IFS= read -r pw_line; do
        case "$pw_line" in
            "Now drawing from '"*)
                [ -z "$pw_source" ] || continue
                pw_tok="${pw_line#*\'}"
                pw_tok="${pw_tok%%\'*}"
                case "$pw_tok" in
                    "AC Power") pw_source="ac" ;;
                    "UPS Power") pw_source="ups" ;;
                    "Battery Power") pw_source="battery" ;;
                    *) return 0 ;;   # unknown source: absent, never guess "ac"
                esac
                ;;
            " -"*)
                # The FIRST non-internal device line is the only UPS candidate
                # (XACA-1391-011): if it is malformed, ups stays null -- a later
                # line may be a different device, so it never stands in for it.
                case "$pw_line" in
                    " -InternalBattery"*) continue ;;   # laptop battery is not a UPS
                esac
                # Every non-internal device line is counted (XACA-1473-013: the
                # ioreg serial fallback is only safe on a single-device host).
                pw_dev_count=$((pw_dev_count + 1))
                [ "$pw_dev_seen" = false ] || continue
                pw_dev_seen=true
                local pw_name="" pw_id="" pw_rest="" pw_pct="" pw_state="" pw_seg=""
                local pw_charging=false pw_mins="null" pw_present="" pw_ok=true
                case "$pw_line" in
                    *" (id="*")"$'\t'*) ;;
                    *) continue ;;
                esac
                pw_name="${pw_line#" -"}"
                pw_name="${pw_name%% (id=*}"
                pw_id="${pw_line#*(id=}"
                pw_id="${pw_id%%)*}"
                pw_rest="${pw_line#*$'\t'}"
                case "$pw_name" in ''|*[[:cntrl:]]*|*\\*|*\"*) pw_ok=false ;; esac
                case "$pw_id" in
                    ''|*[!0-9A-Za-z_.:-]*) pw_ok=false ;;
                esac
                pw_pct="${pw_rest%%\%*}"
                case "$pw_pct" in
                    ''|*[!0-9]*) pw_ok=false ;;
                    *) if [ "${#pw_pct}" -gt 3 ] || [ "$((10#$pw_pct))" -gt 100 ]; then pw_ok=false; fi ;;
                esac
                # present: true|false must be the trailing field.
                case "$pw_rest" in
                    *" present: true") pw_present=true; pw_state="${pw_rest% present: true}" ;;
                    *" present: false") pw_present=false; pw_state="${pw_rest% present: false}" ;;
                    *) pw_ok=false ;;
                esac
                if [ "$pw_ok" = true ]; then
                    pw_state="${pw_state#*%}"
                    local pw_oldifs="$IFS"
                    IFS=';'
                    # shellcheck disable=SC2086
                    set -f; set -- $pw_state; set +f
                    IFS="$pw_oldifs"
                    for pw_seg in "$@"; do
                        pw_seg="$(_system_trim "$pw_seg")"
                        case "$pw_seg" in
                            # exact match: "not charging" must stay false
                            # "finishing charge" = still charging (top-off)
                            "charging"|"finishing charge") pw_charging=true ;;
                            *" remaining")
                                pw_tok="${pw_seg% remaining}"
                                case "$pw_tok" in
                                    [0-9]*:[0-9][0-9])
                                        local pw_h="${pw_tok%%:*}" pw_m="${pw_tok#*:}"
                                        # Both halves must be pure digits, H at most 4 digits, M < 60:
                                        # anything else would reach $(( )) as a syntax error / overflow,
                                        # which aborts a bash 3.2 reporter (set -e) or emits garbage.
                                        case "$pw_h$pw_m" in
                                            *[!0-9]*) ;;
                                            *)
                                                if [ "${#pw_h}" -le 4 ] && [ "$((10#$pw_m))" -lt 60 ]; then
                                                    pw_mins=$(( 10#$pw_h * 60 + 10#$pw_m ))
                                                fi
                                                ;;
                                        esac
                                        ;;
                                esac
                                ;;
                        esac
                    done
                    # Raw id, unquoted, for the XACA-1473-013 serial correlation.
                    pw_raw_id="$pw_id"
                    # id: bare integer stays a JSON number, anything else a string.
                    # A leading zero (0123) is not a valid JSON number, and more
                    # than 15 digits loses precision in a JS Number -- both go
                    # out as strings.
                    case "$pw_id" in
                        *[!0-9]*|0?*) pw_id="\"${pw_id}\"" ;;
                        *) [ "${#pw_id}" -le 15 ] || pw_id="\"${pw_id}\"" ;;
                    esac
                    pw_ups="{\"name\":\"${pw_name}\",\"id\":${pw_id},\"percent\":$((10#$pw_pct)),\"charging\":${pw_charging},\"minutes_remaining\":${pw_mins},\"present\":${pw_present}}"
                fi
                ;;
        esac
    done <<_SYSTEM_POWER_EOF
$pw_out
_SYSTEM_POWER_EOF

    # XACA-1473-002/-013: enrich a found UPS with its hardware serial,
    # correlated to the selected line's id. Only when a ups object was
    # actually built; the key is absent unless a valid serial was read
    # (never "" / null).
    if [ "$pw_ups" != "null" ]; then
        _system_collect_ups_serial "$pw_raw_id" "$pw_dev_count"
        if [ -n "$_SYSTEM_UPS_SERIAL" ]; then
            pw_ups="${pw_ups%\}},\"serial\":\"${_SYSTEM_UPS_SERIAL}\"}"
        fi
    fi

    [ -n "$pw_source" ] || return 0
    _SYSTEM_POWER_JSON="{\"source\":\"${pw_source}\",\"ups\":${pw_ups}}"
    return 0
}

# Prints the cached power JSON, or nothing if it could not be collected
# (absence convention). Does NOT trigger collection. Always exits 0.
_system_power_get() {
    [ -n "$_SYSTEM_POWER_JSON" ] || return 0
    printf '%s' "$_SYSTEM_POWER_JSON"
    return 0
}

# XACA-1687: fleet system name from `kb-fleet-identity get`.
#
# Contract of the helper: exit 0 + prints the system name when this machine
# has a fleet identity; otherwise prints the hostname and exits 3. ONLY an
# exit-0 answer counts -- the exit-3 hostname is discarded.
#
# Three outcomes, cached once per reporter run in _FLEET_SYSTEM_NAME_STATE:
#   absent  -- no helper found        -> payload omits "system_name" entirely
#                                        (consumer without the helper reports
#                                        EXACTLY as before XACA-1687)
#   none    -- helper ran, non-zero   -> "system_name": "" (server clears it)
#   set     -- helper ran, exit 0     -> "system_name": "<first line>"
#
# Helper lookup, first executable wins:
#   1. $FLEET_IDENTITY_HELPER, if SET (even empty/non-executable: then it
#      means "absent" -- the test seam, and an operator off-switch)
#   2. sibling of this script (tap share/scripts/ mirror)
#   3. ../../scripts/kb-fleet-identity (dev checkout: fleet-monitor/client/)
#   4. $AITEAMFORGE_DIR/scripts/kb-fleet-identity, then $HOME/aiteamforge/scripts/
#   5. kb-fleet-identity on PATH
# Every failure degrades to "absent"/"none"; nothing here can abort the
# report under `set -euo pipefail` (the call sits in an `if`).
_FLEET_SYSTEM_NAME_STATE=""
_FLEET_SYSTEM_NAME=""
_system_name_collect() {
    [ -z "$_FLEET_SYSTEM_NAME_STATE" ] || return 0
    _FLEET_SYSTEM_NAME_STATE="absent"
    _FLEET_SYSTEM_NAME=""

    local helper="" candidate="" reporter_dir=""
    if [ -n "${FLEET_IDENTITY_HELPER+x}" ]; then
        [ -n "$FLEET_IDENTITY_HELPER" ] && [ -x "$FLEET_IDENTITY_HELPER" ] && helper="$FLEET_IDENTITY_HELPER"
    else
        reporter_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || reporter_dir=""
        for candidate in \
            "${reporter_dir:+$reporter_dir/kb-fleet-identity}" \
            "${reporter_dir:+$reporter_dir/../../scripts/kb-fleet-identity}" \
            "${AITEAMFORGE_DIR:+$AITEAMFORGE_DIR/scripts/kb-fleet-identity}" \
            "${HOME:+$HOME/aiteamforge/scripts/kb-fleet-identity}"; do
            if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then
                helper="$candidate"
                break
            fi
        done
        if [ -z "$helper" ]; then
            helper="$(command -v kb-fleet-identity 2>/dev/null)" || helper=""
        fi
    fi
    [ -n "$helper" ] || return 0

    local out=""
    if out="$("$helper" get 2>/dev/null </dev/null)"; then
        # First line only; the server sanitizes/caps again regardless.
        local nl='
'
        out="${out%%"$nl"*}"
        if [ -n "$out" ]; then
            _FLEET_SYSTEM_NAME_STATE="set"
            _FLEET_SYSTEM_NAME="$out"
            return 0
        fi
    fi
    _FLEET_SYSTEM_NAME_STATE="none"
    return 0
}

# Build status payload
build_payload() {
    # Prime the live-process sweep in THIS scope so the two command
    # substitutions below share one `ps eww` pass instead of taking one each.
    # Both callees also call it themselves (they must stay correct under a
    # direct call), and the _LCARS_LIVE_MAP_BUILT guard makes those free.
    # This is what makes "sweep once per reporter run" literally true.
    _lcars_build_live_map

    # XACA-1091-004: prime the system-telemetry caches in THIS scope too, for
    # exactly the same reason as _lcars_build_live_map above. Both
    # _system_build_static_map and _system_collect_volatile set MODULE-LEVEL
    # globals (_SYSTEM_STATIC_MAP / _SYSTEM_VOLATILE_MAP); a fork created by
    # `$( )` command substitution gets its own COPY of the process and any
    # collection done inside that subshell is discarded the instant the
    # subshell exits. Calling them here, as plain statements (not inside a
    # substitution), means every `_system_*_get` call below -- even the ones
    # that run inside `$( )` -- merely READS the already-populated cache
    # (their own _BUILT guards see the work is done and return immediately)
    # instead of re-collecting once per getter. One static pass + one
    # volatile pass total, no matter how many keys are read out of them.
    _system_build_static_map
    _system_collect_volatile
    # XACA-1391-003: power (pmset) -- same plain-statement rule as above.
    _system_collect_power

    local sessions=$(get_tmux_sessions)
    local lcars_services=$(get_lcars_services)
    local backup_status=$(get_backup_status)

    # Build backup_status JSON field (null if not available)
    local backup_json="null"
    if [ -n "$backup_status" ]; then
        backup_json="$backup_status"
    fi

    # Escape machine-level string fields sourced from config files / environment
    local machine_id_esc hostname_esc ip_esc os_esc timestamp_esc
    machine_id_esc=$(json_escape "$MACHINE_ID")
    hostname_esc=$(json_escape "$HOSTNAME")
    ip_esc=$(json_escape "$IP_ADDRESS")
    os_esc=$(json_escape "$OS_TYPE")
    timestamp_esc=$(json_escape "$TIMESTAMP")

    # XACA-1687: fleet system name -- see _system_name_collect() for the
    # absent / none / set semantics. Called directly (not in $(...)) so its
    # per-run cache lands in this shell.
    _system_name_collect
    local system_name_json=""
    case "$_FLEET_SYSTEM_NAME_STATE" in
        set)  system_name_json=",\"system_name\":\"$(json_escape "$_FLEET_SYSTEM_NAME")\"" ;;
        none) system_name_json=",\"system_name\":\"\"" ;;
    esac

    # Include dashboard_group if set (XACA-0024)
    local dashboard_group_json=""
    if [ -n "$DASHBOARD_GROUP" ]; then
        dashboard_group_json=",\"dashboard_group\":\"$(json_escape "$DASHBOARD_GROUP")\""
    fi

    # Include fleet_mode in payload (XACA-0024)
    local fleet_mode_json=""
    if [ -n "$FLEET_MODE" ]; then
        fleet_mode_json=",\"fleet_mode\":\"$(json_escape "$FLEET_MODE")\""
    fi

    # Machine-level "system" container (XACA-1031-001, contract amended
    # mid-implementation by the orchestrator to match the frozen convention
    # sibling ticket XACA-1091 established for this same block: an
    # uncollectable LEAF FIELD is OMITTED, never emitted as JSON null. The
    # "system" and "versions" containers themselves are still ALWAYS present.
    # "schema_version" is a sibling of "versions" inside "system" (not inside
    # "versions") -- added now, while there is exactly one consumer, because
    # retrofitting it after XACA-1091 adds ~15 more sibling keys is far more
    # expensive than reserving the slot today.
    _get_aiteamforge_version
    local versions_json="{}"
    if [ -n "$_AITEAMFORGE_VERSION" ]; then
        versions_json="{\"aiteamforge\":\"$(json_escape "$_AITEAMFORGE_VERSION")\"}"
    fi

    # XACA-1091-004: sibling keys inside the SAME "system" object XACA-1031
    # authors above -- not a second "system" literal (EPIC-0061 Decision 8:
    # exactly ONE container). Every getter here reads the caches primed at
    # the top of this function; per the absence convention (contract §3) a
    # getter that printed nothing means "omit this key", never null/""/0.
    # Static, string-typed leaves -- json_escape'd like every other string
    # field in this function, omitted when the getter came back empty.
    local os_version_val="" os_build_val="" os_name_val="" model_val="" arch_val=""
    os_version_val="$(_system_static_get os_version)"
    os_build_val="$(_system_static_get os_build)"
    os_name_val="$(_system_static_get os_name)"
    model_val="$(_system_static_get model)"
    arch_val="$(_system_static_get arch)"

    # Static, integer-typed leaves -- bare JSON numbers, never quoted strings.
    local cores_val="" total_ram_val="" boot_time_val=""
    cores_val="$(_system_static_get cores)"
    total_ram_val="$(_system_static_get total_ram)"
    boot_time_val="$(_system_static_get boot_time)"

    local system_extra_json=""
    [ -n "$os_version_val" ] && system_extra_json="${system_extra_json},\"os_version\":\"$(json_escape "$os_version_val")\""
    [ -n "$os_build_val" ] && system_extra_json="${system_extra_json},\"os_build\":\"$(json_escape "$os_build_val")\""
    [ -n "$os_name_val" ] && system_extra_json="${system_extra_json},\"os_name\":\"$(json_escape "$os_name_val")\""
    [ -n "$model_val" ] && system_extra_json="${system_extra_json},\"model\":\"$(json_escape "$model_val")\""
    [ -n "$arch_val" ] && system_extra_json="${system_extra_json},\"arch\":\"$(json_escape "$arch_val")\""
    # NOTE: test with `[ -n ]` (emptiness), never `[ "$x" != 0 ]`-style
    # truthiness -- a COLLECTED zero (e.g. cores never legitimately 0, but
    # the same rule governs swap/pressure/load below) is real data.
    [ -n "$cores_val" ] && system_extra_json="${system_extra_json},\"cores\":${cores_val}"
    [ -n "$total_ram_val" ] && system_extra_json="${system_extra_json},\"total_ram\":${total_ram_val}"
    [ -n "$boot_time_val" ] && system_extra_json="${system_extra_json},\"boot_time\":${boot_time_val}"

    # Volatile leaves. "memory" and "disk" are nested objects that are
    # OMITTED ENTIRELY when nothing in the group could be collected (contract
    # §2/§3), unlike "system"/"versions" which are always emitted -- so build
    # each group's inner fields first and only wrap it in an object if at
    # least one field survived.
    local memory_used_val="" memory_total_val="" memory_pressure_val=""
    memory_used_val="$(_system_volatile_get memory_used)"
    memory_total_val="$(_system_volatile_get memory_total)"
    memory_pressure_val="$(_system_volatile_get memory_pressure_percent)"

    local memory_fields=""
    [ -n "$memory_used_val" ] && memory_fields="${memory_fields}\"used\":${memory_used_val},"
    [ -n "$memory_total_val" ] && memory_fields="${memory_fields}\"total\":${memory_total_val},"
    [ -n "$memory_pressure_val" ] && memory_fields="${memory_fields}\"pressure_percent\":${memory_pressure_val},"
    if [ -n "$memory_fields" ]; then
        memory_fields="${memory_fields%,}"
        system_extra_json="${system_extra_json},\"memory\":{${memory_fields}}"
    fi

    # swap_used_bytes -- ABSOLUTE BYTES (contract §4, non-negotiable). A
    # collected 0 means "not swapping" -- the healthiest reading -- and IS
    # emitted; `[ -n ]` tests emptiness, not truthiness, so a real 0 survives.
    local swap_used_val=""
    swap_used_val="$(_system_volatile_get swap_used_bytes)"
    [ -n "$swap_used_val" ] && system_extra_json="${system_extra_json},\"swap_used_bytes\":${swap_used_val}"

    local disk_used_val="" disk_free_val="" disk_percent_val=""
    disk_used_val="$(_system_volatile_get disk_used)"
    disk_free_val="$(_system_volatile_get disk_free)"
    disk_percent_val="$(_system_volatile_get disk_percent)"

    local disk_fields=""
    [ -n "$disk_used_val" ] && disk_fields="${disk_fields}\"used\":${disk_used_val},"
    [ -n "$disk_free_val" ] && disk_fields="${disk_fields}\"free\":${disk_free_val},"
    [ -n "$disk_percent_val" ] && disk_fields="${disk_fields}\"percent\":${disk_percent_val},"
    if [ -n "$disk_fields" ]; then
        disk_fields="${disk_fields%,}"
        system_extra_json="${system_extra_json},\"disk\":{${disk_fields}}"
    fi

    # load_average -- JSON array of 3 floats (1m/5m/15m), never a string.
    # _system_volatile_get returns the three tokens space-separated (or
    # nothing at all -- the getter never returns 1 or 2 of the 3; the
    # collector writes the record only once all three parsed).
    local load_average_val=""
    load_average_val="$(_system_volatile_get load_average)"
    if [ -n "$load_average_val" ]; then
        local la_l1="" la_l2="" la_l3=""
        read -r la_l1 la_l2 la_l3 <<_SYSTEM_LOAD_EMIT_EOF
$load_average_val
_SYSTEM_LOAD_EMIT_EOF
        if [ -n "$la_l1" ] && [ -n "$la_l2" ] && [ -n "$la_l3" ]; then
            system_extra_json="${system_extra_json},\"load_average\":[${la_l1},${la_l2},${la_l3}]"
        fi
    fi

    # power -- {"source":..,"ups":..}; key OMITTED (not null/{}) when absent.
    local power_val=""
    power_val="$(_system_power_get)"
    [ -n "$power_val" ] && system_extra_json="${system_extra_json},\"power\":${power_val}"

    cat <<EOF
{
  "machine": {
    "machine_id": "$machine_id_esc",
    "hostname": "$hostname_esc"$system_name_json,
    "ip": "$ip_esc",
    "os": "$os_esc",
    "timestamp": "$timestamp_esc"$dashboard_group_json$fleet_mode_json
  },
  "sessions": $sessions,
  "lcars_services": $lcars_services,
  "backup_status": $backup_json,
  "system": {
    "schema_version": 1,
    "versions": $versions_json$system_extra_json
  }
}
EOF
}

# XACA-1394-002: persist the heartbeat response's top-level accessories[] to a
# local state file that the per-machine power-guard agent reads (EPIC-0067 D3/D4).
#
# FAIL-CLOSED: the consumer treats a stale/absent file as "do nothing", so NOT
# writing is always the safe choice. The file is touched ONLY when the response
# is a JSON object whose `accessories` key is an array (an empty array is a
# legitimate "no attached accessories" and IS written). Old server (no key),
# non-array, unparseable body, or no jq -> file untouched. Never fails the
# heartbeat: the caller does `|| true` and every path here returns 0.
#
# Path: $AITEAMFORGE_ACCESSORY_STATE_FILE, else $HOME/.aiteamforge/run/accessory-state.json
# (the same run dir kb-msg-pull-status / token-report-status already use).
# NOTE: tests extract this function with awk '/^_persist_accessory_state\(\)/,/^}/'
# - keep the opening line and closing brace at column 0.
#
# Optional $2: the receivedAt to stamp (RFC3339 UTC). send_status passes the
# time the chosen response actually ARRIVED, because in hybrid mode the single
# write happens after the whole endpoint loop (XACA-1394-012), and a later
# endpoint's retries can take ~100 s; stamping write time would make the
# reading look fresher than it is. Default: now.
_persist_accessory_state() {
    local body="$1"
    local state_file="${AITEAMFORGE_ACCESSORY_STATE_FILE:-$HOME/.aiteamforge/run/accessory-state.json}"
    local kind dir tmp received_at="${2:-}"

    command -v jq >/dev/null 2>&1 || return 0

    kind=$(printf '%s' "$body" | jq -r '
        if type != "object" then "invalid"
        elif has("accessories") | not then "missing"
        else (.accessories | type) end' 2>/dev/null) || kind="invalid"

    case "$kind" in
        array) ;;
        missing) return 0 ;;   # old server: nothing to persist
        invalid) return 0 ;;   # unparseable / non-object body
        *)
            echo "  ! accessory state not written: accessories is $kind, not an array" >&2
            return 0
            ;;
    esac

    dir=$(dirname "$state_file")
    # A MISSING state dir is created owner-only (0700, the ~/.aiteamforge/run
    # contract from XACA-0385); an existing one is never re-moded (XACA-1394-018).
    if [ ! -d "$dir" ]; then
        mkdir -p "$(dirname "$dir")" 2>/dev/null && mkdir -m 700 "$dir" 2>/dev/null \
            || { echo "  ! accessory state: cannot create $dir" >&2; return 0; }
    fi
    tmp=$(mktemp "$dir/.accessory-state.XXXXXX" 2>/dev/null) || { echo "  ! accessory state: cannot create temp file in $dir" >&2; return 0; }
    [ -n "$received_at" ] || received_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    if printf '%s' "$body" | jq -c --arg r "$received_at" --arg m "${MACHINE_ID:-}" \
            '{schema:1, receivedAt:$r, machine:$m, accessories:.accessories}' > "$tmp" 2>/dev/null \
        && chmod 644 "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$state_file" 2>/dev/null; then
        return 0
    fi
    # Failure: leave no partial temp file behind (state file itself untouched).
    unlink "$tmp" 2>/dev/null
    echo "  ! accessory state: write to $state_file failed" >&2
    return 0
}

# XACA-1394-012: ONE accessory-state write per heartbeat cycle.
#
# In hybrid FLEET_MODE send_status posts to several endpoints (local first,
# then central). Persisting every 2xx response let a local server that has no
# record of an attached-only UPS write accessories:[] moments before central
# wrote the real reading, and a power-guard tick in between reset the debounce
# count. So, while send_status's loop runs (_ACC_COLLECT=1), send_to_endpoint
# hands each 2xx body to _accessory_collect instead of persisting it, and
# _accessory_flush writes once after the loop:
#   - the LAST endpoint whose `accessories` is a NON-EMPTY array wins;
#   - otherwise `[]`, but only if at least one endpoint returned an array;
#   - otherwise nothing (every fail-closed rule of _persist_accessory_state
#     still applies: missing key, non-array, bad JSON, HTTP failure => the
#     file is untouched; the chosen body is re-validated there too).
# A single endpoint collects one body and flushes it: same file, same content.
# Direct callers of send_to_endpoint (no collect mode) persist immediately, as
# before. NOTE: tests extract these with awk - keep the opening line and the
# closing brace at column 0.
_ACC_COLLECT=0
_ACC_PICK_BODY=""
_ACC_PICK_AT=""
_ACC_EMPTY_BODY=""
_ACC_EMPTY_AT=""

_accessory_collect() {
    local body="$1" kind
    command -v jq >/dev/null 2>&1 || return 0
    kind=$(printf '%s' "$body" | jq -r '
        if type != "object" then "invalid"
        elif has("accessories") | not then "missing"
        elif (.accessories | type) != "array" then (.accessories | type)
        elif (.accessories | length) > 0 then "nonempty"
        else "empty" end' 2>/dev/null) || kind="invalid"
    case "$kind" in
        nonempty)
            _ACC_PICK_BODY="$body"
            _ACC_PICK_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            ;;
        empty)
            _ACC_EMPTY_BODY="$body"
            _ACC_EMPTY_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            ;;
        missing|invalid) ;;    # contributes nothing
        *) echo "  ! accessory state not used: accessories is $kind, not an array" >&2 ;;
    esac
    return 0
}

_accessory_flush() {
    if [ -n "$_ACC_PICK_BODY" ]; then
        _persist_accessory_state "$_ACC_PICK_BODY" "$_ACC_PICK_AT" || true
    elif [ -n "$_ACC_EMPTY_BODY" ]; then
        _persist_accessory_state "$_ACC_EMPTY_BODY" "$_ACC_EMPTY_AT" || true
    fi
    _ACC_PICK_BODY=""; _ACC_PICK_AT=""; _ACC_EMPTY_BODY=""; _ACC_EMPTY_AT=""
    return 0
}

# Send status to a single endpoint with retry logic
send_to_endpoint() {
    local payload="$1"
    local endpoint="$2"
    local auth_token="$3"
    local max_retries=3
    local retry_delay=5
    local attempt=1

    # Build auth header if token provided (XACA-0024)
    local auth_header=""
    if [ -n "$auth_token" ]; then
        auth_header="-H \"Authorization: Bearer $auth_token\""
    fi

    while [ $attempt -le $max_retries ]; do
        # Use curl to POST data with timeouts
        # --connect-timeout: max time to establish connection (10s)
        # --max-time: max time for entire operation (30s)
        if [ -n "$auth_token" ]; then
            response=$(curl -s -w "\n%{http_code}" \
                --connect-timeout 10 \
                --max-time 30 \
                -X POST \
                -H "Content-Type: application/json" \
                -H "Authorization: Bearer $auth_token" \
                -d "$payload" \
                "$endpoint" 2>&1)
        else
            response=$(curl -s -w "\n%{http_code}" \
                --connect-timeout 10 \
                --max-time 30 \
                -X POST \
                -H "Content-Type: application/json" \
                -d "$payload" \
                "$endpoint" 2>&1)
        fi

        http_code=$(echo "$response" | tail -1)
        body=$(echo "$response" | sed '$d')

        if [ "$http_code" = "200" ] || [ "$http_code" = "201" ]; then
            echo "  ✓ Reported to $endpoint"
            # XACA-1394-002: best-effort; must never fail the heartbeat.
            # XACA-1394-012: inside send_status's loop, collect; written once after it.
            if [ "${_ACC_COLLECT:-0}" = 1 ]; then
                _accessory_collect "$body" || true
            else
                _persist_accessory_state "$body" || true
            fi
            return 0
        else
            if [ $attempt -lt $max_retries ]; then
                sleep $retry_delay
            fi
        fi

        attempt=$((attempt + 1))
    done

    echo "  ✗ Failed to report to $endpoint (HTTP $http_code)"
    return 1
}


# Send status to all configured endpoints (XACA-0024 hybrid support)
send_status() {
    local payload="$1"
    local success_count=0
    local fail_count=0

    echo "Fleet Mode: $FLEET_MODE"
    echo "Endpoints: ${#API_ENDPOINTS[@]}"

    # XACA-1394-012: one accessory-state write per cycle (see _accessory_flush).
    _ACC_PICK_BODY=""; _ACC_PICK_AT=""; _ACC_EMPTY_BODY=""; _ACC_EMPTY_AT=""
    _ACC_COLLECT=1
    for endpoint in "${API_ENDPOINTS[@]}"; do
        # XACA-0395: send the token to every endpoint, not just non-localhost
        # ones. fleet-monitor's auth gate (FLEET_AUTH_TOKEN) is per-server-
        # process, not per-deployment-topology — a local fleet-monitor instance
        # started with FLEET_AUTH_TOKEN set gates its mutating routes exactly
        # like the fly.dev instance does, so skipping the header for "localhost"
        # endpoints would 401 against a locally-gated server. Matches the
        # sibling reporters (kanban-reporter.sh, knowledge-reporter.sh), which
        # never special-case the endpoint host. Graceful degradation is
        # unaffected: an empty CENTRAL_AUTH_TOKEN still sends no header.
        local auth=""
        if [ -n "$CENTRAL_AUTH_TOKEN" ]; then
            auth="$CENTRAL_AUTH_TOKEN"
        fi

        if send_to_endpoint "$payload" "$endpoint" "$auth"; then
            ((success_count++))
        else
            ((fail_count++))
        fi
    done
    _ACC_COLLECT=0
    _accessory_flush || true

    echo ""
    if [ $success_count -gt 0 ]; then
        echo "✓ Status reported to $success_count endpoint(s)"
        return 0
    else
        echo "✗ Failed to report to any endpoint"
        return 1
    fi
}

# ============================================================================
# kb-msg cross-machine pull (XACA-0777)
# ============================================================================
# Pull any SEALED envelopes addressed to THIS machine off the fleet-monitor
# /api/msg relay, open them locally with this machine's private key, and ingest
# the decrypted records into the local kb-msg inbox — the SAME inbox a Tier-1
# (same-machine) send writes to, so kb-msg inbox/read are identical regardless
# of origin. Best-effort: this NEVER fails the status report, and (XACA-0777-017
# review) must be a silent, zero-cost no-op on any box that hasn't been set up
# for kb-msg — no error, no output, no node/libsodium startup, no network call.

# Bash re-implementation of vault-keygen.js's defaultMachineSlug(): lowercase
# hostname, strip .local / domain, non-alnum -> dash, trim dashes, prefix "m-"
# if it doesn't start with a letter. Used ONLY for the cheap pre-check below —
# msg-client.js is the source of truth for the actual slug at send/pull time.
#
# XACA-1688: a PINNED slug wins over the hostname, in vault-keygen.js's
# pinnedMachineSlug() order: $AITEAMFORGE_MACHINE_ID, then the first line of
# ~/.aiteamforge/machine-slug. The pin keeps the vault key and relay identity
# stable across a hostname rename.
_msg_default_machine_slug() {
    local raw slug pin=""
    pin="${AITEAMFORGE_MACHINE_ID:-}"
    # STRICT (XACA-1688-013/016, the same rule in every reader): env wins when non-blank
    # after trimming ASCII whitespace, else line 1 of the file; ASCII-only, lowercased,
    # canonical slug ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ <= 64, otherwise ignored.
    local _pin_ws=$' \t\r\n\v\f'
    [[ ${#pin} -gt 8192 ]] && pin=$'\001'  # over-long = invalid; never trimmed (bash trim is O(n^2))
    pin="${pin#"${pin%%[!$_pin_ws]*}"}"
    pin="${pin%"${pin##*[!$_pin_ws]}"}"
    if [[ -z "$pin" && -r "$HOME/.aiteamforge/machine-slug" ]]; then
        # whole line 1 (no read cap; over 8192 = invalid; awk reads to EOF, so no SIGPIPE under pipefail); a NUL becomes \001 so it is kept and rejected, not dropped
        pin=$(LC_ALL=C tr '\000' '\001' < "$HOME/.aiteamforge/machine-slug" | LC_ALL=C awk 'NR == 1')
        [[ ${#pin} -gt 8192 ]] && pin=$'\001'  # over-long = invalid; never trimmed (bash trim is O(n^2))
        pin="${pin#"${pin%%[!$_pin_ws]*}"}"
        pin="${pin%"${pin##*[!$_pin_ws]}"}"
    fi
    pin=$(printf '%s' "$pin" | LC_ALL=C tr 'A-Z' 'a-z')
    [[ ${#pin} -le 64 && "$pin" =~ ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ ]] || pin=""
    if [ -n "$pin" ]; then
        raw="$pin"
    else
        raw=$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]')
    fi
    slug=$(printf '%s' "$raw" \
        | sed -E 's/\.local$//' \
        | sed -E 's/\..*$//' \
        | sed -E 's/[^a-z0-9]+/-/g' \
        | sed -E 's/^-+//' \
        | sed -E 's/-+$//')
    if [ -z "$slug" ] || ! grep -qE '^[a-z]' <<<"$slug"; then
        slug=$(printf '%s' "m-${slug}" | sed -E 's/-+$//')
    fi
    printf '%s' "${slug:0:64}"
}

# Does this machine have a vault private key yet (Tier 2 prerequisite)?
# Mirrors vault-keygen.js's two storage backends: macOS Keychain
# (service com.aiteamforge.vault) or the ~/.aiteamforge/vault/<slug>.key
# file fallback. No key => this box never ran vault-keygen => skip Tier 2
# entirely, silently (most boxes, most of the time).
#
# XACA-1090: this predicate is PURELY LOCAL. It reads the Keychain and one file
# path and NEVER contacts the server, so a false answer here says nothing
# whatsoever about registration state on the relay. That distinction is the
# whole ticket — see the guard-2 comment in pull_messages().
#
# It also publishes WHERE it looked, in MSG_VAULT_KEY_LOOKED_IN. The caller has
# to describe the search in its skip record, and having the caller re-derive
# that list would put two places in charge of one fact — the sibling-heuristic
# drift that this tree has already been bitten by. The description is built by
# the code that actually performs the lookups, so the two cannot disagree.
#
# NOTE: tests/bats/kb-msg-pull-status.bats extracts this function with
# `awk '/^_msg_has_vault_key\(\)/,/^}/'`. Keep the opening line and the closing
# brace at column 0 or that extraction silently yields a partial function.
_msg_has_vault_key() {
    local slug="$1"
    MSG_VAULT_KEY_LOOKED_IN=""
    MSG_VAULT_KEY_STORE_STATE="unknown"
    MSG_VAULT_KEY_SEARCH_LIST=""
    [ -n "$slug" ] || return 1
    if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
        MSG_VAULT_KEY_LOOKED_IN="macOS keychain service com.aiteamforge.vault, account '$slug'"
        security find-generic-password -s com.aiteamforge.vault -a "$slug" >/dev/null 2>&1 && return 0
        # XACA-1098: the find failed. Ask a DIFFERENT question to learn whether
        # the store was even reachable. Inline (not a helper) so the awk
        # extraction in tests/bats/kb-msg-pull-status.bats keeps working.
        #
        # `security find-generic-password` exits 44 both for "no such item" and
        # for "this process has no user security session, so the login keychain
        # is not in its search list" (cron). The exit code cannot separate them.
        # So: does the login keychain FILE exist, and does this process's
        # EFFECTIVE search list (`security list-keychains`, no -d) contain it?
        #   file exists + not in list -> "unreachable" (store is there, unseen)
        #   file exists +     in list -> "reachable"   (the item really is absent)
        #   no file / probe failed / empty list -> "unknown" (claim nothing more)
        # MEASURED on M3Pro 2026-10-13 from a login-session shell: the effective
        # list holds login.keychain-db while `-d dynamic` is empty, so only the
        # effective list is used. The cron-side output was NOT measured by the
        # author (a cron context cannot be built without editing the live
        # crontab), so the list is recorded verbatim in the status file and the
        # first cron tick after deploy evidences it. A wrong guess degrades to
        # the old no-vault-key record, never to a confident false claim.
        local _kc_list="" _kc_rc=0 _kc_login="$HOME/Library/Keychains/login.keychain-db"
        _kc_list=$(security list-keychains 2>/dev/null) || _kc_rc=$?
        MSG_VAULT_KEY_SEARCH_LIST=$(printf '%s' "$_kc_list" | tr -d '"' | sed 's/^[[:space:]]*//' | tr '\n' ',' | sed 's/,$//')
        if { [ -f "$_kc_login" ] || [ -f "${_kc_login%-db}" ]; } && [ "$_kc_rc" -eq 0 ] && [ -n "$_kc_list" ]; then
            # `case`, not `printf | grep -q`: under pipefail an early-exiting
            # grep can SIGPIPE printf and flip a reachable store to
            # "unreachable" — the confident false claim this probe must never
            # make (XACA-1404 class; PR #1159 tester round 1).
            case "$_kc_list" in
                *login.keychain*) MSG_VAULT_KEY_STORE_STATE="reachable" ;;
                *)                MSG_VAULT_KEY_STORE_STATE="unreachable" ;;
            esac
        fi
    fi
    if [ -n "$MSG_VAULT_KEY_LOOKED_IN" ]; then
        MSG_VAULT_KEY_LOOKED_IN="$MSG_VAULT_KEY_LOOKED_IN; and $HOME/.aiteamforge/vault/${slug}.key"
    else
        MSG_VAULT_KEY_LOOKED_IN="$HOME/.aiteamforge/vault/${slug}.key"
    fi
    [ -f "$HOME/.aiteamforge/vault/${slug}.key" ] && return 0
    return 1
}

pull_messages() {
    # msg-client.sh is NOT reliably a sibling of THIS script (XACA-1225-008
    # review round 1). The comment this replaced claimed it always is, in
    # both layouts:
    #   dev:      fleet-monitor/client/{fleet-reporter.sh,msg-client.sh}
    #   consumer: ~/aiteamforge/scripts/{fleet-reporter.sh,msg-client.sh}
    # That is true for the DEV checkout and for the raw tap mirror (both
    # keep msg-client.sh/js + vault-keygen.js alongside fleet-reporter.sh —
    # see sync-tap.sh's share/scripts/ mapping), but it is FALSE for the
    # installed consumer copy that the LaunchAgent actually runs:
    # install_fleet_reporter() (homebrew-tap/libexec/installers/
    # install-fleet-monitor.sh) copies ONLY fleet-reporter.sh into
    # "$AITEAMFORGE_DIR/fleet-monitor/client/fleet-reporter.sh" — it never
    # copies msg-client.{sh,js}, vault-keygen.js, or the npm-ci'd
    # node_modules tree there. Those live exclusively under
    # "$AITEAMFORGE_DIR/scripts/". The LaunchAgent template
    # (fleet-reporter-launchagent.template.plist) points ProgramArguments at
    # exactly that fleet-monitor/client/ copy, so on every real consumer
    # this reporter runs with NO msg-client.sh sibling, and the old
    # sibling-only resolution always fell through to the "no-client" skip —
    # the relay pull this function exists to run never actually ran on a
    # provisioned consumer box.
    #
    # Resolve via an ordered candidate list instead, first executable wins:
    #   1. sibling of this script (dev checkout; also covers a copy someone
    #      runs straight out of share/scripts/ or scripts/ before install)
    #   2. $AITEAMFORGE_DIR/scripts/msg-client.sh — where the installer
    #      actually puts it, when AITEAMFORGE_DIR is set (the LaunchAgent's
    #      plist always sets it; see install_fleet_reporter_launchagent())
    #   3. $HOME/aiteamforge/scripts/msg-client.sh — the default consumer
    #      root, for a manual run with AITEAMFORGE_DIR unset
    local reporter_dir
    reporter_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local client_candidates=("$reporter_dir/msg-client.sh")
    # Only add the AITEAMFORGE_DIR candidate when it is actually set — an
    # unset AITEAMFORGE_DIR would otherwise produce "/scripts/msg-client.sh"
    # (a bogus root-relative path that can never exist, and is confusing in
    # the recorded skip reason below).
    [ -n "${AITEAMFORGE_DIR:-}" ] && client_candidates+=("$AITEAMFORGE_DIR/scripts/msg-client.sh")
    # XACA-1225-017 (round 2): only add the $HOME/aiteamforge fallback when it
    # differs from the AITEAMFORGE_DIR candidate just added -- on a real
    # consumer box AITEAMFORGE_DIR defaults to exactly $HOME/aiteamforge, so
    # appending unconditionally listed the identical path twice in the
    # no-client skip reason below (reviewer-observed).
    local home_aiteamforge_client="$HOME/aiteamforge/scripts/msg-client.sh"
    local _have_home_client="false"
    for candidate in "${client_candidates[@]}"; do
        [ "$candidate" = "$home_aiteamforge_client" ] && _have_home_client="true"
    done
    [ "$_have_home_client" = "true" ] || client_candidates+=("$home_aiteamforge_client")
    local client=""
    local candidate
    for candidate in "${client_candidates[@]}"; do
        [ -n "$candidate" ] || continue
        if [ -x "$candidate" ]; then
            client="$candidate"
            break
        fi
    done

    # XACA-1225-017 (round 2): the store must be resolved consistently with
    # where the CLIENT actually lives, not independently via
    # "${AITEAMFORGE_DIR:-$HOME/dev-team}" -- that produced $HOME/dev-team
    # whenever AITEAMFORGE_DIR was unset, even when the
    # $HOME/aiteamforge/scripts/msg-client.sh candidate just above matched.
    # Reproduced by the round-2 reviewer: with AITEAMFORGE_DIR unset, the
    # client resolves under $HOME/aiteamforge, but the store path pointed at
    # $HOME/dev-team/kanban-hooks/msg-store.py, which doesn't exist there --
    # the run recorded "no-store" even though a real client was found, so
    # that whole candidate was a dead end.
    #
    # Resolve via an ordered candidate list, first existing file wins. Mirrors
    # the ordering claude-hooks/msg-inbox-check.sh already uses for this same
    # file (kept in sync deliberately -- see that script's own XACA-1225
    # comment):
    #   1. $AITEAMFORGE_DIR, when set.
    #   2. $reporter_dir/../.. -- the reporter's repo root. Covers the dev
    #      checkout (fleet-monitor/client/../.. = the dev-team repo root,
    #      which has kanban-hooks/ directly under it) and the consumer
    #      OPERATIVE copy (install_fleet_reporter() puts fleet-reporter.sh at
    #      $AITEAMFORGE_DIR/fleet-monitor/client/fleet-reporter.sh, so
    #      ../.. = $AITEAMFORGE_DIR, which also has kanban-hooks/ directly
    #      under it).
    #   3. $reporter_dir/.. -- the consumer DECORATIVE copy at
    #      $AITEAMFORGE_DIR/scripts/fleet-reporter.sh (install-shell.sh ships
    #      fleet-reporter.sh to TWO destinations; see aiteamforge-upgrade.sh's
    #      own "ships to TWO destinations" comment near
    #      update_runtime_helpers). If this script is ever run from there,
    #      ../.. is one hop too far but .. = $AITEAMFORGE_DIR is exactly
    #      right.
    #   4. $HOME/aiteamforge -- the default consumer root, for a manual run
    #      where neither AITEAMFORGE_DIR nor this script's own path helps.
    #   5. $HOME/dev-team -- the old hardcoded default, kept as a last resort.
    local store_candidates=()
    [ -n "${AITEAMFORGE_DIR:-}" ] && store_candidates+=("$AITEAMFORGE_DIR/kanban-hooks/msg-store.py")
    store_candidates+=(
        "$reporter_dir/../../kanban-hooks/msg-store.py"
        "$reporter_dir/../kanban-hooks/msg-store.py"
        "$HOME/aiteamforge/kanban-hooks/msg-store.py"
        "$HOME/dev-team/kanban-hooks/msg-store.py"
    )
    local store=""
    for candidate in "${store_candidates[@]}"; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ]; then
            store="$candidate"
            break
        fi
    done

    # ── Skip reasons are RECORDED, not swallowed (XACA-0885-003) ─────────────
    # Every guard below used to `return 0` without a word. That is the wrong
    # asymmetry: the SEND side errors loudly and fail-closed, while the RECEIVE
    # side went deaf in total silence. An un-provisioned box therefore never
    # learned it was unreachable, and — the part that actually cost us — an
    # empty inbox is indistinguishable from "nobody wrote to me". Mail sat
    # unread for 32 days on this machine while every side of the system
    # reported success.
    #
    # The guards still short-circuit exactly as before, and still BEFORE any
    # node/libsodium startup or network round-trip. What changes is that the
    # reason is written to a state file the doctor can read. Nothing is printed
    # on the normal path: this runs every reporter cycle, and a recurring
    # console warning would be tuned out within a day — which is how the
    # original silence was rationalised in the first place.
    _msg_record_skip() {
        local reason="$1"
        local dir="$HOME/.aiteamforge/run"
        mkdir -p "$dir" 2>/dev/null || return 0
        printf '%s\n' "$reason" > "$dir/kb-msg-pull-status" 2>/dev/null || true
    }

    # Guard 1: msg-client.js/.sh not shipped to this box yet (older tap install,
    # or dev checkout predating XACA-0777) — or shipped somewhere none of the
    # candidates above resolved. Name every path tried, not just one, since
    # which candidate SHOULD have matched depends on the install layout.
    [ -n "$client" ] || {
        _msg_record_skip "no-client: none of these paths is an executable msg-client.sh: $(printf '%s, ' "${client_candidates[@]}" | sed 's/, $//')"
        return 0
    }
    [ -n "$store" ] || {
        _msg_record_skip "no-store: none of these paths is a msg-store.py: $(printf '%s, ' "${store_candidates[@]}" | sed 's/, $//')"
        return 0
    }
    command -v python3 >/dev/null 2>&1 || { _msg_record_skip "no-python3"; return 0; }
    command -v node    >/dev/null 2>&1 || { _msg_record_skip "no-node"; return 0; }

    # Guard 2: no vault private key VISIBLE TO THIS PROCESS.
    #
    # ── XACA-1090: this record states an observation, not a diagnosis ────────
    # The reason recorded here used to read "nothing registered for machine
    # '<slug>' — run kb-msg-provision". Both halves of that were wrong.
    #
    # "nothing registered" overstated the evidence. _msg_has_vault_key is purely
    # local: it reads the Keychain and one file path and never contacts the
    # relay, so it cannot know what is or is not registered anywhere.
    #
    # "run kb-msg-provision" was an unrunnable instruction. MEASURED on
    # darren-m3pro 2026-09-04: kb-msg-provision exits 0, leaves the routing map
    # byte-identical, and the reason text is unchanged afterwards — because
    # nothing was missing for it to create. An operator following the
    # instruction loops forever and concludes they are doing it wrong.
    #
    # The actual cause, measured the same day: `security find-generic-password`
    # for this slug SUCCEEDS from an interactive shell and from `env -i`, but
    # under cron exits 44 — "SecKeychainSearchCopyNext: The specified item could
    # not be found in the keychain". Cron has no user security session, so
    # login.keychain-db is not in its keychain search list. The reporter is
    # scheduled from cron on that box. The key was never absent; it was
    # invisible to this process.
    #
    # Crucially, THIS CODE CANNOT TELL THOSE APART. The predicate returns the
    # same value for "absent" and for "present but invisible to me", so any
    # remedy named here would be a guess. It records what it checked and what it
    # did not find, and stops. `kb-msg doctor` re-runs the identical predicate
    # interactively and reports the DIFFERENCE between the two answers, which is
    # the only place that comparison can actually be made.
    #
    # The `no-vault-key:` prefix is machine-readable and load-bearing — the
    # doctor branches on it and the bats suite matches it. Reword the prose
    # freely; do not change the prefix.
    local machine_slug
    machine_slug=$(_msg_default_machine_slug)
    _msg_has_vault_key "$machine_slug" || {
        # XACA-1098: two prefixes, because two different facts.
        # `no-keychain-session:` = the login keychain exists but is not in THIS
        # process's search list, so the lookup could not have succeeded (fix:
        # schedule from a LaunchAgent). `no-vault-key:` = the store was reachable
        # (or reachability is unknown) and the item was not found. Both quote
        # `machine '<slug>'` identically; kanban-helpers.sh's
        # _kb_msg_recorded_slug depends on that.
        if [ "${MSG_VAULT_KEY_STORE_STATE:-unknown}" = "unreachable" ]; then
            _msg_record_skip "no-keychain-session: the login keychain exists but is not in this process's keychain search list (no user security session - cron-style scheduler), so the vault key for machine '$machine_slug' could not be looked up (effective search list: ${MSG_VAULT_KEY_SEARCH_LIST:-empty}; checked: ${MSG_VAULT_KEY_LOOKED_IN:-unknown locations})"
        else
            _msg_record_skip "no-vault-key: no vault private key for machine '$machine_slug' visible to this process (checked: ${MSG_VAULT_KEY_LOOKED_IN:-unknown locations}${MSG_VAULT_KEY_SEARCH_LIST:+; effective keychain search list: $MSG_VAULT_KEY_SEARCH_LIST; store reachability: ${MSG_VAULT_KEY_STORE_STATE:-unknown}})"
        fi
        return 0
    }

    # Derive the relay base URL from the configured central API endpoint by
    # stripping the trailing /api/... path. Skip when there is no central server.
    local base=""
    if [ -n "${CENTRAL_API:-}" ]; then
        base="${CENTRAL_API%/api/*}"
    fi
    [ -n "$base" ] || { _msg_record_skip "no-relay: CENTRAL_API is unset, so there is no server to pull from"; return 0; }

    # msg-client.js reads FLEET_AUTH_TOKEN from env or fleet-config for the
    # Bearer header; pass the central token through explicitly. Both stderr and
    # exit code are swallowed — a transient relay/decrypt failure must never
    # break the reporter loop for the status report that already succeeded.
    local decrypted
    decrypted=$(FLEET_MONITOR_URL="$base" FLEET_AUTH_TOKEN="${CENTRAL_AUTH_TOKEN:-}" \
        bash "$client" pull --server "$base" 2>/dev/null || true)

    # Record the reached-the-relay state on EVERY cycle that gets this far, not
    # just the ones that found mail. A status file that is only written on the
    # skip paths is worse than none: the last skip reason would outlive the
    # condition that caused it, and the doctor would keep reporting a problem
    # that was fixed weeks ago. "ok" here means the guards passed and the pull
    # was attempted — deliberately NOT "mail arrived", which is not a health
    # signal (an empty inbox is the normal case).
    _msg_record_skip "ok: relay reachable, pull attempted at $(date -u +%Y-%m-%dT%H:%M:%SZ)"

    if [ -n "$decrypted" ]; then
        printf '%s\n' "$decrypted" | python3 "$store" ingest >/dev/null 2>&1 || true
        echo "  ✓ Pulled + ingested cross-machine kb-msg mail"
    fi
}

# ============================================================================
# Weekly token aggregates (XACA-1300-003)
# ============================================================================
# Runs scripts/kb-token-report for the last completed ISO week (final) and the
# current partial week, and POSTs each record to <central>/api/token-reports.
# Design: kanban/plans/XACA-1300/XACA-1300-001_schema.md. Only the AGGREGATE
# record leaves this machine — kb-token-report never emits transcript text.
#
# Cadence: this reporter fires every 60s, but a scan takes ~40s per week on a
# busy machine, so the token report is THROTTLED by a stamp file: at most once
# per FLEET_TOKEN_REPORT_INTERVAL (default 6h) after a clean cycle, or once per
# FLEET_TOKEN_REPORT_RETRY (default 1h) after a failed one. The attempt stamp is
# written BEFORE the scan, so an overlapping cron cycle skips instead of
# starting a second scan.
#
# Best-effort like pull_messages(): never fails the status report. The outcome
# of every attempt (including why nothing was sent) is written to
# ~/.aiteamforge/run/token-report-status, so a silent machine is diagnosable
# on the machine itself; the fleet side shows it as "missing", never zero.
#
# Server replies: 200/201 = stored/replaced/unchanged. 409 = the server already
# holds a better record (a final week, or a newer run) — logged, not retried.
# kb-token-report exit 4 = week outside the recompute window — logged, not an
# error. Anything else marks the cycle failed (retried after the short interval).
send_token_reports() {
    [ "${FLEET_TOKEN_REPORT_DISABLE:-0}" = "1" ] && return 0
    # No endpoint -> nothing to ship to (and "${API_ENDPOINTS[@]}" on an empty
    # array is an unbound-variable abort under set -u on /bin/bash 3.2).
    [ "${#API_ENDPOINTS[@]}" -gt 0 ] || return 0
    local state_dir="${FLEET_TOKEN_REPORT_STATE_DIR:-$HOME/.aiteamforge/run}"
    local status_file="$state_dir/token-report-status"
    local stamp_file="$state_dir/token-report-last"
    mkdir -p "$state_dir" 2>/dev/null || return 0

    # Resolve kb-token-report: explicit override, dev checkout
    # (fleet-monitor/client/../../scripts), consumer $AITEAMFORGE_DIR/scripts,
    # default consumer root, then a flattened sibling (share/scripts layout).
    local reporter_dir tool="" candidate
    reporter_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local candidates=()
    [ -n "${FLEET_TOKEN_REPORT_BIN:-}" ] && candidates+=("$FLEET_TOKEN_REPORT_BIN")
    candidates+=("$reporter_dir/../../scripts/kb-token-report")
    [ -n "${AITEAMFORGE_DIR:-}" ] && candidates+=("$AITEAMFORGE_DIR/scripts/kb-token-report")
    candidates+=("$HOME/aiteamforge/scripts/kb-token-report" "$reporter_dir/kb-token-report")
    for candidate in "${candidates[@]}"; do
        if [ -f "$candidate" ]; then tool="$candidate"; break; fi
    done
    if [ -z "$tool" ]; then
        printf 'no-tool: kb-token-report not found at: %s\n' "$(printf '%s, ' "${candidates[@]}" | sed 's/, $//')" > "$status_file" 2>/dev/null || true
        return 0
    fi
    command -v python3 >/dev/null 2>&1 || { printf 'no-python3\n' > "$status_file" 2>/dev/null; return 0; }

    # Throttle. The stamp holds "<epoch> <ok|fail|running>" of the last attempt.
    local now last_epoch=0 last_result="fail" wait_for
    now=$(date +%s)
    if [ -f "$stamp_file" ]; then
        read -r last_epoch last_result < "$stamp_file" 2>/dev/null || true
        case "$last_epoch" in ''|*[!0-9]*) last_epoch=0 ;; esac
    fi
    if [ "$last_result" = "ok" ]; then
        wait_for="${FLEET_TOKEN_REPORT_INTERVAL:-21600}"
    else
        wait_for="${FLEET_TOKEN_REPORT_RETRY:-3600}"
    fi
    if [ $((now - last_epoch)) -lt "$wait_for" ]; then
        return 0
    fi
    printf '%s running\n' "$now" > "$stamp_file" 2>/dev/null || true

    echo "Shipping weekly token aggregates ($tool)..."
    local result="ok" week rc out_file env_file err_file response http_code endpoint url lines="" reason=""
    out_file=$(mktemp "${TMPDIR:-/tmp}/kb-token-report.XXXXXX") || return 0
    env_file=$(mktemp "${TMPDIR:-/tmp}/kb-token-envelope.XXXXXX") || { rm -f "$out_file"; return 0; }
    err_file=$(mktemp "${TMPDIR:-/tmp}/kb-token-report-err.XXXXXX") || { rm -f "$out_file" "$env_file"; return 0; }
    for week in last current; do
        rc=0
        python3 "$tool" --week "$week" --json --machine "$HOSTNAME" > "$out_file" 2> "$err_file" || rc=$?
        if [ "$rc" -eq 4 ]; then
            # XACA-1300-022: exit 4 has two causes and they need different
            # handling. A week older than the recompute window is a normal,
            # benign refusal (stays "ok", 6h interval). "retention unknown"
            # (unreadable/invalid settings, XACA-1300-017) refuses EVERY week,
            # so the machine goes missing fleet-wide: that is a FAILURE, so the
            # 1h retry applies and the status line says why. No record exists
            # on exit 4 (coverage.retention_source is never emitted), so the
            # cause comes from the tool's own ERROR line. Only that one line is
            # kept, capped at 300 bytes with control characters stripped; the
            # tool never prints transcript text on stderr.
            # `|| true`: no ERROR line makes grep exit 1, which pipefail +
            # set -e would turn into an abort (same class as XACA-0782).
            reason=$(grep -m1 'ERROR:' "$err_file" | head -c 300 | tr -d '\000-\037') || true
            case "$reason" in
                *"retention unknown"*)
                    result="fail"
                    lines="${lines}${week}: refused-recompute (exit 4, retention unknown -> retry 1h): ${reason}"$'\n'
                    ;;
                *)
                    lines="${lines}${week}: refused-recompute (exit 4): ${reason:-no ERROR line on stderr}"$'\n'
                    ;;
            esac
            continue
        elif [ "$rc" -ne 0 ]; then
            result="fail"
            lines="${lines}${week}: kb-token-report exit $rc: $(head -c 300 "$err_file" | tr '\n' ' ')"$'\n'
            continue
        fi
        # Wrap the record in the {machine_id, hostname, record} envelope.
        if ! python3 -c 'import json,sys; rec=json.load(open(sys.argv[1])); json.dump({"machine_id": sys.argv[2], "hostname": sys.argv[3], "record": rec}, open(sys.argv[4], "w"))' \
            "$out_file" "$MACHINE_ID" "$HOSTNAME" "$env_file" 2>/dev/null; then
            result="fail"; lines="${lines}${week}: record was not valid JSON"$'\n'; continue
        fi
        for endpoint in "${API_ENDPOINTS[@]}"; do
            url="${endpoint%/api/*}/api/token-reports"
            if [ -n "${CENTRAL_AUTH_TOKEN:-}" ]; then
                response=$(curl -s -w "\n%{http_code}" --connect-timeout 10 --max-time 60 -X POST \
                    -H "Content-Type: application/json" -H "Authorization: Bearer $CENTRAL_AUTH_TOKEN" \
                    --data-binary "@$env_file" "$url" 2>/dev/null) || true
            else
                response=$(curl -s -w "\n%{http_code}" --connect-timeout 10 --max-time 60 -X POST \
                    -H "Content-Type: application/json" \
                    --data-binary "@$env_file" "$url" 2>/dev/null) || true
            fi
            http_code=$(printf '%s' "$response" | tail -1)
            case "$http_code" in
                200|201) lines="${lines}${week}: sent to $url (HTTP $http_code)"$'\n' ;;
                409)     # capture, then slice (no early-exit consumer downstream of sed)
                         body409="$(printf '%s' "$response" | sed '$d')"
                         lines="${lines}${week}: server kept its record at $url (HTTP 409 ${body409:0:200})"$'\n' ;;
                *)       result="fail"; lines="${lines}${week}: FAILED to send to $url (HTTP ${http_code:-none})"$'\n' ;;
            esac
        done
    done
    rm -f "$out_file" "$env_file" "$err_file"
    printf '%s %s\n' "$now" "$result" > "$stamp_file" 2>/dev/null || true
    printf '%s at %s\n%s' "$result" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$lines" > "$status_file" 2>/dev/null || true
    printf '%s' "$lines" | sed 's/^/  /'
    [ "$result" = "ok" ]
}

# ============================================================================
# MAIN
# ============================================================================

# XACA-1225-002: has this machine ever run install_fleet_monitor() for real?
#
# BACKGROUND: on a fleet=skip consumer (the tap's own non-interactive default
# — see bin/aiteamforge-setup.sh Step 3: "fleet=skip (defaults)") there is no
# fleet-config.json and no machine-identity.json, because install_fleet_monitor()
# — the ONLY thing that writes either — returns early before ever reaching
# create_fleet_reporter_config()/create_machine_identity() (see
# install-fleet-monitor.sh's own NON_INTERACTIVE/INSTALL_FLEET_MONITOR guard
# at the top of that function). load_config()'s environment-variable fallback
# then silently defaults FLEET_MODE to "client" pointing API_ENDPOINT at
# http://localhost:3000/api/status — a server that was never installed.
#
# Purely local, on-disk check — never network, matching _msg_has_vault_key's
# own locality discipline above. Absence of BOTH files means nothing has ever
# told this box where a server is. Presence does NOT mean install_fleet_monitor()
# ran: kb-msg-provision also writes fleet-config.json (.centralServer.apiEndpoint,
# the relay URL), so a provisioned fleet=skip consumer takes the configured
# path below — which is why that path must still pull when the status POST
# fails (see the send_status branch in main()). FLEET_CONFIG_FILE/MACHINE_IDENTITY_FILE
# are computed once near the top of this script (before load_config runs),
# so both are already resolved by the time main() calls this.
#
# REGRESSION FOUND DURING XACA-1225-006 TESTING, FIXED HERE: file presence is
# not the ONLY way this reporter is told where to report. load_config()'s own
# "environment variables (legacy support)" branch above reads FLEET_MODE,
# FLEET_MONITOR_API, FLEET_AUTH_TOKEN, FLEET_LOCAL_PORT and
# FLEET_DASHBOARD_GROUP directly from the environment whenever
# FLEET_CONFIG_FILE is absent — a documented, pre-existing configuration path
# with its own regression test (tests/test-xaca-0395-006-consumer-auth.sh
# case 7, "fleet-reporter.sh sends Authorization header to a localhost
# endpoint"), which sets HOME to a fresh sandbox with NO fleet-config.json/
# machine-identity.json and configures purely via
# FLEET_MODE=standalone/FLEET_LOCAL_PORT/FLEET_AUTH_TOKEN. Checking only the
# two files made that legitimate env-var-only configuration
# indistinguishable from "never configured" — the exact fleet=skip default
# this function exists to detect — so the status POST (and its Authorization
# header) was silently skipped for a machine that WAS told where to report,
# just not via a file. Caught live: this case regressed the moment
# _fleet_status_configured() shipped (measured via the local XACA-1225-006
# regression run — the case failed with "Fleet status reporting not
# configured on this machine" instead of sending the report). A machine
# using neither a file nor any of these vars (the real fleet=skip default —
# see R1 in tests/test-xaca-1225-002-msg-relay-reporter.sh, which explicitly
# unsets all five before asserting the skip path) is unaffected: it still
# takes the not-configured branch exactly as before.
#
# XACA-1225-008 review round 1, Fix 2: bare FLEET_CONFIG_FILE existence
# overstated the evidence the SAME WAY the env-var gap above once did.
# scripts/kb-msg-provision's persist_relay_url() (called from a fleet=skip
# consumer that only ran `kb-msg-provision --server <url>` to reach the
# cross-machine relay, never install_fleet_monitor()) writes
# fleet-config.json containing ONLY the .centralServer key. That file's mere
# presence used to satisfy this function's first arm, routing such a
# consumer into main()'s "configured" branch, which attempts a REAL status
# POST (send_status(), 3 retries x 5s backoff against a dashboard server
# that was never installed) before it ever falls through to pull_messages()
# on failure — burning ~15s of every 60s cycle for a box that only ever
# asked for the kb-msg relay, never a status dashboard.
# create_fleet_reporter_config() (install-fleet-monitor.sh), the ONLY other
# writer of this file, always writes mode + localServer + reporting +
# dashboardGroup alongside centralServer — so a REAL fleet host's file always
# has at least one key besides centralServer. See
# _fleet_config_has_more_than_central_server()'s own header comment, just
# below, for the parse strategy and its unparseable/no-tooling fallback,
# which is deliberately the OLD bare-existence behaviour — this must never
# downgrade a real fleet host on a box lacking jq and python3.

# Returns 0 when $1 parses as a JSON object with at least one top-level key
# other than "centralServer" (a real create_fleet_reporter_config() file —
# XACA-1225-008 review round 1, Fix 2). Returns 1 when it parses and has
# ONLY that key (kb-msg-provision's persist_relay_url() shape). Returns 2
# when the file cannot be parsed as a JSON object at all, or neither jq nor
# python3 is on PATH — the caller treats 2 the same as 0 (fall back to bare
# existence) rather than as "not configured": an unparseable file is not
# evidence a real fleet host isn't real.
#
# Mirrors this script's existing jq-then-python3-then-degrade pattern (see
# _lcars_registry_port_for_team() above) rather than introducing a new one.
_fleet_config_has_more_than_central_server() {
    local file="$1"
    if command -v jq >/dev/null 2>&1; then
        local extra
        extra=$(jq -e 'if type == "object" then ((keys_unsorted - ["centralServer"]) | length) else empty end' "$file" 2>/dev/null)
        case "$extra" in
            '') : ;;   # not a JSON object, or jq itself errored -- fall through to python3
            0) return 1 ;;
            *) return 0 ;;
        esac
    fi
    if command -v python3 >/dev/null 2>&1; then
        FLEET_CONFIG_PROBE_FILE="$file" python3 -c '
import json, os, sys
try:
    with open(os.environ["FLEET_CONFIG_PROBE_FILE"]) as fh:
        data = json.load(fh)
except Exception:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
extra = [k for k in data.keys() if k != "centralServer"]
sys.exit(0 if extra else 1)
' 2>/dev/null
        local rc=$?
        case "$rc" in
            0) return 0 ;;
            1) return 1 ;;
            *) : ;;   # unparseable / unexpected -- fall through to the no-tooling fallback
        esac
    fi
    # Neither tool available, or both failed to parse -- fail back to the OLD
    # behaviour (bare existence = configured) rather than guess.
    return 2
}

_fleet_status_configured() {
    # The env-var arm reads the PRE-load_config() snapshot
    # (_XACA1225_FLEET_ENV_CONFIGURED, captured just above load_config()'s own
    # call site), never the live FLEET_MODE/etc. globals — those are
    # unconditionally overwritten with defaults by load_config() long before
    # this function ever runs (see that snapshot's own comment for the
    # measured failure this avoids).
    local file_configured=false
    if [ -f "$FLEET_CONFIG_FILE" ]; then
        _fleet_config_has_more_than_central_server "$FLEET_CONFIG_FILE"
        case $? in
            1) file_configured=false ;;  # ONLY .centralServer (kb-msg-provision's
                                          # persist_relay_url() shape) -- deliberately
                                          # NOT "configured" via this file
            *) file_configured=true ;;   # 0 = a real fleet-config.json; 2 = unparseable
                                          # or neither jq nor python3 available -- fail
                                          # back to the OLD bare-existence behaviour
                                          # rather than guess wrong on a real fleet host
        esac
    fi
    [ "$file_configured" = "true" ] || [ -f "$MACHINE_IDENTITY_FILE" ] \
        || [ "${_XACA1225_FLEET_ENV_CONFIGURED:-false}" = "true" ]
}

# XACA-1225-016: human-readable reason for _fleet_status_configured()'s
# "false" answer, used only for the diagnostic line main() prints below.
# Kept separate from _fleet_status_configured() itself (which stays a pure
# predicate) -- this only distinguishes what an operator needs to know: does
# a fleet-config.json exist at all, or is it genuinely absent? Before this,
# the not-configured branch always printed "no fleet-config.json / machine
# identity found" even when a relay-only fleet-config.json (kb-msg-provision's
# persist_relay_url(), .centralServer only) was sitting right there -- on a
# host whose status silently stopped, that sent the operator looking for a
# missing file that wasn't missing.
#
# Safe to assume "exists => relay-only" here: this is only ever called after
# _fleet_status_configured() has already returned false. Given that, a
# FLEET_CONFIG_FILE that exists can only be the relay-only (centralServer-only)
# shape -- any other parse result (a real fleet-config.json, or an
# unparseable/no-tooling file, both mapped to file_configured=true above)
# would have made _fleet_status_configured() return true instead.
_xaca1225_fleet_unconfigured_reason() {
    if [ -f "$FLEET_CONFIG_FILE" ]; then
        printf '%s' "relay-only fleet-config.json (no mode/identity)"
    else
        printf '%s' "no fleet-config.json / machine identity found"
    fi
}

# ----------------------------------------------------------------------------
# Notify route push (XACA-1403-002, moved here from kanban-reporter.sh, which no
# cron/LaunchAgent runs and sync-tap.sh does not mirror).
#
# Pushes each team's notify.json v2 routes to the Fleet Monitor hub through
# `kb-notify routes push --team <t> --if-configured`. Cadence: this reporter
# (cron, every minute), THROTTLED here to once per 5 minutes because every call
# spawns python; the module's own content hash + hourly refresh then decides
# whether a PUT actually happens.
#
# Best effort by contract: nothing here may fail or slow the reporter. Output is
# discarded (kb-notify never prints a key, and we do not give it the chance), a
# failure logs ONE static line, a missing kb-notify is a quiet no-op, and each
# call is bounded (no timeout(1) on stock macOS, so a poll-and-kill loop).
#
# kb-notify lookup, first hit wins: $FLEET_NOTIFY_ROUTES_BIN (override), dev
# tree (<reporter dir>/../../scripts), $AITEAMFORGE_DIR/scripts, default
# consumer root ~/aiteamforge/scripts, flattened sibling (share/scripts layout),
# then PATH.
#
# State: $FLEET_NOTIFY_ROUTES_STATE_DIR (default ~/.aiteamforge/run)/
# notify-routes-push-last holds the epoch of the last attempt. Written BEFORE
# the attempt, so a failing push is also throttled rather than retried each
# minute. bash 3.2 safe: no associative arrays, no mapfile.
# ----------------------------------------------------------------------------
push_notify_routes() {
    [ "${FLEET_NOTIFY_ROUTES_DISABLE:-0}" = "1" ] && return 0
    local reporter_dir tool="" candidate
    reporter_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || reporter_dir=""
    local candidates=()
    [ -n "${FLEET_NOTIFY_ROUTES_BIN:-}" ] && candidates+=("$FLEET_NOTIFY_ROUTES_BIN")
    if [ -n "$reporter_dir" ]; then
        candidates+=("$reporter_dir/../../scripts/kb-notify")
    fi
    [ -n "${AITEAMFORGE_DIR:-}" ] && candidates+=("$AITEAMFORGE_DIR/scripts/kb-notify")
    candidates+=("$HOME/aiteamforge/scripts/kb-notify")
    if [ -n "$reporter_dir" ]; then
        candidates+=("$reporter_dir/kb-notify")
    fi
    for candidate in "${candidates[@]}"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then tool="$candidate"; break; fi
    done
    if [ -z "$tool" ]; then
        tool="$(command -v kb-notify 2>/dev/null)" || tool=""
    fi
    [ -n "$tool" ] || return 0

    local state_dir="${FLEET_NOTIFY_ROUTES_STATE_DIR:-$HOME/.aiteamforge/run}"
    local stamp_file="$state_dir/notify-routes-push-last"
    mkdir -p "$state_dir" 2>/dev/null || return 0
    local now last_epoch=0 interval="${FLEET_NOTIFY_ROUTES_INTERVAL:-300}"
    case "$interval" in ''|*[!0-9]*) interval=300 ;; esac
    now=$(date +%s)
    if [ -f "$stamp_file" ]; then
        read -r last_epoch < "$stamp_file" 2>/dev/null || true
        case "$last_epoch" in ''|*[!0-9]*) last_epoch=0 ;; esac
    fi
    if [ $((now - last_epoch)) -lt "$interval" ]; then
        return 0
    fi
    printf '%s\n' "$now" > "$stamp_file" 2>/dev/null || return 0

    # Bounds (XACA-1403 hardening): an epoch-seconds deadline per team (10 s) and
    # a total budget across all teams (20 s). Epoch time, not a sleep counter: on a
    # loaded machine "100 x sleep 0.1" stretched to ~21 s per hung team. Once the
    # budget is spent the remaining teams are skipped (they retry next cycle, since
    # the stamp only throttles to 5 min) with one static log line.
    local team np_pid np_start np_deadline np_budget_end np_now np_hung
    np_start=$(date +%s)
    np_budget_end=$((np_start + 20))
    while IFS= read -r team; do
        [ -n "$team" ] || continue
        np_now=$(date +%s)
        if [ "$np_now" -ge "$np_budget_end" ]; then
            echo "  [warn] notify routes push budget spent; remaining teams skipped until next cycle" >&2
            break
        fi
        np_deadline=$((np_now + 10))
        [ "$np_deadline" -gt "$np_budget_end" ] && np_deadline=$np_budget_end
        "$tool" routes push --team "$team" --if-configured >/dev/null 2>&1 &
        np_pid=$!
        np_hung=0
        while kill -0 "$np_pid" 2>/dev/null; do
            if [ "$(date +%s)" -ge "$np_deadline" ]; then
                np_hung=1
                # No job control here, so the child shares our process group and a
                # group kill would hit the reporter itself: kill its children first.
                pkill -KILL -P "$np_pid" 2>/dev/null || true
                kill -KILL "$np_pid" 2>/dev/null || true
                break
            fi
            sleep 0.1
        done
        # wait reaps the child (a killed one reports non-zero, which is the warning).
        if ! wait "$np_pid" 2>/dev/null || [ "$np_hung" -eq 1 ]; then
            echo "  [warn] notify routes push failed for a team (run: kb-notify routes push --team <team>)" >&2
        fi
    done <<< "$(discover_team_names)"
    return 0
}

main() {
    echo "=== Fleet Status Reporter ==="
    echo "Machine: $HOSTNAME ($IP_ADDRESS)"
    echo "Timestamp: $TIMESTAMP"
    echo ""

    # XACA-1225-002: on a machine that never ran install_fleet_monitor() (see
    # _fleet_status_configured's own header just above for the full
    # rationale), this reporter previously did two wrong things every 60s
    # cycle: (1) burned 3 retries x a 5s backoff POSTing a status report to a
    # phantom http://localhost:3000/api/status that was never installed, and
    # (2) — because main() used to `exit 1` the instant send_status failed —
    # NEVER REACHED pull_messages() at all, so the kb-msg Tier-2 relay pull
    # this reporter exists to run on a fleet=skip box (XACA-1225-002) never
    # ran either. `kb-msg doctor` reported "receive path: never attempted a
    # pull" on every such box, permanently.
    #
    # On the "never configured" path below, this reporter cycle does ONLY the
    # kb-msg pull — no status POST is attempted at all, so there is no
    # phantom-endpoint retry/log spam, and pull_messages() always gets to run.
    #
    # A machine with a fleet-config.json (install_fleet_monitor() OR
    # kb-msg-provision's relay URL) takes the collect/send_status path below;
    # that path now also pulls on a failed status POST.
    if ! _fleet_status_configured; then
        echo "Fleet status reporting not configured on this machine ($(_xaca1225_fleet_unconfigured_reason))."
        echo "This reporter cycle will only check the kb-msg cross-machine relay — no status report will be sent."
        echo ""
        echo "Checking kb-msg relay for cross-machine mail..."
        pull_messages || true
        push_notify_routes || true
        echo ""
        echo "Done."
        exit 0
    fi

    # Build payload
    echo "Collecting tmux session data..."
    payload=$(build_payload)

    # Count sessions.
    # XACA-0782: the trailing `|| true` is REQUIRED, not redundant. Under
    # `set -euo pipefail` (top of file), an idle machine with ZERO tmux sessions
    # yields a payload with no `"name":` occurrences, so `grep -o` exits 1;
    # pipefail propagates that and `set -e` aborts the whole script HERE — before
    # send_status ever runs — so idle machines could never report. `|| true`
    # keeps the (correct, 0) count without letting grep's no-match abort the run.
    session_count=$(echo "$payload" | grep -o '"name":' | wc -l | tr -d ' ') || true
    echo "Found $session_count tmux sessions"
    echo ""

    # Optionally show payload for debugging
    if [ "${FLEET_DEBUG:-0}" = "1" ]; then
        echo "Payload:"
        echo "$payload" | jq '.' 2>/dev/null || echo "$payload"
        echo ""
    fi

    # Send to server
    echo "Reporting to $API_ENDPOINT..."
    if send_status "$payload"; then
        echo ""
        echo "Report complete."
    else
        echo ""
        echo "Report failed. Check API_ENDPOINT configuration."
        # XACA-1225-002: still attempt the mail pull before exiting non-zero.
        # A status POST can fail for reasons the relay pull does not share
        # (a payload/identity rejection on /api/status, a server that serves
        # the relay but not status). On a fleet=skip consumer the pull is the
        # only reason this job runs, so a status failure must not starve it.
        # An unreachable server costs one extra fast-failing request.
        echo ""
        echo "Checking kb-msg relay for cross-machine mail..."
        pull_messages || true
        push_notify_routes || true
        exit 1
    fi

    # Pull cross-machine kb-msg mail for this machine (best-effort; XACA-0777).
    echo ""
    echo "Checking kb-msg relay for cross-machine mail..."
    pull_messages || true

    # Notify routes (XACA-1403-002; throttled to 5 min, best-effort).
    push_notify_routes || true

    # Weekly token aggregates (XACA-1300-003; throttled, best-effort).
    echo ""
    send_token_reports || true
}

# Run main function
main "$@"
