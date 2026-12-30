#!/usr/bin/env bash

# iTerm2 Badge Helper for Claude Code
#
# Functions provided:
#   iterm2_set_user_var     — low-level: fire OSC 1337 SetUserVar (tmux-aware)
#   set_claude_badge        — set the claude_badge user-var to the agent name
#   clear_claude_badge      — clear the claude_badge user-var
#   set_claude_active       — add a live Claude PID to this tab's PID set; prepend
#                             "C " to the tab title when the set goes empty→non-empty
#   clear_claude_active     — remove a PID (and every dead PID) from the set; strip
#                             "C " from the tab title when the set becomes empty
#   _iterm_tab_id           — resolve the current iTerm2 tab identity (ITERM_SESSION_ID or TTY)
#   _iterm_refcount_file    — resolve the path to this tab's state (PID-set) file
#   _claude_owner_pid       — resolve the PID of the nearest `claude` ancestor
#   _iterm_pidset_live      — read a state file, printing only live, de-duplicated PIDs
#   _fire_claude_tab_prefix — internal: call scripts/iterm2_tab_title_prefix.py
#
# Design note (XACA-0214 round 2):
# The original design used OSC 1337 SetUserVar=claude_active combined with a
# Dynamic Profile `Custom Tab Title: \(user.claude_active)\(session.name)` format
# string. iTerm2 only renders the format when no tab title override is set, and
# academy-startup.sh sets every tab's title via `\033]0;<label>\007`, creating an
# override that bypasses the format. Switched to writing `tab.titleOverride`
# directly via iTerm2's Python API, which co-exists with academy's existing
# per-tab label scheme.
#
# Design note (XACA-1843): the per-tab state used to be an integer refcount.
# It leaked upward without bound (observed 8 and 92) because the SessionStart
# hook fires on startup/resume/clear/compact (several increments per process)
# while a process exits only once, and because headless `claude -p` runs inside
# an interactive pane incremented that tab but their exit was classified as a
# turn-end by kanban-stop.py and never decremented. The state is now a SET of
# Claude PIDs (one `pid:<N>` line each): set adds idempotently, clear removes,
# and EVERY read prunes PIDs that fail `kill -0`. The tab is active only while
# a live PID remains, so re-fires are harmless and crash/headless leaks heal on
# the next read. A legacy integer file has no `pid:` lines and reads as empty.
# Known limit: a recycled PID keeps the tab marked until that process exits.

# ---------------------------------------------------------------------------
# State directory (created lazily). Name kept for compatibility with
# scripts/onscreen-heal.sh and the sessions/ mapping subdirectory.
# ---------------------------------------------------------------------------
ITERM_REFCOUNT_DIR="${HOME}/.claude/.iterm_tab_refcount"

# ---------------------------------------------------------------------------
# XACA-1843 bug 1: resolve this file's directory ONCE, at source time.
# _fire_claude_tab_prefix used `dirname "${BASH_SOURCE[0]:-$0}"` at CALL time.
# Under zsh BASH_SOURCE is unset and, inside a function, $0 is the FUNCTION
# NAME, so dirname was "." and the prefix helper was looked up in the CWD:
# _cc_launch's synchronous clear silently failed unless the user happened to
# be in ~/aiteamforge. zsh's `%x` prompt escape names the file being sourced;
# it is read through eval so bash never has to parse zsh-only syntax.
# ---------------------------------------------------------------------------
_iterm_badge_helper_src=""
if [ -n "${BASH_VERSION:-}" ]; then
    _iterm_badge_helper_src="${BASH_SOURCE[0]:-}"
elif [ -n "${ZSH_VERSION:-}" ]; then
    eval '_iterm_badge_helper_src="${(%):-%x}"'
fi
[ -n "$_iterm_badge_helper_src" ] || _iterm_badge_helper_src="$0"
_ITERM_BADGE_HELPER_DIR="$(cd "$(dirname "$_iterm_badge_helper_src")" 2>/dev/null && pwd)" \
    || _ITERM_BADGE_HELPER_DIR=""
export _ITERM_BADGE_HELPER_DIR
unset _iterm_badge_helper_src

# ---------------------------------------------------------------------------
# Resolve the iTerm2 tab-title helper and the Python interpreter that can run
# it. Prefer the dev-team venv (has the `iterm2` PyPI package); fall back to
# system python3 if the venv is missing. Both paths are silent no-ops if
# unresolvable — this helper is best-effort UI decoration.
# ---------------------------------------------------------------------------
_fire_claude_tab_prefix() {
    local action="$1"   # --activate or --deactivate
    # Resolved at source time (see _ITERM_BADGE_HELPER_DIR above), so the call
    # works from any CWD and under both bash and zsh.
    local helper_dir="${_ITERM_BADGE_HELPER_DIR:-}"
    [ -n "$helper_dir" ] || return 0
    local helper="$helper_dir/scripts/iterm2_tab_title_prefix.py"
    [ -f "$helper" ] || return 0

    local python_bin=""
    if [ -x "$helper_dir/.venv/bin/python3" ]; then
        python_bin="$helper_dir/.venv/bin/python3"
    elif command -v python3 >/dev/null 2>&1; then
        python_bin="$(command -v python3)"
    else
        return 0
    fi

    "$python_bin" "$helper" "$action" >/dev/null 2>&1 || true
}


# ---------------------------------------------------------------------------
# Low-level: fire OSC 1337 SetUserVar (works with tmux DCS passthrough)
# ---------------------------------------------------------------------------
iterm2_set_user_var() {
    local name="$1"
    local value="$2"
    # base64 produces a trailing newline on macOS; strip it so the encoded value
    # is clean when embedded in the escape sequence.
    local encoded
    encoded=$(printf '%s' "$value" | base64 | tr -d '\n')

    if [ -n "${TMUX:-}" ]; then
        # In tmux: wrap with DCS passthrough so tmux forwards the inner OSC 1337
        # to the enclosing terminal (iTerm2). The doubled \033 before ]1337 is
        # required by the tmux DCS passthrough specification.
        printf "\033Ptmux;\033\033]1337;SetUserVar=%s=%s\007\033\\" "$name" "$encoded"
    else
        # Direct iTerm2 (no tmux): standard OSC 1337
        printf "\033]1337;SetUserVar=%s=%s\007" "$name" "$encoded"
    fi
}

# ---------------------------------------------------------------------------
# Badge helpers (existing — unchanged)
# ---------------------------------------------------------------------------

# Set Claude Code badge to the given agent name.
set_claude_badge() {
    local agent="${1:-general-purpose}"
    iterm2_set_user_var claude_badge "🤖 $agent"
}

# Clear the claude_badge user-var.
clear_claude_badge() {
    iterm2_set_user_var claude_badge ""
}

# ---------------------------------------------------------------------------
# Tab-identity helpers
# ---------------------------------------------------------------------------

# _iterm_tab_id — echo a stable identifier for the current iTerm2 tab.
#
# Preference order:
#   1. tmux client_tty (when TMUX and TMUX_PANE are set) — each iTerm2 pane
#      hosting a `tmux attach` has its own client_tty, stable for the life
#      of that attach. Required inside the academy fleet because
#      ITERM_SESSION_ID is STALE in tmux panes: the tmux server was spawned
#      from the Startup tab, so every pane it hosts inherits Startup's ID,
#      causing all Claude Code hooks in all tabs to target the wrong tab.
#   2. $ITERM_SESSION_ID (UUID set by iTerm2; correct when not in tmux)
#   3. $TTY (fallback for non-iTerm2 environments)
#   4. $(tty) (last resort)
#   5. "unknown" (no tty context at all)
#
# Returns 0 always; callers must check for "unknown" and no-op if desired.
_iterm_tab_id() {
    if [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ]; then
        local client_tty
        client_tty=$(tmux display-message -p -t "$TMUX_PANE" '#{client_tty}' 2>/dev/null || true)
        if [ -n "$client_tty" ]; then
            printf '%s' "$client_tty"
            return 0
        fi
    fi

    if [ -n "${ITERM_SESSION_ID:-}" ]; then
        printf '%s' "$ITERM_SESSION_ID"
        return 0
    fi

    local tty_val="${TTY:-}"
    if [ -z "$tty_val" ]; then
        tty_val=$(tty 2>/dev/null || true)
    fi

    if [ -n "$tty_val" ] && [ "$tty_val" != "not a tty" ]; then
        printf '%s' "$tty_val"
        return 0
    fi

    printf 'unknown'
    return 0
}

# _iterm_refcount_file [tab_id] — echo the full path to the refcount file for this tab.
#
# Optional $1: explicit tab_id (skips _iterm_tab_id resolver). When omitted,
# resolves via _iterm_tab_id as before. The tab id is sanitized: forward
# slashes (which appear in TTY paths like /dev/ttys001) are replaced with
# underscores so the id is safe as a filename.
_iterm_refcount_file() {
    local tab_id
    if [ -n "${1:-}" ]; then
        tab_id="$1"
    else
        tab_id=$(_iterm_tab_id)
    fi
    # Replace / with _ to make TTY paths safe as filenames.
    local safe_id
    safe_id=$(printf '%s' "$tab_id" | tr '/' '_')
    printf '%s/%s' "$ITERM_REFCOUNT_DIR" "$safe_id"
}

# ---------------------------------------------------------------------------
# Concurrency: flock-or-spin helpers
#
# macOS ships with bash 3.x and does NOT include the Linux `flock` utility.
# We check for flock at runtime and use it when present; otherwise fall back
# to a mkdir-based spin-lock (atomic on POSIX filesystems).
#
# Spin-lock protocol:
#   Lock dir: <refcount-file>.lock
#   Acquire:  mkdir <lock-dir>  — succeeds only if dir doesn't exist (atomic)
#   Release:  rmdir <lock-dir>
#   Timeout:  50 ms poll, 2-second max wait before giving up and proceeding.
# ---------------------------------------------------------------------------

# _acquire_lock <lock_dir>
# Returns 0 on success (lock acquired), 1 on timeout (caller proceeds unlocked).
# Uses atomic mkdir — only one caller wins the race on POSIX filesystems.
_acquire_lock() {
    local lock_dir="$1"
    local attempts=0
    local max_attempts=40  # 40 × 50 ms = 2 seconds

    while [ "$attempts" -lt "$max_attempts" ]; do
        if mkdir "$lock_dir" 2>/dev/null; then
            return 0
        fi
        sleep 0.05
        attempts=$((attempts + 1))
    done
    # Timed out — log to stderr only in debug mode; proceed unlocked.
    if [ "${CLAUDE_ACTIVE_DEBUG:-0}" = "1" ]; then
        printf '[iterm2_badge_helper] WARNING: lock timeout on %s; proceeding unlocked\n' \
               "$lock_dir" >&2
    fi
    return 1
}

# _release_lock <lock_dir>
_release_lock() {
    local lock_dir="$1"
    rmdir "$lock_dir" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# PID-set helpers (XACA-1843)
# ---------------------------------------------------------------------------

# _claude_owner_pid — echo the PID of the nearest ancestor process that is
# Claude Code, starting from this shell. Returns 1 (prints nothing) when no
# such ancestor exists within 12 levels.
#
# The hooks run as claude → [sh -c] → python3 → bash -c, so the nearest claude
# ancestor is the session that fired the hook. For a headless `claude -p` run
# from an interactive session's Bash tool, the NEAREST claude is the headless
# one, so each process registers its own PID and drops out on its own exit.
# CLAUDE_ACTIVE_PID overrides the walk (tests, and callers that already know).
_claude_owner_pid() {
    if [ -n "${CLAUDE_ACTIVE_PID:-}" ]; then
        printf '%s' "$CLAUDE_ACTIVE_PID"
        return 0
    fi
    local pid="$$" depth=0 comm="" args=""
    while [ "$depth" -lt 12 ]; do
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        [ "$pid" -gt 1 ] || return 1
        comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
        case "${comm##*/}" in
            claude|claude.exe)
                printf '%s' "$pid"
                return 0
                ;;
            node)
                # npm-installed Claude Code runs as node; match on its argv.
                args=$(ps -o args= -p "$pid" 2>/dev/null)
                case "$args" in
                    *claude-code*|*/bin/claude*)
                        printf '%s' "$pid"
                        return 0
                        ;;
                esac
                ;;
        esac
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
        depth=$((depth + 1))
    done
    return 1
}

# _iterm_pidset_live <state_file> — print the file's live PIDs, one per line,
# de-duplicated, in file order. Only `pid:<digits>` lines count: a legacy
# integer refcount (or any garbage) reads as an empty set. A PID is live when
# `kill -0` succeeds; everything else is pruned by simply not being printed.
_iterm_pidset_live() {
    local file="$1" line="" p="" seen=" "
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            pid:*) p="${line#pid:}" ;;
            *) continue ;;
        esac
        case "$p" in ''|*[!0-9]*) continue ;; esac
        case "$seen" in *" $p "*) continue ;; esac
        if kill -0 "$p" 2>/dev/null; then
            printf '%s\n' "$p"
            seen="$seen$p "
        fi
    done < "$file"
}

# _iterm_pidset_write <state_file> <newline-separated PIDs> — atomically
# replace the state file (tmp + mv); delete it when the set is empty.
_iterm_pidset_write() {
    local file="$1" pids="$2" line=""
    if [ -z "$pids" ]; then
        rm -f -- "$file" "${file}.tmp"
        return 0
    fi
    printf '%s\n' "$pids" | while IFS= read -r line; do
        if [ -n "$line" ]; then printf 'pid:%s\n' "$line"; fi
    done > "${file}.tmp"
    mv "${file}.tmp" "$file"
}

# _iterm_state_lock <state_file> — take the per-tab lock; sets
# _ITERM_LOCK_MODE to "flock" or "mkdir" for _iterm_state_unlock. Must run in
# the CALLER's shell (not a $(...) subshell) so the flock fd stays open.
# flock (Linux) locks fd 9 on the state file itself, matching
# scripts/onscreen-heal.sh; macOS has no flock and uses an atomic mkdir lock
# at <state_file>.lock. A timed-out mkdir lock proceeds unlocked.
_iterm_state_lock() {
    local file="$1"
    if command -v flock >/dev/null 2>&1; then
        # APPEND mode (>>) so opening the fd never truncates the set.
        # shellcheck disable=SC2094
        exec 9>>"$file"
        flock 9
        _ITERM_LOCK_MODE="flock"
    else
        _acquire_lock "${file}.lock" || true
        _ITERM_LOCK_MODE="mkdir"
    fi
}

# _iterm_state_unlock <state_file>
_iterm_state_unlock() {
    if [ "${_ITERM_LOCK_MODE:-}" = "flock" ]; then
        exec 9>&-
    else
        _release_lock "${1}.lock"
    fi
}

# ---------------------------------------------------------------------------
# claude_active: set (add PID)
# ---------------------------------------------------------------------------

# set_claude_active [tab_id] [pid] — add a Claude PID to this tab's set.
# Optional $1: explicit tab_id; when omitted/empty, resolved via _iterm_tab_id.
# Optional $2: the Claude PID; when omitted/empty, resolved via
# _claude_owner_pid; when neither yields a PID, the call is a no-op.
# Idempotent: adding a PID already in the set changes nothing, so the
# SessionStart re-fires on resume/clear/compact cannot leak.
# When the live set goes from empty to non-empty:
#   - (XACA-1144) fires iterm2_set_user_var claude_active "1" — the OSC 1337
#     transport (tmux DCS passthrough aware) that a REMOTE team's viewing
#     terminal mirrors via scripts/iterm2_claude_active_watch.py, started by
#     <team>-connect.sh. Harmless locally: nothing reads user.claude_active.
#   - fires _fire_claude_tab_prefix --activate, which mutates titleOverride
#     via the LOCAL iTerm2 Python API (XACA-0214 round 2/3); a silent no-op on
#     a remote/headless box.
# ORDER IS LOAD-BEARING (XACA-1144-009): callers wrap this in a 2s timeout and
# the local Python API call costs 1.17s warm / ~3.1s cold, so the 0.03s OSC
# goes first. XACA-1843: the state is written and the lock released BEFORE
# either fire, so a timeout kill during the slow call can neither lose the
# update nor orphan the lock.
# Safe to call from Claude Code hooks; never crashes the caller.
set_claude_active() {
    (
        local tab_id="" pid="" state_file="" live="" was_empty=0
        if [ -n "${1:-}" ]; then
            tab_id="$1"
        else
            tab_id=$(_iterm_tab_id)
        fi
        if [ "${CLAUDE_ACTIVE_DEBUG:-0}" = "1" ]; then
            printf '[iterm2_badge_helper] set_claude_active: tab_id=%s\n' "$tab_id" >&2
        fi
        # No-op if we cannot determine tab context.
        if [ "$tab_id" = "unknown" ]; then
            return 0
        fi

        pid="${2:-}"
        if [ -z "$pid" ]; then
            pid=$(_claude_owner_pid) || pid=""
        fi
        # No owner PID means no claude process to track. Falling back to $$
        # (this short-lived subshell) would add an entry the next read prunes
        # at once, flashing the prefix on and leaving the tab inconsistent, so
        # skip the set entirely (XACA-1843 review advisory).
        if [ -z "$pid" ]; then
            if [ "${CLAUDE_ACTIVE_DEBUG:-0}" = "1" ]; then
                printf '[iterm2_badge_helper] set_claude_active: no claude owner PID; skipping\n' >&2
            fi
            return 0
        fi
        case "$pid" in *[!0-9]*) return 0 ;; esac

        mkdir -p "$ITERM_REFCOUNT_DIR"
        state_file=$(_iterm_refcount_file "$tab_id")
        _iterm_state_lock "$state_file"

        live=$(_iterm_pidset_live "$state_file")
        [ -n "$live" ] || was_empty=1
        case "
$live
" in
            *"
$pid
"*) ;;
            *)
                if [ -n "$live" ]; then
                    live="$live
$pid"
                else
                    live="$pid"
                fi
                ;;
        esac
        _iterm_pidset_write "$state_file" "$live"
        _iterm_state_unlock "$state_file"

        if [ "${CLAUDE_ACTIVE_DEBUG:-0}" = "1" ]; then
            printf '[iterm2_badge_helper] set_claude_active: pid=%s was_empty=%s\n' "$pid" "$was_empty" >&2
        fi
        if [ "$was_empty" -eq 1 ]; then
            iterm2_set_user_var claude_active "1"
            _fire_claude_tab_prefix --activate
        fi
    ) || true
}

# ---------------------------------------------------------------------------
# claude_active: clear (remove PID, prune dead)
# ---------------------------------------------------------------------------

# clear_claude_active [tab_id] [pid] — remove a PID from this tab's set.
# Optional $1: explicit tab_id; when omitted/empty, resolved via _iterm_tab_id.
# Optional $2: the PID to remove. Without it the call only prunes dead PIDs —
# which is what _cc_launch wants, since its `claude` has already exited.
# When the live set is (or becomes) empty: fires the claude_active "0" OSC
# first, then _fire_claude_tab_prefix --deactivate (same ordering note as
# set_claude_active), and the state file is deleted.
# Safe to call from Claude Code hooks; never crashes the caller.
clear_claude_active() {
    (
        local tab_id="" pid="" state_file="" live="" kept="" line=""
        if [ -n "${1:-}" ]; then
            tab_id="$1"
        else
            tab_id=$(_iterm_tab_id)
        fi
        if [ "${CLAUDE_ACTIVE_DEBUG:-0}" = "1" ]; then
            printf '[iterm2_badge_helper] clear_claude_active: tab_id=%s\n' "$tab_id" >&2
        fi
        if [ "$tab_id" = "unknown" ]; then
            return 0
        fi
        pid="${2:-}"

        state_file=$(_iterm_refcount_file "$tab_id")

        # No state: nothing is active — make sure the prefix is clear.
        if [ ! -f "$state_file" ]; then
            iterm2_set_user_var claude_active "0"
            _fire_claude_tab_prefix --deactivate
            return 0
        fi

        _iterm_state_lock "$state_file"
        live=$(_iterm_pidset_live "$state_file")
        if [ -n "$pid" ] && [ -n "$live" ]; then
            kept=$(printf '%s\n' "$live" | while IFS= read -r line; do
                if [ "$line" != "$pid" ]; then printf '%s\n' "$line"; fi
            done)
            live="$kept"
        fi
        _iterm_pidset_write "$state_file" "$live"
        _iterm_state_unlock "$state_file"

        if [ "${CLAUDE_ACTIVE_DEBUG:-0}" = "1" ]; then
            printf '[iterm2_badge_helper] clear_claude_active: pid=%s remaining=%s\n' \
                "${pid:-<prune-only>}" "$(printf '%s' "$live" | tr '\n' ' ')" >&2
        fi
        if [ -z "$live" ]; then
            iterm2_set_user_var claude_active "0"
            _fire_claude_tab_prefix --deactivate
        fi
    ) || true
}

# ---------------------------------------------------------------------------
# Export functions
#
# Bash-only. In zsh, `export -f NAME` is equivalent to `typeset -gxf NAME`,
# which PRINTS the function body to stdout — so sourcing this helper from an
# interactive zsh (as claude_code_cc_aliases.sh does after `claude` exits)
# dumped every function definition to the user's terminal on every CC exit.
# Guard with BASH_VERSION so zsh skips the block. The functions are still
# defined (definitions run earlier); we only lose function export to child
# processes, which zsh doesn't honor in bash's format anyway.
# ---------------------------------------------------------------------------
if [ -n "${BASH_VERSION:-}" ]; then
    export -f iterm2_set_user_var
    export -f set_claude_badge
    export -f clear_claude_badge
    export -f set_claude_active
    export -f clear_claude_active
    export -f _iterm_tab_id
    export -f _iterm_refcount_file
    export -f _acquire_lock
    export -f _release_lock
    export -f _fire_claude_tab_prefix
    export -f _claude_owner_pid
    export -f _iterm_pidset_live
    export -f _iterm_pidset_write
    export -f _iterm_state_lock
    export -f _iterm_state_unlock
fi

# ---------------------------------------------------------------------------
# Default behaviour when sourced with arguments: set the badge.
# Regression tests: tests/test-iterm2-badge-helper-pidset.sh (XACA-1843; they
# replace the old in-file `test-refcount` integer-refcount self-test).
# ---------------------------------------------------------------------------
if [ "$#" -gt 0 ]; then
    set_claude_badge "$@"
fi
