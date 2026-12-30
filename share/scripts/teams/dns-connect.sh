#!/usr/bin/env zsh
# DNS Framework Connect Script (single-instance, DYNAMIC PORT — XACA-0605)
# Hand-authored (NOT rendered): DNS is a fleet-runtime team with no tap conf,
# maintained as a one-off in the repo root alongside dns-startup.sh.
#
# Opens an iTerm2 window pointed at a REMOTE machine's running DNS team via SSH.
# Pure viewer — no remote mutations, no startup, no cleanup, no port forwards.
#
# XACA-1591: this script owns ALL of the team's iTerm2 windows (startup is
# headless). With no host, --local, or a host naming THIS machine it runs in
# LOCAL mode: same full window (LCARS tab, every agent tab and panel), but it
# attaches the local tmux socket directly with no ssh. See "LOCAL vs REMOTE".
#
# Unlike the projects-enabled parametric teams (finance/freelance/legal/medical/
# mainevent), DNS runs ONE LCARS server + ONE tmux session-set. Its umbrella
# sub-repos (DNSProtocols, DNSCore, …) are kanban-level routing (the `subRepo`
# field), NOT separate LCARS instances — so connect takes a HOST ONLY, no
# project argument (XACA-0605 design decision). The remote port is discovered
# at runtime (it may have been self-healed by the port-drift guard, XACA-0626),
# never hardcoded.

# ============================================================================
# Configuration
# ============================================================================
# shellcheck disable=SC1083,SC2039
TEAM_ID="dns"
# shellcheck disable=SC1083,SC2039
TEAM_NAME="DNS Framework"
# shellcheck disable=SC1083,SC2039
TEAM_THEME="Star Trek: Lower Decks"
# shellcheck disable=SC1083,SC2039
AITEAMFORGE_DIR="$HOME/dev-team"
# shellcheck disable=SC1083,SC2039
TMUX_SOCKET="dns"
# Agent sessions (non-LCARS). Mirror dns-startup.sh's session set:
# dns-lcars + dns-<agent> for each of these.
# shellcheck disable=SC1083,SC2039
AGENTS=(command bugbay testing build refactor apidesign docs)

# ============================================================================
# Usage / host argument
# ============================================================================
# zsh: inside a function $0 is the FUNCTION name, so capture it at top level.
SCRIPT_NAME="$(basename "$0")"
SCRIPT_INVOKED="$0"   # XACA-1591: the reopen hint prints the script as invoked
usage() {
    echo ""
    echo "  Usage: ${SCRIPT_NAME} [<host> | --local]"
    echo ""
    echo "  <host>   Tailscale MagicDNS name or SSH-reachable hostname"
    echo "           Example: ${SCRIPT_NAME} darren-m1pro"
    echo "  --local  Attach the team running on THIS machine (no ssh). Same as"
    echo "           giving no host, localhost, or this machine's own name."
    echo ""
    echo "  Opens an iTerm2 window connected to ${TEAM_NAME} running on <host>"
    echo "  (or locally), with the LCARS tab, every agent tab and agent panel."
    echo "  The team must already be running there. To start it: ${TEAM_ID}-startup.sh"
    echo "  (on a remote machine: ssh <host> && ${TEAM_ID}-startup.sh)"
    echo ""
    echo "  DNS is single-instance — there is NO project argument. Its sub-repos"
    echo "  (DNSProtocols, DNSCore, …) are kanban routing, not separate cockpits."
    echo ""
}

# XACA-1591: a leading --local selects local mode explicitly (no host at all
# does too). It is consumed HERE, before the XACA-1871 option guard below, so
# that guard keeps its exact shape and still rejects every other "-" option.
_CONNECT_FORCE_LOCAL=false
if [[ "${1:-}" == "--local" ]]; then
    _CONNECT_FORCE_LOCAL=true
    shift
fi

# XACA-1871: -h/--help prints usage (exit 0). Any other leading "-" is an
# unknown option, never a host name: before this, `--help` went to ssh as a host.
case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    -*)
        echo "  Unknown option: $1" >&2
        usage >&2
        exit 2
        ;;
esac

HOST_ARG="${1:-}"
[[ "$_CONNECT_FORCE_LOCAL" == "true" ]] && HOST_ARG=""

# ============================================================================
# XACA-1591: LOCAL vs REMOTE mode, decided ONCE here
# ============================================================================
# No host (or --local), or a host that names THIS machine, selects LOCAL mode:
# every probe runs here and every tab and agent panel attaches the local tmux
# socket directly. Local mode never runs ssh, so Remote Login does not have to
# be on (it never falls back to `ssh localhost`). Any other host selects REMOTE
# mode, which builds exactly the commands this script built before XACA-1591.
# The helpers below are the ONLY place the two modes differ; every probe, tab
# and panel command is built through them, so the modes cannot drift apart.
#
# "This machine" uses the slug normalisation kb-msg-provision and
# vault-keygen.js use: lowercased, trailing "." and ".local" (mDNS) stripped.
# The argument is compared with `hostname`, `hostname -s` and
# `scutil --get LocalHostName`. A bare short name (no dot) or a Tailscale
# MagicDNS name (*.ts.net, e.g. darren-m3pro.tailnet.ts.net) is also matched
# against the FIRST label of each; any other dotted name must match a local
# name exactly, so test-box.corp.example is NOT this test-box.
# localhost, 127.0.0.1 and ::1 are always local.
_connect_norm_host() {
    local h="${1:l}"
    h="${h%.}"
    h="${h%.local}"
    print -r -- "$h"
}
_connect_local_names() {
    local c
    for c in "$(hostname 2>/dev/null)" "$(hostname -s 2>/dev/null)" \
             "$(scutil --get LocalHostName 2>/dev/null)"; do
        c="$(_connect_norm_host "$c")"
        [[ -n "$c" ]] && print -r -- "$c"
    done
    return 0
}
_connect_host_is_local() {
    local want n
    want="$(_connect_norm_host "$1")"
    [[ -z "$want" ]] && return 0
    case "$want" in
        localhost|127.0.0.1|::1) return 0 ;;
    esac
    for n in "${(@f)$(_connect_local_names)}"; do
        [[ -z "$n" ]] && continue
        [[ "$want" == "$n" ]] && return 0
        # Only a bare short name (no dot) or this machine's Tailscale MagicDNS
        # name (*.ts.net; names are unique within a tailnet) may match on the
        # first label. Any other dotted name must match exactly, so another
        # domain's same-named host (darren-m3pro.corp.example) stays remote
        # (XACA-1591 review advisory).
        [[ ( "$want" != *.* || "$want" == *.ts.net ) && "${want%%.*}" == "${n%%.*}" ]] && return 0
    done
    return 1
}
# The local short hostname (first label, normalised). It names the window in
# local mode, so the title is the same however this machine was named on the
# command line (no host, localhost, Darren-M3Pro.local, a MagicDNS FQDN ...).
_connect_local_short_host() {
    local n
    n="$(_connect_local_names | head -1)"
    n="${n%%.*}"
    print -r -- "${n:-localhost}"
}

if _connect_host_is_local "$HOST_ARG"; then
    CONNECT_LOCAL=true
    HOST="$(_connect_local_short_host)"
    LCARS_HOST="localhost"
else
    CONNECT_LOCAL=false
    HOST="$HOST_ARG"
    LCARS_HOST="$HOST"
fi
# User-facing wording that names SSH only when connect actually uses it
# (XACA-1591 UX advisory). Remote output is unchanged.
if [[ "$CONNECT_LOCAL" == "true" ]]; then
    MSG_RUN_ON="On this machine, run"
    MSG_SIDE="local"
    MSG_CHECKS="Local checks"
else
    MSG_RUN_ON="SSH to ${HOST} and run"
    MSG_SIDE="remote"
    MSG_CHECKS="Remote checks"
fi

# _on_host <connect-timeout> <command> — run <command> on the team's host.
# Remote: the pre-XACA-1591 `ssh -o ConnectTimeout=N -o BatchMode=yes HOST
# "/bin/zsh -lc '<command>'"`, byte for byte. Local: the same command, here.
_on_host() {
    local _ct="$1" _cmd="$2"
    if [[ "${CONNECT_LOCAL:-false}" == "true" ]]; then
        /bin/zsh -c "$_cmd"
    else
        # shellcheck disable=SC2029
        ssh -o ConnectTimeout="$_ct" -o BatchMode=yes "$HOST" "/bin/zsh -lc '${_cmd}'"
    fi
}
# _reopen_cmd — the exact command that reopens this team locally, as the user
# can type it (XACA-1591-017 test gate): the bare script name when that name
# resolves to this script on PATH, else this script's absolute path, shell-
# quoted so a path with spaces still runs as typed.
_reopen_cmd() {
    local _self="${SCRIPT_INVOKED:a}" _cmd _onpath
    _onpath="$(command -v -- "$SCRIPT_NAME" 2>/dev/null)"
    if [[ -n "$_onpath" && "${_onpath:a}" == "$_self" ]]; then
        _cmd="$SCRIPT_NAME"
    else
        _cmd="${(q-)_self}"
    fi
    _cmd+=" --local"
    print -r -- "$_cmd"
}
# _as_str <text> — <text> escaped for an AppleScript "..." literal (the
# Terminal.app fallback types _attach_cmd through `do script "..."`). A no-op
# unless the reopen hint carries a quoted path.
_as_str() {
    local _s="$1"
    _s="${_s//\\/\\\\}"
    _s="${_s//\"/\\\"}"
    print -r -- "$_s"
}
# _attach_cmd <session> — what a tab types to attach tmux session <session>.
# Remote: the reconnecting ssh wrapper (XACA-0774). Local: a direct attach.
#
# Why local mode has NO reconnect loop (XACA-1591-017): remote-tmux-attach.sh
# only loops to survive an SSH transport drop; once its has-session probe finds
# the session gone (team stopped or restarted) it exits and the tab falls back
# to a shell. A local attach has no transport to drop, so the only way it
# returns is that same "session gone" case (or a deliberate detach). A loop
# would never fire usefully and could spin on a deliberately stopped team. So
# the tab attaches once and, when the attach returns, prints one line naming
# the command that reopens the team.
_attach_cmd() {
    if [[ "${CONNECT_LOCAL:-false}" == "true" ]]; then
        local _hint="tmux session $1 has ended or was detached. To reopen this team, run: $(_reopen_cmd)"
        print -r -- "tmux -L ${TMUX_SOCKET} attach -t $1; echo ${(qq)_hint}"
    else
        print -r -- "${AITEAMFORGE_DIR}/scripts/remote-tmux-attach.sh ${HOST} ${TMUX_SOCKET} $1"
    fi
}
# _on_host_tty <command> — what an agent panel types to run <command> on the
# team's host interactively. Remote: the `ssh -t HOST` prefix. Local: no prefix.
_on_host_tty() {
    if [[ "${CONNECT_LOCAL:-false}" == "true" ]]; then
        print -r -- "/bin/zsh -lc '$1'"
    else
        print -r -- "ssh -t ${HOST} \"/bin/zsh -lc '$1'\""
    fi
}

# Window name: "<TEAM_NAME> @ <host>". In local mode <host> is this machine's
# normalised short hostname (see _connect_local_short_host), never "localhost".
ITERM_WINDOW_NAME="${TEAM_NAME} @ ${HOST}"
ITERM_CONNECT_LOG="/tmp/${TEAM_ID}-connect-iterm2-$(date +%Y%m%d-%H%M%S).log"

# ============================================================================
# Local pre-flight checks
# ============================================================================
PREFLIGHT_ERRORS=0

preflight_check() {
    local name="$1" cmd="$2" fix="$3"
    if ! command -v "$cmd" &>/dev/null; then
        echo "  ✗ $name not found"
        echo "    Fix: $fix"
        PREFLIGHT_ERRORS=$((PREFLIGHT_ERRORS + 1))
    fi
}

preflight_check "python3" "python3" "brew install python@3"

if [[ ! -d "/Applications/iTerm.app" ]]; then
    echo "  ✗ iTerm2 not found"
    echo "    Fix: brew install --cask iterm2"
    PREFLIGHT_ERRORS=$((PREFLIGHT_ERRORS + 1))
fi

if [[ -d "/Applications/iTerm.app" ]]; then
    _api=$(defaults read com.googlecode.iterm2 EnableAPIServer 2>/dev/null || true)
    if [[ "$_api" != "1" ]]; then
        echo "  Enabling iTerm2 Python API..."
        defaults write com.googlecode.iterm2 EnableAPIServer -bool true
        echo "  ⚠ iTerm2 must be restarted for Python API to activate."
        echo "    Please quit and restart iTerm2, then run this script again."
        exit 1
    fi
fi

if [[ ! -f "$AITEAMFORGE_DIR/iterm2_window_manager.py" && ! -f "$AITEAMFORGE_DIR/scripts/iterm2_window_manager.py" ]]; then
    echo "  ✗ Window manager not found"
    echo "    Fix: aiteamforge setup"
    PREFLIGHT_ERRORS=$((PREFLIGHT_ERRORS + 1))
fi

if [[ $PREFLIGHT_ERRORS -gt 0 ]]; then
    echo ""
    echo "  $PREFLIGHT_ERRORS pre-flight check(s) failed. Aborting."
    exit 1
fi

# Resolve window manager path
WM="$AITEAMFORGE_DIR/iterm2_window_manager.py"
[[ ! -f "$WM" ]] && WM="$AITEAMFORGE_DIR/scripts/iterm2_window_manager.py"

# Use venv Python for iterm2 module (system Python may not have it)
VENV_PYTHON="$HOME/.aiteamforge/venv/bin/python3"
[[ ! -x "$VENV_PYTHON" ]] && VENV_PYTHON="$AITEAMFORGE_DIR/.venv/bin/python3"
[[ ! -x "$VENV_PYTHON" ]] && VENV_PYTHON="python3"

# ============================================================================
# Dynamic LCARS port resolution (XACA-0605)
# DNS resolves its port at runtime, not from a hardcoded constant:
#   1. serving_port — the REMOTE host's actual running port (its .port file).
#   2. canonical_port — this cockpit's registry (resolve_lcars_port "dns").
#   3. cksum band fallback — mirrors dns-startup.sh's 8180 + hash%20.
# If serving and canonical both resolve and differ, warn (non-fatal, XACA-0608).
# ============================================================================
SERVING_PORT="$(_on_host 5 "cat ~/aiteamforge/lcars-ports/${TEAM_ID}-lcars.port 2>/dev/null || cat ~/dev-team/lcars-ports/${TEAM_ID}-lcars.port 2>/dev/null" \
    2>/dev/null | head -1 | tr -dc '0-9')"

CANONICAL_PORT=""
# shellcheck source=/dev/null
if [[ -f "$AITEAMFORGE_DIR/scripts/lcars-launch-helpers.sh" ]]; then
    source "$AITEAMFORGE_DIR/scripts/lcars-launch-helpers.sh" 2>/dev/null || true
    if typeset -f resolve_lcars_port >/dev/null 2>&1; then
        CANONICAL_PORT="$(resolve_lcars_port "$TEAM_ID" 2>/dev/null | tr -dc '0-9')"
    fi
fi
# Fallback stub (XACA-0674-008): if the helper was missing, define a no-op gate
# so the iTerm checks below degrade silently to "not an iTerm GUI" instead of
# emitting 'command not found: has_iterm_gui' to stderr.
if ! command -v has_iterm_gui >/dev/null 2>&1; then
    has_iterm_gui() { false; }
fi

if [[ -n "$SERVING_PORT" && -n "$CANONICAL_PORT" && "$SERVING_PORT" != "$CANONICAL_PORT" ]]; then
    echo "  ⚠ port drift: ${HOST} serving ${SERVING_PORT} but canonical is ${CANONICAL_PORT} (see XACA-0608)"
fi

LCARS_PORT="$SERVING_PORT"
[[ -z "$LCARS_PORT" ]] && LCARS_PORT="$CANONICAL_PORT"
# cksum band fallback — shared resolve_lcars_port_fallback (XACA-0672) is the single
# source of the band, so this value always matches dns-startup.sh / dns-disconnect.sh.
# Sourced in the CANONICAL_PORT block above, so the function is in scope when present.
if [[ -z "$LCARS_PORT" ]] && typeset -f resolve_lcars_port_fallback >/dev/null 2>&1; then
    # XACA-0853: the literal "dns-framework" and range 20 below are LOAD-BEARING and
    # must NOT be "harmonized" with dns.conf's TEAM_LCARS_PORT_BASE=8180 / RANGE=10.
    # resolve_lcars_port_fallback computes base + cksum(input) % range, so the input
    # STRING and the range determine the port, not just the base. Measured:
    #     "dns-framework" 8180 20  -> 8180   <-- canonical, matches aiteamforge_paths.py
    #     "dns"           8180 10  -> 8187   <-- what "consistency" would produce
    # The mismatch with TEAM_ID and with the conf's range looks like a bug and is not.
    # PRECISELY: the INPUT STRING is what is load-bearing. cksum("dns-framework")
    # = 2744192700, which is divisible by 20, 10 and 5 alike, so the range is
    # currently INERT — swapping 20 for 10 still yields 8180. Do not read that as
    # permission to "tidy" the range: it is inert only for this particular cksum,
    # and changing the string is what actually moves the port (to 8187).
    LCARS_PORT="$(resolve_lcars_port_fallback "dns-framework" 8180 20)"
fi

# ============================================================================
# Resolve remote AITeamForge dir (XACA-1006-004)
# AITEAMFORGE_DIR above is the LOCAL install dir (this machine, running the
# connect script) — it is NOT valid on ${HOST}. The agent-panel command below
# runs on the REMOTE host via ssh, so it needs its own, separately-resolved
# remote path. Shared helper does a FILE probe (scripts/agent-panel-display.sh),
# not a directory-existence probe, across the tap-install / ~/aiteamforge /
# ~/dev-team candidates, and fails loudly rather than guessing. Hard
# dependency — do NOT soft-source with `|| true` (see the helper's header).
# ============================================================================
# shellcheck source=/dev/null
if ! source "${AITEAMFORGE_DIR}/scripts/lcars-remote-atf-resolve.sh"; then
    echo "  ✗ FATAL: required helper scripts/lcars-remote-atf-resolve.sh" >&2
    echo "    not found under \$AITEAMFORGE_DIR. Run 'aiteamforge upgrade'." >&2
    exit 1
fi
# XACA-1591: in local mode the panel runs HERE, so the "remote" install dir
# is this machine's own AITEAMFORGE_DIR and no ssh probe is needed.
if [[ "$CONNECT_LOCAL" == "true" ]]; then
    REMOTE_ATF_DIR="$AITEAMFORGE_DIR"
elif ! REMOTE_ATF_DIR="$(lcars_resolve_remote_atf_dir "$HOST")"; then
    exit 1
fi

# ============================================================================
# Fail-fast remote preflight
# No retries. No auto-start. No remote mutations.
# ============================================================================
[[ -t 1 ]] && clear

echo ""
echo "  ${TEAM_NAME} @ ${HOST}"
echo "   ${TEAM_THEME}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
if [[ "$CONNECT_LOCAL" == "true" ]]; then
    echo "  Checking local host: ${HOST} (local mode: no ssh)"
else
    echo "  Checking remote host: ${HOST}"
fi

_lcars_ok=false
_tmux_ok=false

# Probe 1: LCARS reachability
echo "  Checking LCARS:  http://${LCARS_HOST}:${LCARS_PORT}/api/status ..."
if curl -sf --max-time 3 "http://${LCARS_HOST}:${LCARS_PORT}/api/status" > /dev/null 2>&1; then
    _lcars_ok=true
    echo "    ✓ LCARS responding"
else
    echo "    ✗ LCARS not responding"
fi

# Probe 2: tmux session existence (uses the first agent as the sentinel)
# shellcheck disable=SC2086
_first_agent="${AGENTS[1]}"
echo "  Checking tmux:   ${TEAM_ID}-${_first_agent} on socket ${TMUX_SOCKET} ..."
if _on_host 5 "tmux -L ${TMUX_SOCKET} has-session -t ${TEAM_ID}-${_first_agent}" 2>/dev/null; then
    _tmux_ok=true
    echo "    ✓ tmux session found"
else
    echo "    ✗ tmux session not found"
fi

# Fail fast if either probe failed
if [[ "$_lcars_ok" != "true" || "$_tmux_ok" != "true" ]]; then
    echo ""
    echo "  ✗ ${TEAM_NAME} is not running on ${HOST}"

    if [[ "$_lcars_ok" != "true" ]]; then
        echo "    LCARS:  http://${LCARS_HOST}:${LCARS_PORT} — not responding"
    fi
    if [[ "$_tmux_ok" != "true" ]]; then
        echo "    tmux:   socket '${TMUX_SOCKET}' on ${HOST} — no sessions"
    fi

    echo ""
    echo "    ${MSG_RUN_ON}: ${TEAM_ID}-startup.sh"
    echo ""
    exit 1
fi

echo ""
echo "  ${MSG_CHECKS} passed. Opening iTerm2 window..."
echo ""

# ============================================================================
# Capture the current iTerm2 window BEFORE user can switch
# ============================================================================
if has_iterm_gui; then
    echo "  Capturing current window..."
    "$VENV_PYTHON" "$WM" \
        --action init-team-window \
        --window-title "$ITERM_WINDOW_NAME" \
        2>>"$ITERM_CONNECT_LOG"
    # shellcheck disable=SC2181
    if [[ $? -ne 0 ]]; then
        echo "  Warning: Window capture failed (see $ITERM_CONNECT_LOG)"
    fi
fi

# ============================================================================
# Create iTerm2 tabs
# ============================================================================
echo "  Creating terminal tabs..."

if has_iterm_gui; then

    # ------------------------------------------------------------------
    # LCARS tab (XACA-1638): the tab gets its OWN Initial URL (the remote
    # dashboard) via --initial-url; the shared LCARS Web profile is never
    # rewritten, so concurrent connects/startups cannot swap boards.
    # ------------------------------------------------------------------
    # Presence of the setter = inline-browser (LCARS Web) support is installed.
    LCARS_BROWSER_SCRIPT="$AITEAMFORGE_DIR/scripts/set-lcars-profile-browser.py"
    LCARS_OPENED=false
    if [[ -f "$LCARS_BROWSER_SCRIPT" ]]; then
        echo "  Opening LCARS tab..."
        _lcars_tab_err=$( "$VENV_PYTHON" "$WM" \
            --action create-tab \
            --window-title "$ITERM_WINDOW_NAME" \
            --profile "LCARS Web" \
            --initial-url "http://${LCARS_HOST}:${LCARS_PORT}" \
            --tab-name "LCARS" \
            --command "export ITERM_TAB_TITLE='LCARS' && $(_attach_cmd "${TEAM_ID}-lcars")" \
            2>&1 )
        _lcars_tab_exit=$?
        if [[ $_lcars_tab_exit -eq 0 ]]; then
            LCARS_OPENED=true
            # XACA-1638: surface a per-tab URL mismatch/unverified warning.
            # (captured with 2>&1, and the WM prints each warning on both
            # streams, so de-duplicate.)
            grep -E '🚨|⚠️' <<<"$_lcars_tab_err" | awk '!seen[$0]++' >&2 || true
        else
            echo "  Warning: iTerm2 LCARS tab failed (exit $_lcars_tab_exit)" >&2
            if [[ -n "$_lcars_tab_err" ]]; then
                echo "  Reason: $_lcars_tab_err" >&2
            fi
            echo "  Possible causes: 'LCARS Web' profile not in iTerm2, or Python API unavailable." >&2
            echo "  See full log: $ITERM_CONNECT_LOG" >&2
            echo "$_lcars_tab_err" >> "$ITERM_CONNECT_LOG"
        fi
    else
        echo "  Note: LCARS browser script not found — skipping iTerm2 inline browser." >&2
        echo "  (Expected: $LCARS_BROWSER_SCRIPT)" >&2
    fi

    if [[ "$LCARS_OPENED" != "true" ]]; then
        echo "  Opening LCARS tab without inline browser profile..."
        "$VENV_PYTHON" "$WM" \
            --action create-tab \
            --window-title "$ITERM_WINDOW_NAME" \
            --tab-name "LCARS" \
            --command "export ITERM_TAB_TITLE='LCARS' && $(_attach_cmd "${TEAM_ID}-lcars")" \
            2>>"$ITERM_CONNECT_LOG" || true
    fi
    sleep 0.3

    # ------------------------------------------------------------------
    # Agent tabs — one per entry in AGENTS
    # ------------------------------------------------------------------
    for agent in "${AGENTS[@]}"; do
        echo "  Opening tab: $agent"
        "$VENV_PYTHON" "$WM" \
            --action create-tab \
            --window-title "$ITERM_WINDOW_NAME" \
            --tab-name "$agent" \
            --command "export ITERM_TAB_TITLE='${agent}' && $(_attach_cmd "${TEAM_ID}-${agent}")" \
            2>>"$ITERM_CONNECT_LOG"
        # shellcheck disable=SC2181
        if [[ $? -ne 0 ]]; then
            echo "    Warning: Tab creation failed for $agent (see $ITERM_CONNECT_LOG)" >&2
        fi
        sleep 0.3
    done

    # ------------------------------------------------------------------
    # Agent panels (SSH-delegated to remote host)
    # Wait for iTerm2 Python API to become ready before splitting panels.
    #
    # XACA-0774: intentionally NOT wrapped with remote-tmux-attach.sh — this
    # is a remote display-refresh loop (agent-panel-display.sh polling
    # kanban/tmp state), not a tmux session attach. The reconnect helper only
    # applies to `tmux ... attach` surfaces.
    # ------------------------------------------------------------------
    _api_ready=false
    for _wait in 1 2 3 4 5; do
        if "$VENV_PYTHON" "$WM" \
            --action select-tab \
            --window-title "$ITERM_WINDOW_NAME" \
            --tab-name "${AGENTS[1]}" \
            2>/dev/null; then
            _api_ready=true
            break
        fi
        echo "    ⏳ Waiting for iTerm2 API (attempt $_wait/5)..."
        sleep 2
    done
    if [[ "$_api_ready" != "true" ]]; then
        echo "    ⚠️  iTerm2 API not ready after 10s — agent panels may not open"
    fi

    echo ""
    echo "  Adding agent panels..."
    for agent in "${AGENTS[@]}"; do
        _panel_ok=false
        for _attempt in 1 2 3; do
            "$VENV_PYTHON" "$WM" \
                --action split-agent-panel \
                --window-title "$ITERM_WINDOW_NAME" \
                --tab-name "$agent" \
                --command "$(_on_host_tty "AITEAMFORGE_DIR=${REMOTE_ATF_DIR} ${REMOTE_ATF_DIR}/scripts/agent-panel-display.sh ${TEAM_ID}-${agent}")" \
                2>>"$ITERM_CONNECT_LOG"
            # shellcheck disable=SC2181
            if [[ $? -eq 0 ]]; then
                _panel_ok=true
                break
            fi
            echo "    ⚠️  Panel split attempt $_attempt failed for $agent, retrying..." >> "$ITERM_CONNECT_LOG"
            sleep 1
        done
        if [[ "$_panel_ok" != "true" ]]; then
            echo "    ⚠️  Failed to create agent panel: $agent (see $ITERM_CONNECT_LOG)" >&2
        fi
        sleep 0.3
    done

    # ------------------------------------------------------------------
    # Final focus: switch to LCARS tab
    # ------------------------------------------------------------------
    echo ""
    echo "  Switching to LCARS tab..."
    "$VENV_PYTHON" "$WM" \
        --action select-tab \
        --window-title "$ITERM_WINDOW_NAME" \
        --tab-name "LCARS" \
        2>>"$ITERM_CONNECT_LOG" || true

else
    # Terminal.app fallback: open SSH sessions in new tabs
    echo "  iTerm2 not running — using Terminal.app fallback"
    echo "  Note: LCARS inline browser not available in Terminal.app"
    osascript <<APPLESCRIPT
tell application "Terminal"
    activate
    tell application "System Events"
        tell process "Terminal"
            keystroke "t" using command down
        end tell
    end tell
    delay 0.5
    do script "printf '\\\\033]0;LCARS\\\\007' && $(_as_str "$(_attach_cmd "${TEAM_ID}-lcars")")" in front window
end tell
APPLESCRIPT
    sleep 0.5
    for agent in "${AGENTS[@]}"; do
        # shellcheck disable=SC2027,SC2086
        osascript <<APPLESCRIPT
tell application "Terminal"
    activate
    tell application "System Events"
        tell process "Terminal"
            keystroke "t" using command down
        end tell
    end tell
    delay 0.5
    do script "printf '\\\\033]0;${agent}\\\\007' && $(_as_str "$(_attach_cmd "${TEAM_ID}-${agent}")")" in front window
end tell
APPLESCRIPT
        sleep 0.5
    done
fi

# ============================================================================
# Summary
# ============================================================================
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  ${TEAM_NAME} connected @ ${HOST}"
echo ""
echo "  LCARS:  http://${LCARS_HOST}:${LCARS_PORT}"
echo "  tmux:   ${TMUX_SOCKET} on ${HOST}"
echo ""
echo "  Sessions:"
echo "    LCARS  tmux -L ${TMUX_SOCKET} attach -t ${TEAM_ID}-lcars"
for agent in "${AGENTS[@]}"; do
    echo "    ${agent}   tmux -L ${TMUX_SOCKET} attach -t ${TEAM_ID}-${agent}"
done
echo ""
echo "  This window is a viewer only — no ${MSG_SIDE} mutations."
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

if [[ -s "$ITERM_CONNECT_LOG" ]]; then
    echo "  iTerm2 errors logged to: $ITERM_CONNECT_LOG"
fi

echo "${TEAM_NAME} @ ${HOST} connected!"
