#!/bin/bash
# AITeamForge Doctor - Health check and diagnostics
# Verifies installation and identifies issues

set -eo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# Get framework location
# XACA-1097 DEFECT 2: `command -v brew` only sees $PATH, which under a
# non-login invocation (launchd, a bare `bash aiteamforge-doctor.sh`) can
# exclude brew's own install dir even though brew is genuinely present.
# Stock Homebrew only ever lives at one of two fixed prefixes depending on
# CPU architecture (Apple Silicon vs Intel) — unlike node/gh/claude, it is
# never relocated by a version manager — so an explicit two-prefix fallback
# is proportionate here; the full login-shell resolution below (see
# check_dependencies) is reserved for tools that genuinely move around.
if [ -z "$AITEAMFORGE_HOME" ]; then
  if command -v brew &>/dev/null; then
    AITEAMFORGE_HOME="$(brew --prefix)/opt/aiteamforge/libexec"
  elif [ -x "/opt/homebrew/bin/brew" ]; then
    AITEAMFORGE_HOME="$(/opt/homebrew/bin/brew --prefix)/opt/aiteamforge/libexec"
  elif [ -x "/usr/local/bin/brew" ]; then
    AITEAMFORGE_HOME="$(/usr/local/bin/brew --prefix)/opt/aiteamforge/libexec"
  else
    echo -e "${RED}ERROR: AITEAMFORGE_HOME not set${NC}" >&2
    exit 1
  fi
fi

# Resolve tap-owned Python venv interpreter ($AITEAMFORGE_PYTHON).
# AITEAMFORGE_HOME is set above; python-env.sh lives in its libexec/lib/ subdir.
# shellcheck source=/dev/null
[ -f "$AITEAMFORGE_HOME/libexec/lib/python-env.sh" ] && . "$AITEAMFORGE_HOME/libexec/lib/python-env.sh"

# XACA-0734 (review #1): this script was the FIFTH place with its own LaunchAgent
# opinion, and the only one still asking nothing but "is it loaded?". A plist that
# does not EXIST is a different, worse problem than one that merely is not loaded
# — nothing will ever load it — and this doctor reported that state as a mere
# "not loaded" warning, which is how M1Pro's missing auto-upgrade agent hid in
# plain sight. Source the shared vocabulary (mandatory set + opt-out sentinel +
# applicability gate) so this doctor cannot drift from `aiteamforge doctor`,
# `aiteamforge upgrade`, and the installer.
#
# Sourced DEFENSIVELY: if the lib is absent (a partially-upgraded install), fall
# back to the legacy loaded-only checks rather than crashing the whole doctor.
# shellcheck source=/dev/null
_LAUNCHAGENTS_LIB_OK=false
if [ -f "$AITEAMFORGE_HOME/libexec/lib/launchagents.sh" ]; then
  . "$AITEAMFORGE_HOME/libexec/lib/launchagents.sh" && _LAUNCHAGENTS_LIB_OK=true
fi

# XACA-1070-007: mandatory-team vocabulary (atf_mandatory_teams/
# atf_is_mandatory_team/atf_team_provisioned) — the SAME lib the setup
# wizard's force-append and the upgrade backfill source, so check_config()'s
# mandatory-teams check below can never silently disagree with them about
# which teams are mandatory or what "provisioned" means. Sourced defensively,
# same idiom as launchagents.sh immediately above: a partially-upgraded
# install missing this file degrades that check to a single warning rather
# than crashing this script under `set -eo pipefail` (line 5).
_MANDATORY_TEAMS_LIB_OK=false
if [ -f "$AITEAMFORGE_HOME/libexec/lib/mandatory-teams.sh" ]; then
  . "$AITEAMFORGE_HOME/libexec/lib/mandatory-teams.sh" && _MANDATORY_TEAMS_LIB_OK=true
fi

# XACA-1225-021: vault credential-tier readiness — the SAME lib
# libexec/commands/aiteamforge-doctor.sh and msg-client-deps.sh source, so the
# two doctors cannot disagree (XACA-0807). Defensive, same idiom as above.
_VAULT_READINESS_LIB_OK=false
if [ -f "$AITEAMFORGE_HOME/libexec/lib/vault-readiness.sh" ]; then
  . "$AITEAMFORGE_HOME/libexec/lib/vault-readiness.sh" && _VAULT_READINESS_LIB_OK=true
fi

# XACA-1624-003: managed-policy status — the SAME lib the other doctor and `aiteamforge upgrade`
# source, so none of them can disagree. Defensive like the libs above: absent => WARN, never PASS.
_MANAGED_POLICY_LIB_OK=false
if [ -f "$AITEAMFORGE_HOME/libexec/lib/managed-policy-status.sh" ]; then
  # shellcheck source=/dev/null
  . "$AITEAMFORGE_HOME/libexec/lib/managed-policy-status.sh" && _MANAGED_POLICY_LIB_OK=true
fi

# XACA-1865-009: terminal routing verdicts (one renderer shared with
# libexec/commands/aiteamforge-doctor.sh).
_TERMINAL_ROUTING_LIB_OK=false
if [ -f "$AITEAMFORGE_HOME/libexec/lib/terminal-routing.sh" ]; then
  # shellcheck source=/dev/null
  . "$AITEAMFORGE_HOME/libexec/lib/terminal-routing.sh" && _TERMINAL_ROUTING_LIB_OK=true
fi

# XACA-1918: retired-persona manifest reader (shared with libexec/commands/aiteamforge-doctor.sh).
_RETIRED_PERSONA_LIB_OK=false
if [ -f "$AITEAMFORGE_HOME/libexec/lib/retired-persona-files.sh" ]; then
  # shellcheck source=/dev/null
  . "$AITEAMFORGE_HOME/libexec/lib/retired-persona-files.sh" && _RETIRED_PERSONA_LIB_OK=true
fi

# Working directory
AITEAMFORGE_DIR="${AITEAMFORGE_DIR:-$HOME/aiteamforge}"

# Install profile — read from marker file; defaults to "full" if absent
INSTALL_PROFILE="full"
if [ -f "${AITEAMFORGE_DIR}/.install-profile" ]; then
  INSTALL_PROFILE="$(tr -d '[:space:]' < "${AITEAMFORGE_DIR}/.install-profile")"
fi

# Version — read from VERSION file (single source of truth)
_find_version() { for p in "$AITEAMFORGE_HOME/../VERSION" "$AITEAMFORGE_HOME/VERSION"; do [ -f "$p" ] && cat "$p" | tr -d '[:space:]' && return; done; echo "unknown"; }
VERSION="$(_find_version)"

# Usage
usage() {
  cat <<EOF
AITeamForge Doctor v${VERSION}
Health check and diagnostics for aiteamforge installation

Usage: aiteamforge doctor [options]

Options:
  --verbose              Show detailed diagnostic information
  --fix                  Attempt to fix common issues
  --check <component>    Check specific component only
  -v, --version          Show version
  -h, --help             Show this help

Components:
  dependencies    Check external dependencies
  framework       Check framework installation
  helpers-drift   Installed kanban-helpers.sh function inventory vs shipped template (XACA-1095)
  config          Check configuration files
  services        Check running services
  permissions     Check file permissions
  install         Validate post-install structure (teams, scripts, LCARS, venv)
  mandatory-teams Missing/unprovisioned mandatory team fleet install (XACA-1070)
  persona-orphans Retired persona files still in the working dir + unlisted orphans; report-only (XACA-1918)
  terminal-routing  Boards with no dispatchable / no coordinator-capable terminal (XACA-1865)
  vault-readiness node + libsodium-wrappers + vault-fetch smoke for routed teams (XACA-1225-021)
  plugin-binaries LSP binaries for enabled Claude Code plugins + claude version floor (XACA-1599-007; in the default run since PR-B)
  ttyd-bridge     ttyd present when the iPad cockpit terminal bridge is enabled (XACA-1131)
  managed-policy  Claude Code L1 managed policy installed and current (XACA-1624)
  all             Run all checks (default)

Examples:
  aiteamforge doctor                    # Run all health checks
  aiteamforge doctor --verbose          # Detailed diagnostics
  aiteamforge doctor --check services   # Check services only
  aiteamforge doctor --fix              # Fix common issues
EOF
}

# Parse arguments
VERBOSE=false
FIX=false
CHECK_COMPONENT="all"

while [[ $# -gt 0 ]]; do
  case $1 in
    --verbose)
      VERBOSE=true
      shift
      ;;
    --fix)
      FIX=true
      shift
      ;;
    --check)
      CHECK_COMPONENT="$2"
      shift 2
      ;;
    -v|--version)
      echo "AITeamForge Doctor v${VERSION}"
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo -e "${RED}ERROR: Unknown option: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

# Counters
TOTAL_CHECKS=0
PASSED_CHECKS=0
FAILED_CHECKS=0
WARNING_CHECKS=0

# Check result tracker
check_result() {
  local status=$1
  local message=$2

  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))

  case $status in
    pass)
      echo -e "${GREEN}✓${NC} $message"
      PASSED_CHECKS=$((PASSED_CHECKS + 1))
      ;;
    fail)
      echo -e "${RED}✗${NC} $message"
      FAILED_CHECKS=$((FAILED_CHECKS + 1))
      ;;
    warn)
      echo -e "${YELLOW}⚠${NC} $message"
      WARNING_CHECKS=$((WARNING_CHECKS + 1))
      ;;
  esac

  if [ "$VERBOSE" = true ] && [ $# -gt 2 ]; then
    echo "    ${3}"
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# XACA-1097 DEFECT 2 (XACA-1097-016 follow-up): shared external-tool resolver,
# FILE SCOPE. Used below by check_dependencies(); kept file-scope (not nested)
# so it is exactly ONE resolver per doctor copy, symmetric with
# libexec/commands/aiteamforge-doctor.sh — see that file's matching comment
# for why the previous nested placement was itself a drift defect (dual-doctor
# asymmetry: libexec had this nested PLUS a second, brew-only file-scope
# helper; bin had only the nested one). tests/test-xaca-1097-doctor-phantom-deps.sh
# extracts this function by name via its own sed range (in addition to
# check_result()/check_dependencies()), so file-scope placement does not fall
# outside the sandboxed extraction.
#
# Root cause: this script is routinely invoked under a non-login PATH
# (launchd, a bare `bash aiteamforge-doctor.sh`, CI) that excludes wherever a
# real login+interactive shell would find a tool. `command -v` alone under
# that inherited PATH produced phantom "not found" verdicts for tools
# demonstrably installed and in daily use (measured: node, gh, claude all
# reported missing on M1Pro under a restricted PATH).
#
# Resolution order (see scratchpad/resolver-design-note.md for the measured
# evidence this is built from):
#   1. Ambient PATH (`command -v`) — fast path, already correct whenever
#      this script happens to run with a full PATH.
#   2. Login+INTERACTIVE shell PATH ($SHELL -ilc). On this machine (and any
#      nvm/Herd-style setup) the PATH-mutating logic lives in ~/.zshrc,
#      which only an INTERACTIVE shell sources — a login-only (-l, no -i)
#      shell does NOT read it and resolves to a DIFFERENT, coincidentally-
#      present install (measured: brew Cellar node v26, not the Herd/nvm
#      v22 a real Terminal session actually runs). Using -l alone would
#      silently report the tool a user does not use — a subtler version of
#      the same lie this defect exists to fix. Probed at most ONCE per run,
#      but NOT by a first-call flag set inside this function: every call site
#      is `var="$(_x1097_resolve tool)"`, and command substitution forks, so
#      such a flag would die in the throwaway subshell (measured: 7 spawns).
#      The priming is done EAGERLY IN PARENT SCOPE by
#      _x1097_prime_login_path(), called directly as the first statement of
#      check_dependencies(); the globals it sets are inherited by each
#      capture subshell at fork time. See its own header block below.
#   3. Explicit prefix fallback (/opt/homebrew/bin, /usr/local/bin,
#      ~/.local/bin) for the launchd/daemon case where $SHELL/profile
#      startup itself is unavailable or fails.
# Every candidate is executable-tested before being trusted. PATH entries are
# split on ':' only (via `read -a`, never an unquoted word-split) so a
# directory containing spaces (e.g. Herd's "Application Support" path, a real
# measured case) resolves correctly instead of breaking apart.
#
# Usage: _x1097_resolve <tool-name>. Prints the resolved absolute path on
# stdout and returns 0; prints nothing and returns 1 if not found anywhere.
# ─────────────────────────────────────────────────────────────────────────────
# ─────────────────────────────────────────────────────────────────────────────
# XACA-1097-019: eager, PARENT-SCOPE priming of the login-shell PATH probe.
#
# Every call site below is `var="$(_x1097_resolve tool)"` — command
# substitution ALWAYS forks a subshell, so a readiness flag set *inside*
# _x1097_resolve() only ever lands in that throwaway subshell and is
# invisible to the parent and to every sibling call (each of which forks its
# OWN fresh subshell). A comment on this function used to claim the probe
# below was memoized "to ONE subshell spawn" — measured instead: 7 real
# `$SHELL -ilc` spawns in a single check_dependencies() run (one per tool),
# ~2.6s each here, ~18s added per doctor invocation. The comment described
# behavior the code did not have.
#
# Fix: this function is called DIRECTLY (never via `$( )`) as the very first
# statement of check_dependencies(), before any _x1097_resolve call. A
# direct call runs in the CALLER's shell — check_dependencies() itself is
# invoked as a plain statement from the top-level script/case block, never
# inside a subshell — so the _X1097_LOGIN_PATH*/globals set here persist in
# the main script process for the rest of the run. Every _x1097_resolve call
# still forks its own subshell for its `$( )` capture, but each subshell
# INHERITS the already-primed globals from the parent at fork time, so this
# function's own readiness guard (below) sees them as ready and returns
# immediately without spawning anything.
#
# A caller that reaches _x1097_resolve() without going through
# check_dependencies() first still degrades safely: _x1097_resolve() calls
# this function itself as a fallback, so the probe still runs — once,
# inside that one subshell — rather than being silently skipped. (The
# libexec/commands/ copy of this file has an extra such caller, its
# standalone `--fix venv` remediation path, which bin/ does not define.)
# ─────────────────────────────────────────────────────────────────────────────
_x1097_prime_login_path() {
  [ "${_X1097_LOGIN_PATH_READY:-false}" = true ] && return 0
  _X1097_LOGIN_PATH=""
  if [ -n "${SHELL:-}" ] && [ -x "${SHELL:-}" ]; then
    # XACA-1097-017: bounded, bash-3.2-safe probe. Do NOT assume
    # `timeout`/`gtimeout` exist -- macOS ships neither by default
    # (`timeout(1)` isn't a stock macOS tool at all, and `gtimeout` is a
    # coreutils add-on most boxes won't have). Without a bound, a
    # pathological or merely slow ~/.zshrc/~/.bashrc stalls EVERY tool
    # resolution below with no ceiling, in the exact tool people reach
    # for when something is already broken. Measured 0.55s for a normal
    # shell on this machine; the default below gives ~9x headroom before
    # giving up and falling back to the static prefix list (stage 3)
    # only. Poll granularity is 1s (`sleep 1`) so the bound is an upper
    # limit, not exact to the second -- both are portable on bash 3.2.
    local _x1097_probe_timeout="${AITEAMFORGE_LOGIN_PROBE_TIMEOUT_SECS:-5}"
    local _x1097_probe_tmpfile _x1097_probe_pid _x1097_probe_elapsed=0 _x1097_probe_had_monitor
    # XACA-1097-019: the probe's PATH payload is bracketed by a unique
    # marker line; extraction below takes ONLY "the line immediately after
    # the marker" — never "the first line" and never "the whole captured
    # blob". The entire `$SHELL -ilc` invocation's stdout lands in this
    # tmpfile, so a chatty ~/.zshrc/~/.bashrc that prints so much as one
    # banner line during shell startup shares the file with the real PATH
    # payload. The marker anchor makes LEADING banner noise (anything
    # BEFORE the marker line) inert no matter how many lines it spans. (A
    # prior version of this probe read the raw blob with `read`, which
    # stops at the FIRST newline — a single banner line ahead of the
    # payload silently discarded the ENTIRE real PATH, falling back to the
    # static 3-prefix list with no indication anything was lost. Measured:
    # quiet rc resolves correctly; one banner line -> MISS on every tool
    # outside that static list.)
    #
    # XACA-1097-023: TRAILING output is a SEPARATE hazard the marker anchor
    # does not cover by itself. `$SHELL -ilc` is a LOGIN shell, which
    # guarantees a logout-file pass (~/.zlogout et al.) AFTER the `-c`
    # command's own output finishes, on the same stdout stream captured
    # into this tmpfile. The PATH payload used to be written with
    # `printf '%s'` — no trailing newline — so that logout-file output
    # landed on the SAME LINE as the payload and corrupted the LAST PATH
    # entry (measured: captured `...:/opt/homebrew/bin` followed
    # immediately by `== goodbye from .zlogout ==` with no separator,
    # corrupting the final PATH entry). Terminating the payload with
    # `printf '%s\n'` gives any trailing noise its OWN line, which the
    # `found { print; exit }` awk logic below already discards — it prints
    # only the ONE line immediately after the marker, then stops, so
    # anything on subsequent lines (leading OR trailing) is inert.
    local _x1097_probe_marker="__AITEAMFORGE_X1097_PATH_$$__"
    _x1097_probe_tmpfile="$(mktemp "${TMPDIR:-/tmp}/x1097-loginpath.XXXXXXXX" 2>/dev/null || true)"
    if [ -n "$_x1097_probe_tmpfile" ]; then
      # XACA-1097-023: `set -m` must be enabled in THIS shell (the parent)
      # IMMEDIATELY BEFORE the `&` that backgrounds the job — that is the
      # instant bash decides the job's process group, and job-control
      # decisions happen in the shell that performs the fork, not in
      # whatever the forked process itself does afterward. A prior version
      # of this code put `set -m` INSIDE the backgrounded `( ... )`
      # subshell, which is too late: process-group assignment already
      # happened when the PARENT backgrounded that subshell (inheriting
      # the parent's own pgid, since job control was off in the parent at
      # that moment), so `set -m` running inside the child could not
      # retroactively make itself a new group leader. Measured (bash
      # 3.2.57): `( set -m; exec sleep 5 ) &` left the child's pgid EQUAL
      # TO the parent script's pgid (inherited, not its own); `set -m` in
      # the parent immediately before backgrounding `"$SHELL" -ilc ...`
      # directly produces a child whose pgid EQUALS its own pid, as
      # intended. With that fixed, the timeout branch below can reap the
      # ENTIRE group — not just the direct child — via `kill -- -PID`.
      # Without it, a slow rc file that itself spawns children (a
      # background job, a version-manager hook, a network probe) leaves
      # those GRANDCHILDREN alive and reparented to PID 1 the moment only
      # the direct child is killed (measured).
      #
      # `set -m` is restored to whatever it was before this function ran
      # (never unconditionally turned off) right after the fork, so every
      # exit path below runs with the caller's original job-control
      # setting. `disown` drops the job from this shell's job table
      # immediately after capturing its pid so that a later `wait`/signal
      # on it does not print bash's own "Terminated"/"Done" job-control
      # notification to stderr — measured leaking onto stderr on a killed
      # job even after `set +m`, once a job has been registered as
      # monitored; `disown` before that happens prevents it outright.
      case $- in
        *m*) _x1097_probe_had_monitor=true ;;
        *)   _x1097_probe_had_monitor=false ;;
      esac
      set -m
      "$SHELL" -ilc "printf '%s\n' '$_x1097_probe_marker'; printf '%s\n' \"\$PATH\"" \
        >"$_x1097_probe_tmpfile" 2>/dev/null &
      _x1097_probe_pid=$!
      # XACA-1097 review round 3, finding 1: every bare statement below that
      # can legitimately return nonzero is guarded with `|| true` (matching
      # the existing convention at libexec ~1771/1802/2219) -- this whole
      # function runs under the script's top-level `set -eo pipefail`
      # (line 5). `disown` on a job that already finished, and `wait` on an
      # already-reaped pid, are both real nonzero returns here, not just
      # `kill`. Measured end-to-end against the real script with a hanging
      # $SHELL: WITHOUT these guards the timeout branch's bare
      # `kill -KILL -- -$pid` (rc=1, ESRCH -- SIGTERM just above it already
      # reaped the whole group) aborted the ENTIRE SCRIPT right there --
      # before the fallback warning, before `wait`, before a single
      # dependency verdict -- exit 1, last output line "Install Profile:
      # full", 0 warnings, 0 verdicts. The comment/warning below describing
      # the static-prefix-list fallback was a fallback the code could never
      # reach; this is arguably worse than the original defect (dies
      # silently instead of lying).
      disown "$_x1097_probe_pid" 2>/dev/null || true
      [ "$_x1097_probe_had_monitor" = true ] || set +m
      while [ "$_x1097_probe_elapsed" -lt "$_x1097_probe_timeout" ] && kill -0 "$_x1097_probe_pid" 2>/dev/null; do
        sleep 1
        _x1097_probe_elapsed=$((_x1097_probe_elapsed + 1))
      done
      if kill -0 "$_x1097_probe_pid" 2>/dev/null; then
        # Still running past the bound: explicit fallback, never silent
        # -- a stderr note so a stalled shell-startup file is visible
        # instead of doctor just mysteriously "going slow". Kill the
        # WHOLE process group (negative PID), then escalate to SIGKILL for
        # anything that ignored SIGTERM -- see the `set -m` note above for
        # why a bare `kill "$pid"` alone leaks grandchildren. `|| true` on
        # both kills AND the wait -- see the XACA-1097 review round 3 note
        # above for why a bare nonzero return here used to kill the whole
        # script under `set -e`.
        kill -TERM -- "-$_x1097_probe_pid" 2>/dev/null || true
        sleep 0.2
        kill -KILL -- "-$_x1097_probe_pid" 2>/dev/null || true
        wait "$_x1097_probe_pid" 2>/dev/null || true
        echo "aiteamforge doctor: login-shell PATH probe (\$SHELL -ilc) exceeded ${_x1097_probe_timeout}s and was aborted -- falling back to the static prefix list only (/opt/homebrew/bin, /usr/local/bin, \$HOME/.local/bin). A tool installed elsewhere (nvm, Herd, a version manager) may be misreported as missing. Check \$SHELL's startup files (~/.zshrc, ~/.bashrc, etc.) for something slow or hanging." >&2
      else
        # `|| true`: $SHELL exiting nonzero on the fast (non-timeout) path
        # is unusual but not impossible, and this is a bare statement under
        # `set -e` same as the timeout branch above.
        wait "$_x1097_probe_pid" 2>/dev/null || true
        # Extract ONLY the line immediately following the marker line (see
        # the marker-anchoring note above). `awk`, not `read`/`cat` on the
        # raw blob, so banner noise before OR after the marker is inert.
        # `|| true`: a bare assignment's exit status is the command
        # substitution's (this is NOT a `local` declaration, which would
        # already mask it) -- guard it like every other bare statement here.
        _X1097_LOGIN_PATH="$(awk -v marker="$_x1097_probe_marker" '
            found { print; exit }
            $0 == marker { found = 1 }
          ' "$_x1097_probe_tmpfile" 2>/dev/null)" || true
      fi
      rm -f "$_x1097_probe_tmpfile"
    fi
  fi
  _X1097_LOGIN_PATH_READY=true
}

_x1097_resolve() {
  local tool="$1" resolved dir

  resolved="$(command -v -- "$tool" 2>/dev/null)"
  if [ -n "$resolved" ] && [ -x "$resolved" ]; then
    printf '%s' "$resolved"
    return 0
  fi

  _x1097_prime_login_path

  if [ -n "${_X1097_LOGIN_PATH:-}" ]; then
    local _dirs=()
    IFS=':' read -r -a _dirs <<< "$_X1097_LOGIN_PATH"
    for dir in "${_dirs[@]}"; do
      if [ -n "$dir" ] && [ -x "$dir/$tool" ]; then
        printf '%s' "$dir/$tool"
        return 0
      fi
    done
  fi

  for dir in "/opt/homebrew/bin" "/usr/local/bin" "$HOME/.local/bin"; do
    if [ -x "$dir/$tool" ]; then
      printf '%s' "$dir/$tool"
      return 0
    fi
  done
  return 1
}

# Banner
echo ""
echo -e "${BOLD}╔════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║           AITeamForge Doctor - Health Check                  ║${NC}"
echo -e "${BOLD}╚════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  Install Profile: ${CYAN}${INSTALL_PROFILE}${NC}"
if [ "$INSTALL_PROFILE" = "cockpit" ]; then
  echo -e "  ${YELLOW}Cockpit mode: checks for local-only components (teams, kanban,${NC}"
  echo -e "  ${YELLOW}LCARS server, personas, aliases) are suppressed.${NC}"
fi
echo ""

# Check dependencies
check_dependencies() {
  # XACA-1097-019: prime the login-shell PATH probe ONCE, here, as a direct
  # (non-`$( )`) call in this function's own (parent) scope — see
  # _x1097_prime_login_path()'s header comment for why this specific call
  # site is what makes the memoization actually take effect process-wide.
  _x1097_prime_login_path

  echo -e "${CYAN}Checking external dependencies...${NC}"
  echo ""

  # XACA-1097 DEFECT 2: tool resolution goes through the shared, file-scope
  # _x1097_resolve() helper defined above (see its comment for the full
  # design rationale) rather than a bare `command -v`.

  # Python
  local _py_path
  if _py_path="$(_x1097_resolve python3)"; then
    py_version=$("$_py_path" --version 2>&1 | awk '{print $2}')
    check_result pass "Python 3 (${py_version})"
  else
    check_result fail "Python 3 not found" "Install: brew install python@3.13"
  fi

  # Python — tap-owned venv status check
  if [ -n "${AITEAMFORGE_PYTHON:-}" ] && [ "$AITEAMFORGE_PYTHON" != "python3" ]; then
    if [ -x "$AITEAMFORGE_PYTHON" ]; then
      atf_py_version=$("$AITEAMFORGE_PYTHON" --version 2>&1 | awk '{print $2}')
      check_result pass "AITeamForge venv Python (${atf_py_version:-unknown}) — ${AITEAMFORGE_PYTHON}"
    else
      check_result fail "AITeamForge venv Python not executable: ${AITEAMFORGE_PYTHON}" \
        "Run: brew reinstall aiteamforge"
    fi
  else
    check_result fail "AITeamForge tap-owned venv not found — Python deps unavailable" \
      "Run: brew reinstall aiteamforge"
  fi

  # Node.js
  local _node_path
  if _node_path="$(_x1097_resolve node)"; then
    node_version=$("$_node_path" --version)
    check_result pass "Node.js (${node_version})"
  else
    check_result fail "Node.js not found" "Install: brew install node"
  fi

  # jq
  local _jq_path
  if _jq_path="$(_x1097_resolve jq)"; then
    jq_version=$("$_jq_path" --version)
    check_result pass "jq (${jq_version})"
  else
    check_result fail "jq not found" "Install: brew install jq"
  fi

  # GitHub CLI
  local _gh_path
  if _gh_path="$(_x1097_resolve gh)"; then
    gh_version=$("$_gh_path" --version | head -n1)
    check_result pass "GitHub CLI (${gh_version})"

    # Check if authenticated
    if "$_gh_path" auth status &>/dev/null; then
      check_result pass "GitHub CLI authenticated"
    else
      check_result warn "GitHub CLI not authenticated" "Run: gh auth login"
    fi
  else
    check_result fail "GitHub CLI not found" "Install: brew install gh"
  fi

  # Git
  local _git_path
  if _git_path="$(_x1097_resolve git)"; then
    git_version=$("$_git_path" --version | awk '{print $3}')
    check_result pass "Git (${git_version})"
  else
    check_result fail "Git not found" "Install: xcode-select --install"
  fi

  # iTerm2
  if [ -d "/Applications/iTerm.app" ]; then
    check_result pass "iTerm2"
  else
    check_result fail "iTerm2 not found" "Install: brew install --cask iterm2"
  fi

  # Claude Code
  local _claude_path
  if _claude_path="$(_x1097_resolve claude)"; then
    claude_version=$("$_claude_path" --version 2>&1 || echo "unknown")
    check_result pass "Claude Code (${claude_version})"

    # Check if authenticated
    if [ -f "$HOME/.config/claude/config.json" ]; then
      check_result pass "Claude Code configured"
    else
      check_result warn "Claude Code not configured" "Run: claude auth login"
    fi
  else
    check_result fail "Claude Code not found" "Install: npm install -g @anthropic-ai/claude-code"
  fi

  # Optional: Tailscale (check CLI in PATH, Homebrew, /usr/local, and macOS app)
  # XACA-1097: the pre-existing reference block here was itself incomplete —
  # it probed /opt/homebrew/bin but NOT /usr/local/bin, where tailscale
  # actually lives on both machines this ticket was measured against (Intel
  # brew prefix — /opt/homebrew/bin is Apple Silicon only). Fixed, not just
  # copied.
  if command -v tailscale &>/dev/null; then
    check_result pass "Tailscale (CLI in PATH)"
  elif [ -x "/opt/homebrew/bin/tailscale" ]; then
    check_result pass "Tailscale (Homebrew)"
  elif [ -x "/usr/local/bin/tailscale" ]; then
    check_result pass "Tailscale (Homebrew, Intel prefix)"
  elif [ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]; then
    check_result pass "Tailscale (macOS app)"
  else
    check_result warn "Tailscale not installed (optional)" "Install: brew install --cask tailscale"
  fi

  # Optional: ImageMagick
  if _x1097_resolve convert >/dev/null; then
    check_result pass "ImageMagick (optional)"
  else
    check_result warn "ImageMagick not installed (optional)" "Install: brew install imagemagick"
  fi

  echo ""
}

# Check framework installation
check_framework() {
  echo -e "${CYAN}Checking framework installation...${NC}"
  echo ""

  # Framework directory exists
  if [ -d "$AITEAMFORGE_HOME" ]; then
    check_result pass "Framework directory: ${AITEAMFORGE_HOME}"
  else
    check_result fail "Framework directory not found: ${AITEAMFORGE_HOME}"
    return
  fi

  # Core templates exist in framework
  local core_templates=(
    "share/templates/kanban/kanban-helpers.template.sh"
    "share/templates/aliases/agent-aliases.sh"
    "share/templates/aliases/cc-aliases.sh"
    "share/templates/aliases/worktree-aliases.sh"
  )

  for tmpl in "${core_templates[@]}"; do
    local tmpl_name
    tmpl_name="$(basename "$tmpl")"
    if [ -f "${AITEAMFORGE_HOME}/${tmpl}" ]; then
      check_result pass "${tmpl_name} (template)"
    else
      check_result warn "${tmpl_name} template missing"
    fi
  done

  # Core directories exist
  local core_dirs=(
    "share/templates"
    "share/teams"
    "docs"
    "libexec/commands"
    "libexec/lib"
  )

  for dir in "${core_dirs[@]}"; do
    if [ -d "${AITEAMFORGE_HOME}/${dir}" ]; then
      check_result pass "${dir}/"
    else
      check_result fail "${dir}/ missing"
    fi
  done

  echo ""
}

# Check installed kanban-helpers.sh function inventory vs the shipped template
# (XACA-1095). Mirrors libexec/commands/aiteamforge-doctor.sh's
# check_kanban_helpers_inventory — kept in sync per XACA-0734's precedent that
# these two doctor entry points must not contradict each other on the same
# machine. See that function's header comment for the full rationale.
#
# check_framework (above) only checks that the TEMPLATE exists in the
# framework dir; it never compares it against the INSTALLED copy in
# AITEAMFORGE_DIR. A stale/truncated installed copy still passes that check
# while missing whole kb-* commands (field-confirmed on two consumers: 20 of
# 61 shipped kb-* commands present, 48 missing, including kb-sweep — the
# protected-subitem PR merge gate). Severity is FAIL, not warn: this script's
# own summary lets warnings `exit 0` ("should work but has minor issues"),
# which is exactly the failure shape this check exists to not repeat when the
# merge gate is unusable. `--fix` here remains the unimplemented placeholder
# below (this check does not touch it) — the real remediation is
# `aiteamforge upgrade --non-interactive`, named explicitly in the output.
check_kanban_helpers_inventory() {
  echo -e "${CYAN}Checking kanban-helpers.sh function inventory...${NC}"
  echo ""

  local template="${AITEAMFORGE_HOME}/share/templates/kanban/kanban-helpers.template.sh"
  local installed="${AITEAMFORGE_DIR}/kanban-helpers.sh"

  # Degrade honestly: an unreadable template is a packaging problem on this
  # machine's tap install, not a signal about the installed copy.
  if [ ! -f "$template" ] || [ ! -r "$template" ]; then
    check_result warn "Cannot verify kanban-helpers.sh inventory — shipped template not found/readable: ${template}" \
      "Packaging problem, not a drift signal. Run: brew reinstall aiteamforge"
    echo ""
    return
  fi

  # A missing installed file is worse than a drifted one — no kb-* commands
  # at all are available in that shell.
  if [ ! -f "$installed" ] || [ ! -r "$installed" ]; then
    check_result fail "kanban-helpers.sh not found/readable at ${installed} — no kb-* commands available" \
      "Run: aiteamforge upgrade --non-interactive   (or: aiteamforge setup --upgrade)"
    echo ""
    return
  fi

  local tmpl_funcs installed_funcs tmpl_count installed_count
  tmpl_funcs=$(grep -oE '^[A-Za-z_][A-Za-z0-9_-]*\(\)' "$template" | sed 's/()//' | sort -u | grep '^kb-') || true
  installed_funcs=$(grep -oE '^[A-Za-z_][A-Za-z0-9_-]*\(\)' "$installed" | sed 's/()//' | sort -u | grep '^kb-') || true

  tmpl_count=$(printf '%s\n' "$tmpl_funcs" | grep -c . | head -1) || true
  tmpl_count="${tmpl_count:-0}"
  installed_count=$(printf '%s\n' "$installed_funcs" | grep -c . | head -1) || true
  installed_count="${installed_count:-0}"

  # Predicate self-check (feedback_malformed_check_returns_reassuring_result):
  # the template just passed a readability check and is the single shipped
  # source of every kb-* command. Zero matches here means the regex is
  # broken, not that the install is clean — never let that read as a pass.
  if [ "$tmpl_count" -eq 0 ]; then
    check_result warn "kb-* extraction found 0 functions in the shipped template — extraction pattern likely broken, not evidence of a clean install" \
      "Template checked: ${template}"
    echo ""
    return
  fi

  local missing_funcs missing_count
  missing_funcs=$(comm -23 <(printf '%s\n' "$tmpl_funcs") <(printf '%s\n' "$installed_funcs")) || true
  missing_count=$(printf '%s\n' "$missing_funcs" | grep -c . | head -1) || true
  missing_count="${missing_count:-0}"

  if [ "$missing_count" -eq 0 ]; then
    check_result pass "kanban-helpers.sh has all ${tmpl_count} shipped kb-* commands"
    echo ""
    return
  fi

  local shown_limit=10
  local shown more_note=""
  shown=$(printf '%s\n' "$missing_funcs" | head -"$shown_limit" | paste -sd, -)
  if [ "$missing_count" -gt "$shown_limit" ]; then
    more_note=" …and $((missing_count - shown_limit)) more"
  fi

  # XACA-1095 [Test] (PR #820): name kb-sweep ONLY when it is genuinely missing.
  # This sentence previously hardcoded it regardless of the actual missing set, which
  # (a) misinforms an operator whose kb-sweep is present, and (b) let a test's
  # `assert_contains "kb-sweep"` pass by coincidence even with the dynamic
  # missing-list logic completely broken. A diagnostic that names a command it has
  # not actually checked for is the same defect this ticket exists to fix, wearing
  # the opposite costume.
  local _gate_note=""
  if printf '%s\n' "$missing_funcs" | grep -qx 'kb-sweep'; then
    _gate_note=" — kb-sweep is among them, so the protected-subitem merge gate cannot run on this machine"
  fi
  check_result fail "kanban-helpers.sh is MISSING ${missing_count} of ${tmpl_count} shipped kb-* commands (installed exposes only ${installed_count})${_gate_note}"
  echo "    Missing (first ${shown_limit} of ${missing_count}): ${shown}${more_note}"
  if [ "$VERBOSE" = true ]; then
    echo "    Full list of missing kb-* commands:"
    printf '%s\n' "$missing_funcs" | sed 's/^/      - /'
  else
    echo "    (run with --verbose for the full list of ${missing_count})"
  fi
  echo "    Remediation: run 'aiteamforge upgrade --non-interactive' to refresh kanban-helpers.sh from the shipped template."
  echo "    (doctor --fix does not remediate this — the fix is the upgrade path above, not a doctor auto-fix.)"
  echo ""
}

# Check configuration
check_config() {
  echo -e "${CYAN}Checking configuration...${NC}"
  echo ""

  # Working directory exists
  if [ -d "$AITEAMFORGE_DIR" ]; then
    check_result pass "Working directory: ${AITEAMFORGE_DIR}"
  else
    check_result fail "Working directory not found: ${AITEAMFORGE_DIR}" "Run: aiteamforge setup"
    return
  fi

  # Configuration marker exists
  if [ -f "${AITEAMFORGE_DIR}/.aiteamforge-config" ]; then
    check_result pass "Configuration marker"

    # Read config
    if [ "$VERBOSE" = true ]; then
      echo "    $(cat "${AITEAMFORGE_DIR}/.aiteamforge-config")"
    fi

    # Check installed_features field is present
    # XACA-1097-022: was a bare `command -v jq` — see _x1097_resolve for why
    # that misses jq under a non-login PATH (launchd, CI, bare script run).
    local _jq_path
    if _jq_path="$(_x1097_resolve jq)"; then
      local features_count
      features_count=$("$_jq_path" '.installed_features | length // 0' "${AITEAMFORGE_DIR}/.aiteamforge-config" 2>/dev/null || echo "0")
      if [ "$features_count" -gt 0 ] 2>/dev/null; then
        check_result pass "installed_features field present (${features_count} feature(s))"
      else
        check_result warn "installed_features field missing or empty (run: aiteamforge setup --upgrade)"
      fi

      # Check fleet registration status
      local fleet_reg_status
      fleet_reg_status=$("$_jq_path" -r '.fleet_registration_status // "not_configured"' "${AITEAMFORGE_DIR}/.aiteamforge-config" 2>/dev/null || echo "not_configured")
      case "$fleet_reg_status" in
        registered)
          check_result pass "Fleet registration: registered"
          ;;
        pending)
          check_result warn "Fleet registration: pending (machine identity not yet confirmed)"
          ;;
        not_configured)
          # Not an error — fleet is optional
          if [ "$VERBOSE" = true ]; then
            check_result pass "Fleet registration: not configured (fleet monitor not installed)"
          fi
          ;;
        *)
          check_result warn "Fleet registration: unknown status '${fleet_reg_status}'"
          ;;
      esac
    fi
  else
    check_result fail "Not configured" "Run: aiteamforge setup"
  fi

  # Templates directory
  if [ -d "${AITEAMFORGE_DIR}/templates" ]; then
    check_result pass "Templates directory"
  else
    check_result warn "Templates directory missing"
  fi

  # Deployed alias files (installed by install-shell.sh)
  # Not installed in cockpit mode — skip these checks to avoid false failures.
  if [ "$INSTALL_PROFILE" != "cockpit" ]; then
    local deployed_aliases=(
      "share/aliases/agent-aliases.sh"
      "share/aliases/cc-aliases.sh"
      "share/aliases/worktree-aliases.sh"
    )

    for alias_file in "${deployed_aliases[@]}"; do
      local alias_name
      alias_name="$(basename "$alias_file")"
      if [ -f "${AITEAMFORGE_DIR}/${alias_file}" ]; then
        check_result pass "${alias_name} (deployed)"
      else
        check_result warn "${alias_name} missing" "Run: aiteamforge setup --shell"
      fi
    done

    # XACA-1312: cc-aliases.sh sources this at $AITEAMFORGE_DIR/scripts/
    # cc-account-routing.sh; a missing core makes cc/cc-*/ccc refuse
    # outright (fail-closed, design §6) instead of launching unrouted.
    if [ -f "${AITEAMFORGE_DIR}/scripts/cc-account-routing.sh" ]; then
      check_result pass "cc-account-routing.sh (deployed)"
    else
      check_result warn "cc-account-routing.sh missing — cc/ccc will refuse to launch" "Run: aiteamforge upgrade"
    fi
  else
    check_result pass "Alias files (not installed — cockpit profile)"
  fi

  # Cockpit-critical components: tap venv, iterm2_window_manager.py, connect scripts
  if [ "$INSTALL_PROFILE" = "cockpit" ]; then
    # Tap-owned venv (shared across all profiles, but cockpit hard-depends on it for iTerm2 scripts)
    if [ -n "${AITEAMFORGE_PYTHON:-}" ] && [ "$AITEAMFORGE_PYTHON" != "python3" ] && [ -x "$AITEAMFORGE_PYTHON" ]; then
      check_result pass "Tap-owned Python venv"
    else
      check_result fail "Tap-owned Python venv not provisioned" "Run: brew reinstall aiteamforge"
    fi
    # Window manager script
    if [ -f "${AITEAMFORGE_DIR}/iterm2_window_manager.py" ] || \
       [ -f "${AITEAMFORGE_DIR}/scripts/iterm2_window_manager.py" ]; then
      check_result pass "iterm2_window_manager.py"
    else
      check_result warn "iterm2_window_manager.py missing" "Re-run: aiteamforge setup --cockpit-only"
    fi
    # set-lcars-profile-browser.py
    if [ -f "${AITEAMFORGE_DIR}/scripts/set-lcars-profile-browser.py" ]; then
      check_result pass "set-lcars-profile-browser.py"
    else
      check_result warn "set-lcars-profile-browser.py missing"
    fi
    # Dynamic profile JSON
    local _dyn_profile="$HOME/Library/Application Support/iTerm2/DynamicProfiles/aiteamforge-lcars.json"
    if [ -f "$_dyn_profile" ]; then
      check_result pass "aiteamforge-lcars.json dynamic profile"
    else
      check_result warn "aiteamforge-lcars.json dynamic profile missing" "Re-run: aiteamforge setup --cockpit-only"
    fi
    # Connect scripts
    local _connect_count=0
    for _cs in "${AITEAMFORGE_DIR}"/*-connect.sh; do
      [ -f "$_cs" ] && _connect_count=$((_connect_count + 1))
    done
    if [ "$_connect_count" -gt 0 ]; then
      check_result pass "Connect scripts installed (${_connect_count} team(s))"
    else
      check_result fail "No connect scripts found" "Re-run: aiteamforge setup --cockpit-only"
    fi
  fi

  echo ""
}

# XACA-1269: reporter callback for _xaca1269_check_installer_only_launchagents
# (libexec/lib/launchagents.sh). Remediation is printed unconditionally (NOT
# VERBOSE-gated) for non-pass results, same contract as the mandatory-agent FAIL.
_xaca1269_doctor_emit() {
  local level="$1" msg="$2" fix="${3:-}" line
  check_result "$level" "$msg"
  if [ "$level" != pass ] && [ -n "$fix" ]; then
    while IFS= read -r line; do
      echo "    $line"
    done <<EOF
$fix
EOF
  fi
  return 0
}

# Check services
check_services() {
  echo -e "${CYAN}Checking services...${NC}"
  echo ""

  # In cockpit mode, no local services are expected — LCARS runs on the remote host.
  # Skip LCARS/fleet checks to avoid false "not running" warnings.
  if [ "$INSTALL_PROFILE" = "cockpit" ]; then
    check_result pass "LCARS Kanban server (not applicable — cockpit profile, runs on remote host)"
    check_result pass "Fleet Monitor (not applicable — cockpit profile)"
    check_result pass "LaunchAgents (not installed — cockpit profile)"
    echo ""
    return
  fi

  # LCARS Kanban server — read port from config, check root URL (no /health endpoint)
  local lcars_port=8080
  if [ -f "${AITEAMFORGE_DIR}/lcars-ui/.lcars-port" ]; then
    lcars_port="$(cat "${AITEAMFORGE_DIR}/lcars-ui/.lcars-port" 2>/dev/null || echo 8080)"
  fi
  if curl -s -o /dev/null -w '%{http_code}' "http://localhost:${lcars_port}/" 2>/dev/null | grep -q '200'; then
    check_result pass "LCARS Kanban server (port ${lcars_port})"
  else
    check_result warn "LCARS Kanban server not running" "Start: aiteamforge start lcars"
  fi

  # Fleet Monitor — check server AND client (reporter)
  if [ -d "${AITEAMFORGE_DIR}/fleet-monitor/server" ]; then
    # Server mode: check if server is running
    if curl -s -o /dev/null -w '%{http_code}' http://localhost:3000/ 2>/dev/null | grep -q '200'; then
      check_result pass "Fleet Monitor server (port 3000)"
    else
      check_result warn "Fleet Monitor server not running"
    fi
  fi

  # Fleet reporter client
  if [ -f "${AITEAMFORGE_DIR}/fleet-monitor/client/fleet-reporter.sh" ]; then
    check_result pass "Fleet reporter client installed"
  elif [ -f "$HOME/.aiteamforge/fleet-config.json" ]; then
    check_result warn "Fleet reporter config exists but script missing"
  fi

  # Fleet reporter LaunchAgent
  if launchctl list 2>/dev/null | grep -q "com.aiteamforge.fleet-reporter"; then
    check_result pass "Fleet reporter LaunchAgent loaded"
  elif [ -f "${AITEAMFORGE_DIR}/fleet-monitor/client/fleet-reporter.sh" ]; then
    check_result warn "Fleet reporter LaunchAgent not loaded"
  fi

  # LaunchAgents — XACA-0734 (review #1): ported to the SHARED mandatory set.
  #
  # Note the cockpit early-return at the top of this function already handled the
  # cockpit case, but this gate ALSO covers the kanban-declined install, which the
  # profile marker alone does not. It is the same gate `aiteamforge doctor` and
  # `aiteamforge upgrade` use, which is the whole point: three tools, one answer.
  local _la_dir="${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}"

  if [ "$_LAUNCHAGENTS_LIB_OK" = true ] && ! _xaca0734_launchagents_applicable "$AITEAMFORGE_DIR"; then
    check_result pass "LaunchAgents (not applicable — $(_xaca0734_launchagents_skip_reason "$AITEAMFORGE_DIR"))"
  elif [ "$_LAUNCHAGENTS_LIB_OK" = true ]; then
    local _agent _label
    for _agent in $(_xaca0734_mandatory_launchagent_basenames); do
      _label="${_agent%.plist}"
      if _xaca0734_launchctl_is_loaded "$_label"; then
        check_result pass "${_label} LaunchAgent"
      elif type _xaca1097_launchctl_is_disabled >/dev/null 2>&1 && _xaca1097_launchctl_is_disabled "$_label"; then
        # XACA-1097 subitem 003: present but explicitly DISABLED (launchctl
        # print-disabled), not merely unloaded. `launchctl load` on a disabled
        # agent exits 0 while the agent still never runs (M1Pro-confirmed:
        # kanban-backup/lcars-health/knowledge-sync all had plists on disk,
        # were disabled, and stayed un-loaded through the generic "not
        # loaded" branch below — its `launchctl load` remediation cannot
        # actually fix a disabled agent). Report distinctly with the
        # remediation that actually works.
        check_result warn "${_label} LaunchAgent DISABLED" "Enable: launchctl enable gui/$(id -u)/${_label}"
      elif [ -f "${_la_dir}/${_agent}" ]; then
        # Present but not loaded — a re-login or an explicit load fixes it.
        check_result warn "${_label} LaunchAgent not loaded" "Load: launchctl load ${_la_dir}/${_agent}"
      elif _xaca0734_is_opted_out "$_agent"; then
        # Recorded opt-out: absence is the CORRECT state here, not a defect.
        check_result pass "${_label} LaunchAgent absent (opted out — intentional)"
      else
        # MISSING ENTIRELY and nobody asked for that. This is the M1Pro failure:
        # not merely unloaded — nonexistent, with nothing on the box that would
        # ever create it. A FAIL with a real fix, not a shrug.
        check_result fail "${_label} LaunchAgent MISSING: ${_la_dir}/${_agent}" \
          "Fix: aiteamforge upgrade   (re-materializes mandatory LaunchAgents)"
      fi
    done
  else
    # Legacy fallback — lib unavailable (partially-upgraded install).
    if launchctl list 2>/dev/null | grep -qF "com.aiteamforge.kanban-backup"; then
      check_result pass "Kanban backup LaunchAgent"
    else
      check_result warn "Kanban backup LaunchAgent not loaded"
    fi

    if launchctl list 2>/dev/null | grep -qF "com.aiteamforge.lcars-health"; then
      check_result pass "LCARS health LaunchAgent"
    else
      check_result warn "LCARS health LaunchAgent not loaded"
    fi
  fi

  # XACA-1269: installer-only agents + retired-agent inverse — the SAME shared
  # evaluator `aiteamforge doctor` calls (libexec/lib/launchagents.sh). Skipped
  # on the legacy fallback path where the lib itself is unavailable.
  if [ "$_LAUNCHAGENTS_LIB_OK" = true ]; then
    _xaca1269_check_installer_only_launchagents "$_la_dir" "$AITEAMFORGE_DIR" _xaca1269_doctor_emit
  fi

  echo ""
}

# Check permissions
check_permissions() {
  echo -e "${CYAN}Checking permissions...${NC}"
  echo ""

  # Working directory writable
  if [ -w "$AITEAMFORGE_DIR" ]; then
    check_result pass "Working directory writable"
  else
    check_result fail "Working directory not writable: ${AITEAMFORGE_DIR}"
  fi

  # Scripts executable
  if [ -x "${AITEAMFORGE_HOME}/bin/aiteamforge-cli.sh" ]; then
    check_result pass "CLI scripts executable"
  else
    check_result fail "CLI scripts not executable"
  fi

  echo ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Check: Mandatory Teams (XACA-1070-007)
#
# A "mandatory" team (share/teams/registry.json's "mandatory": true key —
# libexec/lib/mandatory-teams.sh is the ONE place that reads it, shared with
# the setup wizard's force-append and the upgrade backfill) is a team every
# fleet machine is expected to carry. Missing or unprovisioned here means
# force-append/backfill silently didn't run (or hasn't run yet on an
# existing install) — a real fault, not a cosmetic gap.
#
# RETURN-CODE CONTRACT — mirrored deliberately from mandatory-teams.sh's own
# header, do not collapse this: atf_mandatory_teams() exiting 1 means
# "registry.json could not be found/parsed", a DIFFERENT condition than
# "read it fine, zero teams are flagged mandatory" (exit 0, empty stdout).
# Treating both the same would make an unreadable registry silently report
# as "nothing to check" — exactly the failure shape XACA-1070 exists to
# prevent (a check that passes because it could not read its own input).
# Exit-0-empty is a CORRECT, EXPECTED state whenever no registry entry
# carries the flag, so this must PASS cleanly on it, never warn/skip. That
# state is reachable on any consumer pinned to a formula tag cut before
# XACA-1070's activation commit declared `spacedock`, on a downstream-edited
# registry, or if a future release retires the last mandatory team.
#
# XACA-0807: this check is duplicated (by necessity, not oversight) in
# libexec/commands/aiteamforge-doctor.sh — `aiteamforge doctor` and the
# standalone `aiteamforge-doctor` binary are two divergent, both-live copies
# reached by different entrypoints (see XACA-0807 for the full measurement).
# A check added to only one is invisible to half of all invocations; do not
# "fix" the duplication here, that is explicitly out of scope for XACA-1070.
# ─────────────────────────────────────────────────────────────────────────────
check_mandatory_teams() {
  echo -e "${CYAN}Checking mandatory teams...${NC}"
  echo ""

  if [ "$_MANDATORY_TEAMS_LIB_OK" != true ] || ! command -v atf_mandatory_teams >/dev/null 2>&1; then
    # PR #865 review, item 4 — see libexec/commands/aiteamforge-doctor.sh's
    # copy of this same gate for the full rationale (Formula + git guarantee
    # mandatory-teams.sh's presence in a real install, so "missing" is a
    # genuine FAULT there, not a shrug; the two copies previously disagreed
    # on this arm and now agree). Gated on the sibling common.sh existing
    # under the SAME AITEAMFORGE_HOME/libexec/lib -- present -> a real,
    # otherwise-populated install missing exactly this one file -> FAULT.
    # Absent -> AITEAMFORGE_HOME itself doesn't look like a real framework
    # root (the G5 test's deliberately unfaithful layout) -> degrade to WARN
    # rather than pile a second, redundant fault onto whatever the
    # framework-directory check already reported for that same root cause.
    if [ -f "${AITEAMFORGE_HOME}/libexec/lib/common.sh" ]; then
      check_result fail "mandatory-teams.sh not available even though this looks like a real install (common.sh is present) — cannot check mandatory team provisioning" \
        "Expected: ${AITEAMFORGE_HOME}/libexec/lib/mandatory-teams.sh (XACA-1070). Run: aiteamforge setup --upgrade  (repairs a partial or corrupted install)"
    else
      check_result warn "mandatory-teams.sh not available — cannot check mandatory team provisioning" \
        "Expected: ${AITEAMFORGE_HOME}/libexec/lib/mandatory-teams.sh (XACA-1070)"
    fi
    echo ""
    return
  fi

  # `|| _mand_rc=$?` (not a bare `local x=$(cmd)`, which always discards the
  # command substitution's exit status) survives this script's `set -eo
  # pipefail` (line 5) without losing the real return code we branch on below.
  local _mand_teams _mand_rc=0
  _mand_teams="$(atf_mandatory_teams)" || _mand_rc=$?

  if [ "$_mand_rc" -ne 0 ]; then
    # Registry unreadable/unparseable — a FAULT. atf_mandatory_teams() already
    # wrote the specific diagnostic to stderr; this still needs its own
    # check_result so it lands in TOTAL/FAILED_CHECKS and the exit code.
    check_result fail "Could not determine mandatory teams — share/teams/registry.json is missing or unparseable" \
      "Run: aiteamforge setup --upgrade  (re-provisions/repairs the tap's team registry; see the stderr diagnostic above for the exact parse failure) (XACA-1070)"
    echo ""
    return
  fi

  if [ -z "$_mand_teams" ]; then
    # A registry with no mandatory-flagged entry is a legitimate state, not a
    # fault: clean pass, not a warning, not a skip. Reachable on a consumer
    # pinned before XACA-1070 declared `spacedock`, or a downstream-edited
    # registry. Do NOT name a specific team in the message — membership is data.
    check_result pass "No mandatory teams declared in this registry"
    echo ""
    return
  fi

  local _team
  while IFS= read -r _team; do
    [ -n "$_team" ] || continue
    if atf_team_provisioned "$_team"; then
      check_result pass "Mandatory team '${_team}' is provisioned"
    else
      check_result fail "Mandatory team '${_team}' is MISSING or not provisioned on this machine" \
        "Run: aiteamforge upgrade  (the upgrade backfill provisions mandatory teams onto existing installs)"
    fi
  done <<EOF
$_mand_teams
EOF

  echo ""
}

# XACA-1918: retired persona files left in the working dir. Renders
# rpf_doctor_rows (libexec/lib/retired-persona-files.sh); report-only, see the
# libexec copy's header. Mirrored in libexec/commands/aiteamforge-doctor.sh (XACA-0807).
check_persona_orphans() {
  echo -e "${CYAN}Checking retired persona files...${NC}"
  echo ""

  if [ "$_RETIRED_PERSONA_LIB_OK" != true ] || ! command -v rpf_doctor_rows >/dev/null 2>&1; then
    check_result warn "retired-persona-files.sh not available — could not check for retired persona files" \
      "Expected: ${AITEAMFORGE_HOME}/libexec/lib/retired-persona-files.sh (XACA-1918)"
    echo ""
    return 0
  fi

  local _rows _sev _msg _detail
  _rows="$(rpf_doctor_rows "${AITEAMFORGE_HOME}/share/config/retired-persona-files.tsv" \
    "$AITEAMFORGE_DIR" "${AITEAMFORGE_HOME}/share")" || true
  while IFS="$(printf '\t')" read -r _sev _msg _detail; do
    case "$_sev" in
      pass|warn|fail)
        check_result "$_sev" "$_msg"
        if [ "$_sev" != pass ] && [ -n "$_detail" ]; then
          echo "    $_detail"
        fi
        ;;
      info) echo -e "  ${BLUE}i${NC} $_msg" ;;
    esac
  done <<EOF
$_rows
EOF
  echo ""
  return 0
}

# XACA-1865-009: can the release orchestrator route work on this machine's
# boards? Renders aitf_terminal_routing_report (libexec/lib/terminal-routing.sh);
# see that lib's header. WARN per board with no dispatchable / no
# coordinator-capable terminal (team names only), one PASS row when all boards
# are fine, WARN when terminal_roles.py is not on this box yet.
# terminal_roles.py: the framework (Cellar) copy first, then the working-dir copy.
# Mirrored in libexec/commands/aiteamforge-doctor.sh (XACA-0807).
check_terminal_routing() {
  echo -e "${CYAN}Checking terminal routing (release orchestrator seats)...${NC}"
  echo ""

  if [ "$_TERMINAL_ROUTING_LIB_OK" != true ] || ! command -v aitf_terminal_routing_report >/dev/null 2>&1; then
    check_result warn "terminal-routing.sh not available — could not check terminal routing" \
      "Expected: ${AITEAMFORGE_HOME}/libexec/lib/terminal-routing.sh (XACA-1865)"
    echo ""
    return 0
  fi

  local roles_py report _sev _msg _detail
  roles_py="$(aitf_terminal_roles_script \
    "${AITEAMFORGE_HOME}/share/kanban-hooks/terminal_roles.py" \
    "${AITEAMFORGE_DIR}/kanban-hooks/terminal_roles.py")"
  report="$(aitf_terminal_routing_report "$roles_py" "${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}")" || true
  while IFS="$(printf '\t')" read -r _sev _msg _detail; do
    case "$_sev" in
      pass|warn|fail)
        check_result "$_sev" "$_msg"
        # This doctor's check_result has no detail column; the fix hint is the
        # point of a WARN row, so print it.
        if [ "$_sev" != pass ] && [ -n "$_detail" ]; then
          echo "    $_detail"
        fi
        ;;
      info) echo -e "  ${BLUE}i${NC} $_msg" ;;
      *) : ;;
    esac
  done <<TREOF
$report
TREOF

  echo ""
  return 0
}

# XACA-1225-021: vault credential-tier readiness. Renders
# aitf_vault_readiness_report (libexec/lib/vault-readiness.sh); see that lib's
# header for the checks and severity rule. Mirrored in
# libexec/commands/aiteamforge-doctor.sh (XACA-0807).
check_vault_readiness() {
  echo -e "${CYAN}Checking vault credential tier readiness...${NC}"
  echo ""

  if [ "$_VAULT_READINESS_LIB_OK" != true ] || ! command -v aitf_vault_readiness_report >/dev/null 2>&1; then
    check_result warn "vault-readiness.sh not available — could not check the vault credential tier" \
      "Expected: ${AITEAMFORGE_HOME}/libexec/lib/vault-readiness.sh"
    echo ""
    return
  fi

  local report _sev _msg _detail
  report="$(aitf_vault_readiness_report "${AITEAMFORGE_DIR}/scripts" "${AITEAMFORGE_DIR}/kanban-hooks")" || true
  while IFS="$(printf '\t')" read -r _sev _msg _detail; do
    case "$_sev" in
      pass|warn|fail) check_result "$_sev" "$_msg" "$_detail" ;;
      info) echo -e "  ${BLUE}i${NC} $_msg" ;;
      *) : ;;
    esac
  done <<VREOF
$report
VREOF

  echo ""
}

# XACA-1599-007: Claude Code plugin LSP binaries. FAIL-CLOSED: renders
# `kb-sync-plugins binaries`, which requires every enabled LSP plugin's binary to be
# present (a declared probe is authoritative: /usr/bin/sourcekit-lsp alone proves
# nothing), the plugin->binary map to cover every enabled LSP plugin (and match the
# plugin's own lspServers command), and claude to meet minClaudeVersion. A missing
# tool, a missing manifest or any unexpected exit status is a FAIL, never a pass.
# Mirrored in libexec/commands/aiteamforge-doctor.sh (XACA-0807).
check_plugin_binaries() {
  echo -e "${CYAN}Checking Claude Code plugin binaries...${NC}"
  echo ""

  local tool manifest report rc
  tool="${AITEAMFORGE_DIR}/scripts/kb-sync-plugins"
  manifest="${AITEAMFORGE_DIR}/.claude/plugins-manifest.json"

  if [ ! -x "$tool" ]; then
    check_result fail "kb-sync-plugins not installed -- cannot verify plugin binaries" "Expected: $tool"
    echo ""
    return
  fi
  if [ ! -f "$manifest" ]; then
    check_result fail "plugins-manifest.json missing -- cannot verify plugin binaries" "Expected: $manifest"
    echo ""
    return
  fi

  report="$(KBSPL_MANIFEST="$manifest" "$tool" binaries 2>&1)" && rc=0 || rc=$?
  # Every arm names its OWN cause, and the report is shown exactly once: the pass arm hands it to
  # check_result (shown only with --verbose); each other arm passes no detail and prints it below,
  # so --verbose cannot print a failing report twice (XACA-1599-017).
  #   0  all present            1  a binary is missing        3  cannot verify
  #   70 kb-sync-plugins itself crashed (a bug, not a missing binary: XACA-1599-016; a Python
  #      traceback used to exit 1 and read as "binary missing")
  case "$rc" in
    0) check_result pass "Plugin binaries present; claude meets the version floor" "$report" ;;
    1) check_result fail "Required plugin binary missing (fix: kb-sync-plugins binaries --install)" ;;
    3)
      case "$report" in
        # Warn only for the clean case: the tool's own "binaries" no-hosted line AND a claude
        # that meets the floor. A malformed registry ("nothing can be verified") or a claude
        # that is BELOW_FLOOR/UNRUNNABLE also prints NO_HOSTED_TEAMS and must stay a failure.
        *"NO_HOSTED_TEAMS: binaries --"*"(floor "*"): OK"*)
          # Nothing resolved on this machine, so nothing was checked: neither a pass nor a failure.
          check_result warn "Plugin binaries: nothing to verify -- no team on this machine resolves to an existing session directory" ;;
        *"claude ? (floor "*"): UNRUNNABLE"*)
          # XACA-2042: the tool prints this line only after the manifest, the binary map and the
          # team registry passed, and a missing binary is rc 1, so claude is the only problem left.
          # A claude that is installed but does not run, or is not on PATH (the only place the tool
          # looks), prints the same line. Only CI may go on, and only when claude is not there at all.
          if [ -n "${KBSPL_CLAUDE:-}" ] || _x1097_resolve claude >/dev/null; then
            check_result fail "Plugin binaries unverifiable (claude is installed but not on PATH, or 'claude --version' fails) -- not a pass"
          elif [ "${GITHUB_ACTIONS:-}" = "true" ] || [ "${CI:-}" = "true" ]; then
            check_result warn "Plugin binaries not verified: Claude Code not found (expected-absent in CI)"
          else
            check_result fail "Plugin binaries cannot be verified: Claude Code not found (install: npm install -g @anthropic-ai/claude-code)"
          fi
          ;;
        *)
          check_result fail "Plugin binaries unverifiable (manifest, binary map or claude problem) -- not a pass" ;;
      esac
      ;;
    70) check_result fail "kb-sync-plugins crashed (a bug in the tool, not a missing binary; rc=70)" ;;
    *) check_result fail "kb-sync-plugins binaries failed unexpectedly (rc=$rc)" ;;
  esac
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$report" | sed 's/^/    /'
  fi

  echo ""
}

# Check post-install structure via validate-install library
check_install() {
  echo -e "${CYAN}Checking post-install structure...${NC}"
  echo ""

  # Locate validate-install library alongside this script's framework home
  local val_lib=""
  for _cand in \
      "${AITEAMFORGE_HOME}/libexec/lib/validate-install.sh" \
      "$(dirname "$(realpath "$0" 2>/dev/null || echo "$0")")/../libexec/lib/validate-install.sh"; do
    if [ -f "$_cand" ]; then
      val_lib="$_cand"
      break
    fi
  done

  if [ -z "$val_lib" ]; then
    echo -e "${YELLOW}⚠ validate-install library not found — skipping${NC}"
    echo "  Expected: ${AITEAMFORGE_HOME}/libexec/lib/validate-install.sh"
    WARNING_CHECKS=$((WARNING_CHECKS + 1))
    TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
    return
  fi

  # Source and run — the library manages its own output and counters
  source "$val_lib"
  if validate_installation "${AITEAMFORGE_DIR}"; then
    PASSED_CHECKS=$((PASSED_CHECKS + _VAL_PASS))
    WARNING_CHECKS=$((WARNING_CHECKS + _VAL_WARN))
    TOTAL_CHECKS=$((TOTAL_CHECKS + _VAL_PASS + _VAL_WARN + _VAL_FAIL))
  else
    PASSED_CHECKS=$((PASSED_CHECKS + _VAL_PASS))
    WARNING_CHECKS=$((WARNING_CHECKS + _VAL_WARN))
    FAILED_CHECKS=$((FAILED_CHECKS + _VAL_FAIL))
    TOTAL_CHECKS=$((TOTAL_CHECKS + _VAL_PASS + _VAL_WARN + _VAL_FAIL))
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# XACA-1131: ttyd terminal-bridge readiness.
#
# DECISION (XACA-1131-001, option b): ttyd is deliberately NOT a formula
# dependency. The bridge is config-gated OFF by default
# (~/.aiteamforge/ttyd-bridge.json), and most consumers never open an iPad
# cockpit pane, so `depends_on "ttyd"` would add a network-terminal binary to
# every install to serve a feature most boxes have not enabled. The price of
# keeping it optional is that ttyd can be missing on a box that HAS enabled the
# bridge; kb-ttyd-bridge.sh then renders LaunchAgents whose jobs cannot start
# (its soft-fail is deliberate). Before this check nothing reported that state,
# so the cockpit panes were dead with no signal. The invariant this enforces:
# a consumer is never SILENTLY unable to run a feature the product ships.
#
#   config absent / bridge would treat it as OFF -> pass, and the line still
#                                  says whether ttyd is present
#   config present but unparseable -> warn (the bridge treats it as OFF)
#   enabled, ttyd missing          -> FAIL (fix: brew install ttyd)
#   enabled, ttyd present          -> pass
#
# "ENABLED" MUST MEAN WHAT THE BRIDGE MEANS, not what looks reasonable. The
# bridge's _config_get runs python json.load, requires a JSON-object root,
# prints a bool as true/false and ANY other value as-is, and _feature_enabled
# compares that output (after the shell strips trailing newlines) to "true".
# So {"enabled": "true"} (a STRING) is ON to the bridge, and a file holding
# two JSON documents is unparseable and therefore OFF. A first cut of this
# check used jq and got both wrong: it passed the string case as "disabled"
# (the very silent failure this check exists to catch) and failed the
# two-document case (PR #1586 review). The python below reproduces the
# bridge's decision; tests/test-xaca-1028-ttyd-template-resolver.sh T21 runs
# a table of config shapes through BOTH this function and the bridge's real
# _config_get and fails on any disagreement, so the two cannot drift silently.
#
# ttyd resolution mirrors the bridge's _render: command -v ttyd, else the
# Homebrew prefix path it writes into the plist. KB_TTYD_CONFIG and
# AITF_DOCTOR_TTYD_FALLBACK exist for the test sandbox.
# ─────────────────────────────────────────────────────────────────────────────
check_ttyd_bridge() {
  echo -e "${CYAN}Checking terminal bridge (ttyd)...${NC}"
  echo ""
  local cfg="${KB_TTYD_CONFIG:-$HOME/.aiteamforge/ttyd-bridge.json}"
  local fallback="${AITF_DOCTOR_TTYD_FALLBACK:-/opt/homebrew/bin/ttyd}"
  local ttyd_path="" state="off"

  ttyd_path="$(command -v ttyd 2>/dev/null || true)"
  if [ -z "$ttyd_path" ] && [ -x "$fallback" ]; then
    ttyd_path="$fallback"
  fi

  if [ -f "$cfg" ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      check_result warn "python3 not found -- cannot read the terminal-bridge config" "Config: $cfg"
      echo ""
      return
    fi
    # Prints on | off | unparseable. See the header: this is the bridge's rule.
    state="$(CFG="$cfg" python3 -c '
import json, os
try:
    with open(os.environ["CFG"]) as fh:
        doc = json.load(fh)
    if not isinstance(doc, dict):
        raise ValueError("root is not an object")
except Exception:
    print("unparseable")
    raise SystemExit(0)
val = doc.get("enabled", "false")
out = ("true" if val else "false") if isinstance(val, bool) else str(val)
print("on" if out.rstrip("\n") == "true" else "off")
' 2>/dev/null)" || state="unparseable"
    [ -n "$state" ] || state="unparseable"
  fi

  case "$state" in
    on)
      if [ -n "$ttyd_path" ]; then
        check_result pass "Terminal bridge enabled; ttyd present (${ttyd_path})" "Config: $cfg"
      else
        check_result fail "Terminal bridge ENABLED but ttyd is not installed -- its LaunchAgents cannot start (fix: brew install ttyd && kb-ttyd-bridge.sh reconcile)" "Config: $cfg"
      fi
      ;;
    unparseable)
      check_result warn "Terminal bridge config is not a valid JSON object -- the bridge treats it as DISABLED" "Config: $cfg"
      ;;
    *)
      if [ -n "$ttyd_path" ]; then
        check_result pass "Terminal bridge disabled (ttyd present: ${ttyd_path})" "Enable in: $cfg"
      else
        check_result pass "Terminal bridge disabled (ttyd not installed; required only if you enable it: brew install ttyd)" "Enable in: $cfg"
      fi
      ;;
  esac
  echo ""
}

# XACA-1624-003: Claude Code L1 managed policy (root-owned; blocks superpowers, commit-commands,
# ralph-loop). Verdicts come from libexec/lib/managed-policy-status.sh (shared with the other
# doctor and `aiteamforge upgrade`): OK is the only PASS; absent/stale is a WARN with the exact
# full-path install command; anything unreadable is a WARN "cannot determine", never a PASS.
# Skipped (INFO, not counted) on the dev machine and for staged/sandbox CLAUDE_CONFIG_DIR.
# This check never installs anything and never runs sudo. Mirrored in
# libexec/commands/aiteamforge-doctor.sh.
check_managed_policy() {
  echo -e "${CYAN}Checking Claude Code managed policy...${NC}"
  echo ""

  if [ "$_MANAGED_POLICY_LIB_OK" != true ]; then
    check_result warn "Claude Code managed policy: cannot determine status (managed-policy-status.sh not available)" \
      "Expected: ${AITEAMFORGE_HOME}/libexec/lib/managed-policy-status.sh (XACA-1624). Run: aiteamforge upgrade"
    echo ""
    return 0
  fi

  atf_mp_evaluate "$AITEAMFORGE_DIR"
  case "$ATF_MP_VERDICT" in
    SKIP) echo -e "${BLUE}ℹ${NC} ${ATF_MP_SUMMARY}" ;;
    OK) check_result pass "$ATF_MP_SUMMARY" ;;
    *)
      check_result warn "$ATF_MP_SUMMARY"
      printf '%s\n' "$ATF_MP_HINT" | sed 's/^/    /'
      ;;
  esac
  echo ""
}

# Run checks based on component
case "$CHECK_COMPONENT" in
  dependencies)
    check_dependencies
    ;;
  framework)
    check_framework
    ;;
  helpers-drift)
    check_kanban_helpers_inventory
    ;;
  config)
    check_config
    ;;
  services)
    check_services
    ;;
  permissions)
    check_permissions
    ;;
  install)
    check_install
    ;;
  mandatory-teams)
    check_mandatory_teams
    ;;
  persona-orphans)
    check_persona_orphans
    ;;
  terminal-routing)
    check_terminal_routing
    ;;
  vault-readiness)
    check_vault_readiness
    ;;
  plugin-binaries)
    check_plugin_binaries
    ;;
  ttyd-bridge)
    check_ttyd_bridge
    ;;
  managed-policy)
    check_managed_policy
    ;;
  all)
    check_dependencies
    check_framework
    check_kanban_helpers_inventory
    check_config
    check_services
    check_permissions
    check_install
    check_mandatory_teams
    check_terminal_routing
    check_persona_orphans
    check_vault_readiness
    check_plugin_binaries
    check_ttyd_bridge
    check_managed_policy
    ;;
  *)
    echo -e "${RED}ERROR: Unknown component: ${CHECK_COMPONENT}${NC}" >&2
    usage >&2
    exit 1
    ;;
esac

# Summary
echo -e "${BOLD}Summary${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Total checks:    ${TOTAL_CHECKS}"
echo -e "Passed:          ${GREEN}${PASSED_CHECKS}${NC}"
echo -e "Warnings:        ${YELLOW}${WARNING_CHECKS}${NC}"
echo -e "Failed:          ${RED}${FAILED_CHECKS}${NC}"
echo ""

# Overall status
if [ $FAILED_CHECKS -eq 0 ]; then
  if [ $WARNING_CHECKS -eq 0 ]; then
    echo -e "${GREEN}✓ All checks passed - aiteamforge is healthy!${NC}"
    exit 0
  else
    echo -e "${YELLOW}⚠ Some warnings detected - aiteamforge should work but has minor issues${NC}"
    exit 0
  fi
else
  echo -e "${RED}✗ Some checks failed - aiteamforge may not function correctly${NC}"
  echo ""
  if [ "$FIX" = true ]; then
    echo "Attempting to fix issues..."
    # Placeholder for auto-fix functionality
    echo "(Auto-fix not yet implemented)"
  else
    echo "Run with --fix to attempt automatic fixes"
    echo "Or run: aiteamforge setup --upgrade"
  fi
  exit 1
fi
