#!/usr/bin/env zsh
# Agent Panel Display - Terminal-based agent info display
# Renders avatar via imgcat + agent info with ANSI formatting
# Runs in a narrow split pane, refreshes when data changes
#
# Usage: agent-panel-display.sh <session-code>
# Example: agent-panel-display.sh firebase-ops

SESSION_CODE="${1:?Usage: agent-panel-display.sh <session-code>}"

# ═══════════════════════════════════════════════════════════════════════
# OPT-IN DIAGNOSTICS (XACA-1134-005)
# Set LCARS_PANEL_DEBUG=1 to report avatar/imgcat resolution decisions to
# stderr. Silent by default and stderr-only, deliberately: this script
# renders directly into a live terminal panel, and any stray STDOUT would
# corrupt the display. Without this, a missing avatars dir was
# indistinguishable from an empty crew strip -- both just rendered nothing,
# and finding the actual cause (XACA-1134) took a multi-day mechanism hunt
# across a remote connect-script env chain. This turns that into one run
# with the flag set.
# ═══════════════════════════════════════════════════════════════════════
_panel_debug() {
    # -r is load-bearing: without it zsh interprets backslash escapes, and since
    # XACA-1138 this carries magick's OWN stderr -- external, uncontrolled text. A
    # `\e` in it would become a real ESC byte, and in a tmux pane fd 2 paints the
    # same terminal as fd 1, corrupting the frame this wrapper exists to protect.
    [[ "$LCARS_PANEL_DEBUG" == "1" ]] && print -r -u2 -- "[panel-debug] $*"
}
# Predicate form, for guarding call sites whose ARGUMENTS are expensive.
# _panel_debug's own guard runs too late for those: zsh expands a call's
# arguments before the function body decides whether to print, so any $(...)
# inside a _panel_debug argument forks a subshell on EVERY render even with
# the flag off. That matters here -- render_panel runs in a polling display
# loop. Wrap those call sites in `if _panel_debug_on; then ... fi` instead.
_panel_debug_on() {
    [[ "$LCARS_PANEL_DEBUG" == "1" ]]
}

# magick wrapper (XACA-1138-002). Every magick call in this file discarded its
# stderr via `2>/dev/null`, which made a rounding/composite failure
# unrecoverable: the only evidence of WHY no output file appeared was the text
# being thrown away. This restores that text -- but ONLY under
# LCARS_PANEL_DEBUG, and only through _panel_debug (fd 2). It must never reach
# stdout: this script paints a live terminal panel and stray stdout corrupts
# the frame, which would be a worse bug than the one being diagnosed.
#
# With the flag OFF the call is byte-for-byte the old behaviour -- plain
# `magick ... 2>/dev/null`, no subshell, no temp file. That matters: these run
# in a polling render loop, and it is the same reason _panel_debug_on exists
# (see the note above). The stderr-capturing form forks a subshell, so it is
# kept strictly behind the flag.
#
# Usage: _panel_magick <label> <magick args...>
# Returns magick's own exit status, so existing `|| continue` call sites work.
_panel_magick() {
    local _pm_label="$1"; shift
    if ! _panel_debug_on; then
        magick "$@" 2>/dev/null
        return $?
    fi
    # `2>&1 >/dev/null` order is load-bearing: fd2 is pointed at the capture
    # pipe FIRST, then fd1 is sent to /dev/null. That captures stderr only.
    # Discarding stdout is safe here -- every call site writes its result to a
    # PNG32:<file> target, so magick produces no stdout to lose.
    local _pm_err _pm_rc
    _pm_err=$(magick "$@" 2>&1 >/dev/null)
    _pm_rc=$?
    if (( _pm_rc != 0 )); then
        _panel_debug "${_pm_label}: magick exited ${_pm_rc}"
    fi
    if [[ -n "$_pm_err" ]]; then
        local _pm_line
        while IFS= read -r _pm_line; do
            [[ -n "$_pm_line" ]] && _panel_debug "${_pm_label}: magick stderr: ${_pm_line}"
        done <<< "$_pm_err"
    fi
    return $_pm_rc
}

# _panel_image_usable <file> -- cheap plausibility check before painting a RAW
# image as a fallback. imgcat exits 0 on a zero-byte file, a truncated PNG and a
# valid PNG alike (measured), so its exit status can never tell us whether an
# image actually appeared. Without this guard the XACA-1138 fallback would paint
# garbage for a corrupt source AND set avatar_rendered=true, suppressing the
# XACA-1134 placeholder -- strictly worse than before, for exactly the input
# XACA-1134 was filed to make visible. Signature check only; this runs in a
# polling render loop, so no magick identify.
_panel_image_usable() {
    [[ -s "$1" ]] || return 1
    local _sig _end
    # Head: the 8-byte PNG signature -- rejects not-a-PNG.
    _sig=$(head -c 8 "$1" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')
    [[ "$_sig" == "89504e470d0a1a0a" ]] || return 1
    # Tail: the IEND chunk that terminates every complete PNG -- rejects a
    # TRUNCATED file, which a signature check alone happily accepts. This is
    # the disk-full shape: magick writes a valid header, hits the limit, and
    # leaves a headed-but-unfinished file behind (measured under `ulimit -f 8`:
    # rc=25, 4096 bytes, correct signature, no IEND). Two 8-byte reads, no
    # `magick identify` -- this runs in a polling render loop.
    _end=$(tail -c 8 "$1" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')
    [[ "$_end" == "49454e44ae426082" ]]
}

# Resolve avatars directory (checked in priority order):
#   1. Flat avatars pool via explicit env override ($AITEAMFORGE_DIR/avatars/)
#   2. Fleet monitor avatars via explicit env override
#      ($AITEAMFORGE_DIR/fleet-monitor/server/public/avatars/)
#   3. Dev-team source tree (development machines,
#      $HOME/dev-team/fleet-monitor/server/public/avatars/) -- unconditional,
#      kept ahead of the two candidates below so this change does not alter
#      resolution on a dev machine where it already wins today.
#   4. Flat avatars pool at the standard per-user consumer install location
#      ($HOME/aiteamforge/avatars/) -- UNCONDITIONAL, does not depend on
#      AITEAMFORGE_DIR resolving correctly. Added XACA-1134: on a consumer
#      host where a connect script's AITEAMFORGE_DIR resolves to a homebrew
#      tap path instead of ~/aiteamforge (see lcars-remote-atf-resolve.sh's
#      candidate order: tap -> ~/aiteamforge -> ~/dev-team), candidates 1-2
#      miss even though the real 300+ file avatar pool lives right here.
#      Placed AFTER candidate 3 (dev-team) so it only fires once 1-3 have
#      already missed -- it never overrides a dev machine's existing
#      resolution, it only rescues the consumer-host case that had nothing.
#   5. Fleet monitor avatars sibling at that same consumer install location
#      ($HOME/aiteamforge/fleet-monitor/server/public/avatars/) -- added for
#      symmetry with candidate 2/3's fleet-monitor shape; same reasoning and
#      placement as candidate 4.
#   6. Homebrew cellar (AITEAMFORGE_HOME)
#
# Each entry below is "<label>|<path>" in ONE list, deliberately: an earlier
# revision kept labels in a second parallel array indexed by position, which a
# future edit could desync (add a candidate to one list, forget the other) and
# the diagnostic would then confidently name the WRONG candidate. Given this
# ticket exists because a check reported the reassuring answer against the
# wrong input, a diagnostic that can lie is not acceptable here. Pairing label
# and path in a single entry makes that class of drift impossible.
AVATARS_DIR=""
_avatars_dir_candidates=(
    "AITEAMFORGE_DIR/avatars|${AITEAMFORGE_DIR:+$AITEAMFORGE_DIR/avatars}"
    "AITEAMFORGE_DIR/fleet-monitor/server/public/avatars|${AITEAMFORGE_DIR:+$AITEAMFORGE_DIR/fleet-monitor/server/public/avatars}"
    "HOME/dev-team/fleet-monitor/server/public/avatars|$HOME/dev-team/fleet-monitor/server/public/avatars"
    "HOME/aiteamforge/avatars|$HOME/aiteamforge/avatars"
    "HOME/aiteamforge/fleet-monitor/server/public/avatars|$HOME/aiteamforge/fleet-monitor/server/public/avatars"
    "AITEAMFORGE_HOME/fleet-monitor/server/public/avatars|${AITEAMFORGE_HOME:+$AITEAMFORGE_HOME/fleet-monitor/server/public/avatars}"
)
_avatars_dir_candidate_idx=0
for _entry in "${_avatars_dir_candidates[@]}"; do
    _avatars_dir_candidate_idx=$((_avatars_dir_candidate_idx + 1))
    _label="${_entry%%|*}"
    _candidate="${_entry#*|}"
    if [[ -n "$_candidate" && -d "$_candidate" ]]; then
        AVATARS_DIR="$_candidate"
        # Wording is deliberate: this reports that the DIRECTORY EXISTS, which
        # is all the -d test above established. It does NOT mean the avatar you
        # are looking for is in it -- an existing-but-empty pool resolves here
        # and still renders no image. Per-image outcomes are reported separately
        # by the "avatar lookup"/"crew strip"/"terminal logo" lines below; read
        # past this one before concluding anything.
        _panel_debug "AVATARS_DIR: candidate ${_avatars_dir_candidate_idx} (${_label}) directory EXISTS -> $AVATARS_DIR (existence only; see per-image lines below)"
        break
    fi
done
if [[ -z "$AVATARS_DIR" ]]; then
    _panel_debug "AVATARS_DIR: NO CANDIDATE MATCHED -- AITEAMFORGE_DIR='${AITEAMFORGE_DIR:-<unset>}' AITEAMFORGE_HOME='${AITEAMFORGE_HOME:-<unset>}' HOME='$HOME'"
fi

# Resolve imgcat from multiple possible locations:
#   1. iTerm2 shell integration (standard install path)
#   2. System-installed imgcat (e.g., via homebrew or manual install)
# Guards like [[ -x "$IMGCAT" ]] will silently skip image display if not found.
if [[ -x "$HOME/.iterm2/imgcat" ]]; then
    IMGCAT="$HOME/.iterm2/imgcat"
elif command -v imgcat &>/dev/null; then
    IMGCAT="$(command -v imgcat)"
else
    IMGCAT=""
fi
_panel_debug "IMGCAT resolved: ${IMGCAT:-<not found>}"
SCRIPT_PATH="${0:A}"
SCRIPT_DIR="${SCRIPT_PATH:h}"
SCRIPT_MTIME=$(stat -f %m "$SCRIPT_PATH" 2>/dev/null)

# Load shared tmp-dir helper (maps session → kanban/tmp/)
source "${SCRIPT_DIR}/lcars-tmp-dir.sh"

# ═══════════════════════════════════════
# THEME-PACK LOOKUP (XACA-2016 P4a, plan D8/D9)
# ═══════════════════════════════════════
# The avatar, terminal-logo and crew-strip lookups below ask the team's theme
# pack (scripts/theme_packs.py `asset`) BEFORE the flat AVATARS_DIR names, so
# art moved into a pack (SNW first, P4c) and a board re-themed with
# theme.series both still render. A miss of any kind (no python3, no
# theme_packs.py, no packs, no match) leaves the flat lookup exactly as it was.
# Installed, theme_packs.py finds no packs on its own (D9): pass the roots this
# shell already knows.
_APD_THEME_PACKS=""
_APD_PACK_ROOT=""
if command -v python3 >/dev/null 2>&1; then
    for _tp_cand in "${AITEAMFORGE_THEME_PACKS_PY:-}" \
                    "${SCRIPT_DIR}/theme_packs.py" \
                    "${AITEAMFORGE_HOME:+${AITEAMFORGE_HOME}/scripts/theme_packs.py}" \
                    "${AITEAMFORGE_DIR:+${AITEAMFORGE_DIR}/scripts/theme_packs.py}"; do
        if [[ -n "$_tp_cand" && -f "$_tp_cand" ]]; then
            _APD_THEME_PACKS="$_tp_cand"
            break
        fi
    done
    for _tp_cand in "${AITEAMFORGE_HOME:+${AITEAMFORGE_HOME}/share/themes}" \
                    "${AITEAMFORGE_DIR:+${AITEAMFORGE_DIR}/.claude/themes-master}"; do
        [[ -n "$_tp_cand" && -d "$_tp_cand" ]] && _APD_PACK_ROOT="${_APD_PACK_ROOT:+${_APD_PACK_ROOT}:}${_tp_cand}"
    done
    unset _tp_cand
fi
_panel_debug "theme packs: resolver='${_APD_THEME_PACKS:-<none: flat lookups only>}' roots='${_APD_PACK_ROOT:-<script defaults>}'"
# Memo of lookups (hits AND misses): render_panel runs on every board/JSON
# change, and each `asset` call is a ~25ms python3 start. Keys carry the
# board's theme.series, re-read (one jq) only when the board's mtime changes,
# so a re-theme is picked up on the next render without a periodic flush that
# would re-spawn python3 for every tile at once (PR #1455 review). The memo is
# still dropped every _APD_PACK_TTL seconds as a backstop for pack files that
# change on disk (an upgrade), which no board write signals.
_APD_PACK_CACHE=""
_APD_PACK_CACHE_AT=0
_APD_PACK_TTL=3600
_APD_PACK_BOARD_MTIME=""
_APD_PACK_SERIES=""

# _panel_pack_asset <team> <kind> <name>
# On a hit sets _PANEL_PACK_HIT to the file and returns 0; otherwise returns 1.
# Sets a global instead of printing: a $(...) caller would run it in a
# subshell and lose the memo. Plain POSIX-ish syntax on purpose (no zsh-only
# expansions, no assoc arrays): scripts/tests/test-agent-panel-display.sh
# extracts it and runs it under bash.
_panel_pack_asset() {
    _PANEL_PACK_HIT=""
    [[ -n "${_APD_THEME_PACKS:-}" && -n "${1:-}" && -n "${3:-}" ]] || return 1
    local _ppa_rest="" _ppa_out="" _ppa_mt=""
    # Board theme check: one stat per lookup (lookups run only on a redraw),
    # one jq per board write. No per-second gate: a write landing in the same
    # second as the previous lookup must still be seen (PR #1455 test gate).
    if [[ -n "${BOARD_FILE:-}" && -f "${BOARD_FILE}" ]]; then
        # Sub-second mtime so two writes in one second still differ (PR #1455
        # test gate). GNU first (`stat -f` means --file-system there and would
        # "succeed" with a constant), then BSD/macOS.
        _ppa_mt=$(stat -c %.9Y "$BOARD_FILE" 2>/dev/null) \
            || _ppa_mt=$(stat -f %Fm "$BOARD_FILE" 2>/dev/null) || _ppa_mt=""
        if [[ "$_ppa_mt" != "${_APD_PACK_BOARD_MTIME:-}" ]]; then
            _APD_PACK_BOARD_MTIME="$_ppa_mt"
            _APD_PACK_SERIES=$(jq -r '.theme.series // ""' "$BOARD_FILE" 2>/dev/null) || _APD_PACK_SERIES=""
        fi
    fi
    local _ppa_key="${BOARD_FILE:-}|${_APD_PACK_SERIES:-}|$1|$2|$3"
    if [[ -z "$_APD_PACK_CACHE" ]] || (( ${SECONDS:-0} - ${_APD_PACK_CACHE_AT:-0} >= ${_APD_PACK_TTL:-300} )); then
        _APD_PACK_CACHE=$'\n'
        _APD_PACK_CACHE_AT=${SECONDS:-0}
    fi
    case "$_APD_PACK_CACHE" in
        *$'\n'"${_ppa_key}"$'\t'*)
            _ppa_rest="${_APD_PACK_CACHE#*$'\n'"${_ppa_key}"$'\t'}"
            _PANEL_PACK_HIT="${_ppa_rest%%$'\n'*}"
            [[ -n "$_PANEL_PACK_HIT" ]]
            return
            ;;
    esac
    # Positional params are function-local in zsh and bash: build argv there.
    set -- asset "$1" "$2" "$3"
    [[ -n "${BOARD_FILE:-}" && -f "${BOARD_FILE}" ]] && set -- "$@" --board "$BOARD_FILE"
    [[ -n "${_APD_PACK_ROOT:-}" ]] && set -- "$@" --root "$_APD_PACK_ROOT"
    _ppa_out=$(python3 "$_APD_THEME_PACKS" "$@" 2>/dev/null) || _ppa_out=""
    [[ -n "$_ppa_out" && -f "$_ppa_out" ]] || _ppa_out=""
    _APD_PACK_CACHE="${_APD_PACK_CACHE}${_ppa_key}"$'\t'"${_ppa_out}"$'\n'
    _PANEL_PACK_HIT="$_ppa_out"
    [[ -n "$_PANEL_PACK_HIT" ]]
}

# Resolve per-team tmp directory once at startup.
# Most LCARS temp files are session/team-scoped and live here.
# Exceptions that stay in /tmp/:
#   /tmp/lcars-twemoji/        — shared emoji PNG cache across all teams
#   /tmp/lcars-resize-lock     — cross-session resize coordination
#   /tmp/lcars-port-forwards/  — system-level port forward PIDs
LCARS_TMP=$(_get_lcars_tmp_dir "$SESSION_CODE")

JSON_BASE="${LCARS_TMP}lcars-agent-${SESSION_CODE}"
JSON_FILE="${JSON_BASE}.json"
LAST_WINDOW_INDEX=""
LAST_CONTENT_FINGERPRINT=""
LAST_CREW_LIST=""

# ═══════════════════════════════════════
# SLEEP/WAKE DETECTION + STAGGERED POLLING
# ═══════════════════════════════════════
# Compute a per-panel stagger offset (0.0–1.5s) based on session code hash
# This prevents all panels from polling at the exact same instant
STAGGER_HASH=$(printf '%s' "$SESSION_CODE" | md5 | tr -cd '0-9' | cut -c1-8)
STAGGER_MOD=$(echo "$STAGGER_HASH % 150" | bc)
STAGGER_OFFSET=$(echo "scale=2; $STAGGER_MOD / 100" | bc)
SLEEP_THRESHOLD=5  # If sleep 2 takes longer than this, system was asleep

# Derive tmux socket from session code (team name is the prefix before first hyphen)
# e.g., "academy-engineering" → socket "academy", "firebase-ops" → socket "firebase"
TMUX_SOCKET="${SESSION_CODE%%-*}"
# Handle special cases: dns-framework sessions use "dns" socket
[[ "$TMUX_SOCKET" == "dns" ]] && true  # already correct
TMUX_CMD=(tmux -L "$TMUX_SOCKET")

# ANSI color codes
RESET="\033[0m"
BOLD="\033[1m"
DIM="\033[2m"
GOLD="\033[38;5;178m"
RED="\033[38;5;167m"
BLUE="\033[38;5;74m"
GREEN="\033[38;5;114m"
TEAL="\033[38;5;73m"
ORANGE="\033[38;5;208m"
GRAY="\033[38;5;245m"
WHITE="\033[38;5;255m"

CYAN="\033[38;5;81m"
YELLOW="\033[38;5;226m"

# XACA-1673: resolve the agent-panel width from ITERM2_TEAM_PANEL_COLS using
# the SAME rule as iterm2_window_manager.py's _resolve_dim (ASCII digits after
# trimming surrounding whitespace, 10..1000 inclusive, else default 30). Without
# this the width-drift check below would keep resizing a non-default split back
# to 30 cols while every new split re-applies the override. Invalid values fall
# back silently here (stdout is the panel); the Python side emits the warning.
# Portable bash/zsh on purpose: the test harness extracts it under bash.
resolve_panel_target_cols() {
    local raw="${ITERM2_TEAM_PANEL_COLS:-}"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    case "$raw" in
        ''|*[!0123456789]*) echo 30; return 0 ;;
    esac
    raw="${raw#"${raw%%[!0]*}"}"   # strip leading zeros (Python int() accepts them)
    if [[ -z "$raw" || ${#raw} -gt 4 ]]; then
        echo 30; return 0
    fi
    if (( 10#$raw >= 10 && 10#$raw <= 1000 )); then
        echo "$(( 10#$raw ))"
    else
        echo 30
    fi
}

# XACA-1988: succeed (0) when the watchdog should ask the window manager to
# re-pin this panel: an exact width mismatch, not the old +/-5 tolerance.
# The tolerance kept a panel that a remote client (Yosei iPad/iPhone) grew
# from 30 to 35 cols there forever. It existed because the old resize nudged
# the layout every time; pin_agent_panel keeps the window frame and is a
# no-op once the panel is at target, so an exact check cannot cascade.
# Needs ITERM_SESSION_ID: resize-pane finds the pane by it, and a panel run
# over `ssh -t` (the *-connect.sh scripts) has none, so polling there would
# only spawn a python that can never resize anything. The watch-panels
# daemon on the iTerm2 host (started by split-agent-panel) covers those.
# Portable bash/zsh on purpose: the test harness extracts it under bash.
panel_width_needs_pin() {
    local current="$1" target="$2"
    [[ -n "${ITERM_SESSION_ID:-}" ]] || return 1
    [[ "$current" =~ ^[0-9]+$ && "$target" =~ ^[0-9]+$ ]] || return 1
    (( current != target ))
}

# XACA-1988 (PR #1463 advisory): print the width resize-pane reported
# ("target_cols=N" line) when it is a plain integer in 10..1000 (GEOMETRY_MIN..MAX), else nothing.
# The watchdog adopts it as TARGET_COLS so it compares against the width the
# panel is actually pinned to. Portable bash/zsh (the tests run it under bash).
panel_target_from_resize_output() {
    local line value=""
    while IFS= read -r line; do
        [[ "$line" =~ ^target_cols=([0-9]+)$ ]] || continue
        value="${line#target_cols=}"
    done <<< "$1"
    [[ -n "$value" && ${#value} -le 4 ]] && (( 10#$value >= 10 && 10#$value <= 1000 )) || return 0
    echo $(( 10#$value ))
}

# XACA-2027: print the last pin result resize-pane reported ("pin_result=X"
# line; X is ok, pinned, too-narrow, unconverged or unpinned), else nothing.
panel_pin_result_from_resize_output() {
    local line value=""
    while IFS= read -r line; do
        [[ "$line" =~ ^pin_result=([a-z-]+)$ ]] || continue
        value="${line#pin_result=}"
    done <<< "$1"
    [[ -n "$value" ]] && echo "$value"
    return 0
}

# XACA-2027 (from XACA-1988-016): succeed (0) while the watchdog should NOT
# retry a pin. After a result other than ok/pinned (a phone-width window that
# is too narrow, a layout that will not converge, a python that failed) the
# watchdog remembers the panel width it failed at. Retrying at the same width
# can only fail the same way and would spawn a python every 30s forever, so
# it waits until the width changes (the window was resized) or
# PANEL_PIN_RETRY_SECS (default 600) pass, in case something else changed.
# Usage: panel_pin_backed_off <current_cols> <backoff_cols> <backoff_since> <now>
# Portable bash/zsh (the tests run it under bash).
panel_pin_backed_off() {
    local current="$1" backoff_cols="$2" since="$3" now="$4"
    local retry="${PANEL_PIN_RETRY_SECS:-600}"
    [[ -n "$backoff_cols" && "$current" == "$backoff_cols" ]] || return 1
    [[ "$since" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ && "$retry" =~ ^[0-9]+$ ]] || return 1
    (( now - since < retry ))
}

# Word-wrap text at word boundaries to fit within pane width.
# Usage: word_wrap "long text here" [max_width]
# Outputs wrapped lines, one per echo. Caller applies color codes per line.
word_wrap() {
    local text="$1"
    local max_width="${2:-$TARGET_COLS}"
    local line=""

    for word in ${=text}; do
        if [[ -z "$line" ]]; then
            line="$word"
        elif (( ${#line} + 1 + ${#word} <= max_width )); then
            line="$line $word"
        else
            echo "$line"
            line="$word"
        fi
    done
    [[ -n "$line" ]] && echo "$line"
}

# Print word-wrapped text with ANSI color prefix/suffix on each line.
# Usage: print_wrapped "text" "prefix_codes" "suffix_codes" [max_width]
print_wrapped() {
    local text="$1"
    local prefix="$2"
    local suffix="${3:-$RESET}"
    local max_width="${4:-$TARGET_COLS}"

    word_wrap "$text" "$max_width" | while IFS= read -r line; do
        echo "${prefix}${line}${suffix}"
    done
}

# Theme color map
get_theme_color() {
    case "${1:l}" in
        command)        echo "$RED" ;;
        operations)     echo "$GOLD" ;;
        sciences|science) echo "$TEAL" ;;
        engineering)    echo "$ORANGE" ;;
        security)       echo "$RED" ;;
        observation)    echo "$BLUE" ;;
        incident)       echo "$RED" ;;
        promenade)      echo "$GOLD" ;;
        *)              echo "$GOLD" ;;
    esac
}

# ═══════════════════════════════════════════════════════════════════════
# WINDOW IDENTITY (XACA-1255)
#
# This panel is launched ONCE PER SESSION as an iTerm split, OUTSIDE tmux:
#     agent-panel-display.sh <session-code>
# It has no tmux pane of its own, so the only thing it can honestly report is
# "which window of <session-code> is currently active". Several Claude chats
# run in different WINDOWS of one session; the panel is session-level.
#
# It used to read that index out of a shared file written by a tmux hook
# installed with `set-hook -g` (GLOBAL). That channel was wrong three ways:
#   (A) the file could be arbitrarily stale relative to tmux reality, so the
#       MISSION block showed a DIFFERENT chat's kanban item;
#   (B) the file was seeded only when ABSENT, so a restarted panel inherited a
#       stale index indefinitely with no staleness check;
#   (C) `-g` installs ONE hook per tmux SERVER, shared by every session on the
#       socket, and the hook body baked in ${LCARS_TMP} — which is resolved PER
#       SESSION. The last panel to start fleet-wide decided where every
#       session's index got written. MEASURED 2026-09-16: 9 panels across 2
#       distinct kanban tmp dirs shared 1 global hook, and 5 command-* index
#       files sat 23 days stale while their panels were running.
#
# Fix: ask tmux, live, on every render, scoped to THIS panel's own session.
# (B) and (C) cease to exist rather than being guarded, because the panel no
# longer READS the shared file at all.
# ═══════════════════════════════════════════════════════════════════════

# The panel does NOT read this file any more. It is kept — and kept fresh —
# only because lcars-ui/server.py::serve_agent_panel_data() still resolves the
# per-window agent JSON through it (proven by grep, 2026-09-16; it is the sole
# remaining reader outside the *-shutdown.sh cleanup globs and session-reaper).
# Do not delete it without fixing that reader first.
ACTIVE_WINDOW_FILE="${LCARS_TMP}lcars-active-window-${SESSION_CODE}"

# Retire the legacy GLOBAL hook (defect C). It is one option per tmux SERVER
# with a single ${LCARS_TMP} baked in, and a socket hosts sessions from
# DIFFERENT tmp dirs (e.g. academy-chancellor -> ~/dev-team/kanban/tmp/ while
# academy-medical -> ~/medical/general/kanban/tmp/), so whichever panel started
# last sent every session's index to its own dir. Unsetting is idempotent —
# every panel does it and then installs its own session-scoped hook below.
# Rollout note: a NEW panel clearing the global hook would strand an OLD panel
# that still reads the shared file — but panels self-restart on this script's
# mtime (see the poll loop), so every panel is on the new code within a poll
# cycle of the deploy.
"${TMUX_CMD[@]}" set-hook -gu session-window-changed 2>/dev/null

# PER-SESSION hook (`-t`), NEVER `-g`. This keeps the file above fresh for
# server.py on every window switch, confined to this session — so the
# ${LCARS_TMP} baked into the body is always the right tmp dir for the session
# the hook fires for. Do NOT "simplify" this back to `-g`: a global hook is one
# hook per tmux server, shared by every session on the socket, and the last
# panel to start anywhere in the fleet wins (defect C above).
#
# ── XACA-1255-023: THE INSTALL IS VERIFIED AND RETRIED ────────────────────
#
# This used to be a single fire-and-forget `set-hook ... 2>/dev/null` with no
# check and no retry. A panel started BEFORE its tmux session exists — which is
# ordinary during session bring-up — silently got NO hook, forever. MEASURED on
# tmux 3.6a: `set-hook -t no-such-session` exits 1 and installs nothing, and
# that 1 was being discarded.
#
# WHAT DEPENDS ON WHAT (stated explicitly, because the dependency is currently
# invisible and that is the trap):
#   * server.py's /api/agent-panel resolves the per-window agent JSON through
#     ${ACTIVE_WINDOW_FILE}. It is the ONLY remaining reader.
#   * TWO independent writers keep that file fresh: this hook (event-driven, on
#     every window switch) and refresh_active_window_file() (polled, on change
#     and at least once every 60s).
#   * Because the 60s heartbeat exists, a missing hook is currently MASKED —
#     the file still gets written, just up to 60s late, and server.py's own
#     staleness budget is 180s, so nothing visibly breaks.
#   * That masking is a coincidence of two numbers, NOT a design. Raise the
#     heartbeat interval above server.py's 180s budget, or make the heartbeat
#     conditional, and a silently-missing hook becomes a real outage with no
#     signal pointing at it.
# So the redundancy is deliberate and is documented here, AND the hook install
# is verified rather than assumed. Either mechanism alone is sufficient; the
# failure mode this removes is having neither while believing you have one.
WINDOW_HOOK_BODY="run-shell 'echo #{window_index} > ${LCARS_TMP}lcars-active-window-#{session_name}'"
WINDOW_HOOK_INSTALLED=0

# Install the per-session hook and CONFIRM it by reading the value back.
# Returns 0 once the hook is verifiably present, 1 otherwise (caller retries).
install_window_hook() {
    [[ "${WINDOW_HOOK_INSTALLED:-0}" = "1" ]] && return 0

    "${TMUX_CMD[@]}" set-hook -t "$SESSION_CODE" session-window-changed \
        "$WINDOW_HOOK_BODY" 2>/dev/null

    # VERIFY BY VALUE, never by key presence and never by exit code.
    # `set-hook -gu` (the legacy-global retirement above) leaves the option KEY
    # present with an EMPTY value — MEASURED on tmux 3.6a: `show-options -gv
    # session-window-changed` returns rc=0 and an empty string after the unset.
    # So a grep for the key name would match a hook that does not exist, and rc
    # would call it success. Only the BODY proves an install.
    #
    # Matching on the ${LCARS_TMP} path fragment rather than the whole string is
    # deliberate: tmux normalises the quoting when it echoes a hook back
    # (single quotes in, double quotes out), so a byte-equality check would
    # never match. The fragment is also the thing actually worth asserting — it
    # is what defect C got wrong, baking one session's tmp dir into every
    # session's hook.
    local readback
    readback=$(tmux_bounded_probe "${WINDOW_PROBE_TIMEOUT_S:-1.5}" \
        "${TMUX_CMD[@]}" show-options -v -t "$SESSION_CODE" session-window-changed 2>/dev/null) || readback=""
    readback="${readback%%$'\n'*}"
    case "$readback" in
        *"${LCARS_TMP}lcars-active-window-"*)
            WINDOW_HOOK_INSTALLED=1
            return 0
            ;;
    esac
    return 1
}

# NOTE: install_window_hook is NOT called here. Its readback uses
# tmux_bounded_probe and WINDOW_PROBE_TIMEOUT_S, both of which are defined
# BELOW — see the "STARTUP CALL" block after tmux_bounded_probe for why the
# call site moved and what the old ordering silently broke (XACA-1255-027).

# ── BOUNDED tmux PROBE (XACA-1255-020) ────────────────────────────────────
#
# XACA-1255 replaced a local `cat` of a shared index file with LIVE tmux
# queries. That is the right answer for correctness, but it handed the render
# loop a new failure mode the file read never had: `tmux display-message`
# against a wedged server — or a socket path that accepts the connection and
# then never speaks tmux's protocol — BLOCKS INDEFINITELY. A panel that polls
# every ~2s would hang forever on the first such call. A `cat` could not do
# that.
#
# Same exposure, same remedy as kanban-helpers.sh's _kb_tmux_bounded_probe
# (XACA-0830-002): no dependency on `timeout`/`gtimeout` (macOS ships
# neither), a sibling watchdog subshell SIGKILLs the probe if it outlives the
# deadline, whichever side finishes first wins, and the loser is reaped.
#
# DELIBERATE DIVERGENCE from that function: it uses zsh's `zselect` module
# with a `sleep` watchdog as its documented fallback. This one uses the
# `sleep` path ONLY, because scripts/tests/test-agent-panel-display.sh
# extracts these functions and runs them under BASH — `zmodload`/`zselect`
# are zsh-only and would make the extracted copy die. `sleep` accepts a
# fractional argument on both macOS/BSD and GNU coreutils, so the timeout
# stays a plain decimal string and needs no arithmetic (bash 3.2 has no
# float math).
#
# Inherits _kb_tmux_bounded_probe's known, accepted limitation: the `sleep`
# is a real forked grandchild, so killing the watchdog subshell does not kill
# it. If the probe answers early, one short-lived `sleep` lingers for at most
# the remaining timeout, reparents to launchd, and is reaped normally. Not a
# leak — bounded by WINDOW_PROBE_TIMEOUT_S.
WINDOW_PROBE_TIMEOUT_S="${AGENT_PANEL_TMUX_TIMEOUT_S:-1.5}"

tmux_bounded_probe() {
    local timeout_s="$1"
    shift
    [[ $# -gt 0 ]] || return 1

    # SELF-DEFENDING DEADLINE. An empty or malformed timeout makes the watchdog's
    # `sleep` fail INSTANTLY, so it SIGKILLs the probe before the probe can
    # answer — every call then returns empty and every window reads
    # "unavailable". That is a mass false-negative wearing the costume of a
    # working guard: the same "reports a verdict it could not actually reach"
    # shape _kb_tmux_bounded_probe documents for its own zselect fallback.
    #
    # Not hypothetical — MEASURED here: WINDOW_PROBE_TIMEOUT_S is a TOP-LEVEL
    # assignment, and scripts/tests/test-agent-panel-display.sh extracts only
    # FUNCTIONS, so under that harness the variable is unset and every probe
    # died instantly (17 failures, all of them "window never resolves").
    # Anything that reads this value from outside the full script hits the same
    # trap, so the default belongs HERE, not only at the assignment site.
    case "$timeout_s" in
        ''|*[!0-9.]*|*.*.*) timeout_s="1.5" ;;
        .) timeout_s="1.5" ;;
    esac

    local tmpfile
    tmpfile=$(mktemp "${TMPDIR:-/tmp}/lcars-panel-probe.XXXXXX" 2>/dev/null) || return 1

    "$@" >"$tmpfile" 2>/dev/null &
    local cmd_pid=$!

    ( sleep "$timeout_s" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null ) &
    local watchdog_pid=$!

    wait "$cmd_pid" 2>/dev/null
    local rc=$?

    kill -KILL "$watchdog_pid" 2>/dev/null
    wait "$watchdog_pid" 2>/dev/null

    cat "$tmpfile" 2>/dev/null
    rm -f "$tmpfile" 2>/dev/null
    return $rc
}

# ── STARTUP CALL: install_window_hook, AFTER its dependencies (XACA-1255-027) ─
#
# THE DEFECT THIS FIXES: this call used to sit immediately after
# install_window_hook's DEFINITION, ~35 lines above — which is before
# tmux_bounded_probe() and WINDOW_PROBE_TIMEOUT_S exist. A shell function is
# resolved at CALL time, so the readback line inside install_window_hook ran
# `tmux_bounded_probe` when no such command was defined: command-not-found,
# swallowed by the `2>/dev/null` inside the `$(...)` capture, readback empty,
# the case match fails, `return 1`. The startup VERIFICATION could therefore
# never succeed on its first call — dead code that reported failure regardless
# of whether the hook had actually installed.
#
# It stayed invisible because it SELF-CORRECTS: the poll loop calls
# install_window_hook again ~2s later, by which time everything is defined, and
# WINDOW_HOOK_INSTALLED latches. The only observable symptom was a ~2s window in
# which the script believed the hook was missing while it was in fact present.
#
# THIS IS THE SAME SHAPE THE TICKET ALREADY FIXED ELSEWHERE: a verification step
# that always fails, masked by a retry, reads identically to a verification step
# that works. The 60s refresh_active_window_file heartbeat masking the
# unverified hook (XACA-1255-022) was that shape; leaving this one in the same
# file would be a second instance of it.
#
# WHY HERE and not earlier: everything install_window_hook touches (TMUX_CMD,
# SESSION_CODE, WINDOW_HOOK_BODY, tmux_bounded_probe, WINDOW_PROBE_TIMEOUT_S) is
# defined above this line, and nothing between the old call site and here reads
# WINDOW_HOOK_INSTALLED. Keep this call BELOW tmux_bounded_probe; moving it back
# up silently restores the dead-code state.
install_window_hook || true

# ── WINDOW-FIELD VALIDATORS — BYTE-IDENTICAL TO kanban-helpers.sh (XACA-1255-028) ─
#
# These two function bodies are a VERBATIM COPY of kanban-helpers.sh's
# _kb_is_valid_window_index / _kb_is_valid_window_name. The copy exists because
# this script is standalone zsh with no kanban dependency: sourcing
# kanban-helpers.sh here would pull in the whole board/jq/lock machinery (and
# its own tmux probing) into a 2-second render loop, for two predicates.
#
# A COPY IS A DRIFT HAZARD, AND IT ALREADY DRIFTED. Before this change the panel
# did not have these functions at all — it inlined a "mirroring" check that
# ran `tr -d '[:space:]'` over the index and `tr -d '\r\n\t'` over the name
# FIRST, so the panel ACCEPTED " 5" and a tab-bearing name where
# kanban-helpers.sh REJECTS both. Two sites doing the same check differently is
# precisely the class XACA-1255-019 exists to remove, and a comment claiming
# they mirror each other is not a mechanism.
#
# THE MECHANISM: tests/test-xaca-1255-panel-hook-and-validators.sh extracts both
# definitions from both files and asserts they are byte-identical. Editing one
# without the other fails that suite loudly — it does not silently diverge.
# If you change either definition, change BOTH, in the same commit.
#
# Do NOT "improve" this copy in place (no whitespace tolerance, no
# normalisation). Normalising input before validating is what produced the
# divergence: it makes the panel answer a question the canonical validator was
# never asked.
_kb_is_valid_window_index() {
    [[ "${1-}" =~ ^[0-9]+$ ]]
}

_kb_is_valid_window_name() {
    local n="${1-}"
    [[ -n "$n" ]] || return 1
    case "$n" in
        *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    esac
    return 0
}

# ── WINDOW IDENTITY: ONE atomic, bounded, validated probe per render ───────
#
# TRAP (the load-bearing fact of this ticket): `tmux display-message -t
# <bad-session> -p '#I'` EXITS 0 and prints an EMPTY field — a failure that
# reads as a success. Verified 2026-09-16 on the academy socket: rc=0, output
# ''. Re-verified for the COMBINED format below on an isolated socket:
#     display-message -t no-such-session -p '#S\t#I\t#W'  ->  rc=0, out=$'\t\t'
# So the exit code is never the predicate; only the VALUE is.
#
# ATOMICITY (XACA-1255-019, same defect class as the kanban-helpers resolver):
# index and name used to be TWO separate `display-message` calls. A session
# dying between them yielded a REAL index beside an EMPTY name — and a caller
# that defaulted the name then minted a FABRICATED identity. One call cannot
# half-answer: either the target resolved and both fields are real, or it did
# not and both are empty. The name is taken as the remainder after the tab, so
# a window name containing colons or spaces survives intact.
#
# FORK BUDGET (XACA-1255-020): this used to be up to 5 blocking tmux forks per
# render (get_active_json, get_window_index, get_window_name, get_crew_avatars,
# plus ~2 more per 2s poll via compute_content_fingerprint). The cache below
# collapses that to ONE. It works because a subshell INHERITS its parent's
# variables: render_panel and the poll loop refresh the cache in the PARENT
# shell, so every `$(get_window_index)` subshell downstream reads the cached
# value and forks nothing. Cache writes made INSIDE a subshell are discarded,
# which is correct and harmless — they are never relied upon.
#
# With the cache invalid (its default, and the state every unit test runs in)
# each call probes exactly as before, so the zero-argument contract of
# get_window_index / get_window_name is unchanged.
WINDOW_ID_CACHE_VALID=0
WINDOW_ID_CACHE_OK=0
WINDOW_ID_CACHE_INDEX=""
WINDOW_ID_CACHE_NAME=""

# Mark the cached identity stale. Call in the PARENT shell before a render or
# poll iteration, never inside a subshell (the write would be discarded).
invalidate_window_identity() {
    WINDOW_ID_CACHE_VALID=0
}

# Perform the single bounded probe and populate the cache. Always returns 0;
# WINDOW_ID_CACHE_OK says whether the window actually resolved.
refresh_window_identity() {
    WINDOW_ID_CACHE_OK=0
    WINDOW_ID_CACHE_INDEX=""
    WINDOW_ID_CACHE_NAME=""
    WINDOW_ID_CACHE_VALID=1

    local raw idx nm
    # `${...:-1.5}`, NOT a bare "$WINDOW_PROBE_TIMEOUT_S" (XACA-1255-020).
    # WINDOW_PROBE_TIMEOUT_S is a TOP-LEVEL assignment; anything that loads only
    # the FUNCTIONS (scripts/tests/test-agent-panel-display.sh does exactly that)
    # leaves it unset, and under `set -u` — which that harness sets, and which
    # tests/test-kanban-helpers-nounset.sh exists to defend — a bare reference
    # ABORTS the subshell before tmux_bounded_probe's own default can apply.
    # MEASURED: 17 failures, every one presenting as "window never resolves"
    # rather than as an unbound-variable error, because the abort happened
    # inside a `$(...)` capture.
    raw=$(tmux_bounded_probe "${WINDOW_PROBE_TIMEOUT_S:-1.5}" \
        "${TMUX_CMD[@]}" display-message -t "$SESSION_CODE" -p '#I'$'\t''#W' 2>/dev/null) || raw=""
    # First line only; a multi-line answer is not a window identity.
    raw="${raw%%$'\n'*}"
    case "$raw" in
        *$'\t'*) ;;   # must carry the tab separator, else it is not our format
        *) return 0 ;;
    esac
    idx="${raw%%$'\t'*}"
    nm="${raw#*$'\t'}"
    # VALUE validation through the SHARED validator definitions above — not a
    # re-implementation of them, and deliberately with NO normalisation step in
    # front (XACA-1255-028). The `tr -d '[:space:]'` / `tr -d '\r\n\t'` scrub
    # that used to sit here is what made this site accept " 5" and a tab-bearing
    # name that kanban-helpers.sh rejects: stripping before validating answers a
    # different question than the canonical validator was asked.
    #
    # Both must pass or NEITHER field is published — that all-or-nothing rule
    # is what stops a half-resolved pane from pairing a real index with an
    # invented name.
    _kb_is_valid_window_index "$idx" || return 0
    _kb_is_valid_window_name "$nm" || return 0

    WINDOW_ID_CACHE_INDEX="$idx"
    WINDOW_ID_CACHE_NAME="$nm"
    WINDOW_ID_CACHE_OK=1
    return 0
}

# Live, session-scoped window index. Prints the index, or nothing at all.
# Returns 1 when the window cannot be resolved; callers must render an explicit
# unavailable state, not another window's data.
get_window_index() {
    [[ "${WINDOW_ID_CACHE_VALID:-0}" = "1" ]] || refresh_window_identity
    [[ "${WINDOW_ID_CACHE_OK:-0}" = "1" ]] || return 1
    echo "${WINDOW_ID_CACHE_INDEX:-}"
}

# Live, session-scoped window NAME — used to label the MISSION with the window
# it belongs to, so a chat sitting in a different window of the same session is
# never misled into reading it as its own.
get_window_name() {
    [[ "${WINDOW_ID_CACHE_VALID:-0}" = "1" ]] || refresh_window_identity
    [[ "${WINDOW_ID_CACHE_OK:-0}" = "1" ]] || return 1
    echo "${WINDOW_ID_CACHE_NAME:-}"
}

# Keep server.py's copy of the index truthful while this panel is running.
# The old code seeded the file ONLY when it was absent (defect B), so a stale
# value survived forever. Writing on change — and at least once a minute —
# means a stale mtime now unambiguously says "no panel is running for this
# session", which is what makes a reader-side staleness guard meaningful.
ACTIVE_WINDOW_FILE_REFRESHED=0
refresh_active_window_file() {
    local idx="$1"
    [[ "$idx" =~ ^[0-9]+$ ]] || return
    local now cur=""
    now=$(date +%s)
    [[ -f "$ACTIVE_WINDOW_FILE" ]] && cur=$(cat "$ACTIVE_WINDOW_FILE" 2>/dev/null | tr -d '[:space:]')
    if [[ "$cur" != "$idx" ]] || (( now - ACTIVE_WINDOW_FILE_REFRESHED >= 60 )); then
        echo "$idx" > "$ACTIVE_WINDOW_FILE" 2>/dev/null
        ACTIVE_WINDOW_FILE_REFRESHED=$now
    fi
}

# Get the JSON file for the currently active tmux window.
# NOTE the fallback: when the window is unresolvable, or that window has no
# agent JSON of its own, this still returns the session-level file so the
# IDENTITY block (avatar/developer/role) keeps rendering. That fallback is
# deliberately NOT trusted for the MISSION block — render_panel decides that
# separately via RENDER_WINDOW_TRUSTED (XACA-1255-006), because a fallback file
# belongs to whichever window last wrote it, which may not be this one.
get_active_json() {
    local win_idx
    win_idx=$(get_window_index) || win_idx=""
    if [[ -n "$win_idx" ]]; then
        local win_file="${JSON_BASE}-w${win_idx}.json"
        if [[ -f "$win_file" ]]; then
            echo "$win_file"
            return
        fi
    fi
    # Fallback to main session JSON
    echo "$JSON_FILE"
}

# Resolve the per-window subagent tracking file for a window index.
#
# XACA-1255: three call sites (get_crew_avatars, compute_content_fingerprint,
# and the poll loop) interpolated the index straight into this path. When tmux
# cannot resolve a window the index is EMPTY, and that built
# "lcars-subagents-<session>-w.json" — a path naming a window that cannot
# exist. It was harmless only because every use was an [[ -f ]] test that
# always failed; a malformed path that merely fails to MATCH is a coincidence,
# not a design, and any later use (a write, a glob, an error message) would
# act on nonsense. Prints nothing and returns non-zero when there is no window
# to name, mirroring the guard get_active_json() above already applies.
#
# The numeric test — not merely a non-empty one — matches get_window_index()'s
# own contract: anything that is not a run of digits is not a window index.
subagent_file_for_window() {
    local idx="$1"
    [[ "$idx" =~ ^[0-9]+$ ]] || return 1
    echo "${LCARS_TMP}lcars-subagents-${SESSION_CODE}-w${idx}.json"
}

# Read JSON field (uses RENDER_JSON_FILE set by render_panel)
json_field() {
    local jf="${RENDER_JSON_FILE:-$JSON_FILE}"
    [[ -f "$jf" ]] && jq -r ".$1 // empty" "$jf" 2>/dev/null
}

# Batch-read all panel fields in a single jq invocation.
# Returns one field per line (avoids zsh IFS collapse on consecutive tab delimiters
# which caused amb_handle to be empty when worktree was empty).
json_read_all() {
    local jf="${RENDER_JSON_FILE:-$JSON_FILE}"
    [[ -f "$jf" ]] || return
    jq -r '.team // "", .developer // "", .role // "", .location // "", .terminal // "", .terminal_desc // "", .theme // "", .avatar // "", .worktree // "", .amb_handle // ""' "$jf" 2>/dev/null
}

# Get the kanban board file path for this session
get_board_file() {
    local board_prefix="${SESSION_CODE%-*}"
    for search_dir in \
        "$HOME/dev-team/kanban" \
        "/Users/Shared/Development/Main Event/MainEventApp-iOS/kanban" \
        "/Users/Shared/Development/Main Event/MainEventApp-Android/kanban" \
        "/Users/Shared/Development/Main Event/MainEventApp-Functions/kanban" \
        "/Users/Shared/Development/Main Event/dev-team/kanban" \
        "/Users/Shared/Development/DNSFramework/kanban" \
        "/Users/Shared/Development/DoubleNode/Starwords/kanban" \
        "/Users/Shared/Development/DoubleNode/appPlanning/kanban" \
        "/Users/Shared/Development/DoubleNode/WorkStats/kanban" \
        "$HOME/finance/personal/kanban" \
        "$HOME/legal/coparenting/kanban" \
        "$HOME/medical/general/kanban" \
    ; do
        local candidate="${search_dir}/${board_prefix}-board.json"
        if [[ -f "$candidate" ]]; then
            echo "$candidate"
            return
        fi
    done
}

# Extract kanban info from board file via jq (returns JSON)
get_kanban_info() {
    local board_file="$1"
    local terminal_id="$2"   # e.g., "engineering"
    local window_name="$3"   # e.g., "scripts"
    [[ -z "$board_file" || ! -f "$board_file" ]] && return
    local window_id="${terminal_id}:${window_name}"
    jq -c --arg wid "$window_id" '
        (.activeWindows // []) as $wins |
        (.backlog // []) as $bl |
        ($wins | map(select(.id == $wid)) | first // null) as $aw |
        if $aw == null then {}
        else
            {task: ($aw.task // ""), win_status: ($aw.status // ""), work_mode: ($aw.workMode // "")} +
            (if $aw.workingOnId then
                ($bl | map(select(.id == $aw.workingOnId)) | first // null) as $item |
                if $item then {item_id: $item.id, item_title: $item.title, item_status: ($item.status // "")}
                else {}
                end
            else
                ($bl | map(
                    if .worktreeWindowId == $wid then
                        {item_id: .id, item_title: .title, item_status: (.status // "")}
                    elif ((.subitems // []) | map(select(.worktreeWindowId == $wid)) | length) > 0 then
                        (.subitems | map(select(.worktreeWindowId == $wid)) | first) as $sub |
                        {item_id: $sub.id, item_title: $sub.title, item_status: ($sub.status // "")}
                    else null
                    end
                ) | map(select(. != null)) | first // {})
            end)
        end
    ' "$board_file" 2>/dev/null || echo '{}'
}

# Read a field from kanban JSON result
kanban_field() {
    echo "$KANBAN_JSON" | jq -r ".$1 // empty" 2>/dev/null
}

# Get crew avatars from subagent tracking file (Task tool subagents spawned by this session)
# Supports both legacy format (["reno"]) and new expiry format ([{"type":"reno","expires":null}])
get_crew_avatars() {
    local win_idx=$(get_window_index)
    # No resolvable window means no subagent file to read (XACA-1255).
    local subagent_file
    subagent_file=$(subagent_file_for_window "$win_idx") || return
    [[ ! -f "$subagent_file" ]] && return

    # Skip stale files (>1 hour old = likely orphaned).
    # Long-running background test/review bots can run 10-30+ min, and the
    # file's mtime only updates when add/remove runs — so the 10-min cap we
    # used to have here would hide still-active bots (XACA-0170).
    local file_mtime=$(stat -f %m "$subagent_file" 2>/dev/null || echo 0)
    local file_age=$(( $(date +%s) - file_mtime ))
    (( file_age > 3600 )) && return

    # Extract unique agent types from tracking file
    # Handles both legacy string format and current object format
    jq -r '
        if type == "array" and length > 0 then
            map(if type == "string" then . elif type == "object" and .type then .type else empty end)
            | unique | if length > 0 then join(" ") else empty end
        else empty
        end
    ' "$subagent_file" 2>/dev/null
}

# Create composite crew avatar images (4 per row, rounded rectangle)
render_crew_strip() {
    local agents=("$@")
    local per_row=4
    local total=${#agents[@]}
    local row=0
    local idx=1  # zsh arrays are 1-indexed
    local size=40
    local radius=8
    local spacing=6

    if ! command -v magick &>/dev/null; then
        # Not a niche path: consumer hosts routinely lack ImageMagick, so the
        # crew strip is unconditionally absent there for a reason that has
        # nothing to do with avatars. Before this line that was invisible, and
        # an empty strip looked identical to a broken AVATARS_DIR -- exactly the
        # ambiguity XACA-1134-005 exists to remove.
        _panel_debug "crew strip: SKIPPED — no magick on PATH (crew strip cannot render without it); ${#agents[@]} agent(s) requested"
        return
    fi
    _panel_debug "crew strip: rendering ${#agents[@]} agent(s) from AVATARS_DIR='${AVATARS_DIR:-<empty>}'"

    # Clean up stale row strip files before regenerating.
    # Without this, shrinking the crew (e.g., 5→2 agents) leaves old r1.png on disk
    # and the cached display loop would show stale avatars below the current strip.
    # NOTE: Use (N) glob qualifier to avoid zsh "no matches found" error
    # when no strip files exist (zsh evaluates globs before the command runs)
    local stale_crew=(${LCARS_TMP}lcars-crew-${SESSION_CODE}-r*.png(N))
    (( ${#stale_crew[@]} )) && rm -f "${stale_crew[@]}"

    while (( idx <= total )); do
        local magick_args=()
        local row_count=0

        for (( i=idx; i <= total && i < idx+per_row; i++ )); do
            local agent="${agents[$i]}"
            # Glob across all team prefixes for this agent's avatar (prefer _panel.png)
            # XACA-2016 D8: per size tier, this team's pack first (render_panel's
            # $team), then the flat cross-team glob.
            local agent_files=()
            _panel_pack_asset "${team:-}" avatar_panel "$agent" && agent_files=("$_PANEL_PACK_HIT")
            [[ ${#agent_files[@]} -eq 0 ]] && agent_files=(${AVATARS_DIR}/*_${agent}_avatar_panel.png(N))
            [[ ${#agent_files[@]} -eq 0 ]] && _panel_pack_asset "${team:-}" avatar "$agent" && agent_files=("$_PANEL_PACK_HIT")
            [[ ${#agent_files[@]} -eq 0 ]] && agent_files=(${AVATARS_DIR}/*_${agent}_avatar.png(N))
            if [[ ${#agent_files[@]} -eq 0 ]]; then
                # The (N) nullglob makes this indistinguishable from "no crew"
                # without a log line -- report each individual miss by name.
                _panel_debug "crew strip: agent '${agent}' MISS — no *_${agent}_avatar[_panel].png under '${AVATARS_DIR:-<empty>}'"
                continue
            fi
            local agent_file="${agent_files[1]}"
            # Add spacer before each avatar after the first
            if (( row_count > 0 )); then
                magick_args+=(\( -size ${spacing}x${size} xc:none \))
            fi
            magick_args+=(\( "$agent_file" -resize ${size}x${size} \
                \( -size ${size}x${size} xc:black -fill white \
                   -draw "roundrectangle 0,0,$((size-1)),$((size-1)),${radius},${radius}" \) \
                -alpha off -compose CopyOpacity -composite \))
            ((row_count++))
        done

        if [[ $row_count -gt 0 ]]; then
            local crew_strip="${LCARS_TMP}lcars-crew-${SESSION_CODE}-r${row}.png"
            _panel_magick "crew strip" "${magick_args[@]}" +append PNG32:"$crew_strip"
            if [[ -f "$crew_strip" && -x "$IMGCAT" ]]; then
                _panel_debug "crew strip: row ${row} imgcat invoking (${row_count} avatar(s)) on $crew_strip"
                "$IMGCAT" -H 3 -W 100% "$crew_strip"
            elif _panel_debug_on; then
                _panel_debug "crew strip: row ${row} NOT displayed — strip exists=$([[ -f "$crew_strip" ]] && echo yes || echo no), IMGCAT executable=$([[ -x "$IMGCAT" ]] && echo yes || echo no)"
            fi
        fi

        (( idx += per_row ))
        (( row++ ))
    done
}

# Detect if this session is running in remote mode
is_remote_session() {
    # Check for port forward PID files for this session
    # NOTE: Use find instead of ls glob to avoid zsh "no matches found" error
    # when no .pid files exist (zsh evaluates globs before the command runs)
    local port_forward_count=$(find /tmp/lcars-port-forwards -name '*.pid' 2>/dev/null | wc -l)
    if [[ $port_forward_count -gt 0 ]]; then
        return 0  # Remote mode
    fi

    # Check for REMOTE_HOST environment variable
    if [[ -n "$REMOTE_HOST" ]]; then
        return 0  # Remote mode
    fi

    # Check for agent data sync process
    if [[ -f "/tmp/agent-data-sync-${SESSION_CODE}.pid" ]]; then
        local sync_pid=$(cat "/tmp/agent-data-sync-${SESSION_CODE}.pid" 2>/dev/null)
        if [[ -n "$sync_pid" ]] && ps -p "$sync_pid" > /dev/null 2>&1; then
            return 0  # Remote mode
        fi
    fi

    return 1  # Local mode
}

# Get remote host info if in remote mode
get_remote_host_info() {
    # Try to extract from sync PID filename or env var
    if [[ -n "$REMOTE_HOST" ]]; then
        echo "$REMOTE_HOST"
        return
    fi

    # Try to extract from port forward files
    local port_forward_file=$(find /tmp/lcars-port-forwards -name '*.pid' 2>/dev/null | head -1)
    if [[ -n "$port_forward_file" ]]; then
        # Extract hostname from filename pattern: hostname-port.pid
        local basename="${port_forward_file##*/}"
        local hostname="${basename%-*.pid}"
        echo "$hostname"
        return
    fi

    echo "remote"  # Generic fallback
}

# Compute a fingerprint of all data sources that feed the panel render.
# Uses stat (mtime+size) instead of full file reads — orders of magnitude cheaper.
# With 7+ teams × multiple panels polling every 2s, cat+md5 on 100KB kanban files
# was causing massive unnecessary I/O. stat syscalls cost almost nothing by comparison.
compute_content_fingerprint() {
    local active_json=$(get_active_json)
    local win_idx=$(get_window_index)
    # Empty when the window is unresolvable; the [[ -f ]] below then simply
    # contributes nothing to the fingerprint, as before (XACA-1255).
    local subagent_file
    subagent_file=$(subagent_file_for_window "$win_idx") || subagent_file=""
    local board_file=$(get_board_file)

    # Use stat (mtime+size) instead of full file reads — orders of magnitude cheaper
    local fp=""
    if [[ -f "$active_json" ]]; then
        fp+=$(stat -f "%m:%z" "$active_json" 2>/dev/null)
    fi
    fp+="|"
    if [[ -n "$board_file" && -f "$board_file" ]]; then
        fp+=$(stat -f "%m:%z" "$board_file" 2>/dev/null)
    fi
    fp+="|"
    if [[ -f "$subagent_file" ]]; then
        fp+=$(stat -f "%m:%z" "$subagent_file" 2>/dev/null)
    fi
    fp+="|${win_idx}"

    # AMB badge cache — only check every 5 minutes (not every 2s poll cycle).
    # Uses a timestamp file per-session instead of jq parsing on every cycle.
    # This prevents 30 panels × jq invocations every 2 seconds.
    fp+="|"
    local amb_ts_file="${LCARS_TMP}lcars-amb-fpcheck-${SESSION_CODE}"
    local now_epoch=$(date +%s)
    local last_amb_check=0
    [[ -f "$amb_ts_file" ]] && last_amb_check=$(cat "$amb_ts_file" 2>/dev/null)
    if (( now_epoch - last_amb_check >= 300 )); then
        echo "$now_epoch" > "$amb_ts_file"
        # Only now do the expensive AMB cache stat lookup
        local amb_cache_glob=(${LCARS_TMP}lcars-amb-*.json(N))
        for amb_f in "${amb_cache_glob[@]}"; do
            fp+=$(stat -f "%m:%z" "$amb_f" 2>/dev/null)
        done
    fi

    echo "$fp"
}

# Fetch AMB badges for an agent handle (cached with 5-min TTL)
# Uses curl -o to write directly to file (preserves emoji UTF-8 bytes)
# Returns "ok" if badges exist, empty string if none
get_amb_badges() {
    local handle="$1"
    [[ -z "$handle" ]] && return

    local cache_file="${LCARS_TMP}lcars-amb-${handle}.json"
    local cache_ttl=300  # 5 minutes

    # Check cache freshness
    if [[ -f "$cache_file" ]]; then
        local cache_mtime=$(stat -f %m "$cache_file" 2>/dev/null || echo 0)
        local cache_age=$(( $(date +%s) - cache_mtime ))
        if (( cache_age < cache_ttl )); then
            # Cache is fresh — check if it has badges
            local count=$(jq '[.data[]?] | length' "$cache_file" 2>/dev/null)
            [[ "$count" -gt 0 ]] 2>/dev/null && echo "ok"
            return
        fi
    fi

    # Fetch from AMB API — write directly to file (not through shell variable)
    local api_url="https://dev.agentbadges.com/api/v1/agents/${handle}/patches"
    local tmp_file="${cache_file}.tmp"
    curl -s --connect-timeout 5 --max-time 10 -o "$tmp_file" "$api_url" 2>/dev/null

    if [[ -f "$tmp_file" ]] && jq -e '.data' "$tmp_file" &>/dev/null; then
        mv "$tmp_file" "$cache_file"
        local count=$(jq '[.data[]?] | length' "$cache_file" 2>/dev/null)
        [[ "$count" -gt 0 ]] 2>/dev/null && echo "ok"
    else
        rm -f "$tmp_file"
        # API failed — use stale cache if available
        if [[ -f "$cache_file" ]]; then
            local count=$(jq '[.data[]?] | length' "$cache_file" 2>/dev/null)
            [[ "$count" -gt 0 ]] 2>/dev/null && echo "ok"
        fi
    fi
}

# Render AMB badge emojis as circular Twemoji badges via imgcat (2 rows max)
# Each badge: dark circle background (#1a1a2e) with Twemoji emoji centered inside
# Extracts emoji codepoints via Python, downloads Twemoji PNGs (cached forever),
# composites circular badges via ImageMagick (cached until badge data changes)
# Also writes badge names to ${LCARS_TMP}lcars-amb-names-<handle>.txt for label rendering
render_amb_badges() {
    local handle="$1"
    local cache_file="${LCARS_TMP}lcars-amb-${handle}.json"
    # Three separate silent returns below; each reports a DIFFERENT cause for
    # the same visible outcome (no badge strip), which is why they are logged
    # apart rather than as one message.
    if [[ ! -f "$cache_file" ]]; then
        _panel_debug "amb badges: SKIPPED — no cache file for handle '${handle}' ($cache_file)"
        return
    fi
    if ! command -v magick &>/dev/null; then
        _panel_debug "amb badges: SKIPPED — no magick on PATH (badge strip cannot render without it)"
        return
    fi
    if [[ ! -x "$IMGCAT" ]]; then
        _panel_debug "amb badges: SKIPPED — IMGCAT not executable ('${IMGCAT:-<empty>}')"
        return
    fi

    local twemoji_dir="/tmp/lcars-twemoji"
    local badge_dir="/tmp/lcars-twemoji/badges"
    # NOTE: twemoji_dir stays in /tmp/ — it's a shared emoji PNG cache across all teams
    mkdir -p "$twemoji_dir" "$badge_dir"

    # Extract emoji codepoints and badge names via Python
    # Reads file as bytes to handle both raw UTF-8 emoji and JSON surrogate pair escapes
    # Output format: codepoint<TAB>name (one per line)
    local codepoints=()
    local badge_names=()
    while IFS=$'\t' read -r cp bname; do
        [[ -n "$cp" ]] && codepoints+=("$cp") && badge_names+=("$bname")
    done < <(python3 - "$cache_file" <<'PYEOF'
import json, sys
with open(sys.argv[1], 'rb') as f:
    data = json.loads(f.read())
for p in data.get('data', [])[:10]:
    emoji = p.get('emoji', '')
    name = p.get('name', '')
    if not emoji:
        continue
    cps = [f'{ord(c):x}' for c in emoji if ord(c) != 0xfe0f]
    print(f"{'-'.join(cps)}\t{name}")
PYEOF
)

    # Write badge names to file for label rendering
    local names_file="${LCARS_TMP}lcars-amb-names-${handle}.txt"
    printf '%s\n' "${badge_names[@]}" > "$names_file"

    if [[ ${#codepoints[@]} -eq 0 ]]; then
        _panel_debug "amb badges: SKIPPED — cache parsed but yielded ZERO codepoints for '${handle}' (badge data empty or unparseable)"
        return
    fi

    local circle_size=46    # Outer circle diameter
    local emoji_size=18     # Emoji size inside circle
    local spacing=4         # Gap between badges
    local per_row=4         # Badges per row

    # Build circular badge for each codepoint (cached per-emoji)
    local badge_files=()
    for cp in "${codepoints[@]}"; do
        local png_file="${twemoji_dir}/${cp}.png"
        local badge_file="${badge_dir}/${cp}.png"

        # Download Twemoji PNG if not cached
        if [[ ! -f "$png_file" ]]; then
            curl -s --connect-timeout 3 --max-time 5 \
                "https://cdn.jsdelivr.net/gh/twitter/twemoji@14.0.2/assets/72x72/${cp}.png" \
                -o "$png_file" 2>/dev/null
            if [[ ! -f "$png_file" ]] || ! file "$png_file" 2>/dev/null | grep -q PNG; then
                rm -f "$png_file" 2>/dev/null
                continue
            fi
        fi

        # Create circular badge if not cached (or if source emoji PNG is newer)
        if [[ ! -f "$badge_file" || "$png_file" -nt "$badge_file" ]]; then
            local half=$((circle_size / 2))
            _panel_magick "amb badges" \
                \( -size ${circle_size}x${circle_size} xc:'#1a1a2e' \
                   -fill '#2a2a3e' -stroke '#3a3a5e' -strokewidth 1 \
                   -draw "circle ${half},${half} ${half},1" \) \
                \( "$png_file" -resize ${emoji_size}x${emoji_size} \) \
                -gravity center -composite \
                \( -size ${circle_size}x${circle_size} xc:black -fill white \
                   -draw "circle ${half},${half} ${half},0" \) \
                -alpha off -compose CopyOpacity -composite \
                PNG32:"$badge_file" || continue
        fi

        badge_files+=("$badge_file")
    done

    if [[ ${#badge_files[@]} -eq 0 ]]; then
        _panel_debug "amb badges: SKIPPED — ${#codepoints[@]} codepoint(s) resolved but ZERO badge images were built (twemoji fetch or magick composite failed)"
        return
    fi

    # Composite badges into row strips (up to 2 rows)

    local total=${#badge_files[@]}
    local row=0
    local idx=1  # zsh arrays are 1-indexed

    while (( idx <= total && row < 2 )); do
        local magick_args=()
        local row_count=0

        for (( i=idx; i <= total && i < idx+per_row; i++ )); do
            if (( row_count > 0 )); then
                magick_args+=(\( -size ${spacing}x${circle_size} xc:none \))
            fi
            magick_args+=(\( "${badge_files[$i]}" \))
            ((row_count++))
        done

        if [[ $row_count -gt 0 ]]; then
            local strip_file="${LCARS_TMP}lcars-amb-strip-${handle}-r${row}.png"
            _panel_magick "amb badges" "${magick_args[@]}" +append PNG32:"$strip_file"
            if [[ -f "$strip_file" ]]; then
                _panel_debug "amb badges: row ${row} strip built (${row_count} badge(s)) -> $strip_file"
            else
                _panel_debug "amb badges: row ${row} strip NOT built — magick composite produced no output ($strip_file)"
            fi
        fi

        (( idx += per_row ))
        (( row++ ))
    done
}

# Format relative timestamp from an epoch file
# Usage: format_relative_time <epoch_file> <label>
# Example output: "heartbeat 5m ago" or "last ping 2h ago"
format_relative_time() {
    local ts_file="$1"
    local label="$2"
    [[ ! -f "$ts_file" ]] && return

    local epoch=$(cat "$ts_file" 2>/dev/null)
    [[ -z "$epoch" || "$epoch" == "0" ]] && return

    local now_epoch=$(date +%s)
    local diff=$(( now_epoch - epoch ))

    if (( diff < 60 )); then
        echo "${label} just now"
    elif (( diff < 3600 )); then
        echo "${label} $(( diff / 60 ))m ago"
    elif (( diff < 86400 )); then
        echo "${label} $(( diff / 3600 ))h ago"
    else
        echo "${label} $(( diff / 86400 ))d ago"
    fi
}

# Format last heartbeat time (written by kanban-hook.py PostToolUse)
get_amb_last_heartbeat_display() {
    local handle="$1"
    format_relative_time "$HOME/.claude/.last_heartbeat_time_${handle}" "heartbeat"
}

# Format last ping time (written by amb-ping-timestamp.sh)
get_amb_last_ping_display() {
    local handle="$1"
    format_relative_time "$HOME/.claude/.last_ping_time_${handle}" "last ping"
}

# ═══════════════════════════════════════════════════════════════════════
# CC-USAGE INDICATOR (XACA-0243 terminal port)
# Renders 2 lines at the top of every agent panel:
#   Line 1: [5H · 19% · GREEN]      (band-coloured) or [5H · OFFLINE]
#   Line 2: ▓▓▓▓▓░░░░░░░░░░░ 19%   (text-mode progress bar)
# Cached via tmp file with 30s TTL so we don't curl on every panel render.
# Resolves the team's LCARS port by walking SESSION_CODE prefixes longest
# to shortest until a matching ${prefix}-lcars.port file is found.
# ═══════════════════════════════════════════════════════════════════════
# Compose a "dimmed" SGR sequence by prefixing the dim attribute to a base
# color. Inputs are ANSI escape strings (e.g. "$GREEN"); standard terminals
# stack SGR attributes within a single sequence boundary.
dim_color() {
    printf '%b' "${DIM}$1"
}

get_team_lcars_port() {
    local prefix="$1"
    while [[ "$prefix" == *-* ]]; do
        prefix="${prefix%-*}"
        local port_file="${AITEAMFORGE_DIR:-$HOME/dev-team}/lcars-ports/${prefix}-lcars.port"
        if [[ -f "$port_file" ]]; then
            tr -d '[:space:]' < "$port_file"
            return 0
        fi
    done
    return 1
}

render_usage_indicator() {
    local cache_file="${LCARS_TMP}lcars-usage-panel-${SESSION_CODE}.txt"
    local now=$(date +%s)
    local needs_fetch=true
    if [[ -f "$cache_file" ]]; then
        local cache_mtime=$(stat -f %m "$cache_file" 2>/dev/null || echo 0)
        local cache_age=$(( now - cache_mtime ))
        (( cache_age < 30 )) && needs_fetch=false
    fi

    if [[ "$needs_fetch" == "true" ]]; then
        local port
        port=$(get_team_lcars_port "$SESSION_CODE") || return 0
        # ok|stale|stale_age|band|pct  — '|' separator, 'ERR' on any failure
        local resp
        resp=$(curl -s -m 2 "http://localhost:${port}/api/usage/current" 2>/dev/null) || resp=""
        if [[ -z "$resp" ]]; then
            printf 'ERR' > "$cache_file"
        else
            printf '%s' "$resp" | jq -r '
                ((.ok // false) | tostring) + "|" +
                ((.stale // false) | tostring) + "|" +
                ((.stale_age_seconds // 0) | tostring) + "|" +
                (.current.band // "NONE") + "|" +
                ((.current.used_pct_of_cap // 0) | tostring)
            ' > "$cache_file" 2>/dev/null || printf 'ERR' > "$cache_file"
        fi
    fi

    local cached
    cached=$(<"$cache_file")
    [[ -z "$cached" || "$cached" == "ERR" ]] && return 0

    local ok stale stale_age band pct
    IFS='|' read -r ok stale stale_age band pct <<< "$cached"

    # Pick band colour
    local band_color="$GRAY"
    case "$band" in
        GREEN)   band_color="$GREEN" ;;
        AMBER)   band_color="$ORANGE" ;;
        RED)     band_color="$RED" ;;
        UNKNOWN) band_color="$GOLD" ;;
        NONE|*)  band_color="$GRAY" ;;
    esac

    local pct_int=${pct%%.*}
    [[ -z "$pct_int" ]] && pct_int=0

    # Line 1: status label
    local label
    if [[ "$ok" != "true" ]]; then
        label="[5H · OFFLINE]"
        band_color=$(dim_color "$GRAY")
    elif [[ "$stale" == "true" ]]; then
        # Promote stale_age to h/m if > 60s
        local age_str
        if (( stale_age < 60 )); then
            age_str="${stale_age}s"
        elif (( stale_age < 3600 )); then
            age_str="$(( stale_age / 60 ))m"
        elif (( stale_age < 86400 )); then
            age_str="$(( stale_age / 3600 ))h"
        else
            age_str="$(( stale_age / 86400 ))d"
        fi
        label="[5H · STALE ${age_str}]"
        band_color=$(dim_color "$band_color")
    else
        label="[5H · ${pct_int}% · ${band}]"
    fi
    printf "%b%s%b\n" "$band_color" "$label" "$RESET"

    # Line 2: text-mode progress bar (only when ok and not offline; show empty on offline)
    if [[ "$ok" == "true" && "$band" != "NONE" ]]; then
        local bar_width=20
        local filled=$(( pct_int * bar_width / 100 ))
        (( filled > bar_width )) && filled=$bar_width
        (( filled < 0 )) && filled=0
        local empty=$(( bar_width - filled ))
        local bar=""
        local i
        for (( i=0; i<filled; i++ )); do bar+="▓"; done
        for (( i=0; i<empty; i++ )); do bar+="░"; done
        printf "%b%s%b %b%d%%%b\n" "$band_color" "$bar" "$RESET" "$DIM" "$pct_int" "$RESET"
    fi
}

render_panel() {
    # Clear screen + scrollback buffer (needed to wipe iTerm2 inline images)
    printf '\033[H\033[2J\033[3J'

    # ONE tmux probe for the whole render (XACA-1255-020). Done HERE, in the
    # parent shell, so every `$(...)` subshell below — get_active_json,
    # get_window_index, get_window_name, get_crew_avatars — inherits the result
    # and forks no tmux of its own. Previously each of those probed
    # independently: up to 5 blocking, unbounded tmux calls per render.
    invalidate_window_identity
    refresh_window_identity

    # Resolve which JSON file to read (window-specific or fallback)
    RENDER_JSON_FILE=$(get_active_json)

    # Resolve window identity LIVE from tmux, scoped to this panel's own
    # session (XACA-1255). RENDER_WINDOW_TRUSTED is true only when tmux gave us
    # a real window index AND the JSON we are about to read is that window's
    # OWN file. Anything else — tmux unreachable, session gone, a remote panel
    # with no local tmux, or a resolved window that has no agent JSON yet —
    # means we do not know whose mission this is, and the MISSION block must
    # say so rather than confidently render some other window's kanban item.
    RENDER_WINDOW_INDEX=$(get_window_index) || RENDER_WINDOW_INDEX=""
    RENDER_WINDOW_NAME=$(get_window_name) || RENDER_WINDOW_NAME=""
    if [[ -n "$RENDER_WINDOW_INDEX" && "$RENDER_JSON_FILE" == "${JSON_BASE}-w${RENDER_WINDOW_INDEX}.json" ]]; then
        RENDER_WINDOW_TRUSTED=true
    else
        RENDER_WINDOW_TRUSTED=false
    fi
    refresh_active_window_file "$RENDER_WINDOW_INDEX"

    # Detect remote mode and show waiting message if data not synced yet
    local is_remote=false
    local remote_host=""
    if is_remote_session; then
        is_remote=true
        remote_host=$(get_remote_host_info)
    fi

    if [[ ! -f "$RENDER_JSON_FILE" ]]; then
        echo ""
        if [[ "$is_remote" == "true" ]]; then
            echo "${DIM}  Awaiting${RESET}"
            echo "${DIM}  remote data...${RESET}"
            echo ""
            echo "${GRAY}Connecting to${RESET}"
            echo "${WHITE}${remote_host}${RESET}"
        else
            echo "${DIM}  Awaiting${RESET}"
            echo "${DIM}  agent...${RESET}"
        fi
        return
    fi

    # Batch-read all fields in ONE jq invocation (one field per line avoids zsh IFS tab collapse)
    local team developer role location terminal_name terminal_desc theme avatar worktree amb_handle
    local panel_data
    panel_data=$(json_read_all)
    if [[ -n "$panel_data" ]]; then
        {
            read -r team
            read -r developer
            read -r role
            read -r location
            read -r terminal_name
            read -r terminal_desc
            read -r theme
            read -r avatar
            read -r worktree
            read -r amb_handle
        } <<< "$panel_data"
    fi

    local TC=$(get_theme_color "$theme")

    # ═══════════════════════════════════════
    # CC-USAGE INDICATOR (XACA-0243)
    # 2 lines at the top: status label + progress bar.
    # No-op if the team's LCARS server isn't reachable or has no /api/usage/current.
    # ═══════════════════════════════════════
    render_usage_indicator
    echo ""

    # ═══════════════════════════════════════
    # UPPER SECTION: Avatar + Developer Info
    # ═══════════════════════════════════════

    # Display avatar image via imgcat (rounded corners)
    # Use pre-generated _panel.png (200x200) with fallback to full _avatar.png
    local avatar_panel="${AVATARS_DIR}/${team}_${avatar}_avatar_panel.png"
    local avatar_file="${avatar_panel}"
    # XACA-2016 D8: per size tier, the team's pack first, then the flat file.
    # (Panel tier before full tier keeps today's pre-made 200px panels for
    # every crew whose pack holds no panel.)
    if _panel_pack_asset "$team" avatar_panel "$avatar"; then
        avatar_file="$_PANEL_PACK_HIT"
    elif [[ ! -f "$avatar_file" ]]; then
        if _panel_pack_asset "$team" avatar "$avatar"; then
            avatar_file="$_PANEL_PACK_HIT"
        else
            avatar_file="${AVATARS_DIR}/${team}_${avatar}_avatar.png"
        fi
    fi
    # Guarded: the $(...) below would fork subshells on every poll otherwise.
    if _panel_debug_on; then
        _panel_debug "avatar: lookup AVATARS_DIR='${AVATARS_DIR:-<empty>}' team='$team' avatar='$avatar' tried='$avatar_panel' found=$([[ -f "$avatar_file" ]] && echo "yes ($avatar_file)" || echo no) IMGCAT=$([[ -x "$IMGCAT" ]] && echo "${IMGCAT} (executable)" || echo "${IMGCAT:-<empty>} (not executable)")"
    fi
    # Tracks whether anything was actually painted, so the fallback below fires
    # for EVERY way this block can render nothing -- not just a missing file,
    # but also a magick rounding that silently produced no output. Those failed
    # identically to the user before: a blank hole where the avatar belongs.
    local avatar_rendered=false
    if [[ -f "$avatar_file" && -x "$IMGCAT" ]]; then
        local rounded_file="${LCARS_TMP}lcars-avatar-${SESSION_CODE}-${avatar}-rounded.png"
        if command -v magick &>/dev/null; then
            # Cache: only run magick if cached file doesn't exist or source is newer
            # `! _panel_image_usable` is the XACA-1138 addition: without it a
            # truncated/corrupt cached file satisfies -f, magick is skipped, and
            # the bad file is painted on EVERY render until the SOURCE mtime
            # changes -- it never self-heals.
            # Memoised (PR #843 review): the usable-check costs 27-124ms per
            # call (six subprocesses -- head/tail each through od and tr; four
            # independent measurements on this box spanned that range, so treat
            # it as load-dependent, not a constant -- an earlier revision of
            # this comment said 27-49ms, which excluded the slowest two). The common
            # valid-cache path used to pay it TWICE per site: with the logo
            # block that is ~110-195ms of forking on every render. Evaluate it
            # once here, reuse the verdict below, and re-check only when magick
            # actually ran and could have changed the file -- measured 2 calls
            # -> 1 per site on a warm valid cache.
            local _rounded_ok=false
            if [[ -f "$rounded_file" && ! "$avatar_file" -nt "$rounded_file" ]] && _panel_image_usable "$rounded_file"; then
                _rounded_ok=true
            fi
            if [[ "${_rounded_ok}" != "true" ]]; then
                _panel_magick "avatar" "$avatar_file" \
                    $([[ "$avatar_file" != *_panel.png ]] && echo "-resize 200x200") \
                    \( -size 200x200 xc:black -fill white \
                       -draw "roundrectangle 0,0,199,199,30,30" \) \
                    -alpha off -compose CopyOpacity -composite \
                    PNG32:"$rounded_file"
                # magick ran and may have produced a new file -- this is the
                # ONLY case that needs a second look.
                _panel_image_usable "$rounded_file" && _rounded_ok=true
            fi
            if [[ "${_rounded_ok}" == "true" ]]; then
                _panel_debug "avatar: imgcat invoking on rounded $rounded_file"
                "$IMGCAT" -W 100% -H 12 "$rounded_file"
                avatar_rendered=true
            else
                # Rounding produced NO OUTPUT FILE. Before XACA-1138 this arm
                # displayed NOTHING -- yet a displayable raw file is often
                # sitting right here, and the no-magick branch below proves it
                # paints fine. Degrade to square corners, not to a blank hole.
                #
                # Which causes actually land here, measured:
                #   magick error / unwritable $LCARS_TMP -> no file at all, so
                #     the fallback fires and paints the raw image. Fixed.
                #   corrupt source PNG -> magick fails, so we DO reach here,
                #     but the raw source is itself the broken file.
                #     _panel_image_usable rejects it and the placeholder fires
                #     instead of imgcat painting garbage.
                #   disk full -> magick leaves a TRUNCATED file (measured under
                #     `ulimit -f 8`: rc=25, 4096 bytes, valid signature, no
                #     IEND). The cache guard's usability check rejects it, so
                #     magick RE-RUNS rather than the corrupt file being painted
                #     forever; if the disk is still full the retry truncates
                #     again, this arm is reached, and the raw source paints.
                #
                # Residual gap: the guard checks the PNG signature and the IEND
                # terminator, so it catches truncation and wrong-type, but not
                # arbitrary corruption in the MIDDLE of an otherwise
                # well-formed file. `magick identify` would catch that and is
                # too expensive for a polling render loop.
                if _panel_image_usable "$avatar_file"; then
                    _panel_debug "avatar: magick rounding produced no output file ($rounded_file) — falling back to raw $avatar_file"
                    "$IMGCAT" -W 100% -H 12 "$avatar_file"
                    # Must be set here too, or the placeholder below prints
                    # UNDERNEATH the avatar we just successfully painted.
                    avatar_rendered=true
                else
                    # Raw source is empty or not a PNG -- painting it would show
                    # nothing while suppressing the placeholder. Leave
                    # avatar_rendered=false so the operator gets the explicit
                    # degraded state instead of an unexplained blank.
                    _panel_debug "avatar: magick rounding produced no output file ($rounded_file) AND raw $avatar_file is empty/not-a-PNG — showing placeholder"
                fi
            fi
        else
            _panel_debug "avatar: imgcat invoking on raw $avatar_file (no magick on PATH, skipping rounding)"
            "$IMGCAT" -W 100% -H 12 "$avatar_file"
            avatar_rendered=true
        fi
    else
        if _panel_debug_on; then
            _panel_debug "avatar: imgcat SKIPPED entire block — avatar_file exists=$([[ -f "$avatar_file" ]] && echo yes || echo no), IMGCAT executable=$([[ -x "$IMGCAT" ]] && echo yes || echo no)"
        fi
    fi
    # Visible degraded state (XACA-1134, UX finding 1). Previously the panel
    # rendered NOTHING here -- a blank gap indistinguishable from a panel that
    # simply has no avatar, which is how this defect survived unreported for
    # months across all 11 teams. Matches the file's existing missing-data
    # convention (the ${DIM} "Awaiting"/"agent..." block above).
    # Shown only where an image is genuinely EXPECTED: the avatar is the panel's
    # primary identity affordance and every agent has one. Deliberately NOT
    # applied to the crew strip or AMB badges, where absence is a legitimate
    # state (no other agents online; agent not registered with AMB) and a
    # placeholder would cry wolf on a healthy panel.
    # One dim indented line, no brackets (XACA-1138-022: "Avatar unavailable"
    # is 18 chars, 20 with the indent, so it fits TARGET_COLS=30 and the earlier
    # two-line split needlessly separated the noun from its predicate). An
    # earlier revision split "[avatar unavailable]" across a break, leaving an
    # unclosed "[avatar" alone on a line -- punctuation used nowhere else here.
    # On a component whose whole job is to signal a glitch, looking like one is
    # a bad failure mode.
    if [[ "$avatar_rendered" != "true" ]]; then
        echo "${DIM}  Avatar unavailable${RESET}"
    fi

    echo ""
    print_wrapped "$developer" "${TC}${BOLD}" "${RESET}"
    print_wrapped "$role" "${TC}" "${RESET}"

    # AMB badges (optional — only for registered agents)
    # Renders as Twemoji circular badge strips via imgcat (terminal font lacks emoji glyphs)
    # Up to 2 rows of 4 badges each (per_row=4), cached at 3 tiers (emoji PNG, badge circle, row strip)
    # PERF: API fetch (curl/jq/python3/magick) only runs every 5 min, not every render.
    if [[ -n "$amb_handle" ]]; then
        # Throttled fetch: only call the AMB API every 5 minutes per handle.
        # The cache file mtime acts as the throttle — get_amb_badges() already checks TTL,
        # but we avoid even calling it (and its jq/stat overhead) unless TTL has expired.
        local cache_file="${LCARS_TMP}lcars-amb-${amb_handle}.json"
        local amb_needs_fetch=false
        if [[ ! -f "$cache_file" ]]; then
            amb_needs_fetch=true
        else
            local cache_mtime=$(stat -f %m "$cache_file" 2>/dev/null || echo 0)
            local cache_age=$(( $(date +%s) - cache_mtime ))
            (( cache_age >= 300 )) && amb_needs_fetch=true
        fi
        if [[ "$amb_needs_fetch" == "true" ]]; then
            get_amb_badges "$amb_handle" > /dev/null
        fi

        echo ""
        echo "${GRAY}@${amb_handle}${RESET}"
        local hb_display=$(get_amb_last_heartbeat_display "$amb_handle")
        [[ -n "$hb_display" ]] && echo "${DIM}${hb_display}${RESET}"
        local ping_display=$(get_amb_last_ping_display "$amb_handle")
        [[ -n "$ping_display" ]] && echo "${DIM}${ping_display}${RESET}"
        # Render badge row strips (cached — only regenerated when badge data changes)
        if [[ -f "$cache_file" ]]; then
            # Check staleness: regenerate if badge data is newer than row-0 strip,
            # or if names file is missing (needed for label rendering)
            local r0_strip="${LCARS_TMP}lcars-amb-strip-${amb_handle}-r0.png"
            local names_file="${LCARS_TMP}lcars-amb-names-${amb_handle}.txt"
            local r0_strip_mtime=$(stat -f %m "$r0_strip" 2>/dev/null || echo 0)
            local cache_data_mtime=$(stat -f %m "$cache_file" 2>/dev/null || echo 0)
            if [[ ! -f "$r0_strip" || ! -f "$names_file" || "$cache_data_mtime" -gt "$r0_strip_mtime" ]]; then
                render_amb_badges "$amb_handle"
            fi
            # Display badge image rows
            for row_idx in 0 1; do
                local row_strip="${LCARS_TMP}lcars-amb-strip-${amb_handle}-r${row_idx}.png"
                if [[ -f "$row_strip" && -x "$IMGCAT" ]]; then
                    _panel_debug "amb badges: row ${row_idx} imgcat invoking on $row_strip"
                    "$IMGCAT" -H 3 -W 100% "$row_strip"
                elif _panel_debug_on; then
                    # Row 1 is legitimately absent when the agent has <=4 badges
                    # (per_row=4), and this message is BYTE-IDENTICAL in that case
                    # and in a genuine build failure -- it reports only whether the
                    # strip file and $IMGCAT were present, never which condition
                    # failed. Telling them apart means noticing the ABSENCE of the
                    # "row N strip NOT built" line from the build phase, which on a
                    # cached render is never emitted either. Do not restate the old
                    # claim that this is self-distinguishing (XACA-1138-010).
                    _panel_debug "amb badges: row ${row_idx} NOT displayed — strip exists=$([[ -f "$row_strip" ]] && echo yes || echo no), IMGCAT executable=$([[ -x "$IMGCAT" ]] && echo yes || echo no)"
                fi
            done
            # List all badge names as individual lines below the images
            if [[ -f "$names_file" ]]; then
                while IFS= read -r bname; do
                    [[ -n "$bname" ]] && echo "${DIM}${bname}${RESET}"
                done < "$names_file"
            fi
        fi
    fi

    # ═══════════════════════════════════════
    # DIVIDER
    # ═══════════════════════════════════════
    echo ""
    echo "${TC}━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
    echo ""

    # ═══════════════════════════════════════
    # LOWER SECTION: Terminal Logo + Station
    # ═══════════════════════════════════════

    # Derive terminal logo from session code with fallback chain
    # Try _panel.png first, then fall back to full _logo.png
    # Full match: academy-engineering → academy_engineering_logo_panel.png
    # Team + last part: freelance-acme-starwords-command → freelance_command_logo_panel.png
    local logo_file=""
    # XACA-2016 D8: the team's pack first in each size tier. The pack's
    # terminal id is the session code after "<team>-" (dashes as
    # underscores), else its last segment; legacy logo names are accepted
    # (stellar_cartography -> stellar).
    local _logo_term="" _logo_last="${SESSION_CODE##*-}" _logo_kind="" _logo_name=""
    if [[ -n "${team:-}" && "$SESSION_CODE" == "${team}-"* ]]; then
        _logo_term="${SESSION_CODE#"${team}"-}"
        _logo_term="${_logo_term//-/_}"
    fi
    [[ "$_logo_last" == "$_logo_term" ]] && _logo_last=""
    for suffix in "_logo_panel.png" "_logo.png"; do
        _logo_kind="${suffix#_}"
        _logo_kind="${_logo_kind%.png}"
        for _logo_name in "$_logo_term" "$_logo_last"; do
            [[ -n "$_logo_name" ]] || continue
            if _panel_pack_asset "${team:-}" "$_logo_kind" "$_logo_name"; then
                logo_file="$_PANEL_PACK_HIT"
                break
            fi
        done
        [[ -n "$logo_file" ]] && break
        # Try full match
        local candidate="${AVATARS_DIR}/${SESSION_CODE//-/_}${suffix}"
        if [[ -f "$candidate" ]]; then
            logo_file="$candidate"
            break
        fi
        # Try team + last segment
        local team_prefix="${SESSION_CODE%%-*}"
        local last_part="${SESSION_CODE##*-}"
        candidate="${AVATARS_DIR}/${team_prefix}_${last_part}${suffix}"
        if [[ -f "$candidate" ]]; then
            logo_file="$candidate"
            break
        fi
        # Try globbing for partial match
        local term_part="${SESSION_CODE#*-}"
        term_part="${term_part//-/_}"
        local glob_match=(${AVATARS_DIR}/${team_prefix}_${term_part}*${suffix}(N[1]))
        if [[ -n "$glob_match" ]]; then
            logo_file="$glob_match"
            break
        fi
    done
    # The loop above tries three name shapes across two suffixes and falls
    # through silently when all six miss -- report which way it ended.
    if _panel_debug_on; then
        _panel_debug "terminal logo: AVATARS_DIR='${AVATARS_DIR:-<empty>}' session='$SESSION_CODE' -> $([[ -f "$logo_file" ]] && echo "matched $logo_file" || echo "NO MATCH (tried full/team+last/glob shapes for _logo_panel.png and _logo.png)")"
    fi
    # Mirrors avatar_rendered. Scoped deliberately: only a logo that was FOUND
    # but could not be painted is worth reporting. A session with no logo is
    # normal, and the terminal name/description print beneath either way, so a
    # placeholder for the absent case would cry wolf (XACA-1138-021).
    local logo_rendered=false
    if [[ -f "$logo_file" && -x "$IMGCAT" ]]; then
        local rounded_logo="${LCARS_TMP}lcars-termlogo-${SESSION_CODE}-rounded.png"
        if command -v magick &>/dev/null; then
            # Cache: only run magick if cached file doesn't exist or source is newer
            # `! _panel_image_usable` is the XACA-1138 addition: without it a
            # truncated/corrupt cached file satisfies -f, magick is skipped, and
            # the bad file is painted on EVERY render until the SOURCE mtime
            # changes -- it never self-heals.
            # Memoised (PR #843 review): the usable-check costs 27-124ms per
            # call (six subprocesses -- head/tail each through od and tr; four
            # independent measurements on this box spanned that range, so treat
            # it as load-dependent, not a constant -- an earlier revision of
            # this comment said 27-49ms, which excluded the slowest two). The common
            # valid-cache path used to pay it TWICE per site: with the logo
            # block that is ~110-195ms of forking on every render. Evaluate it
            # once here, reuse the verdict below, and re-check only when magick
            # actually ran and could have changed the file -- measured 2 calls
            # -> 1 per site on a warm valid cache.
            local _logo_ok=false
            if [[ -f "$rounded_logo" && ! "$logo_file" -nt "$rounded_logo" ]] && _panel_image_usable "$rounded_logo"; then
                _logo_ok=true
            fi
            if [[ "${_logo_ok}" != "true" ]]; then
                _panel_magick "terminal logo" "$logo_file" \
                    $([[ "$logo_file" != *_panel.png ]] && echo "-resize 200x200") \
                    \( -size 200x200 xc:black -fill white \
                       -draw "circle 100,100 100,0" \) \
                    -alpha off -compose CopyOpacity -composite \
                    PNG32:"$rounded_logo"
                # magick ran and may have produced a new file -- this is the
                # ONLY case that needs a second look.
                _panel_image_usable "$rounded_logo" && _logo_ok=true
            fi
            if [[ "${_logo_ok}" == "true" ]]; then
                _panel_debug "terminal logo: imgcat invoking on rounded logo $rounded_logo"
                "$IMGCAT" -W 100% -H 10 "$rounded_logo"
                logo_rendered=true
            else
                # Same raw fallback as the avatar block above (XACA-1138). This
                # site was the worse of the two: no rendered-flag and no
                # placeholder, so a rounding failure degraded to total silence.
                if _panel_image_usable "$logo_file"; then
                    _panel_debug "terminal logo: magick rounding produced no output file ($rounded_logo) — falling back to raw logo $logo_file"
                    "$IMGCAT" -W 100% -H 10 "$logo_file"
                    logo_rendered=true
                else
                    _panel_debug "terminal logo: magick rounding produced no output file ($rounded_logo) AND raw $logo_file is empty/not-a-PNG — nothing to paint"
                fi
            fi
        else
            _panel_debug "terminal logo: imgcat invoking on raw logo $logo_file (no magick on PATH)"
            "$IMGCAT" -W 100% -H 10 "$logo_file"
            logo_rendered=true
        fi
    elif _panel_debug_on; then
        _panel_debug "terminal logo: NOT displayed — logo_file exists=$([[ -f "$logo_file" ]] && echo yes || echo no), IMGCAT executable=$([[ -x "$IMGCAT" ]] && echo yes || echo no)"
    fi
    # Degraded state for the logo, deliberately narrower than the avatar's
    # (XACA-1138-021). The guard is `-f "$logo_file"`, NOT just !logo_rendered:
    # a session with no logo art is a perfectly normal state and must stay
    # silent, or every logo-less terminal grows a permanent warning. This fires
    # only when a logo WAS found and still could not be painted -- previously
    # the one failure on this panel that produced no output of any kind.
    if [[ "$logo_rendered" != "true" && -f "$logo_file" ]]; then
        echo "${DIM}  Logo unavailable${RESET}"
    fi

    echo ""
    # SESSION-scoped vs WINDOW-scoped identity (XACA-1255-015).
    #
    # team / developer / role / location / avatar / amb_handle are valid for the
    # whole tmux session and stay CORRECT even when the window is unresolved, so
    # they render normally in every state -- a degraded panel is still a panel.
    #
    # terminal_name / terminal_desc are WINDOW-scoped. When RENDER_WINDOW_TRUSTED
    # is false they describe whichever window last wrote the session-level
    # fallback file, which may not be this one. Printing them in WHITE BOLD there
    # made the panel contradict itself: full confidence directly above a MISSION
    # block saying it cannot resolve that very window -- with the confident half
    # on top, which is what the eye hits first.
    #
    # They are DEMOTED, not hidden. A probable window name is still useful; it
    # just must not outrank the caveat beneath it. ${DIM} is this file's
    # established "this data is not reliable" idiom (see `Avatar unavailable` /
    # `Logo unavailable`, XACA-1138-021/022).
    if [[ "$RENDER_WINDOW_TRUSTED" == "true" ]]; then
        print_wrapped "$terminal_name" "${WHITE}${BOLD}" "${RESET}"
        print_wrapped "$terminal_desc" "${GRAY}" "${RESET}"
    else
        print_wrapped "$terminal_name" "${DIM}" "${RESET}"
        print_wrapped "$terminal_desc" "${DIM}" "${RESET}"
        # Say WHY it is dim. Dimness alone is a signal only to someone who
        # already knows the convention.
        if [[ -n "$terminal_name" || -n "$terminal_desc" ]]; then
            echo "${DIM}  (unconfirmed window)${RESET}"
        fi
    fi

    # ═══════════════════════════════════════
    # MISSION: Current kanban item + subitems
    # ═══════════════════════════════════════
    # Degraded state (XACA-1255-006): if we could not establish which window
    # this mission would belong to, say so. Absence of an answer must never
    # render as a confident wrong answer — that is the original bug.
    local board_file=$(get_board_file)
    if [[ "$RENDER_WINDOW_TRUSTED" != "true" ]]; then
        echo ""
        echo "${TC}━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
        echo "${GRAY}MISSION${RESET}"
        # ${DIM} sentence case, matching this file's OWN missing-data idiom
        # (`  Avatar unavailable` / `  Logo unavailable`, XACA-1138-021/022),
        # whose comments reason explicitly that a louder placeholder "would cry
        # wolf". This is that same normal condition -- a remote panel, or a
        # window with no agent in it yet -- not an incident (XACA-1255-016).
        #
        # The previous RED+BOLD+ALLCAPS was a style that appears nowhere else in
        # this file, and RED is already spoken for here: get_theme_color maps it
        # to command/security/incident, and the MISSION status dot uses it for
        # `paused`. Reusing it for "normal" drains it of meaning where it
        # actually matters.
        echo "${DIM}  Unavailable${RESET}"
        # Terse and user-meaningful. The old copy was implementation detail
        # ("tmux could not resolve the active window for this session.") that
        # cost THREE wrapped lines of a 30-column pane to say what the next line
        # already implies. The window NAME is dropped from this line too -- it is
        # on screen a few lines above, in the identity block.
        if [[ -z "$RENDER_WINDOW_INDEX" ]]; then
            print_wrapped "Window not identified." "${DIM}" "${RESET}"
        else
            print_wrapped "No agent in win ${RENDER_WINDOW_INDEX} yet." "${DIM}" "${RESET}"
        fi
        # KEEP THIS SENTENCE. It states the POLICY rather than the symptom, and
        # the policy is what earns trust: the panel is deliberately choosing to
        # show nothing over showing someone else's mission. Everything else on
        # this block is negotiable copy; this line is the product.
        print_wrapped "Not showing another window's item." "${DIM}" "${RESET}"
    elif [[ -n "$board_file" && -f "$board_file" ]]; then
        local terminal_id="${SESSION_CODE##*-}"
        KANBAN_JSON=$(get_kanban_info "$board_file" "$terminal_id" "$terminal_name")
        local item_id=$(kanban_field item_id)
        local item_title=$(kanban_field item_title)
        local task=$(kanban_field task)
        local win_status=$(kanban_field win_status)
        local work_mode=$(kanban_field work_mode)

        # Map work mode to emoji indicator
        local work_mode_indicator=""
        case "$work_mode" in
            DEV)    work_mode_indicator=" 🔧 DEV" ;;
            TEST)   work_mode_indicator=" 🧪 TEST" ;;
            REVIEW) work_mode_indicator=" 👁  REVIEW" ;;
            DEBUG)  work_mode_indicator=" 🐛 DEBUG" ;;
        esac

        if [[ -n "$item_id" || -n "$task" ]]; then
            echo ""
            echo "${TC}━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
            # Label the MISSION with the window it belongs to. The panel is
            # session-level and cannot show N windows' missions at once, so a
            # chat in a different window of this session must be able to see at
            # a glance that this item is not theirs (XACA-1255-006).
            local win_label=""
            if [[ -n "$RENDER_WINDOW_INDEX" ]]; then
                # The INDEX is the only genuinely new character in this label.
                # The tmux window name is normally IDENTICAL to terminal_name --
                # verified on live data (w0->chancellor-cmd, w1->architecture,
                # w2->strategy, w3->coordination) -- and terminal_name is already
                # on screen in WHITE BOLD two lines up. The old label spent 21 of
                # 30 columns restating it, in ${DIM} with no color, which made the
                # whole point of XACA-1255 the LEAST prominent element on the
                # panel while sitting beside the MOST prominent, the CYAN+BOLD
                # item id (XACA-1255-017).
                #
                # So: spend the columns on the name only when it actually differs
                # from what is already shown, and give what remains ${TC} theme
                # color (the same color as the section rule directly above it) so
                # it reads as a deliberate tag rather than an afterthought.
                local win_tag="win ${RENDER_WINDOW_INDEX}"
                if [[ -n "$RENDER_WINDOW_NAME" && "$RENDER_WINDOW_NAME" != "$terminal_name" ]]; then
                    # Width budget for "MISSION [win <idx>: <name>]":
                    #   "MISSION " 8 + "[" 1 + "win " 4 + ${#idx} + ": " 2 + L + "]" 1
                    # so L <= TARGET_COLS - 16 - ${#idx}.
                    #
                    # The old `TARGET_COLS - 17` hard-coded a ONE-character index.
                    # MEASURED before this change: `MISSION [win 12: release-engin]`
                    # is 31 columns in a 30-column pane, wrapping the "]" alone
                    # onto the next line -- precisely the failure XACA-1138-022
                    # already fixed once for "[avatar unavailable]".
                    local name_max=$(( TARGET_COLS - 16 - ${#RENDER_WINDOW_INDEX} ))
                    (( name_max < 4 )) && name_max=4
                    local win_name="$RENDER_WINDOW_NAME"
                    # Truncate VISIBLY. The old `${NAME:0:13}` cut with no marker,
                    # so "release-engineering-backlog" became "release-engin" and
                    # read as a complete name -- on the one component whose entire
                    # job is naming the window.
                    if (( ${#win_name} > name_max )); then
                        win_name="${win_name:0:$((name_max - 1))}…"
                    fi
                    win_tag="${win_tag}: ${win_name}"
                fi
                win_label=" ${TC}${BOLD}[${win_tag}]${RESET}"
            fi
            echo "${GRAY}MISSION${RESET}${win_label}"

            if [[ -n "$item_id" ]]; then
                echo "${CYAN}${BOLD}${item_id}${RESET}${YELLOW}${work_mode_indicator}${RESET}"
                print_wrapped "$item_title" "${WHITE}" "${RESET}"
            fi

            if [[ -n "$task" && "$task" != "Claude Code started" ]]; then
                echo ""
                # Status indicator
                local status_icon=""
                case "$win_status" in
                    coding)     status_icon="${GREEN}●${RESET}" ;;
                    testing)    status_icon="${YELLOW}●${RESET}" ;;
                    planning)   status_icon="${BLUE}●${RESET}" ;;
                    pr_review)  status_icon="${ORANGE}●${RESET}" ;;
                    paused)     status_icon="${RED}●${RESET}" ;;
                    awaiting-answer) status_icon="${YELLOW}◆${RESET}" ;;
                    *)          status_icon="${GRAY}●${RESET}" ;;
                esac
                # First line gets the status icon, remaining lines indent to match
                local first=true
                word_wrap "$task" $(( TARGET_COLS - 2 )) | while IFS= read -r line; do
                    if [[ "$first" == "true" ]]; then
                        echo "${status_icon} ${GRAY}${line}${RESET}"
                        first=false
                    else
                        echo "  ${GRAY}${line}${RESET}"
                    fi
                done
            fi
        fi
    fi

    # ═══════════════════════════════════════
    # CREW ON DECK: Subagent avatars (no text)
    # ═══════════════════════════════════════
    local crew_list=($(get_crew_avatars))
    local crew_key="${crew_list[*]}"
    if [[ ${#crew_list[@]} -gt 0 ]]; then
        echo ""
        if [[ "$crew_key" != "$LAST_CREW_LIST" ]]; then
            # Crew changed — regenerate composite strip images via ImageMagick
            LAST_CREW_LIST="$crew_key"
            render_crew_strip "${crew_list[@]}"
        else
            # Crew unchanged — redisplay cached strip images without re-running magick
            local row=0
            while [[ -f "${LCARS_TMP}lcars-crew-${SESSION_CODE}-r${row}.png" ]]; do
                [[ -x "$IMGCAT" ]] && "$IMGCAT" -H 3 -W 100% "${LCARS_TMP}lcars-crew-${SESSION_CODE}-r${row}.png"
                ((row++))
            done
        fi
    fi
}

# Hide cursor for clean display
tput civis 2>/dev/null

# Cleanup on exit
cleanup() {
    tput cnorm 2>/dev/null
    # Kill any child processes we spawned
    jobs -p 2>/dev/null | xargs -r kill 2>/dev/null
    exit 0
}
trap cleanup EXIT INT TERM HUP

# Font is set via the "Agent Panel" iTerm2 profile (created by iterm2_window_manager.py split-agent-panel)

# Capture initial state before render.
# Seed the window-identity cache in the parent shell first (XACA-1255-020) so
# this whole start-up block costs ONE tmux probe rather than one per call.
invalidate_window_identity
refresh_window_identity
ACTIVE_JSON=$(get_active_json)
if [[ -f "$ACTIVE_JSON" ]]; then
    LAST_MTIME=$(stat -f %m "$ACTIVE_JSON" 2>/dev/null)
else
    LAST_MTIME=""
fi
LAST_WINDOW_INDEX=$(get_window_index) || LAST_WINDOW_INDEX=""
refresh_active_window_file "$LAST_WINDOW_INDEX"
BOARD_FILE=$(get_board_file)
LAST_BOARD_MTIME=""
[[ -n "$BOARD_FILE" && -f "$BOARD_FILE" ]] && LAST_BOARD_MTIME=$(stat -f %m "$BOARD_FILE" 2>/dev/null)
LAST_SUBAGENT_MTIME=""
TARGET_COLS=$(resolve_panel_target_cols)
# Stagger the first width check by session-unique offset (0-30s)
# so panels don't all fire at once after a bulk restart.
LAST_WIDTH_CHECK=$(( $(date +%s) + (STAGGER_HASH % 30) ))
# Watchdog backoff state (XACA-2027, panel_pin_backed_off).
PIN_BACKOFF_COLS=""
PIN_BACKOFF_SINCE=0
WINDOW_MGR="$HOME/dev-team/iterm2_window_manager.py"
render_panel

# Capture initial content fingerprint
LAST_CONTENT_FINGERPRINT=$(compute_content_fingerprint)

# _apd_iterm_host_gone — succeed (0) only when this panel should exit because
# the iTerm2 that hosts it has died (prevents orphan processes).
#
# XACA-1340, two defects that each killed panels while iTerm2 was running:
#
# 1. `-a` is load-bearing. macOS pgrep EXCLUDES the calling process's
#    ancestors unless -a is given, and a locally launched panel runs INSIDE
#    iTerm2 — so a plain `pgrep -f "iTerm.app"` could never see the iTerm2
#    that hosts it. The old check passed only on incidental matches (other
#    processes whose argv merely contained "iTerm.app", e.g. MCP servers
#    carrying iTerm's utilities dir in an inline PATH, or transient iTerm XPC
#    workers); once those exited, the panel exited. `-x iTerm2` matches the
#    app's process name exactly, so incidental argv matches no longer count.
#
# 2. Every *-connect.sh launches this panel via `ssh -t ${HOST} …`, where a
#    pgrep probes the REMOTE host's process table, not the machine whose iTerm2
#    displays the pane. Under SSH the check is unnecessary: closing the pane (or
#    iTerm2 dying) drops the connection and sshd HUPs this loop. Do NOT swap in
#    has_iterm_gui() — it now carries -a too (via iterm_app_running(), XACA-1341),
#    but that doesn't help here: this loop runs ON the remote host over the SSH
#    session, so any pgrep it runs — -a or not — still probes the REMOTE
#    process table, which never has an iTerm2 to find, and TERM_PROGRAM is
#    generally not forwarded over ssh either. The SSH_CONNECTION/SSH_TTY
#    short-circuit above is the actual correct check for this code path.
_apd_iterm_host_gone() {
    [[ -n "${SSH_CONNECTION:-}" || -n "${SSH_TTY:-}" ]] && return 1
    ! pgrep -a -x iTerm2 > /dev/null 2>&1
}

# Poll for changes (window switches, file updates, script self-update)
while true; do
    # Check if iTerm2 is still alive — exit if it died (prevents orphan processes)
    if _apd_iterm_host_gone; then
        echo "iTerm2 not running — exiting agent panel display" >&2
        exit 0
    fi

    # Staggered sleep: base 2s + per-panel offset to prevent simultaneous polling
    local loop_start=$(date +%s)
    sleep $(echo "2 + $STAGGER_OFFSET" | bc)

    # ── Sleep/Wake Detection ──────────────────────────────
    # If the sleep took much longer than expected, the system was asleep.
    # Add a staggered wake delay so panels don't all resume at once.
    local loop_elapsed=$(( $(date +%s) - loop_start ))
    if (( loop_elapsed > SLEEP_THRESHOLD )); then
        # System just woke up — stagger resume by session-unique offset (0-5s)
        local wake_delay=$(echo "scale=2; ($STAGGER_OFFSET * 3) + 1" | bc)
        sleep "$wake_delay"
    fi

    # Self-restart if script file was updated on disk
    CURRENT_SCRIPT_MTIME=$(stat -f %m "$SCRIPT_PATH" 2>/dev/null)
    if [[ "$CURRENT_SCRIPT_MTIME" != "$SCRIPT_MTIME" ]]; then
        tput cnorm 2>/dev/null
        exec "$SCRIPT_PATH" "$SESSION_CODE"
    fi

    # ── Quick mtime checks (cheap) ───────────────────────
    local needs_render=false

    # Check if active tmux window changed.
    # This is now a LIVE tmux query (XACA-1255), so a transient tmux hiccup can
    # flip this to empty for one cycle and back. That is correct, not a bug: an
    # unresolvable window means the panel should re-render into the explicit
    # MISSION UNAVAILABLE state. It cannot busy-spin — each iteration sleeps ~2s
    # and renders at most once, and the fingerprint gate below still applies.
    # ONE probe per poll iteration (XACA-1255-020), in the parent shell so the
    # subshells below — and compute_content_fingerprint's own get_active_json /
    # get_window_index — all read the same cached answer instead of each firing
    # its own blocking tmux call. Invalidate FIRST: a window switch between
    # iterations must be seen, so the cache never outlives one iteration.
    invalidate_window_identity
    refresh_window_identity

    # XACA-1255-023: retry the hook until it verifiably lands. A panel that
    # started before its tmux session existed got no hook and, before this,
    # never tried again. install_window_hook() short-circuits to a no-op once
    # installed, so the steady-state cost is one variable test per poll — it
    # only touches tmux while the hook is genuinely still missing.
    install_window_hook || true

    CURRENT_WINDOW_INDEX=$(get_window_index) || CURRENT_WINDOW_INDEX=""
    # Keep server.py's copy of the index fresh even on cycles that do not render.
    refresh_active_window_file "$CURRENT_WINDOW_INDEX"
    if [[ "$CURRENT_WINDOW_INDEX" != "$LAST_WINDOW_INDEX" ]]; then
        LAST_WINDOW_INDEX="$CURRENT_WINDOW_INDEX"
        ACTIVE_JSON=$(get_active_json)
        LAST_MTIME=$(stat -f %m "$ACTIVE_JSON" 2>/dev/null)
        needs_render=true
    fi

    # Check if active JSON file was modified
    if [[ "$needs_render" != "true" ]]; then
        ACTIVE_JSON=$(get_active_json)
        if [[ -f "$ACTIVE_JSON" ]]; then
            CURRENT_MTIME=$(stat -f %m "$ACTIVE_JSON" 2>/dev/null)
            if [[ "$CURRENT_MTIME" != "$LAST_MTIME" ]]; then
                LAST_MTIME="$CURRENT_MTIME"
                needs_render=true
            fi
        fi
    fi

    # Check if kanban board file was modified
    if [[ "$needs_render" != "true" && -n "$BOARD_FILE" && -f "$BOARD_FILE" ]]; then
        local current_board_mtime=$(stat -f %m "$BOARD_FILE" 2>/dev/null)
        if [[ "$current_board_mtime" != "$LAST_BOARD_MTIME" ]]; then
            LAST_BOARD_MTIME="$current_board_mtime"
            needs_render=true
        fi
    fi

    # Check if subagent tracking file changed
    if [[ "$needs_render" != "true" ]]; then
        # Reuse the index resolved at the top of this iteration rather than
        # re-querying tmux a second time in the same 2s cycle.
        # An unresolvable window yields no path at all rather than a
        # "-w.json" one (XACA-1255). Behaviour is unchanged: with no file to
        # consider, the elif below still clears a previously-seen mtime and
        # schedules a render.
        # Declare WITH an initializer: this is the top-level while loop, and a
        # bare `local subagent_file` on the 2nd+ iteration makes zsh print
        # "subagent_file=<path>" to stdout, i.e. into the panel (regressed by XACA-1255;
        # same symptom as XACA-0137-043).
        local subagent_file=""
        subagent_file=$(subagent_file_for_window "$CURRENT_WINDOW_INDEX") || subagent_file=""
        if [[ -n "$subagent_file" && -f "$subagent_file" ]]; then
            local current_sub_mtime=$(stat -f %m "$subagent_file" 2>/dev/null)
            if [[ "$current_sub_mtime" != "$LAST_SUBAGENT_MTIME" ]]; then
                LAST_SUBAGENT_MTIME="$current_sub_mtime"
                needs_render=true
            fi
        elif [[ -n "$LAST_SUBAGENT_MTIME" ]]; then
            LAST_SUBAGENT_MTIME=""
            needs_render=true
        fi
    fi

    # ── Content fingerprint gate (skip render if data unchanged) ──
    if [[ "$needs_render" == "true" ]]; then
        local current_fingerprint=$(compute_content_fingerprint)
        if [[ "$current_fingerprint" == "$LAST_CONTENT_FINGERPRINT" ]]; then
            # mtime changed but content is identical — skip the expensive render
            needs_render=false
        else
            LAST_CONTENT_FINGERPRINT="$current_fingerprint"
        fi
    fi

    # ── Render only if content actually changed ───────────
    if [[ "$needs_render" == "true" ]]; then
        render_panel
    fi

    # Enforce fixed pane width (check every ~30 seconds). This is the
    # FALLBACK: the watch-panels daemon (XACA-1988) re-pins within ~1s of a
    # resize; this catches panels it missed. Exact width, see
    # panel_width_needs_pin. 10s lockfile cooldown serializes resizes system-wide.
    local now=$(date +%s)
    if (( now - LAST_WIDTH_CHECK >= 30 )); then
        LAST_WIDTH_CHECK=$now
        local current_cols=$(tput cols 2>/dev/null)
        if panel_width_needs_pin "$current_cols" "$TARGET_COLS" &&
                ! panel_pin_backed_off "$current_cols" "$PIN_BACKOFF_COLS" "$PIN_BACKOFF_SINCE" "$now"; then
            local lockfile="/tmp/lcars-resize-lock"
            if [[ -f "$lockfile" ]]; then
                local lock_age=$(( now - $(stat -f %m "$lockfile" 2>/dev/null || echo 0) ))
                if (( lock_age < 10 )); then
                    continue
                fi
            fi
            touch "$lockfile"
            # No --target-cols (XACA-1988): resize-pane pins to the width
            # stored on this panel at split time, so the watchdog and the
            # watch-panels daemon can never want different widths. It reports
            # that width; adopt it, or a watchdog whose env differs would
            # spawn a no-op resize every 30s.
            local resize_out="" adopted=""
            resize_out=$(python3 "$WINDOW_MGR" -a resize-pane 2>/dev/null)
            adopted=$(panel_target_from_resize_output "$resize_out")
            [[ -n "$adopted" ]] && TARGET_COLS=$adopted
            # XACA-2027: back off at this width unless the pin took.
            case "$(panel_pin_result_from_resize_output "$resize_out")" in
                ok|pinned) PIN_BACKOFF_COLS="" ;;
                *) PIN_BACKOFF_COLS=$current_cols; PIN_BACKOFF_SINCE=$now ;;
            esac
        fi
    fi
done
