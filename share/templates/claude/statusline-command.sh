#!/usr/bin/env bash
# This file is a template — {{ORG_NAME}}, {{ORG_SLUG}}, {{SHARED_DEV_ROOT}},
# etc. are substituted at install time by the AITeamForge installer.
# Do not edit the rendered copy directly.

# TNG-Themed Status Line for Claude Code
# Matches the exact zsh prompt structure and colors
#
# AUTOMATIC THEME DETECTION:
# This script automatically detects your terminal theme by reading ~/.claude_tng_theme
# which is written by the ios_prompt() function in ~/.zshrc
#
# Usage in terminal:
#   ios_prompt bridge        - Switch to Main Bridge (Command Red)
#   ios_prompt engineering   - Switch to Engineering (Operations Gold)
#   ios_prompt sickbay       - Switch to Sickbay (Medical Teal)
#   ios_prompt holodeck      - Switch to Holodeck (Operations Gold)
#   ios_prompt observation   - Switch to Observation Lounge (Science Teal)
#   ios_prompt stellar       - Switch to Stellar Cartography (Operations Gold)
#   ios_theme_status         - Show current theme
#
# Claude Code will automatically pick up the theme change on the next status line refresh

# Read JSON input from stdin
input=$(cat)
model=$(echo "$input" | jq -r '.model.display_name')
dir=$(echo "$input" | jq -r '.workspace.current_dir')
user=$(whoami)
hostname=$(hostname -s)
short_dir=$(basename "$dir")

# ============================================================================
# Fleet System Name (XACA-1687)
# ============================================================================
# Renders `[user@Sol · ai-sol]` when this machine has a fleet identity, and
# today's exact `[user@ai-sol]` otherwise. Contract of the helper:
# `kb-fleet-identity get` prints the system name + exits 0 when an identity
# exists; otherwise prints `hostname -s` and exits 3. ANY non-zero exit, a
# missing/non-executable helper, empty output, or a name equal to the hostname
# (case-insensitively) => no system name => today's output, byte for byte.
#
# The statusline renders on every refresh, so the helper is NOT called per
# render: the resolved label (possibly empty = "no identity") is cached per
# user+hostname for KB_FLEET_IDENTITY_CACHE_TTL_MIN minutes (default 10).
# A cache hit costs one `find` fork.
#
# Env (tests / overrides):
#   KB_FLEET_IDENTITY_BIN        helper path; when SET (even to a non-existent
#                                path) no other location is probed
#   KB_FLEET_IDENTITY_CACHE_DIR  cache dir (default ${TMPDIR:-/tmp})
#   KB_FLEET_IDENTITY_CACHE_TTL_MIN  cache TTL in minutes (default 10)
# First line only, conservative charset (apostrophe kept for names like Qo'noS),
# so nothing the helper or a cache file holds can inject terminal escapes.
# Applied on BOTH the helper path and the cache-read path (XACA-1687 review r1).
_sl_fid_clean() {
    printf '%s\n' "$1" | head -n 1 | tr -cd "[:alnum:] ._'-"
}

_sl_resolve_fleet_system() {
    local _bin="" _cand _out _lc_sys _lc_host
    if [ -n "${KB_FLEET_IDENTITY_BIN+x}" ]; then
        _bin="$KB_FLEET_IDENTITY_BIN"
    else
        # Same location conventions as the loader probe below: dev-team checkout,
        # then the brew-installed tap (formula installs scripts/ under libexec/).
        # Last: the tap working dir, where a tap Mac keeps the helper because the
        # public tap never ships it (XACA-1926). The launchd fleet reporter finds
        # it there too, and the helper finds its registry in ../config next to it.
        # No PATH lookup (dropped in XACA-1926): PATH is not a documented home for
        # the helper, tmux never used it, and in the shipped template a
        # `command -v` of an unshipped command is a call the XACA-1151 guard flags.
        for _cand in \
            "${HOME}/dev-team/scripts/kb-fleet-identity" \
            "${AITEAMFORGE_HOME:+${AITEAMFORGE_HOME}/scripts/kb-fleet-identity}" \
            "/opt/homebrew/opt/aiteamforge/libexec/scripts/kb-fleet-identity" \
            "/usr/local/opt/aiteamforge/libexec/scripts/kb-fleet-identity" \
            "${AITEAMFORGE_DIR:-${HOME}/aiteamforge}/scripts/kb-fleet-identity"; do
            if [ -n "$_cand" ] && [ -x "$_cand" ]; then
                _bin="$_cand"
                break
            fi
        done
    fi
    [ -n "$_bin" ] && [ -x "$_bin" ] || return 0
    _out=$("$_bin" get 2>/dev/null) || return 0
    # First line only; keep a conservative charset so nothing the helper prints
    # can inject terminal escapes into the statusline.
    _out=$(_sl_fid_clean "$_out")
    [ -n "$_out" ] || return 0
    _lc_sys=$(printf '%s' "$_out" | tr '[:upper:]' '[:lower:]')
    _lc_host=$(printf '%s' "$hostname" | tr '[:upper:]' '[:lower:]')
    [ "$_lc_sys" = "$_lc_host" ] && return 0
    printf '%s' "$_out"
}

fleet_system=""
_sl_fid_cache="${KB_FLEET_IDENTITY_CACHE_DIR:-${TMPDIR:-/tmp}}"
_sl_fid_cache="${_sl_fid_cache%/}/kb-fleet-identity.${user}.${hostname}.cache"
# Trust the cache only if it is a regular file WE own: with TMPDIR unset the cache
# lives in shared /tmp, where another local user could plant one. The owner is
# compared to KB_FLEET_IDENTITY_CACHE_TRUST_UID (default: our own $UID) - the
# override exists so the test can make its own file look foreign-owned, since an
# unprivileged test cannot create a file owned by somebody else (review r2, 023).
_sl_fid_owned() {
    local _owner
    # GNU first: BSD stat rejects -c (falls through), while GNU `stat -f` means
    # filesystem status and could print junk with exit 0.
    _owner=$(stat -c %u "$1" 2>/dev/null || stat -f %u "$1" 2>/dev/null) || return 1
    case "$_owner" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_owner" = "${KB_FLEET_IDENTITY_CACHE_TRUST_UID:-$UID}" ]
}
if [ -f "$_sl_fid_cache" ] && [ ! -L "$_sl_fid_cache" ] && _sl_fid_owned "$_sl_fid_cache" \
    && [ -n "$(find "$_sl_fid_cache" -mmin "-${KB_FLEET_IDENTITY_CACHE_TTL_MIN:-10}" 2>/dev/null)" ]; then
    IFS= read -r fleet_system < "$_sl_fid_cache" || true
    fleet_system=$(_sl_fid_clean "$fleet_system")
else
    fleet_system=$(_sl_resolve_fleet_system)
    # Atomic replace (mktemp + mv) so a concurrent render never reads a torn file;
    # mv over a planted symlink replaces the link rather than following it.
    _sl_fid_tmp=$(mktemp "${_sl_fid_cache}.XXXXXX" 2>/dev/null) \
        && printf '%s\n' "$fleet_system" > "$_sl_fid_tmp" \
        && mv -f "$_sl_fid_tmp" "$_sl_fid_cache" 2>/dev/null \
        || rm -f "${_sl_fid_tmp:-}" 2>/dev/null
    unset _sl_fid_tmp
fi
unset _sl_fid_cache

# ============================================================================
# Working Item Detection
# ============================================================================
# Get the current kanban item being worked on from the board file

# ─────────────────────────────────────────────────────────────────────────────
# Load the canonical team-path config loader (XACA-0168).
# Provides aiteamforge_team_kanban_dir() for dynamic team→path resolution.
# Guard against double-sourcing is built into the loader itself.
# ─────────────────────────────────────────────────────────────────────────────
if [ -z "${_AITEAMFORGE_PATHS_LOADED:-}" ]; then
    for _sl_loader_candidate in \
        "${HOME}/dev-team/homebrew-tap/libexec/lib/aiteamforge-paths.sh" \
        "$(brew --prefix 2>/dev/null)/share/aiteamforge/libexec/lib/aiteamforge-paths.sh" \
        "${HOME}/.aiteamforge/lib/aiteamforge-paths.sh"; do
        if [ -f "$_sl_loader_candidate" ]; then
            # shellcheck source=/dev/null
            source "$_sl_loader_candidate"
            break
        fi
    done
    unset _sl_loader_candidate
fi

# Return the kanban directory for a given team.
# Delegates to aiteamforge_team_kanban_dir() (XACA-0168) when available;
# falls back to a built-in case statement for environments without the loader.
_get_team_kanban_dir() {
    local team="$1"

    # Prefer the canonical loader
    if command -v aiteamforge_team_kanban_dir &>/dev/null 2>&1; then
        local _result
        _result=$(aiteamforge_team_kanban_dir "$team" 2>/dev/null)
        if [ -n "$_result" ]; then
            echo "$_result"
            return 0
        fi
    fi

    # Fallback: built-in case statement (kept for environments without the loader)
    case "$team" in
        academy)                        echo "${HOME}/dev-team/kanban" ;;
        # TODO(installer): {{SHARED_DEV_ROOT}} and {{ORG_NAME}} resolved at install time
        ios)                            echo "{{SHARED_DEV_ROOT}}/{{ORG_NAME}}App-iOS/kanban" ;;
        android)                        echo "{{SHARED_DEV_ROOT}}/{{ORG_NAME}}App-Android/kanban" ;;
        firebase)                       echo "{{SHARED_DEV_ROOT}}/{{ORG_NAME}}App-Functions/kanban" ;;
        command|{{ORG_SLUG}})           echo "{{SHARED_DEV_ROOT}}/dev-team/kanban" ;;
        dns)                            echo "${HOME}/dns-framework/kanban" ;;
        spacedock)                            echo "${HOME}/.aiteamforge/spacedock/kanban" ;;
        freelance)                      echo "${HOME}/dev-team/kanban" ;;
        # NOTE: Specific freelance-<client>-<project> team IDs are registered at
        # install time and resolved via aiteamforge_team_kanban_dir() above.
        # The dynamic loader handles per-install team routing without hardcoding
        # client or project names here. If the loader is unavailable, freelance
        # teams fall through to the generic freelance arm above.
        # TODO(installer): add registered team ID arms here during install if needed.
        legal-coparenting)              echo "${HOME}/legal/coparenting/kanban" ;;
        finance-personal)               echo "${HOME}/finance/personal/kanban" ;;
        medical|medical-general)        echo "${HOME}/medical/general/kanban" ;;
        # XACA-1161: this default arm used to `echo "${HOME}/dev-team/kanban"`,
        # so EVERY unregistered team — and the empty string, and a typo — silently
        # resolved to Academy's board with rc=0. Callers then read and wrote another
        # team's kanban. A wrong-but-plausible path is worse than an error here,
        # because nothing downstream can tell it was wrong. Refuse loudly instead;
        # site 7 (_kb_get_kanban_dir) was hardened against this same class in
        # XACA-0383 and this copy never was.
        #
        # The arms ABOVE are deliberately retained: on a tap consumer the
        # aiteamforge-paths loader is not discoverable at any of the paths this
        # script probes, so they are the ONLY registry this function has. Do not
        # retire them to resolver calls until loader discovery is fixed (XACA-1133).
        *)                              return 1 ;;
    esac
}

get_working_item() {
    # Detect team/terminal/window from tmux session
    # Use $TMUX_PANE to explicitly target the correct pane when running from
    # background processes (hooks), where the implicit "current pane" may be wrong.
    local session_name window_name
    local pane_target="${TMUX_PANE:-}"
    if [[ -n "$pane_target" ]]; then
        session_name=$(tmux display-message -t "$pane_target" -p '#S' 2>/dev/null || echo "")
        window_name=$(tmux display-message -t "$pane_target" -p '#W' 2>/dev/null || echo "main")
    else
        session_name=$(tmux display-message -p '#S' 2>/dev/null || echo "")
        window_name=$(tmux display-message -p '#W' 2>/dev/null || echo "main")
    fi

    # If not in tmux, can't determine context
    [[ -z "$session_name" ]] && return

    # Extract team and terminal from session name
    # Terminal is the last segment, team is everything before
    local terminal team
    terminal="${session_name##*-}"
    team="${session_name%-*}"

    # Build window_id (terminal:window_name)
    local window_id="${terminal}:${window_name}"

    # Determine board file using per-team kanban directory mapping
    local kanban_dir
    kanban_dir=$(_get_team_kanban_dir "$team")
    local board_file="${kanban_dir}/${team}-board.json"

    # Reject truly unknown teams (empty team string means bad session name)
    [[ -z "$team" ]] && return

    # Check board file exists
    [[ ! -f "$board_file" ]] && return

    # Method 1: Query for workingOnId from matching activeWindow
    local working_id
    working_id=$(jq -r --arg wid "$window_id" \
        '.activeWindows[] | select(.id == $wid) | .workingOnId // empty' \
        "$board_file" 2>/dev/null)

    # Method 2: Fallback - check backlog items for worktreeWindowId
    # This handles cases where the activeWindow wasn't synced but the item is assigned
    if [ -z "$working_id" ]; then
        working_id=$(jq -r --arg wid "$window_id" \
            '.backlog[] | select(.worktreeWindowId == $wid and .activelyWorking == true) | .id // empty' \
            "$board_file" 2>/dev/null | head -1)
    fi

    # Method 3: Check subitems for worktreeWindowId
    if [ -z "$working_id" ]; then
        working_id=$(jq -r --arg wid "$window_id" \
            '.backlog[].subitems[]? | select(.worktreeWindowId == $wid and .status == "in_progress") | .id // empty' \
            "$board_file" 2>/dev/null | head -1)
    fi

    # Output working_id and workMode pipe-separated for caller to split
    if [ -n "$working_id" ]; then
        local work_mode
        work_mode=$(jq -r --arg wid "$window_id" \
            '.activeWindows[] | select(.id == $wid) | .workMode // empty' \
            "$board_file" 2>/dev/null)
        echo "${working_id}|${work_mode}"
    fi
}

# Get the working item and work mode (pipe-separated: "ITEM-ID|WORK_MODE")
_working_data=$(get_working_item)
working_item="${_working_data%%|*}"
work_mode="${_working_data#*|}"
# If no pipe delimiter in output, work_mode equals working_item — clear it
[[ "$work_mode" == "$working_item" ]] && work_mode=""

# Map work mode to emoji+label indicator
work_mode_indicator=""
case "$work_mode" in
    DEV)    work_mode_indicator="🔧 DEV" ;;
    TEST)   work_mode_indicator="🧪 TEST" ;;
    REVIEW) work_mode_indicator="👁  REVIEW" ;;
    DEBUG)  work_mode_indicator="🐛 DEBUG" ;;
esac

# XACA-1993: the queue age of a CI check that never started on the working item's PR, from kb-pr-monitor's stall record
# ($KBPM_STATE_DIR/ci-queue-stall/<owner>__<repo>-pr-<N>.json, removed once the check starts). Prints e.g.
# `⚠ CI queued 41m` / `⚠ CI queued 5h01m` (the coordinator messages' h/m form), or nothing. A record names the head it was written for; it is shown only while that head is the
# workspace's HEAD or its upstream, so a record left from an older push never shows a stale age. The wait is the one
# kb-pr-monitor measured (detectedAt - oldest queuedSince), never `now - queuedSince`: the record is only rewritten when
# kb-pr-monitor re-runs, so a check that started since must not read as an ever-growing stall. An undated record shows
# nothing (PR #1503 review).
# Cheap when there is no stall: one directory test; jq and git run only on records that mention the item.
_sl_ci_queue_age() {
    local item="$1" wsdir="$2" sdir f age heads
    sdir="${KBPM_STATE_DIR:-$HOME/.aiteamforge/run/kb-pr-monitor}/ci-queue-stall"
    [ -n "$item" ] && [ -d "$sdir" ] || return 0
    for f in $(grep -l -F -- "\"$item\"" "$sdir"/*pr-*.json 2>/dev/null); do
        [ -n "$heads" ] || heads=" $(git -C "${wsdir:-.}" rev-parse -q --verify HEAD 2>/dev/null) $(git -C "${wsdir:-.}" rev-parse -q --verify '@{u}' 2>/dev/null) "
        age=$(jq -r --arg i "$item" --arg heads "$heads" 'select(.item == $i)
              | (.head // "") as $h | select(($h | type) == "string" and ($h | length) > 0 and ($heads | contains(" " + $h + " ")))
              | (.detectedAt // "") as $d | select(($d | type) == "string" and ($d | length) > 0)
              | ($d | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) as $det
              | [.checks[]?.queuedSince | strings | sub("\\.[0-9]+Z$"; "Z")
              | fromdateiso8601] | if length > 0 then (([$det - min, 0] | max) / 60 | floor) else empty end' "$f" 2>/dev/null)
        case "$age" in ''|*[!0-9]*) continue ;; esac
        if [ "$age" -ge 60 ]; then
            printf '⚠ CI queued %dh%02dm' $((age / 60)) $((age % 60))
        else
            printf '⚠ CI queued %sm' "$age"
        fi
        return 0
    done
}
ci_queue_indicator=$(_sl_ci_queue_age "$working_item" "$dir")

# Parse context window data for percentage calculation
context_size=$(echo "$input" | jq -r '.context_window.context_window_size // 200000')
usage=$(echo "$input" | jq '.context_window.current_usage // null')

if [ "$usage" != "null" ]; then
    input_tokens=$(echo "$usage" | jq -r '.input_tokens // 0')
    cache_creation=$(echo "$usage" | jq -r '.cache_creation_input_tokens // 0')
    cache_read=$(echo "$usage" | jq -r '.cache_read_input_tokens // 0')
    current_tokens=$((input_tokens + cache_creation + cache_read))
    context_percent=$((current_tokens * 100 / context_size))
else
    context_percent=0
fi

# Determine context color indicator based on percentage
if [ "$context_percent" -lt 50 ]; then
    context_color="82"    # Green
    context_indicator="🟢"
elif [ "$context_percent" -lt 75 ]; then
    context_color="226"   # Yellow
    context_indicator="🟡"
else
    context_color="196"   # Red
    context_indicator="🔴"
fi

# Parse lines changed from cost data
lines_added=$(echo "$input" | jq -r '.cost.total_lines_added // 0')
lines_removed=$(echo "$input" | jq -r '.cost.total_lines_removed // 0')
lines_info="+${lines_added} -${lines_removed}"

# Get git branch and status if available
branch=$(git -C "$dir" --no-optional-locks branch --show-current 2>/dev/null || echo '')

# Get git status counts (modified and untracked files)
if [ -n "$branch" ]; then
    # Get modified files count (includes modified, added, deleted, renamed)
    modified_count=$(git -C "$dir" --no-optional-locks status --porcelain 2>/dev/null | grep -E "^[MADR ]M|^M |^A |^D |^R " | wc -l | tr -d ' ')

    # Get untracked files count
    untracked_count=$(git -C "$dir" --no-optional-locks status --porcelain 2>/dev/null | grep "^??" | wc -l | tr -d ' ')

    # Build git status string
    status_parts=""
    [ "$modified_count" -gt 0 ] && status_parts="${status_parts}±${modified_count}"
    [ "$untracked_count" -gt 0 ] && status_parts="${status_parts}+${untracked_count}"

    # Build git info with branch, file status, and session lines changed
    # Format: (branch ±files+untracked/+added -removed) with colored lines
    esc=$'\033'
    lines_colored="${esc}[38;5;82m+${lines_added} ${esc}[38;5;196m-${lines_removed}${esc}[38;5;226m"
    if [ -n "$status_parts" ]; then
        git_info="(${branch} ${status_parts}/${lines_colored})"
    else
        git_info="(${branch}/${lines_colored})"
    fi
else
    esc=$'\033'
    lines_colored="${esc}[38;5;82m+${lines_added} ${esc}[38;5;196m-${lines_removed}${esc}[38;5;226m"
    git_info="(${lines_colored})"
fi

# Function to get theme data for ALL teams
get_theme_data() {
    local theme_code="$1"

    case "$theme_code" in
        # iOS (TNG) themes
        CMD|BRIDGE)
            echo "88:88:⭐:MAIN BRIDGE"
            ;;
        ENG|ENGINEERING)
            echo "136:136:⚙️:MAIN ENGINEERING"
            ;;
        MED|SICKBAY)
            echo "37:37:⚕️:SICKBAY"
            ;;
        HOL|HOLODECK)
            echo "136:136:🎮:HOLODECK"
            ;;
        OBS|OBSERVATION)
            echo "37:37:📚:OBSERVATION LOUNGE"
            ;;
        SCI|STELLAR)
            echo "136:136:🔬:STELLAR CARTOGRAPHY"
            ;;
        # Academy (32nd Century) themes
        CHANCELLOR)
            echo "160:196:🎓:CHANCELLOR"
            ;;
        ENGINEERING)
            echo "178:184:🔧:ENGINEERING"
            ;;
        MEDICAL)
            echo "33:39:📚:MEDICAL"
            ;;
        TRAINING)
            echo "178:184:🎯:TRAINING"
            ;;
        # Command (DSC) themes
        COMMAND|ADMIRAL)
            echo "27:33:⭐:STARFLEET COMMAND"
            ;;
        OPERATIONS)
            echo "178:184:⚙️:OPERATIONS"
            ;;
        STRATEGIC)
            echo "160:196:🎯:STRATEGIC"
            ;;
        COMMUNICATIONS)
            echo "51:45:📡:COMMUNICATIONS"
            ;;
        INTELLIGENCE)
            echo "240:250:🔍:INTELLIGENCE"
            ;;
        # {{ORG_NAME}} (VOY) themes — org-specific theme set, installed by org plugin
        VOY-COMMAND)
            echo "160:196:⭐:VOY COMMAND"
            ;;
        VOY-ENGINEERING)
            echo "178:184:⚙️:VOY ENGINEERING"
            ;;
        VOY-SCIENCE)
            echo "27:33:🔬:ASTROMETRICS"
            ;;
        VOY-SICKBAY)
            echo "37:45:⚕️:VOY SICKBAY"
            ;;
        VOY-TACTICAL)
            echo "178:184:🎯:VOY TACTICAL"
            ;;
        VOY-COMMS)
            echo "51:45:📡:VOY COMMS"
            ;;
        VOY-HELM)
            echo "178:184:🚀:VOY HELM"
            ;;
        # DNS Framework (Lower Decks) themes
        LD-COMMAND)
            echo "178:184:⭐:LD COMMAND"
            ;;
        LD-BUGBAY)
            echo "37:45:⚕️:BUG BAY"
            ;;
        LD-TESTING)
            echo "178:184:🛡️:TESTING"
            ;;
        LD-BUILD)
            echo "178:184:⚙️:BUILD"
            ;;
        LD-REFACTOR)
            echo "27:33:🔬:REFACTOR"
            ;;
        LD-APIDESIGN)
            echo "27:33:📐:API DESIGN"
            ;;
        LD-DOCS)
            echo "178:184:📚:DOCS"
            ;;
        # Firebase (DS9) themes
        OPS)
            echo "27:33:🔥:OPS CENTER"
            ;;
        # Android (TOS) themes
        TOS-BRIDGE)
            echo "220:226:⭐:TOS BRIDGE"
            ;;
        # Freelance (ENT) themes - Enterprise NX-01
        ENT-CMD|ENT-COMMAND)
            echo "27:33:🚀:ENT COMMAND"
            ;;
        ENT-ENG|ENT-ENGINEERING)
            echo "178:184:⚙️:ENT ENGINEERING"
            ;;
        ENT-SCI|ENT-SCIENCE)
            echo "30:37:🔬:ENT SCIENCE"
            ;;
        ENT-MED|ENT-SICKBAY)
            echo "30:37:⚕️:ENT SICKBAY"
            ;;
        ENT-TAC|ENT-TACTICAL)
            echo "178:184:🎯:ENT TACTICAL"
            ;;
        ENT-COM|ENT-COMMS)
            echo "30:37:📡:ENT COMMS"
            ;;
        ENT-HLM|ENT-HELM)
            echo "178:184:🚀:ENT HELM"
            ;;
        *)
            echo "240:250:💻:SYSTEM"
            ;;
    esac
}

# Function to detect current theme
detect_theme() {
    # Method 1: Check for ALL team environment variables (highest priority)
    if [ -n "$CLAUDE_ACADEMY_THEME" ]; then
        theme_data=$(get_theme_data "$CLAUDE_ACADEMY_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    if [ -n "$CLAUDE_COMMAND_THEME" ]; then
        theme_data=$(get_theme_data "$CLAUDE_COMMAND_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    # xaca-0139:allowed — env var naming follows CLAUDE_<TEAM_SLUG>_THEME convention; mainevent is a stable team slug
    if [ -n "$CLAUDE_MAINEVENT_THEME" ]; then
        # xaca-0139:allowed — stable team-slug constant (see CLAUDE_MAINEVENT_THEME above)
        theme_data=$(get_theme_data "VOY-$CLAUDE_MAINEVENT_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    if [ -n "$CLAUDE_DNS_THEME" ]; then
        theme_data=$(get_theme_data "LD-$CLAUDE_DNS_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    if [ -n "$CLAUDE_DS9_THEME" ]; then
        theme_data=$(get_theme_data "$CLAUDE_DS9_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    if [ -n "$CLAUDE_TOS_THEME" ]; then
        theme_data=$(get_theme_data "TOS-$CLAUDE_TOS_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    if [ -n "$CLAUDE_ENT_THEME" ]; then
        theme_data=$(get_theme_data "ENT-$CLAUDE_ENT_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    if [ -n "$CLAUDE_TNG_THEME" ]; then
        theme_data=$(get_theme_data "$CLAUDE_TNG_THEME")
        if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
            echo "$theme_data"
            return
        fi
    fi

    # Method 2: Check for session-specific theme files (if TERM_SESSION_ID exists)
    if [ -n "$TERM_SESSION_ID" ]; then
        for theme_file in "$HOME"/.claude_*_theme_${TERM_SESSION_ID}; do
            if [ -f "$theme_file" ]; then
                saved_theme=$(cat "$theme_file" 2>/dev/null | tr -d '\n\r' | tr '[:lower:]' '[:upper:]')
                theme_data=$(get_theme_data "$saved_theme")
                if [ "$theme_data" != "240:250:💻:SYSTEM" ]; then
                    echo "$theme_data"
                    return
                fi
            fi
        done
    fi

    # Method 3: Check git branch for hints
    if [ -n "$branch" ]; then
        case "$branch" in
            *"hotfix"*|*"bugfix"*)
                echo "37:37:⚕️:SICKBAY"
                return
                ;;
            *"feature"*)
                echo "136:136:⚙️:MAIN ENGINEERING"
                return
                ;;
        esac
    fi

    # Default fallback
    echo "240:250:💻:SYSTEM"
}

# Detect and parse theme
theme_data=$(detect_theme)
border_color=$(echo "$theme_data" | cut -d':' -f1)
accent_color=$(echo "$theme_data" | cut -d':' -f2)
emoji=$(echo "$theme_data" | cut -d':' -f3)
title=$(echo "$theme_data" | cut -d':' -f4)

# Build status line for Claude Code (points up to content above)
# Format: └─[emoji TITLE]─[📌ITEM]─[user@hostname]─[path](branch ±files/+added -removed)─[model:percent%indicator]
# Uses └─ (points up) instead of ┌─ (points down) since status line is at bottom
# Context indicator: 🟢 <50%, 🟡 50-75%, 🔴 >75%
# Working item: Only shown when workingOnId is set in kanban board

# Build working item segment (only if set)
working_item_segment=""
if [ -n "$working_item" ]; then
    if [ -n "$work_mode_indicator" ]; then
        working_item_segment="─[📌 ${working_item} ${work_mode_indicator}]"
    else
        working_item_segment="─[📌 ${working_item}]"
    fi
    # XACA-1993: a stalled CI queue on this item's PR shows inside the same segment
    [ -n "$ci_queue_indicator" ] && working_item_segment="${working_item_segment%]} "$'\033'"[38;5;214m${ci_queue_indicator}"$'\033'"[38;5;51m]"
fi

# Use $'...' syntax for proper escape sequence handling
esc=$'\033'

# XACA-1687: `System · ` prefix inside the host segment; empty => today's output
fleet_host_prefix=""
if [ -n "$fleet_system" ]; then
    fleet_host_prefix="${esc}[38;5;51m${fleet_system}${esc}[38;5;${border_color}m · "
fi

printf "%s" "${esc}[38;5;${border_color}m└─["\
"${esc}[1;38;5;255m${emoji} ${title}"\
"${esc}[0;38;5;${border_color}m]"\
"${esc}[38;5;51m${working_item_segment}"\
"${esc}[38;5;${border_color}m─["\
"${esc}[38;5;226m${user}"\
"${esc}[38;5;${border_color}m@${fleet_host_prefix}"\
"${esc}[38;5;51m${hostname}"\
"${esc}[38;5;${border_color}m]─["\
"${esc}[38;5;255m${short_dir}"\
"${esc}[38;5;${border_color}m]"\
"${esc}[38;5;226m${git_info}"\
"${esc}[38;5;${border_color}m─["\
"${esc}[38;5;255m${model}"\
"${esc}[38;5;${border_color}m:"\
"${esc}[38;5;${context_color}m${context_percent}%${context_indicator}"\
"${esc}[38;5;${border_color}m]"\
"${esc}[0m"
