#!/bin/bash
# aiteamforge-doctor.sh
# Comprehensive health check and diagnostics for aiteamforge installation
# Verifies dependencies, configuration, services, and system health

set -eo pipefail

# XACA-1934: doctor is read-only toward the keg. Python it starts from the keg
# (e.g. lcars_ports.py in check_lcars_port_drift) would otherwise write
# __pycache__/*.pyc INTO the Cellar, and launchd WatchPaths on the Cellar dir is
# recursive, so that write fired com.aiteamforge.cellar-watch: a full working-dir
# refresh caused by a health check. Exported so every child python inherits it.
# A python run with -I or -E IGNORES this variable: such a launch must pass -B.
export PYTHONDONTWRITEBYTECODE=1

# Get framework location
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBEXEC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Source shared libraries
source "${LIBEXEC_DIR}/lib/common.sh"
source "${LIBEXEC_DIR}/lib/config.sh"
source "${LIBEXEC_DIR}/lib/constants.sh"
# XACA-0734: shared LaunchAgent vocabulary — mandatory set, opt-out sentinel, and
# the render+load helper backing the `--fix` backstop in check_launchagents /
# _apply_remediation. Must come after common.sh (print_*/_aitf_launchctl) and
# config.sh (get_working_dir, used by the renderer to resolve {{AITEAMFORGE_DIR}}).
source "${LIBEXEC_DIR}/lib/launchagents.sh"
# XACA-0650: resolve tap-owned venv Python (sets AITEAMFORGE_PYTHON)
# shellcheck source=../lib/python-env.sh
[ -f "${LIBEXEC_DIR}/lib/python-env.sh" ] && source "${LIBEXEC_DIR}/lib/python-env.sh" 2>/dev/null || true
# XACA-0655: path resolvers for check_board_resolution — use the SAME resolver
# functions the runtime uses (kanban-dir resolution, org placeholder detection)
# rather than reinventing path logic. Both carry include-guards (idempotent).
# shellcheck source=../lib/aiteamforge-paths.sh
[ -f "${LIBEXEC_DIR}/lib/aiteamforge-paths.sh" ] && source "${LIBEXEC_DIR}/lib/aiteamforge-paths.sh" 2>/dev/null || true
# shellcheck source=../lib/kanban-paths.sh
[ -f "${LIBEXEC_DIR}/lib/kanban-paths.sh" ] && source "${LIBEXEC_DIR}/lib/kanban-paths.sh" 2>/dev/null || true
# XACA-1322-013: shared vault-fetch.js/vault-keygen.js drift detector, also
# sourced by validate-install.sh -- ONE implementation for both callers (see
# vault-drift.sh's own header comment for why the duplicate mattered).
# shellcheck source=../lib/vault-drift.sh
[ -f "${LIBEXEC_DIR}/lib/vault-drift.sh" ] && source "${LIBEXEC_DIR}/lib/vault-drift.sh" 2>/dev/null || true
# XACA-1225-021: vault credential-tier readiness (node / libsodium-wrappers /
# vault-fetch smoke) — ONE implementation shared with bin/aiteamforge-doctor.sh
# and msg-client-deps.sh's install-time loud warning.
# shellcheck source=../lib/vault-readiness.sh
[ -f "${LIBEXEC_DIR}/lib/vault-readiness.sh" ] && source "${LIBEXEC_DIR}/lib/vault-readiness.sh" 2>/dev/null || true
# XACA-1070-007: mandatory-team vocabulary (atf_mandatory_teams/
# atf_is_mandatory_team/atf_team_provisioned) — the SAME lib the setup
# wizard's force-append and the upgrade backfill source, so this doctor
# check can never silently disagree with them about which teams are
# mandatory or what "provisioned" means. Sourced defensively, same idiom as
# the two libs immediately above: a partially-upgraded install missing this
# file degrades check_mandatory_teams() to a single warning rather than
# aborting the whole doctor run under this script's `set -eo pipefail`.
# shellcheck source=../lib/mandatory-teams.sh
[ -f "${LIBEXEC_DIR}/lib/mandatory-teams.sh" ] && source "${LIBEXEC_DIR}/lib/mandatory-teams.sh" 2>/dev/null || true

# XACA-1865-009: terminal routing verdicts (one renderer shared with
# bin/aiteamforge-doctor.sh). Defensive: absent => check_terminal_routing WARNs.
# shellcheck source=/dev/null
[ -f "${LIBEXEC_DIR}/lib/terminal-routing.sh" ] && source "${LIBEXEC_DIR}/lib/terminal-routing.sh" 2>/dev/null || true
# XACA-1918: retired-persona manifest reader (canonical in dev-team tap-src/, mirrored).
[ -f "${LIBEXEC_DIR}/lib/retired-persona-files.sh" ] && source "${LIBEXEC_DIR}/lib/retired-persona-files.sh" 2>/dev/null || true

# XACA-1624-003: managed-policy status — the SAME lib bin/aiteamforge-doctor.sh and
# `aiteamforge upgrade` source. Defensive: absent => WARN "cannot determine", never PASS.
_MANAGED_POLICY_LIB_OK=false
if [ -f "${LIBEXEC_DIR}/lib/managed-policy-status.sh" ]; then
  # shellcheck source=../lib/managed-policy-status.sh
  source "${LIBEXEC_DIR}/lib/managed-policy-status.sh" 2>/dev/null && _MANAGED_POLICY_LIB_OK=true
fi

# Version — read from VERSION file (single source of truth)
_find_version() { for p in "${LIBEXEC_DIR}/../VERSION" "${LIBEXEC_DIR}/../../VERSION"; do [ -f "$p" ] && cat "$p" | tr -d '[:space:]' && return; done; echo "unknown"; }
VERSION="$(_find_version)"

# Counters
TOTAL_CHECKS=0
PASSED_CHECKS=0
FAILED_CHECKS=0
WARNING_CHECKS=0

# Options
VERBOSE=false
FIX=false
CHECK_COMPONENT="all"
PREFLIGHT=false   # XACA-0655-004: first-launch fast/critical self-heal subset

# Usage
usage() {
  cat <<EOF
AITeamForge Doctor v${VERSION}
Comprehensive health check and diagnostics

Usage: aiteamforge doctor [options]

Options:
  --verbose              Show detailed diagnostic information
  --fix                  Attempt to fix common issues
  --check <component>    Check specific component only
  -v, --version          Show version
  -h, --help             Show this help

Components:
  dependencies    External dependencies (brew, node, python, etc.)
  tap-trust       Homebrew tap-trust gate (untrusted tap blocks upgrades) (XACA-0676)
  python-venv     Tap-owned Python venv + required packages + real import test (XACA-0650/0655)
  framework       Framework installation integrity
  version-drift   Cellar vs working-dir version drift (XACA-0578)
  helpers-drift   Installed kanban-helpers.sh function inventory vs shipped template (XACA-1095)
  vault-drift     vault-fetch.js / vault-keygen.js vs shipped copy byte drift (XACA-1322)
  vault-readiness node + libsodium-wrappers + vault-fetch smoke for routed teams (XACA-1225-021)
  plugin-binaries LSP binaries for enabled Claude Code plugins + claude version floor (XACA-1599-007; in the default run since PR-B)
  ttyd-bridge     ttyd present when the iPad cockpit terminal bridge is enabled (XACA-1131)
  managed-policy  Claude Code L1 managed policy installed and current (XACA-1624)
  config          Configuration files and validity
  board           Kanban board resolution + template/stub-collision detection (XACA-0655)
  terminal-routing  Boards with no dispatchable / no coordinator-capable terminal (XACA-1865)
  connect         Cockpit connect scripts: every shipped team template + installed instances (XACA-0845, XACA-1871)
  services        Running services + LCARS server durability (XACA-0655)
  lcars-port-drift  LCARS server bound to a non-canonical port (XACA-0706/0613)
  lcars-python-runtime  LCARS python >=3.10 floor + launchd-context resolver + server.py 3.9-safety (XACA-0713)
  release-test-python  A python3 that can run the release-test suite (pytest + provider 'requires'); slow, not in --preflight (XACA-2001)
  launchagents    LaunchAgent status
  git             Git repository health
  network         Network connectivity (Tailscale if configured)
  disk            Disk space for kanban backups
  mandatory-teams Missing/unprovisioned mandatory team fleet install (XACA-1070)
  persona-orphans Retired persona files still in the working dir + unlisted orphans; report-only (XACA-1918)
  ci-capability   CI runner capability state: dormant|enabled|paused|pending|misconfigured + provision skew (XACA-1443-004)
  all             Run all checks (default)

Examples:
  aiteamforge doctor                    # Run all health checks
  aiteamforge doctor --verbose          # Detailed diagnostics
  aiteamforge doctor --check services   # Check services only
  aiteamforge doctor --fix              # Auto-fix common issues

Exit Codes:
  0 - All checks passed
  1 - Warnings detected (system should work)
  2 - Failures detected (system may not work correctly)
EOF
}

# Parse arguments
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
    --preflight)
      # XACA-0655-004: first-launch self-heal. Runs only the fast/critical
      # subset (venv+iterm2 import, board resolution, server durability),
      # auto-applies SAFE remediations SILENTLY, logs one line per action, and
      # never blocks. Implies --fix; output is summarized to a single line.
      PREFLIGHT=true
      FIX=true
      DOCTOR_QUIET=true
      shift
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
      print_error "Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

# Check result tracker
check_result() {
  local status=$1
  local message=$2
  local detail="${3:-}"

  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))

  case $status in
    pass)
      print_success "$message"
      PASSED_CHECKS=$((PASSED_CHECKS + 1))
      ;;
    fail)
      print_error "$message"
      FAILED_CHECKS=$((FAILED_CHECKS + 1))
      ;;
    warn)
      print_warning "$message"
      WARNING_CHECKS=$((WARNING_CHECKS + 1))
      ;;
  esac

  if [ "$VERBOSE" = true ] && [ -n "$detail" ]; then
    echo "    $detail"
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# XACA-1097 DEFECT 2 (XACA-1097-016 follow-up): shared external-tool
# resolver, FILE SCOPE.
#
# This one function now backs EVERY binary-resolution need in this file:
# attempt_remediation()'s "venv" case, check_tap_trust() (both need brew),
# AND check_dependencies() below (python3/node/jq/gh/git/claude/convert).
# It used to be split into TWO helpers — this one (brew-only, two-prefix,
# file scope) plus a second, general-purpose one nested inside
# check_dependencies() — which was itself a fresh instance of the dual-
# doctor drift this ticket's fix exists to reduce (subitem 005 / XACA-0807):
# bin/aiteamforge-doctor.sh had only the nested resolver, libexec had both.
# Folded into ONE so there is exactly one resolution helper per doctor copy,
# with the same name and shape in both.
#
# Root cause: this script is routinely invoked under a non-login PATH
# (launchd, a bare script run, CI) that can exclude wherever a real
# login+interactive shell would find a tool. `command -v` alone under that
# inherited PATH produced phantom "not found" verdicts for tools
# demonstrably installed and in daily use (measured: node, gh, claude all
# reported missing on M1Pro under a restricted PATH; brew itself can go
# missing the same way, silently suppressing postinstall/tap-trust checks).
#
# Resolution order (see scratchpad/resolver-design-note.md for the measured
# evidence this is built from):
#   1. Ambient PATH (`command -v`) — fast path, already correct whenever
#      this script happens to run with a full PATH. Covers brew's common
#      case immediately, same as before.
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
#      capture subshell at fork time, shared across every caller (brew
#      included). See its own header block below. Brew does not
#      strictly need this stage (it only ever lives at one of two fixed
#      prefixes, unlike node/gh/claude, which relocate) but sharing it costs
#      nothing extra: the spawn only happens at all if stage 1 already
#      missed, and it happens at most once regardless of how many callers
#      hit that path.
#   3. Explicit prefix fallback (/opt/homebrew/bin, /usr/local/bin,
#      ~/.local/bin) for the launchd/daemon case where $SHELL/profile
#      startup itself is unavailable or fails. Brew's original two prefixes
#      are both in this list.
# Every candidate is executable-tested before being trusted. PATH entries are
# split on ':' only (via `read -a`, never an unquoted word-split) so a
# directory containing spaces (e.g. Herd's "Application Support" path, a real
# measured case) resolves correctly instead of breaking apart.
#
# tests/test-xaca-1097-doctor-phantom-deps.sh extracts this function by name
# via its own sed range (in addition to check_result()/check_dependencies()),
# so file-scope placement does not fall outside the sandboxed extraction.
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
# check_dependencies() first (e.g. attempt_remediation()'s standalone `--fix
# venv` path, or check_tap_trust()'s brew lookup) still degrades safely:
# _x1097_resolve() calls this function itself as a fallback, so the probe
# still runs — once, inside that one subshell — rather than being silently
# skipped.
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

# ─────────────────────────────────────────────────────────────────────────────
# Remediation dispatch (XACA-0655-003)
#
# attempt_remediation <issue-kind> [--apply]
#
# Single reusable remediation engine shared by `doctor --fix` AND the
# first-launch preflight self-heal (XACA-0655-004). Each issue-kind maps to a
# remediation classified SAFE (idempotent, auto-applicable) or RISKY (re-runs
# setup / rewrites config — print-only, NEVER auto-applied).
#
# Modes:
#   default (no --apply): PRINT the exact fix command, do not run it.
#   --apply             : auto-run SAFE remediations; still print-only for RISKY.
#
# Returns 0 if a remediation was applied or printed; 1 on unknown kind.
# Every applied action is logged to stdout (callers may redirect).
#
# issue-kinds:
#   venv        SAFE  — brew postinstall aiteamforge  (re-provision venv + deps)
#   keepalive   SAFE  — launchctl load lcars-health plist
#   server      SAFE  — aiteamforge start kanban
#   board|setup RISKY — print `aiteamforge setup` (rewrites config — never auto)
# ─────────────────────────────────────────────────────────────────────────────
REMEDIATION_LOG=""   # populated with one line per action taken/suggested
_remediation_note() {
  # Append a line to the in-memory remediation log AND echo it.
  local line="$1"
  REMEDIATION_LOG="${REMEDIATION_LOG}${line}"$'\n'
  echo "$line"
}

attempt_remediation() {
  local kind="$1"
  local apply=false
  [ "${2:-}" = "--apply" ] && apply=true

  case "$kind" in
    venv)
      # SAFE: idempotent — brew postinstall re-provisions the venv from
      # requirements.txt without touching user config.
      if [ "$apply" = true ]; then
        _remediation_note "[fix] venv: running 'brew postinstall aiteamforge'"
        local _venv_brew
        if _venv_brew="$(_x1097_resolve brew)"; then
          if "$_venv_brew" postinstall aiteamforge >/dev/null 2>&1; then
            _remediation_note "[fix] venv: brew postinstall completed"
          else
            _remediation_note "[fix] venv: brew postinstall FAILED — run manually: brew postinstall aiteamforge"
          fi
        else
          _remediation_note "[fix] venv: brew not found — install Homebrew, then: brew postinstall aiteamforge"
        fi
      else
        _remediation_note "[suggest] venv: brew postinstall aiteamforge"
      fi
      ;;
    keepalive)
      # SAFE: idempotent — launchctl load is a no-op if already loaded, and the
      # render path below rewrites a plist from the shipped template.
      #
      # XACA-0734: this used to be load-only. When the plist was MISSING it just
      # printed "run: aiteamforge setup" and gave up — so a box that never had the
      # agent stayed broken, and `doctor --fix` (the thing you run precisely when
      # something is broken) could not fix it. Now --fix renders the plist from the
      # template and loads it, using the shared lib so this does not become a fourth
      # copy of the render logic.
      local _ka_agent="com.aiteamforge.lcars-health.plist"
      local _ka_dir="${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}"
      local plist="${_ka_dir}/${_ka_agent}"
      if [ "$apply" = true ]; then
        if [ -f "$plist" ]; then
          _remediation_note "[fix] keepalive: launchctl load ${plist}"
          local _ka_stderr
          _ka_stderr="$(_aitf_launchctl load "$plist" 2>&1 >/dev/null)" || \
            _remediation_note "[fix] keepalive: launchctl load returned non-zero (${_ka_stderr:-may already be loaded})"
        elif ! _xaca0734_launchagents_applicable; then
          # XACA-0734 review, BLOCKING 1: this install RECORDED that it has no
          # LaunchAgents (cockpit / kanban declined). `--fix` must not "fix" a box
          # into a state it deliberately opted out of — on a cockpit box the
          # lcars-health agent would poll an LCARS server that runs on a DIFFERENT
          # machine, failing on every tick forever.
          _remediation_note "[info] keepalive: not applicable — $(_xaca0734_launchagents_skip_reason)"
        elif _xaca0734_is_opted_out "$_ka_agent"; then
          # Recorded opt-out — the user removed this on purpose. Absence is the
          # CORRECT state; report it as information, never as a failure to fix.
          _remediation_note "[info] keepalive: ${_ka_agent} is opted out ($(_xaca0734_optout_file)) — leaving it absent"
        else
          _remediation_note "[fix] keepalive: plist missing — rendering ${plist} from template"
          # XACA-0734: discoverability hint on the materialize path — mirrors
          # update_launchagents' identical hint in aiteamforge-upgrade.sh.
          _xaca0734_print_optout_hint "$_ka_agent"
          local _ka_framework
          _ka_framework="$(get_framework_dir)"
          if _xaca0734_render_and_load_launchagent "$_ka_agent" "$_ka_framework" "$_ka_dir"; then
            _remediation_note "[fix] keepalive: rendered and loaded ${_ka_agent}"
          elif [ -f "$plist" ]; then
            # Rendered, but launchd did not register it (load returns 0 even on
            # reject — hence the launchctl list verify inside the lib helper).
            _remediation_note "[fix] keepalive: rendered ${plist} but it did not register — activate with: launchctl load ${plist}"
          else
            _remediation_note "[fix] keepalive: could not render ${_ka_agent} (template missing?) — run: aiteamforge setup"
          fi
        fi
      else
        if ! _xaca0734_launchagents_applicable; then
          _remediation_note "[info] keepalive: not applicable — $(_xaca0734_launchagents_skip_reason)"
        elif _xaca0734_is_opted_out "$_ka_agent"; then
          _remediation_note "[info] keepalive: ${_ka_agent} is opted out — nothing to do"
        elif [ -f "$plist" ]; then
          _remediation_note "[suggest] keepalive: launchctl load ${plist}"
        else
          _remediation_note "[suggest] keepalive: render + load ${_ka_agent} (aiteamforge doctor --fix)"
          _xaca0734_print_optout_hint "$_ka_agent"
        fi
      fi
      ;;
    server)
      # SAFE: idempotent — `aiteamforge start kanban` leaves a healthy server
      # running and only (re)launches a missing one.
      #
      # PREFLIGHT EXCEPTION (XACA-0655 review fix): in --preflight mode we are
      # running at the very top of `aiteamforge start`, which is itself about to
      # bring the server up. Shelling out to `aiteamforge start kanban` here is
      # both premature (the parent start does it moments later) AND the trigger
      # for first-launch recursion. So under preflight we never auto-start the
      # server — we only record a suggestion. (The start.sh re-entry guard is the
      # hard backstop; this keeps the behavior correct, not just non-fatal.)
      if [ "$apply" = true ] && [ "${PREFLIGHT:-false}" != true ]; then
        _remediation_note "[fix] server: aiteamforge start kanban"
        if command -v aiteamforge >/dev/null 2>&1; then
          aiteamforge start kanban >/dev/null 2>&1 || \
            _remediation_note "[fix] server: 'aiteamforge start kanban' returned non-zero"
        else
          _remediation_note "[fix] server: 'aiteamforge' not on PATH — run: aiteamforge start kanban"
        fi
      else
        _remediation_note "[suggest] server: aiteamforge start kanban"
      fi
      ;;
    board|setup)
      # RISKY: `aiteamforge setup` rewrites configuration — too risky to auto-apply.
      # ALWAYS print-only, even under --apply.
      _remediation_note "[manual] config/board: aiteamforge setup  (rewrites config — apply manually)"
      ;;
    *)
      return 1
      ;;
  esac
  return 0
}

# Banner — suppressed in quiet preflight mode (XACA-0655-004).
if [ "${DOCTOR_QUIET:-false}" != "true" ]; then
  [[ -t 1 ]] && clear
  print_header "AITEAMFORGE DOCTOR - HEALTH CHECK"
fi

# Check: External Dependencies
check_dependencies() {
  # XACA-1097-019: prime the login-shell PATH probe ONCE, here, as a direct
  # (non-`$( )`) call in this function's own (parent) scope — see
  # _x1097_prime_login_path()'s header comment for why this specific call
  # site is what makes the memoization actually take effect process-wide.
  _x1097_prime_login_path

  print_section "Checking External Dependencies"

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

    # Check authentication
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
  # XACA-0698: iTerm2 and Claude Code are intentionally absent on headless CI
  # runners (GH Actions macOS). We downgrade these to 'warn' in CI so the doctor
  # exit-code stays clean for the 'aiteamforge doctor' gate in the E2E acceptance
  # test. On a real consumer workstation (no CI env var) they remain hard failures
  # so a misconfigured install is still surfaced correctly.
  # CI detection: standard GITHUB_ACTIONS=true or CI=true env vars (both set by GH
  # Actions). Not set by a normal interactive terminal session.
  _doc_ci_mode=false
  [ "${GITHUB_ACTIONS:-}" = "true" ] || [ "${CI:-}" = "true" ] && _doc_ci_mode=true

  if [ -d "/Applications/iTerm.app" ]; then
    check_result pass "iTerm2"
  elif [ "$_doc_ci_mode" = "true" ]; then
    check_result warn "iTerm2 not found (expected-absent in CI)" "Install locally: brew install --cask iterm2"
  else
    check_result fail "iTerm2 not found" "Install: brew install --cask iterm2"
  fi

  # Claude Code
  local _claude_path
  if _claude_path="$(_x1097_resolve claude)"; then
    claude_version=$("$_claude_path" --version 2>&1 || echo "unknown")
    check_result pass "Claude Code (${claude_version})"

    # Check authentication
    if [ -f "$HOME/.config/claude/config.json" ]; then
      check_result pass "Claude Code configured"
    else
      check_result warn "Claude Code not configured" "Run: claude auth login"
    fi
  elif [ "$_doc_ci_mode" = "true" ]; then
    check_result warn "Claude Code not found (expected-absent in CI)" "Install locally: npm install -g @anthropic-ai/claude-code"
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
}

# Check: Homebrew tap-trust gate (XACA-0676)
# Recent Homebrew refuses to load formulae from an untrusted tap when
# $HOMEBREW_REQUIRE_TAP_TRUST is set. On a gated box this makes `brew outdated`/
# `brew upgrade` silently no-op — the machine rots on an old version while every
# upgrade reports success. This diagnostic surfaces that condition LOUDLY.
# Detection only (warn-loud): the fix is a one-liner the operator runs explicitly.
check_tap_trust() {
  print_section "Checking Homebrew Tap Trust"

  local tap
  tap="$(_aitf_tap_name)"

  # XACA-1097 DEFECT 2: was a bare `command -v brew` — see _x1097_resolve
  # above for why that produced a phantom "not found" under a non-login PATH.
  local _tt_brew
  if ! _tt_brew="$(_x1097_resolve brew)"; then
    check_result warn "Homebrew not found — cannot verify tap trust" \
      "Install Homebrew, then: brew trust --tap ${tap}"
    return
  fi

  # Only meaningful when aiteamforge is actually installed/tapped via Homebrew.
  if ! "$_tt_brew" list aiteamforge &>/dev/null \
     && ! "$_tt_brew" tap 2>/dev/null | grep -qi "${tap}"; then
    print_info "  aiteamforge not installed via Homebrew tap — tap-trust check not applicable"
    return
  fi

  if tap_load_refused; then
    check_result fail "Homebrew is REFUSING to load the aiteamforge formula (UNTRUSTED TAP) — upgrades are silently BLOCKED and this box will stay on the OLD version" \
      "Run: brew trust --tap ${tap}"
  else
    check_result pass "aiteamforge tap is trusted (formula loads)"
  fi
}

# Check: Tap-owned Python venv and required deps (XACA-0650)
# The tap venv is provisioned by the Formula post_install at:
#   $HOMEBREW_PREFIX/var/aiteamforge/venv
# If iterm2 or another required dep is missing, the fix is always:
#   brew postinstall aiteamforge  (re-provisions the venv from requirements.txt)
check_python_venv() {
  print_section "Checking Tap-Owned Python Venv"

  # AITEAMFORGE_PYTHON resolved by python-env.sh at the top of this file.
  local atf_python="${AITEAMFORGE_PYTHON:-}"

  if [ -z "$atf_python" ] || [ "$atf_python" = "python3" ]; then
    check_result fail "Tap-owned Python venv not found" \
      "Run: brew postinstall aiteamforge  (provisions the venv with all Python deps)"
    if [ "$FIX" = true ]; then
      print_info "  --fix: run 'brew postinstall aiteamforge' to reprovision the venv"
    fi
    return
  fi

  if [ ! -x "$atf_python" ]; then
    check_result fail "Tap-owned venv Python not executable: ${atf_python}" \
      "Run: brew postinstall aiteamforge"
    return
  fi

  local atf_py_version
  atf_py_version=$("$atf_python" --version 2>&1 | awk '{print $2}')
  check_result pass "Tap-owned venv Python (${atf_py_version:-unknown}) — ${atf_python}"

  # Check required deps from requirements.txt using pip show
  local venv_bin
  venv_bin="$(dirname "$atf_python")"
  local venv_pip="${venv_bin}/pip"

  if [ ! -x "$venv_pip" ]; then
    check_result fail "pip not found in tap venv — venv may be incomplete" \
      "Run: brew postinstall aiteamforge"
    return
  fi

  # Parse required Python packages from share/requirements.txt.
  # Strip comments, blank lines, PEP 508 version specifiers, extras, and
  # environment markers.  Fall back to the known set if the file is unreadable.
  local requirements_file="${LIBEXEC_DIR}/../share/requirements.txt"
  local required_packages=()
  if [ -r "$requirements_file" ]; then
    while IFS= read -r line; do
      # Skip blank lines and comment lines
      [[ -z "$line" || "$line" == \#* ]] && continue
      # Strip from first PEP 508 operator/marker/extras char onward:
      #   <>=~!  version comparisons  (==, >=, <=, ~=, !=, >, <)
      #   ;      environment markers  (pkg ; python_version < '3')
      #   [      extras spec          (pkg[extra]==1.0)
      local pkg_name
      pkg_name="${line%%[<>=~!;[]*}"
      # Trim leading whitespace
      pkg_name="${pkg_name#"${pkg_name%%[![:space:]]*}"}"
      # Trim trailing whitespace
      pkg_name="${pkg_name%"${pkg_name##*[![:space:]]}"}"
      [[ -n "$pkg_name" ]] && required_packages+=("$pkg_name")
    done < "$requirements_file"
  fi
  if [ "${#required_packages[@]}" -eq 0 ]; then
    # Fallback: requirements.txt unreadable or empty — use known set
    required_packages=("iterm2" "pyzipper")
  fi

  for pkg in "${required_packages[@]}"; do
    if "$venv_pip" show "$pkg" &>/dev/null; then
      local pkg_ver
      pkg_ver="$("$venv_pip" show "$pkg" 2>/dev/null | grep '^Version:' | awk '{print $2}')"
      check_result pass "${pkg} package installed (${pkg_ver:-unknown version})"
    else
      check_result fail "${pkg} package missing from tap venv" \
        "Run: brew postinstall aiteamforge  (re-provisions the venv from requirements.txt)"
      if [ "$FIX" = true ]; then
        attempt_remediation venv >/dev/null 2>&1 || true
        print_info "  --fix: ran 'brew postinstall aiteamforge' to reinstall ${pkg}"
      fi
    fi
  done

  # XACA-0655: real importability test.
  # `pip show <pkg>` passing is NOT proof the module imports — a broken/partial
  # install or wrong interpreter can leave metadata present but the import failing
  # at runtime. So we additionally run an actual `import` and gate on exit status.
  #
  # Why iterm2 ALONE gets a real-import probe (XACA-0655-008 review): iterm2 is a
  # native/C-extension-style package whose import genuinely fails when the venv is
  # half-provisioned, and it is the one module the iTerm2 window-manager automation
  # imports at launch — a silent import failure here directly bricks first use, the
  # exact failure mode this doctor exists to catch. The other requirements (e.g.
  # pyzipper) are pure-Python and import-trivial once pip reports them installed, so
  # the pip-show loop above is sufficient for them; adding redundant import probes
  # would only slow the check without catching a distinct real-world failure. If a
  # future launch-critical native dep is added, give it its own probe here.
  local import_probe="iterm2"
  if "$atf_python" -c "import ${import_probe}" >/dev/null 2>&1; then
    check_result pass "${import_probe} module imports cleanly (real import test)"
  else
    local import_err
    import_err="$("$atf_python" -c "import ${import_probe}" 2>&1 | tail -n1)"
    check_result fail "${import_probe} pip-show passes but 'import ${import_probe}' FAILS — broken/partial venv install" \
      "Run: brew postinstall aiteamforge  (re-provisions the venv). Import error: ${import_err}"
    if [ "$FIX" = true ]; then
      attempt_remediation venv >/dev/null 2>&1 || true
      print_info "  --fix: ran 'brew postinstall aiteamforge' to repair the venv import"
    fi
  fi
}

# Check: Framework Installation
check_framework() {
  print_section "Checking Framework Installation"

  local framework_dir
  framework_dir=$(get_framework_dir)

  # Framework directory exists
  if [ -d "$framework_dir" ]; then
    check_result pass "Framework directory: ${framework_dir}"
  else
    check_result fail "Framework directory not found: ${framework_dir}"
    return
  fi

  # Core templates exist in framework
  local core_templates=(
    "share/templates/kanban/kanban-helpers.template.sh"
    "share/templates/aliases/agent-aliases.sh"
    "share/templates/aliases/worktree-aliases.sh"
  )

  for tmpl in "${core_templates[@]}"; do
    local tmpl_name
    tmpl_name="$(basename "$tmpl")"
    if [ -f "${framework_dir}/${tmpl}" ]; then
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
    if [ -d "${framework_dir}/${dir}" ]; then
      check_result pass "${dir}/"
    else
      check_result warn "${dir}/ missing"
    fi
  done

  # Check if wizard UI library exists
  if [ -f "${framework_dir}/libexec/lib/wizard-ui.sh" ]; then
    check_result pass "Wizard UI library"
  else
    check_result fail "Wizard UI library missing"
  fi
}

# Check: Cellar-vs-working-dir version drift (XACA-0578)
# Detects when `brew upgrade aiteamforge` ran but `aiteamforge upgrade --non-interactive`
# did NOT follow (e.g. cellar-watch LaunchAgent is disabled/missing/broken).
# The .installed-version stamp is written by the installer and by `aiteamforge upgrade`
# (via aitf_write_installed_version); doctor backfills it once from the install config
# on older boxes. A stamp still missing after that is a FAULT (XACA-1102), not a warn.
check_version_drift() {
  print_section "Checking Cellar vs Working-Dir Version"

  local framework_dir working_dir
  framework_dir=$(get_framework_dir)
  working_dir=$(get_working_dir)

  # --- Cellar VERSION (what brew upgraded to) ---
  local cellar_version=""
  local cellar_version_file=""
  for _candidate in "${framework_dir}/../VERSION" "${framework_dir}/VERSION"; do
    if [ -f "$_candidate" ]; then
      cellar_version_file="$_candidate"
      cellar_version="$(cat "$_candidate" | tr -d '[:space:]' | sed 's/^v//')"
      break
    fi
  done
  unset _candidate

  if [ -z "$cellar_version" ]; then
    check_result fail "Cellar VERSION file not found (checked ${framework_dir}/../VERSION)" \
      "Verify FRAMEWORK_DIR resolves correctly: ${framework_dir}"
    return
  fi

  # --- Working-dir installed version ---
  # XACA-1102: the .installed-version stamp is the ONLY source. The installer
  # writes it; on boxes provisioned before that, the one-time backfill below (and
  # the CLI's) seeds it from the INSTALL-TIME config version. It runs HERE, on the
  # check path only (not on --help or arg errors), and a seed is reported, never
  # silent. There is no config-version fallback any more: a stamp still missing
  # after the backfill means provisioning failed.
  local installed_version=""
  local drift_mode="stamp"
  local stamp_file="${working_dir}/.installed-version"
  local _bf_msg=""

  if command -v aitf_backfill_installed_version >/dev/null 2>&1; then
    _bf_msg="$(aitf_backfill_installed_version 2>&1 >/dev/null || true)"
    [ -n "$_bf_msg" ] && print_info "  ${_bf_msg}"
  fi

  if [ -f "$stamp_file" ]; then
    installed_version="$(tr -d '[:space:]' < "$stamp_file" | sed 's/^v//')"
  fi

  if [ -z "$installed_version" ]; then
    local _missing_what="missing"
    [ -e "$stamp_file" ] && _missing_what="present but empty/unreadable"
    check_result fail "Working-dir version stamp ${_missing_what}: provisioning did not write a valid ${stamp_file}. This is a bug; please report it" \
      "Repair: write the version this working dir was INSTALLED at (not the Cellar version, which would hide drift) to ${stamp_file}, e.g. from the \"version\" in ${working_dir}/.aiteamforge-config, then re-run doctor"
    return
  fi

  # --- Compare ---
  if [ "$cellar_version" = "$installed_version" ]; then
    check_result pass "Cellar v${cellar_version} matches working-dir v${installed_version}" \
      "Version stamp mode: ${drift_mode}"
  else
    check_result warn "Cellar v${cellar_version} BUT working-dir v${installed_version} — run: aiteamforge upgrade --non-interactive" \
      "Stamp file: ${stamp_file} | Drift mode: ${drift_mode}"
    if [ "$VERBOSE" = true ]; then
      echo "    Cellar VERSION file: ${cellar_version_file}"
      echo "    Working-dir stamp:   ${stamp_file}"
      echo "    Stamp mode:          ${drift_mode}"
    fi
  fi
}

# Check: kanban-helpers.sh function inventory vs shipped template (XACA-1095)
#
# check_version_drift (above) catches an upgrade that never ran, by comparing
# a version NUMBER. This check catches a different and more dangerous failure
# mode: the installed kanban-helpers.sh can be missing whole FUNCTIONS the
# shipped template defines, independent of whether any version stamp looks
# current. A stale copy still "works" — it exists, sources cleanly, and
# exposes some kb-* commands — while silently missing others.
#
# Field-confirmed (XACA-1095) on two consumers (darren-m4-mini,
# darren-m1pro-mbp): a byte-identical 6,083-line installed kanban-helpers.sh
# exposed 20 of the 61 kb-* commands the shipped template defines. 48 were
# missing, including kb-sweep (the protected-subitem PR merge gate), kb-epic,
# kb-release*, and the kb-run/kb-work/kb-pick/kb-recover lifecycle family —
# on both machines, silently, for an unknown number of upgrade cycles.
#
# Severity is FAIL, not warn, and deliberately so. check_version_drift's warn
# for the adjacent symptom rendered as "should work but has minor issues" and
# was never acted on while kb-sweep was unusable on the affected machines —
# a check that only reaches an unattended log as a warning nobody reads is not
# a gate. A FAIL blocks this script's exit code (2 vs 1 for warn-only) and
# prints as a red ✗ in the Summary, the most visible signal this script has.
# This does not by itself fix the "nobody reads the log" problem — that
# requires a human (or a monitor) to consume `aiteamforge doctor`'s exit code
# or output — but failing is strictly harder to miss than warning.
#
# This check does NOT hook into `attempt_remediation`/`--fix`: the actual fix
# (refreshing kanban-helpers.sh from the template) is `aiteamforge upgrade`'s
# job, not doctor's — see XACA-1095's sibling subitem, which makes the
# upgrade path refresh kanban-helpers.sh and fail loudly on a stale copy
# rather than silently skipping. `--fix` here would either duplicate that
# logic or shell out to the same broader, riskier upgrade command doctor's
# other RISKY (config/board) issue-kinds already print-only rather than
# auto-apply. We follow that precedent: name the exact command, do not run it.
check_kanban_helpers_inventory() {
  print_section "Checking kanban-helpers.sh Function Inventory"

  local framework_dir working_dir
  framework_dir=$(get_framework_dir)
  working_dir=$(get_working_dir)

  local template="${framework_dir}/share/templates/kanban/kanban-helpers.template.sh"
  local installed="${working_dir}/kanban-helpers.sh"

  # Degrade honestly: a template we cannot read is a PACKAGING problem on
  # THIS machine's tap install, not evidence about the installed copy. Never
  # let "couldn't check" fall through and render as a pass or as silence.
  if [ ! -f "$template" ] || [ ! -r "$template" ]; then
    check_result warn "Cannot verify kanban-helpers.sh inventory — shipped template not found/readable: ${template}" \
      "Packaging problem, not a drift signal. Run: brew reinstall aiteamforge"
    return
  fi

  # An installed file that is missing entirely is worse than one that has
  # drifted — no kb-* commands at all are available in that shell.
  if [ ! -f "$installed" ] || [ ! -r "$installed" ]; then
    check_result fail "kanban-helpers.sh not found/readable at ${installed} — no kb-* commands available" \
      "Run: aiteamforge upgrade --non-interactive   (or: aiteamforge setup)"
    return
  fi

  # Extract top-level kb-* function names from both files.
  local tmpl_funcs installed_funcs tmpl_count installed_count
  tmpl_funcs=$(grep -oE '^[A-Za-z_][A-Za-z0-9_-]*\(\)' "$template" | sed 's/()//' | sort -u | grep '^kb-') || true
  installed_funcs=$(grep -oE '^[A-Za-z_][A-Za-z0-9_-]*\(\)' "$installed" | sed 's/()//' | sort -u | grep '^kb-') || true

  tmpl_count=$(printf '%s\n' "$tmpl_funcs" | grep -c . | head -1) || true
  tmpl_count="${tmpl_count:-0}"
  installed_count=$(printf '%s\n' "$installed_funcs" | grep -c . | head -1) || true
  installed_count="${installed_count:-0}"

  # Predicate self-check (feedback_malformed_check_returns_reassuring_result):
  # the template FILE just passed the readability check above and is the
  # single shipped source of every kb-* command. If the extraction pattern
  # finds zero kb-* functions in it, the REGEX is broken — that must never be
  # allowed to read as "0 missing, clean install".
  if [ "$tmpl_count" -eq 0 ]; then
    check_result warn "kb-* extraction found 0 functions in the shipped template — extraction pattern likely broken, not evidence of a clean install" \
      "Template checked: ${template}"
    return
  fi

  local missing_funcs missing_count
  missing_funcs=$(comm -23 <(printf '%s\n' "$tmpl_funcs") <(printf '%s\n' "$installed_funcs")) || true
  missing_count=$(printf '%s\n' "$missing_funcs" | grep -c . | head -1) || true
  missing_count="${missing_count:-0}"

  if [ "$missing_count" -eq 0 ]; then
    check_result pass "kanban-helpers.sh has all ${tmpl_count} shipped kb-* commands" \
      "Installed: ${installed} | Template: ${template}"
    return
  fi

  # Name the missing commands: a bounded list by default (the ask is to name
  # them, not to flood the terminal with up to 60), with the TOTAL count
  # always in the always-visible one-line message so it can't be missed.
  # The full exhaustive list is available with --verbose.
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
}

# Check: vault-fetch.js / vault-keygen.js drift (XACA-1322)
#
# vault-fetch.js require()s ./vault-keygen.js (a same-directory sibling in
# scripts/) and calls several kg.* members on it to locate/talk to the
# fleet-monitor relay. An upgrade that refreshes vault-fetch.js but leaves a
# stale vault-keygen.js beside it crashes `cc` at runtime with
# "kg.<name> is not a function". check_framework's required-file inventory
# (and validate-install.sh's _val_check_scripts) only confirm BOTH files are
# PRESENT — that check is blind to a case where the sibling exists but is
# stale. This check verifies both installed files are byte-identical to the
# copies this tap release shipped, directly in `aiteamforge doctor`.
#
# XACA-1322-013: the actual detection logic lives in the shared
# libexec/lib/vault-drift.sh (_aitf_vault_drift_check), sourced above -- this
# function only renders that result in doctor's check_result style. Do not
# re-add drift-detection logic here; fix vault-drift.sh instead so
# validate-install.sh's copy of this check can't drift from it again (that
# duplication is exactly what let the same false-PASS/false-FAIL bug ship
# in both places -- PR #965 review). vault-drift.sh does a byte comparison
# against the shipped copy only -- no JS parsing, so it has no use for this
# file's PATH-aware node resolver (_x1097_resolve) or any node resolver at
# all (PR #965 rounds 2-5, see vault-drift.sh's own header).
check_vault_keygen_drift() {
  print_section "Checking Vault Fetch/Keygen Compatibility"

  local working_dir framework_dir scripts_dir fetch_js shipped_dir
  working_dir=$(get_working_dir)
  framework_dir=$(get_framework_dir)
  scripts_dir="${working_dir}/scripts"
  fetch_js="${scripts_dir}/vault-fetch.js"
  shipped_dir="${framework_dir}/share/scripts"

  if [ ! -f "$fetch_js" ]; then
    print_info "  vault-fetch.js not installed — vault drift check not applicable"
    return
  fi

  if ! command -v _aitf_vault_drift_check >/dev/null 2>&1; then
    check_result warn "vault-drift.sh not available — could not verify vault-keygen.js/vault-fetch.js compatibility" \
      "Expected: ${LIBEXEC_DIR}/lib/vault-drift.sh"
    return
  fi

  _aitf_vault_drift_check "$scripts_dir" "$shipped_dir"

  case "$_AITF_VD_STATUS" in
    PASS) check_result pass "$_AITF_VD_MSG" ;;
    WARN) check_result warn "$_AITF_VD_MSG" ;;
    FAIL) check_result fail "$_AITF_VD_MSG" ;;
    *) : ;;  # SKIP (or unset) -- nothing to render; the fetch_js gate above already covers it
  esac
}

# XACA-1225-021: is the vault credential tier usable? Renders
# aitf_vault_readiness_report (lib/vault-readiness.sh) — see that lib's header
# for the checks, the fail-closed severity rule and why the scripts dir is
# <working_dir>/scripts. Mirrored in bin/aiteamforge-doctor.sh (XACA-0807).
check_vault_readiness() {
  print_section "Checking Vault Credential Tier Readiness"

  if ! command -v aitf_vault_readiness_report >/dev/null 2>&1; then
    check_result warn "vault-readiness.sh not available — could not check the vault credential tier" \
      "Expected: ${LIBEXEC_DIR}/lib/vault-readiness.sh"
    return
  fi

  local working_dir report _sev _msg _detail
  working_dir=$(get_working_dir)
  report="$(aitf_vault_readiness_report "${working_dir}/scripts" "${working_dir}/kanban-hooks")" || true
  while IFS="$(printf '\t')" read -r _sev _msg _detail; do
    case "$_sev" in
      pass|warn|fail) check_result "$_sev" "$_msg" "$_detail" ;;
      info) print_info "  $_msg" ;;
      *) : ;;
    esac
  done <<VREOF
$report
VREOF
}

# XACA-1599-007: Claude Code plugin LSP binaries. FAIL-CLOSED: renders
# `kb-sync-plugins binaries`, which requires every enabled LSP plugin's binary to be
# present (a declared probe is authoritative: /usr/bin/sourcekit-lsp alone proves
# nothing), the plugin->binary map to cover every enabled LSP plugin (and match the
# plugin's own lspServers command), and claude to meet minClaudeVersion. A missing
# tool, a missing manifest or any unexpected exit status is a FAIL, never a pass.
# Mirrored in bin/aiteamforge-doctor.sh (XACA-0807).
check_plugin_binaries() {
  print_section "Checking Claude Code Plugin Binaries"

  local working_dir tool manifest report rc
  working_dir=$(get_working_dir)
  tool="${working_dir}/scripts/kb-sync-plugins"
  manifest="${working_dir}/.claude/plugins-manifest.json"

  if [ ! -x "$tool" ]; then
    check_result fail "kb-sync-plugins not installed -- cannot verify plugin binaries" "Expected: $tool"
    return
  fi
  if [ ! -f "$manifest" ]; then
    check_result fail "plugins-manifest.json missing -- cannot verify plugin binaries" "Expected: $manifest"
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
  print_section "Checking Terminal Bridge (ttyd)"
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
}

# XACA-1624-003: Claude Code L1 managed policy (root-owned; blocks superpowers, commit-commands,
# ralph-loop). Verdicts come from lib/managed-policy-status.sh (shared with the other doctor and
# `aiteamforge upgrade`): OK is the only PASS; absent/stale is a WARN with the exact full-path
# install command; anything unreadable is a WARN "cannot determine", never a PASS. Skipped (INFO,
# not counted) on the dev machine and for staged/sandbox CLAUDE_CONFIG_DIR. Never installs
# anything, never runs sudo. Mirrored in bin/aiteamforge-doctor.sh.
check_managed_policy() {
  print_section "Checking Claude Code Managed Policy"

  if [ "$_MANAGED_POLICY_LIB_OK" != true ]; then
    check_result warn "Claude Code managed policy: cannot determine status (managed-policy-status.sh not available)" \
      "Expected: ${LIBEXEC_DIR}/lib/managed-policy-status.sh (XACA-1624). Run: aiteamforge upgrade"
    return 0
  fi

  atf_mp_evaluate "$(get_working_dir)"
  case "$ATF_MP_VERDICT" in
    SKIP) print_info "$ATF_MP_SUMMARY" ;;
    OK) check_result pass "$ATF_MP_SUMMARY" ;;
    *)
      check_result warn "$ATF_MP_SUMMARY"
      printf '%s\n' "$ATF_MP_HINT" | sed 's/^/    /'
      ;;
  esac
}

# Check: Configuration
check_config() {
  print_section "Checking Configuration"

  local working_dir
  working_dir=$(get_working_dir)

  # Working directory exists
  if [ -d "$working_dir" ]; then
    check_result pass "Working directory: ${working_dir}"
  else
    check_result fail "Working directory not found: ${working_dir}" "Run: aiteamforge setup"
    return
  fi

  # Configuration marker exists
  if is_configured; then
    check_result pass "Configuration marker"

    # Validate config structure
    if validate_config; then
      check_result pass "Config file valid JSON"

      # Show config details in verbose mode
      if [ "$VERBOSE" = true ]; then
        echo "    Machine: $(get_machine_name)"
        echo "    Machine ID: $(get_machine_id)"
        echo "    Version: $(get_installed_version)"
        echo "    Teams: $(get_configured_teams)"
      fi
    else
      check_result fail "Config file invalid"
    fi
  else
    check_result fail "Not configured" "Run: aiteamforge setup"
  fi

  # Check kanban directory
  if [ -d "${working_dir}/kanban" ]; then
    check_result pass "Kanban directory"

    # Count board files
    local board_count
    board_count=$(find "${working_dir}/kanban" -name "*-board.json" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$VERBOSE" = true ]; then
      echo "    Kanban boards: ${board_count}"
    fi
  else
    check_result warn "Kanban directory missing"
  fi

  # Check LCARS UI directory
  if [ -d "${working_dir}/lcars-ui" ]; then
    check_result pass "LCARS UI directory"
  else
    check_result warn "LCARS UI directory missing"
  fi
}

# Check: Kanban Board Resolution (XACA-0655-001)
# Verifies the kanban board the runtime would resolve actually exists, parses as
# valid JSON, and is a REAL configured board — not a template/placeholder stub
# laid down before `aiteamforge setup` ran.
#
# Stub-collision detection is the key new value: an install whose org slug is
# still "example-org" (the shipped placeholder) is "configured `setup` never ran".
# Such an install resolves TEMPLATE paths that can lay down / mask a real team
# board. We mirror the runtime signal — _atf_paths_org_name treats "example-org"
# as "not configured" and returns empty — to detect that condition explicitly.
check_board_resolution() {
  print_section "Checking Kanban Board Resolution"

  local working_dir
  working_dir=$(get_working_dir)

  # ── Stub-collision / not-configured detection ─────────────────────────────
  # Probe the org slug the SAME way the runtime resolver does. When the slug is
  # still the shipped "example-org" placeholder, `setup` was never run and any
  # board we resolve is a template stub — flag it explicitly with the exact fix.
  local org_slug="example-org"
  if command -v _aiteamforge_org_slug >/dev/null 2>&1; then
    org_slug=$(_aiteamforge_org_slug 2>/dev/null || echo "example-org")
  fi
  if [ "$org_slug" = "example-org" ] || [ -z "$org_slug" ]; then
    # Only fail if there is ALSO no per-user team-paths overlay configured — a
    # fully de-branded single-org install (e.g. Academy dev box) legitimately
    # has no organization.yaml but DOES have a real board. Distinguish the two:
    # template-stub == placeholder org AND no configured team-paths overlay.
    local team_paths_overlay
    team_paths_overlay="${HOME}/.aiteamforge/team-paths.json"
    if [ ! -f "$team_paths_overlay" ]; then
      check_result fail "Org identity is the unconfigured placeholder (slug='example-org') and no team-paths overlay exists — board resolution would return a TEMPLATE stub" \
        "Run: aiteamforge setup  (provisions org identity + a real team board; otherwise the placeholder template can mask/collide with a real team board)"
      # PRE-EXISTING BUG (surfaced by the tap-CI manifest-drain fix, XACA-0862):
      # a bare `[ "$FIX" = true ] && attempt_remediation setup` followed by a
      # bare `return` makes this function's return status inherit the FALSE
      # branch's exit code (1) whenever FIX=false — the common, no-`--fix` case.
      # check_board_resolution is called as an unguarded statement under this
      # script's `set -eo pipefail` (line 6), so that spurious nonzero return
      # silently aborted the ENTIRE doctor run right here: no Summary section,
      # no later checks (services/launchagents/network/disk), and — the
      # observable symptom this fixes — no "run with --fix" suggestion, since
      # the script never reached the code that prints it. Explicit if/fi +
      # explicit `return 0` makes the function's own completion status
      # independent of whether remediation ran; check_result already tracks
      # the fail via FAILED_CHECKS, which is what the Summary/exit-code logic
      # is supposed to key off, not this function's incidental return value.
      if [ "$FIX" = true ]; then
        attempt_remediation setup
      fi
      return 0
    fi
    # Placeholder org but an overlay exists — proceed but note it in verbose.
    if [ "$VERBOSE" = true ]; then
      echo "    Note: org slug is 'example-org' but a team-paths overlay exists at ${team_paths_overlay} — resolving via overlay"
    fi
  fi

  # ── Resolve the active team's kanban dir via the runtime resolver ─────────
  # Determine which team to resolve: first configured team if available, else
  # the default 'academy'. get_configured_teams may return 1 under set -e, so
  # guard with || true.
  local teams_str=""
  teams_str=$(get_configured_teams 2>/dev/null) || true
  local active_team=""
  if [ -n "$teams_str" ]; then
    # First whitespace-delimited token is the primary configured team.
    active_team="${teams_str%% *}"
  fi
  [ -z "$active_team" ] && active_team="academy"

  # Resolve the kanban dir using the SAME resolver the product uses.
  # Prefer the org-aware aiteamforge_team_kanban_dir; fall back to get_kanban_dir
  # (the .aiteamforge-config-driven resolver) when the team-paths resolver yields
  # nothing for this team.
  # active_team is a BASE id from .teams[] ("finance"), but aiteamforge_team_kanban_dir
  # is a REGISTRY lookup and the registry keys profile-scoped teams by INSTANCE id
  # ("finance-personal"). Passing the base id straight in always missed and fell
  # through to get_kanban_dir — the fallback masked the defect rather than resolving
  # it, so doctor reported a path it reached by accident (XACA-0792-002, same defect
  # shape as XACA-0792 itself). Resolve first; get_kanban_dir keeps the BASE id
  # because it is .aiteamforge-config-driven and maps template→instance internally.
  local registry_key="$active_team"
  if command -v aiteamforge_resolve_team_key >/dev/null 2>&1; then
    registry_key=$(aiteamforge_resolve_team_key "$active_team" 2>/dev/null) || registry_key="$active_team"
    [ -z "$registry_key" ] && registry_key="$active_team"
  fi

  local kanban_dir=""
  if command -v aiteamforge_team_kanban_dir >/dev/null 2>&1; then
    kanban_dir=$(aiteamforge_team_kanban_dir "$registry_key" 2>/dev/null) || true
  fi
  if [ -z "$kanban_dir" ] && command -v get_kanban_dir >/dev/null 2>&1; then
    kanban_dir=$(get_kanban_dir "$active_team" 2>/dev/null) || true
  fi
  # Last-resort fallback: the working dir's kanban/ subtree.
  [ -z "$kanban_dir" ] && kanban_dir="${working_dir}/kanban"

  if [ ! -d "$kanban_dir" ]; then
    check_result fail "Kanban directory does not resolve for team '${active_team}': ${kanban_dir}" \
      "Run: aiteamforge setup  (provisions the kanban tree). Checked: ${kanban_dir}"
    return
  fi
  check_result pass "Kanban directory resolves for '${active_team}': ${kanban_dir}"

  # ── Resolve the board file ────────────────────────────────────────────────
  # Board filenames use the INSTANCE id (get_board_id maps template→instance).
  local board_id="$active_team"
  if command -v get_board_id >/dev/null 2>&1; then
    board_id=$(get_board_id "$active_team" 2>/dev/null) || board_id="$active_team"
  fi

  local board_file="${kanban_dir}/${board_id}-board.json"
  # If the exact instance board isn't present, fall back to the first *-board.json
  # in the dir so we still validate SOMETHING real (and can detect a stub).
  if [ ! -f "$board_file" ]; then
    local first_board
    first_board=$(find "$kanban_dir" -maxdepth 1 -name "*-board.json" 2>/dev/null | head -n1)
    if [ -n "$first_board" ]; then
      board_file="$first_board"
    fi
  fi

  if [ ! -f "$board_file" ]; then
    check_result fail "No *-board.json found at resolved kanban dir for '${active_team}'" \
      "Run: aiteamforge setup  (provisions the board). Expected: ${kanban_dir}/${board_id}-board.json"
    return
  fi

  # ── Validate the board parses + has real structure ────────────────────────
  # Prefer the tap-owned Python (always present) for a JSON+structure check in
  # one shot; fall back to jq if Python is unavailable.
  local board_status="" board_team="" board_count="" _jq_path
  if [ -n "${AITEAMFORGE_PYTHON:-}" ]; then
    # Emit: "<status>\t<team>\t<backlog_count>" — status is ok|badjson|empty.
    local board_probe
    board_probe=$("${AITEAMFORGE_PYTHON}" - "$board_file" <<'PYEOF' 2>/dev/null || true
import sys, json
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
except Exception:
    print("badjson\t\t")
    sys.exit(0)
team = ""
t = data.get("team")
if isinstance(t, dict):
    team = str(t.get("id") or t.get("name") or "")
elif isinstance(t, str):
    team = t
# Count backlog/items structure — board is real if it has any structure keys.
backlog = data.get("backlog")
n = len(backlog) if isinstance(backlog, list) else (len(backlog) if isinstance(backlog, dict) else 0)
# A board with no team AND no recognizable structure is an empty/placeholder stub.
has_struct = bool(team) or isinstance(backlog, (list, dict)) or any(
    k in data for k in ("columns", "items", "lanes", "board")
)
status = "ok" if has_struct else "empty"
print(f"{status}\t{team}\t{n}")
PYEOF
)
    board_status="${board_probe%%	*}"
    local _rest="${board_probe#*	}"
    board_team="${_rest%%	*}"
    board_count="${_rest##*	}"
  elif _jq_path="$(_x1097_resolve jq)"; then
    if "$_jq_path" empty "$board_file" >/dev/null 2>&1; then
      board_status="ok"
      board_team=$("$_jq_path" -r '.team.id // .team.name // (.team|strings) // ""' "$board_file" 2>/dev/null)
      board_count=$("$_jq_path" -r '(.backlog | length) // 0' "$board_file" 2>/dev/null)
    else
      board_status="badjson"
    fi
  else
    check_result warn "Cannot validate board JSON — no Python venv or jq available" \
      "Board file present: ${board_file}"
    return
  fi

  case "$board_status" in
    ok)
      check_result pass "Board resolves + parses: $(basename "$board_file") (team='${board_team:-?}', backlog=${board_count:-0})" \
        "Board file: ${board_file}"
      ;;
    empty)
      check_result warn "Board parses but looks like an empty/placeholder stub (no team + no backlog/columns): $(basename "$board_file")" \
        "Run: aiteamforge setup  to provision a real team board. File: ${board_file}"
      ;;
    badjson|*)
      check_result fail "Board file is unparseable JSON: $(basename "$board_file")" \
        "Restore from backup or run: aiteamforge setup. File: ${board_file}"
      ;;
  esac
}

# ─────────────────────────────────────────────────────────────────────────────
# Check: cockpit connect scripts (XACA-0845, naming updated for XACA-0862)
#
# Cross-checks the instances this box INSTALLED against the *-connect.sh files
# actually on disk, and reports BOTH directions:
#
#   missing — an installed instance with no connect script. The actionable
#             failure, and the XACA-0845 symptom: a parametric team was
#             scriptless precisely BECAUSE it was selected during setup, since
#             selection routed it down the install path that refused to render
#             one.
#   orphan  — a connect script matching no installed instance, typically a
#             conf-default instance ("legal-default") written by a pass that did
#             not know the real project, a pre-0.11.5 bare-team name, or (since
#             XACA-0862) a pre-team-scoping per-instance file — e.g.
#             "finance-personal-connect.sh" — left behind after this box
#             re-installed/upgraded to the team-scoped "finance-connect.sh".
#             That last shape is retired, non-destructively, by
#             `aiteamforge migrate --retire-legacy-connect-scripts`, NOT by
#             this check (see below).
#
# XACA-0862: PARAMETRIC teams (finance/legal/medical/freelance —
# TEAM_HAS_PROJECTS="true" AND a shipped parametric startup script, the same
# predicate install-team.sh's _is_parametric_team() uses) now render exactly
# ONE team-scoped connect script per team ("<base>-connect.sh") instead of one
# per registered project instance. This check's "installed" identifier for a
# parametric base collapses to the bare team id accordingly — see the
# parametric-bases discovery and the python composition below. A box that
# has not re-installed/upgraded since XACA-0862 may still have the OLD
# instance-keyed files on disk; those now correctly fall into the orphan
# direction below.
#
# SOURCE OF TRUTH is ${WORKING_DIR}/.aiteamforge-config `.teams[]`, NOT
# ~/.aiteamforge/team-paths.json. The registry is written by
# aiteamforge-team-paths-wizard.py, which enables every catalogued team by
# default (and writes all 16 verbatim under --accept-defaults), so registry
# membership does not imply the team was ever set up — it would make this check
# report a "missing connect script" for every catalogued team on every box. See
# the matching rationale in aiteamforge-upgrade.sh's update_connect_scripts
# (XACA-0845-008).
#
# COCKPIT INSTALLS ARE EXEMPT FROM THE ORPHAN DIRECTION (XACA-0845-016).
# They record an EMPTY .teams[] on purpose — a cockpit box is a thin client that
# installs no teams locally — so cross-checking against it made EVERY connect
# script an orphan: 8 warnings and 0 passes on a cockpit-shaped install, each
# advising the user (under --verbose) to delete the files the box exists to
# provide. An earlier revision of this comment claimed that shape was benign
# ("reports orphans only, never spurious missing entries"); it was not — orphans
# were the false positive. Direction 2 is now skipped entirely on that profile;
# direction 1 stays live because .teams[] already makes it self-suppressing
# there. See the block comment at the direction-2 loop for the full rationale.
#
# This check REPORTS ONLY and never removes anything, on EVERY profile. An
# orphan is a dead script; deleting one someone still invokes is a worse failure
# than leaving it, and the file is the only remaining record of how it got there.
# Removal stays a deliberate human act. The cockpit gate suppresses REPORTING,
# never files — test S4 pins that no deletion path exists here at all.
# ─────────────────────────────────────────────────────────────────────────────
# Resolve the install profile for a working dir. $1 = working dir.
# Echoes "cockpit", "full", or whatever marker value was recorded.
#
# PRIMARY signal is the `.install-profile` marker file — the same one
# libexec/lib/launchagents.sh (:227, :334) and libexec/lib/validate-install.sh
# (:571) already read, and bin/aiteamforge-doctor.sh (:53) already parses.
# Reading the same marker as every sibling is deliberate: a second, differently
# derived notion of "is this a cockpit box" is exactly the sibling-heuristic
# drift that makes two checks contradict each other on one machine.
#
# FALLBACK is `.install_profile` inside .aiteamforge-config, which
# bin/aiteamforge-setup.sh (:1677) writes from the same variable in the same
# pass that writes the marker (:1691). It costs one python call and closes the
# case where the marker was lost but the config survived — on a cockpit box the
# fallback is the difference between a clean report and a screen of advice to
# delete files the box exists to provide.
_connect_scripts_install_profile() {
  local _wd="$1"
  local _p="" _py_path

  if [ -f "${_wd}/.install-profile" ] && [ -r "${_wd}/.install-profile" ]; then
    _p="$(tr -d '[:space:]' < "${_wd}/.install-profile" 2>/dev/null || true)"
  fi

  if [ -z "$_p" ] && _py_path="$(_x1097_resolve python3)"; then
    # NOTE FOR EDITORS: no apostrophes in the here-doc body (bash 3.2 does not
    # treat a here-doc nested inside $( ) as opaque). See XACA-0845.
    _p="$("$_py_path" - "${_wd}/.aiteamforge-config" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
    val = cfg.get("install_profile")
    if val:
        print(str(val).strip())
except Exception:
    pass
PYEOF
)"
  fi

  [ -n "$_p" ] || _p="full"
  printf '%s\n' "$_p"
}

check_connect_scripts() {
  print_section "Checking Cockpit Connect Scripts"

  local _working_dir _framework_dir
  _working_dir="$(get_working_dir)"
  _framework_dir="$(get_framework_dir)"
  local _install_config="${_working_dir}/.aiteamforge-config"

  local _py_path
  if ! _py_path="$(_x1097_resolve python3)"; then
    check_result warn "python3 unavailable — cannot cross-check connect scripts against installed teams"
    return
  fi

  # XACA-0862: a PARAMETRIC team (TEAM_HAS_PROJECTS="true" in
  # share/teams/<base>.conf, quoted — an unquoted grep finds nothing — AND a
  # shipped share/scripts/teams/<base>-startup.sh) now renders exactly ONE
  # team-scoped connect script, "<base>-connect.sh", regardless of how many
  # project instances are registered for it. Before XACA-0862 the render was
  # INSTANCE-keyed ("finance-personal-connect.sh", one file per registered
  # project). Determine "which bases are parametric" using the SAME predicate
  # install-team.sh's _is_parametric_team() uses, so this check and the
  # renderer can never silently disagree about whose name is team-scoped vs
  # instance-scoped. A box that has not yet re-installed/upgraded since
  # XACA-0862 may still carry the old instance-keyed files on disk — those are
  # now legitimately orphaned (see the "orphan" case below) and are retired,
  # non-destructively, by `aiteamforge migrate --retire-legacy-connect-scripts`
  # (never by this check — it stays report-only, see the block comment above
  # _connect_scripts_install_profile).
  local _parametric_bases=() _pb_conf _pb_base
  for _pb_conf in "${_framework_dir}"/share/teams/*.conf; do
    [ -f "$_pb_conf" ] || continue
    _pb_base="$(basename "$_pb_conf" .conf)"
    if grep -qE '^TEAM_HAS_PROJECTS="true"' "$_pb_conf" \
        && [ -f "${_framework_dir}/share/scripts/teams/${_pb_base}-startup.sh" ]; then
      _parametric_bases+=("$_pb_base")
    fi
  done

  # NOTE FOR EDITORS: no apostrophes anywhere in the here-doc body below. Under
  # bash 3.2 a here-doc nested inside $( ) is NOT opaque, so one stray single
  # quote unterminates the whole file. See XACA-0845.
  local _installed
  _installed="$("$_py_path" - "$_install_config" "${_parametric_bases[@]}" <<'PYEOF' 2>/dev/null || true
import json, sys

# Compose the expected identifier EXACTLY as the install-team.sh renderer now
# produces filenames (XACA-0862):
#   parametric base (argv[2:])         -> "<base>"                (team-scoped)
#   everything else, no project        -> "<base>"
#   everything else, project only      -> "<base>-<project>"
#   everything else, project + client  -> "<base>-<client>-<project>"
# Components are lowercased. Non-parametric bases still expand per registered
# project/client the way instance-keyed installs always have — XACA-0862 only
# changed the four TEAM_HAS_PROJECTS templates (finance/legal/medical/
# freelance) to a single shared script per team; a base outside that set never
# had a project/client-composed connect script to begin with, and .team_paths
# entries for it (if any) are not connect-relevant here.
#
# XACA-0845-015: client_id was ignored here, so a freelance box (the only
# TEAM_REQUIRES_CLIENT_ID template that ships) produced a DOUBLE false positive
# from one install: the composed-but-wrong "freelance-<project>" was reported
# missing, while the correct on-disk "freelance-<client>-<project>" script was
# reported an orphan. That composition is now used ONLY for non-parametric
# bases; freelance itself is parametric and collapses to "freelance" below,
# same as finance/legal/medical.
parametric = set(sys.argv[2:])
out = []
try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
    paths = cfg.get("team_paths", {}) or {}
    for base in cfg.get("teams", []) or []:
        base = str(base)
        if base in parametric:
            out.append(base)
            continue
        entry = paths.get(base) or {}
        pid = entry.get("project_id")
        cid = entry.get("client_id")
        if pid:
            pid = str(pid).lower()
            if cid:
                out.append("%s-%s-%s" % (base, str(cid).lower(), pid))
            else:
                out.append("%s-%s" % (base, pid))
        else:
            out.append(base)
except Exception:
    pass

for i in sorted(set(x for x in out if x)):
    print(i)
PYEOF
)"

  local _on_disk="" _cs _inst _missing=0 _orphans=0 _on_disk_count=0
  for _cs in "${_working_dir}"/*-connect.sh; do
    [ -f "$_cs" ] || continue
    _inst="$(basename "$_cs")"
    _on_disk="${_on_disk}${_inst%-connect.sh}"$'\n'
    _on_disk_count=$((_on_disk_count + 1))
  done

  local _profile
  _profile="$(_connect_scripts_install_profile "$_working_dir")"

  # Direction 0 (XACA-1871): EVERY shipped template needs its cockpit pair on
  # EVERY machine, hosted here or not, because the pair is how this box reaches
  # a team hosted elsewhere. One row per template that is missing either half.
  # A warning, not a failure: the box still works for every team it does
  # have, and `aiteamforge upgrade` recreates the missing scripts.
  local _templates="" _tpl_conf _tpl _tpl_missing=0 _tpl_count=0 _tpl_absent
  for _tpl_conf in "${_framework_dir}"/share/teams/*.conf; do
    [ -f "$_tpl_conf" ] || continue
    _tpl="$(basename "$_tpl_conf" .conf)"
    _templates="${_templates}${_tpl}"$'\n'
    _tpl_count=$((_tpl_count + 1))
    _tpl_absent=""
    [ -f "${_working_dir}/${_tpl}-connect.sh" ] || _tpl_absent="${_tpl}-connect.sh"
    if [ ! -f "${_working_dir}/${_tpl}-disconnect.sh" ]; then
      _tpl_absent="${_tpl_absent:+${_tpl_absent} and }${_tpl}-disconnect.sh"
    fi
    if [ -n "$_tpl_absent" ]; then
      _tpl_missing=$((_tpl_missing + 1))
      check_result warn "Team template '${_tpl}' is missing ${_tpl_absent}" \
        "Run: aiteamforge upgrade (renders connect/disconnect scripts for every shipped team)"
    fi
  done
  if [ "$_tpl_count" -gt 0 ] && [ "$_tpl_missing" -eq 0 ]; then
    check_result pass "Connect/disconnect scripts present for all ${_tpl_count} shipped team template(s)"
  fi

  if [ -z "$_installed" ] && [ -z "$_on_disk" ]; then
    check_result pass "No installed team instances to cross-check"
    return
  fi

  # Direction 1: installed but no script — the actionable failure. A missing
  # TEMPLATE-named script was already reported by direction 0, so only an
  # instance-scoped name (a non-parametric base with a project) warns here.
  while IFS= read -r _inst; do
    [ -n "$_inst" ] || continue
    if [ -f "${_working_dir}/${_inst}-connect.sh" ]; then
      check_result pass "Connect script present for ${_inst}"
    elif printf '%s' "$_templates" | grep -qx -- "$_inst"; then
      _missing=$((_missing + 1))
    else
      _missing=$((_missing + 1))
      check_result warn "Installed instance '${_inst}' has no connect script" \
        "Run: aiteamforge upgrade (recreates missing cockpit scripts)"
    fi
  done <<< "$_installed"

  # Direction 2: script with no installed instance — reported, never removed.
  #
  # SUPPRESSED ENTIRELY ON COCKPIT INSTALLS (XACA-0845-016).
  # ───────────────────────────────────────────────────────
  # A cockpit box is a thin client: LCARS and kanban run on a REMOTE host, and
  # setup deliberately records an EMPTY `.teams[]` because this box installs no
  # teams locally. Its connect scripts are therefore not evidence of a problem —
  # they are the entire reason the box exists. Cross-checking them against an
  # array that is empty BY DESIGN makes every single script an "orphan": the
  # check returned 8 warnings and 0 passes on a cockpit-shaped install, and
  # under --verbose attached "If it is genuinely unused, remove it by hand" to
  # each one. That advice, followed, would tell a user to delete their whole
  # cockpit. A check that is 100% false-positive on a supported profile is worse
  # than no check: it trains people to ignore doctor output, and this one runs in
  # the `all` fan-out, so it fired on every cockpit doctor run.
  #
  # Direction 1 is deliberately NOT gated. It is driven by `.teams[]`, which is
  # empty on a stock cockpit box, so it self-suppresses there without a special
  # case — it emits nothing rather than something wrong. Keeping it live means a
  # cockpit box that DOES record an installed instance (a profile changed after
  # the fact, a hand-edited config) still gets the actionable, non-destructive
  # "run aiteamforge upgrade" report. Gating direction 1 on the profile would buy
  # nothing and would blind the one case where it still has something true to say.
  #
  # The suppression is REPORTING-ONLY, consistent with the rest of this check:
  # no file is touched, and no deletion path exists on any profile.
  if [ "$_profile" = "cockpit" ]; then
    if [ "$_on_disk_count" -gt 0 ]; then
      check_result pass "Cockpit install — ${_on_disk_count} connect script(s) present; orphan cross-check skipped (a cockpit box installs no local teams by design)"
    fi
  else
    while IFS= read -r _inst; do
      [ -n "$_inst" ] || continue
      # XACA-1871: a template's own script is expected on every machine
      # (direction 0), so it is never an orphan. Only non-template names
      # (legacy per-instance files, conf-default leftovers) are checked.
      if printf '%s' "$_templates" | grep -qx -- "$_inst"; then
        continue
      fi
      if ! printf '%s\n' "$_installed" | grep -qx -- "$_inst"; then
        _orphans=$((_orphans + 1))
        # XACA-0862: give a more specific, actionable hint when this orphan is
        # a LEGACY per-instance file for a team that has since moved to a
        # team-scoped script — "<base>-<suffix>-connect.sh" where <base> is a
        # known parametric team AND "<base>-connect.sh" already exists (the
        # replacement has landed, so the old file is genuinely superseded, not
        # just unrecognised). Anchored on the known base list — never a bare
        # prefix match — so a short id cannot swallow a longer one.
        local _co_hint="Left in place deliberately. If it is genuinely unused, remove it by hand."
        local _co_base
        for _co_base in "${_parametric_bases[@]}"; do
          case "$_inst" in
            "${_co_base}-"*)
              if [ -f "${_working_dir}/${_co_base}-connect.sh" ]; then
                _co_hint="Superseded by team-scoped ${_co_base}-connect.sh (XACA-0862). Run: aiteamforge migrate --retire-legacy-connect-scripts (moves it to a timestamped backup, never deletes)."
              fi
              ;;
          esac
        done
        check_result warn "Connect script '${_inst}-connect.sh' matches no installed instance" \
          "$_co_hint"
      fi
    done <<< "$_on_disk"
  fi

  if [ "$_missing" -eq 0 ] && [ "$_orphans" -eq 0 ] && [ "$_tpl_missing" -eq 0 ] && [ "$_profile" != "cockpit" ]; then
    check_result pass "Connect scripts match installed instances exactly"
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# Check: Mandatory Teams (XACA-1070-007)
#
# A "mandatory" team (share/teams/registry.json's "mandatory": true key —
# libexec/lib/mandatory-teams.sh is the ONE place that reads it, shared with
# the setup wizard's force-append and the upgrade backfill) is a team every
# fleet machine is expected to carry. A mandatory team missing or left
# unprovisioned on this box means force-append/backfill silently didn't run
# (or hasn't run yet on an existing install) — that's a real fault, not a
# cosmetic gap, which is why this check exists at all.
#
# RETURN-CODE CONTRACT — mirrored deliberately from mandatory-teams.sh's own
# header, do not "simplify" this away: atf_mandatory_teams() exiting 1 means
# "registry.json could not be found/parsed", which is a DIFFERENT condition
# than "read it fine, zero teams are flagged mandatory" (exit 0, empty
# stdout). Collapsing those two into one code path would make an unreadable
# registry silently report as "nothing to check, all good" — exactly the
# failure shape XACA-1070 exists to prevent (a check that passes because it
# could not read its own input). Exit-0-empty is the CORRECT, EXPECTED state
# whenever no registry entry carries the flag (reachable on a consumer pinned
# before XACA-1070's activation declared `spacedock`, or a downstream-edited
# registry; formerly also true of every box, when nothing was yet declared
# shipped), so this check must PASS cleanly on that, never warn/skip.
# ─────────────────────────────────────────────────────────────────────────────
check_mandatory_teams() {
  print_section "Checking Mandatory Teams"

  if ! command -v atf_mandatory_teams >/dev/null 2>&1; then
    # PR #865 review, item 4: this used to be an unconditional WARN. Reviewer's
    # ruling (accepted): there is no healthy "absent" state for mandatory-
    # teams.sh in a real install -- git tracks it and the Formula ships it, so
    # its own sibling arm 12 lines below (registry.json unreadable) already
    # treats "can't determine mandatory teams" as a FAULT, and the
    # launchagents.sh precedent right above this file's own preamble degrades
    # to a check that still asserts SOMETHING concrete (a legacy `launchctl
    # list` fallback) -- there is no equivalent fallback here; "lib missing"
    # just means "cannot check" outright, which is a worse, not equal,
    # signal. Escalating unconditionally, though, would also turn a
    # fundamentally-wrong LIBEXEC_DIR/AITEAMFORGE_HOME (pointed at something
    # that isn't a real tap install at all) into a second, redundant fault on
    # top of whatever the framework-directory check already reported for that
    # same root cause. Gate on a sibling file (common.sh, the one piece of
    # shared infrastructure every check in this doctor already depends on)
    # existing in the SAME lib/ directory: present -> this looks like a real,
    # otherwise-populated install with exactly one file missing -> genuine
    # FAULT. Absent -> LIBEXEC_DIR itself doesn't look like a real framework
    # root -> degrade to the original WARN rather than pile on.
    if [ -f "${LIBEXEC_DIR}/lib/common.sh" ]; then
      check_result fail "mandatory-teams.sh not available even though this looks like a real install (common.sh is present) — cannot check mandatory team provisioning" \
        "Expected: ${LIBEXEC_DIR}/lib/mandatory-teams.sh (XACA-1070). Run: aiteamforge setup --upgrade  (repairs a partial or corrupted install)"
    else
      check_result warn "mandatory-teams.sh not available — cannot check mandatory team provisioning" \
        "Expected: ${LIBEXEC_DIR}/lib/mandatory-teams.sh (XACA-1070)"
    fi
    return
  fi

  # `|| _mand_rc=$?` (not a bare `local x=$(cmd)`, which always discards the
  # command substitution's exit status) is the same idiom used elsewhere in
  # this file (see check_board_resolution's `teams_str=$(get_configured_teams
  # 2>/dev/null) || true`) to survive this script's `set -eo pipefail` without
  # losing the real return code we need to branch on below.
  local _mand_teams _mand_rc=0
  _mand_teams="$(atf_mandatory_teams)" || _mand_rc=$?

  if [ "$_mand_rc" -ne 0 ]; then
    # Registry unreadable/unparseable — a FAULT. atf_mandatory_teams() already
    # wrote the specific diagnostic to stderr; this still needs its own
    # check_result so it lands in TOTAL/FAILED_CHECKS and the exit code.
    check_result fail "Could not determine mandatory teams — share/teams/registry.json is missing or unparseable" \
      "Run: aiteamforge setup --upgrade  (re-provisions/repairs the tap's team registry; see the stderr diagnostic above for the exact parse failure) (XACA-1070)"
    return
  fi

  if [ -z "$_mand_teams" ]; then
    # A registry with no mandatory-flagged entry is a legitimate state, not a
    # fault: clean pass, not a warning, not a skip. Reachable on a consumer
    # pinned before XACA-1070 declared `spacedock`, or a downstream-edited
    # registry. Do NOT name a specific team in the message — membership is data.
    check_result pass "No mandatory teams declared in this registry"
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
}

# XACA-1918: retired persona files left in the working dir. Renders
# rpf_doctor_rows (lib/retired-persona-files.sh), which reads the Cellar's
# share/config/retired-persona-files.tsv. REPORT-ONLY: WARN for a listed retired
# file still present (aiteamforge upgrade prunes it, backup first); info rows for a
# listed file kept because the release still ships its name, and for unlisted
# orphans (never pruned: they may be the user's); one PASS row when clean.
# Mirrored in bin/aiteamforge-doctor.sh (XACA-0807).
check_persona_orphans() {
  print_section "Checking Retired Persona Files"

  if ! command -v rpf_doctor_rows >/dev/null 2>&1; then
    check_result warn "retired-persona-files.sh not available — could not check for retired persona files" \
      "Expected: ${LIBEXEC_DIR}/lib/retired-persona-files.sh (XACA-1918)"
    return 0
  fi

  local _fw _wd _rows _sev _msg _detail
  _fw="$(get_framework_dir)"
  _wd="$(get_working_dir)"
  _rows="$(rpf_doctor_rows "${_fw}/share/config/retired-persona-files.tsv" "$_wd" "${_fw}/share")" || true
  while IFS="$(printf '\t')" read -r _sev _msg _detail; do
    case "$_sev" in
      pass|warn|fail) check_result "$_sev" "$_msg" "$_detail" ;;
      info) print_info "$_msg" ;;
    esac
  done <<EOF
$_rows
EOF
  return 0
}

# XACA-1865-009: can the release orchestrator route work on this machine's
# boards? Renders aitf_terminal_routing_report (lib/terminal-routing.sh), which
# renders terminal_roles.py `check --json` — see that lib's header. WARN (never
# FAIL) per board with no dispatchable terminal and per board with no
# coordinator-capable terminal, team names only; one PASS row when every board
# is fine; WARN when terminal_roles.py has not been shipped to this box yet.
# terminal_roles.py: the framework (Cellar) copy first — same release as this
# doctor — then the working-dir copy `aiteamforge upgrade` syncs.
# Mirrored in bin/aiteamforge-doctor.sh (XACA-0807).
check_terminal_routing() {
  print_section "Checking Terminal Routing (release orchestrator seats)"

  if ! command -v aitf_terminal_routing_report >/dev/null 2>&1; then
    check_result warn "terminal-routing.sh not available — could not check terminal routing" \
      "Expected: ${LIBEXEC_DIR}/lib/terminal-routing.sh (XACA-1865)"
    return 0
  fi

  local framework_dir working_dir roles_py report _sev _msg _detail
  framework_dir="$(get_framework_dir 2>/dev/null)" || framework_dir=""
  working_dir="$(get_working_dir 2>/dev/null)" || working_dir=""
  roles_py="$(aitf_terminal_roles_script \
    "${framework_dir:+${framework_dir}/share/kanban-hooks/terminal_roles.py}" \
    "${working_dir:+${working_dir}/kanban-hooks/terminal_roles.py}")"
  report="$(aitf_terminal_routing_report "$roles_py" "${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}")" || true
  while IFS="$(printf '\t')" read -r _sev _msg _detail; do
    case "$_sev" in
      pass|warn|fail)
        check_result "$_sev" "$_msg" "$_detail"
        # The fix hint is the point of a WARN row; check_result only prints the
        # detail under --verbose, so print it here otherwise.
        if [ "$_sev" != pass ] && [ "$VERBOSE" != true ] && [ -n "$_detail" ]; then
          echo "    $_detail"
        fi
        ;;
      info) print_info "  $_msg" ;;
      *) : ;;
    esac
  done <<TREOF
$report
TREOF
  return 0
}

# Check: Services
check_services() {
  print_section "Checking Services"

  # LCARS Kanban server — read port from config, check root URL (no /health endpoint)
  local lcars_port=8080
  local lcars_working_dir
  lcars_working_dir=$(get_working_dir)
  if [ -f "${lcars_working_dir}/lcars-ui/.lcars-port" ]; then
    lcars_port="$(cat "${lcars_working_dir}/lcars-ui/.lcars-port" 2>/dev/null || echo 8080)"
  fi
  local lcars_up=false
  if curl -s -o /dev/null -w '%{http_code}' "http://localhost:${lcars_port}/" 2>/dev/null | grep -q '200'; then
    check_result pass "LCARS Kanban server (port ${lcars_port})"
    lcars_up=true
  else
    check_result warn "LCARS Kanban server not running"
    if [ "$VERBOSE" = true ]; then
      echo "    Start: aiteamforge start kanban"
    fi
    if [ "$FIX" = true ]; then
      attempt_remediation server --apply
    fi
  fi

  # XACA-0655: server DURABILITY — reachability alone is not enough. If the
  # keepalive/auto-restart LaunchAgent is not loaded, the server will die on the
  # next crash and NOT come back, leaving the box silently broken. Surface that.
  # (warn, not fail: the server may be up right now — the risk is future durability.)
  if _xaca0734_launchctl_is_loaded "com.aiteamforge.lcars-health"; then
    [ "$VERBOSE" = true ] && echo "    Durability: lcars-health keepalive LaunchAgent loaded"
  else
    if [ "$lcars_up" = true ]; then
      check_result warn "LCARS server is UP but has NO durability mechanism (lcars-health keepalive LaunchAgent not loaded) — it will NOT auto-restart after a crash" \
        "Run: launchctl load ~/Library/LaunchAgents/com.aiteamforge.lcars-health.plist"
    else
      check_result warn "LCARS keepalive LaunchAgent (lcars-health) not loaded — no auto-restart on crash" \
        "Run: launchctl load ~/Library/LaunchAgents/com.aiteamforge.lcars-health.plist"
    fi
    if [ "$FIX" = true ]; then
      attempt_remediation keepalive --apply
    fi
  fi

  # Port-file consistency: the .lcars-port file should match the port the server
  # is actually answering on. A stale port file means health checks / launchers
  # probe the wrong port and the keepalive can flap.
  if [ "$lcars_up" = true ] && [ -f "${lcars_working_dir}/lcars-ui/.lcars-port" ]; then
    local port_file_val
    port_file_val="$(tr -d '[:space:]' < "${lcars_working_dir}/lcars-ui/.lcars-port" 2>/dev/null || echo '')"
    if [ -n "$port_file_val" ] && [ "$port_file_val" != "$lcars_port" ]; then
      check_result warn "LCARS .lcars-port file (${port_file_val}) disagrees with the live serving port (${lcars_port})" \
        "Fix: stop/restart LCARS so the port file is rewritten — aiteamforge restart kanban"
    elif [ "$VERBOSE" = true ]; then
      echo "    Durability: .lcars-port (${port_file_val}) matches live port"
    fi
  fi

  # Fleet Monitor — check server AND client (reporter)
  local working_dir
  working_dir=$(get_working_dir)

  if [ -d "${working_dir}/fleet-monitor/server" ]; then
    # Server mode: check if server is running
    local fleet_running=false
    # shellcheck disable=SC2086
    for port in $FLEET_MONITOR_PORT_SCAN_RANGE; do
      if curl -s -o /dev/null -w '%{http_code}' "http://localhost:${port}/" 2>/dev/null | grep -q '200'; then
        check_result pass "Fleet Monitor server (port ${port})"
        fleet_running=true
        break
      fi
    done

    if [ "$fleet_running" = false ]; then
      check_result warn "Fleet Monitor server not running"
      if [ "$VERBOSE" = true ]; then
        echo "    Start: aiteamforge start fleet"
      fi
    fi
  fi

  # Fleet reporter client
  if [ -f "${working_dir}/fleet-monitor/client/fleet-reporter.sh" ]; then
    check_result pass "Fleet reporter client installed"
  elif [ -f "$HOME/.aiteamforge/fleet-config.json" ]; then
    check_result warn "Fleet reporter config exists but script missing"
  fi
}

# Check: LCARS servers bound to a NON-CANONICAL port (XACA-0706)
# ─────────────────────────────────────────────────────────────────────────────
# Root cause of XACA-0613: after a port-resolver refresh (e.g. v0.15.0 moved a
# team's cksum-derived lcars_port), a long-lived <instance>-lcars session keeps
# serving on the OLD port. The launcher's has-session idempotency guard then
# blocks recreation, so script/config fixes never rebind the running session —
# it quietly serves the wrong port until it dies, unnoticed. lcars-health-check
# now self-heals this; the doctor SURFACES it so an operator sees the drift even
# if the keepalive LaunchAgent isn't loaded.
#
# Detection (mirrors lcars-health-check.sh::detect_lcars_bound_ports): every
# LCARS server is launched as `env LCARS_TEAM=<team> ... <python> server.py
# <PORT>`. We read each live server.py's argv+env via `ps eww`, pull the team
# from `LCARS_TEAM=` and the bound port from the token after `server.py`, then
# compare against the team's CANONICAL port resolved by the shipped
# share/kanban-hooks/lcars_ports.py helper. A mismatch is a FAIL (XACA-0706): the
# server may answer right now, but it is bound to the wrong port — the launcher's
# has-session guard blocks rebinding it, health checks probe the canonical port,
# and when this stale-port server crashes nothing restarts it on canonical (the
# exact XACA-0613 refresh-gap incident this check exists to surface).
check_lcars_port_drift() {
  print_section "Checking LCARS Port Drift"

  # Locate the shipped canonical-port resolver. share/ is a sibling of libexec/.
  local ports_helper="${LIBEXEC_DIR}/../share/kanban-hooks/lcars_ports.py"
  if [ ! -f "$ports_helper" ]; then
    check_result warn "LCARS port-drift check skipped — port resolver not found (${ports_helper})"
    return 0
  fi

  local py="${AITEAMFORGE_PYTHON:-python3}"

  # Sweep live LCARS servers. pgrep returns 1 (and empty) when none match; the
  # `|| true` keeps set -e from aborting here (no servers running is normal).
  local pids
  pids="$(pgrep -f 'server\.py' 2>/dev/null || true)"
  if [ -z "$pids" ]; then
    check_result pass "No LCARS servers running (no port drift possible)"
    return 0
  fi

  local drift_found=false
  local checked=0
  local _pid _args _team _bound_port _canonical
  for _pid in $pids; do
    [ -z "$_pid" ] && continue
    _args="$(ps eww -o args= -p "$_pid" 2>/dev/null || true)"
    [ -z "$_args" ] && continue

    # Only LCARS servers carry LCARS_TEAM in their env. Parse team (no spaces).
    case "$_args" in
      *" LCARS_TEAM="*) ;;
      *) continue ;;
    esac
    _team="${_args##* LCARS_TEAM=}"
    _team="${_team%%[[:space:]]*}"
    [ -z "$_team" ] && continue

    # Bound port = first integer token immediately after "server.py ".
    _bound_port="${_args#*server.py }"
    _bound_port="${_bound_port%%[![:digit:]]*}"
    [ -z "$_bound_port" ] && continue

    # Resolve the team's canonical port. lcars_ports.py prints "team:port" on
    # stdout (warnings to stderr). `|| true` guards set -e on a skip/exit-1.
    _canonical="$("$py" "$ports_helper" "$_team" 2>/dev/null | head -1 || true)"
    _canonical="${_canonical#*:}"
    if [ -z "$_canonical" ]; then
      check_result warn "LCARS server for team '${_team}' is on port ${_bound_port} but its canonical port could not be resolved" \
        "Verify '${_team}' is registered in aiteamforge_paths.py / team-paths.json"
      drift_found=true
      checked=$((checked + 1))
      continue
    fi

    checked=$((checked + 1))
    if [ "$_bound_port" != "$_canonical" ]; then
      check_result fail "LCARS server for team '${_team}' is bound to NON-CANONICAL port ${_bound_port} (canonical is ${_canonical})" \
        "Reconcile: run lcars-health-check.sh (it now self-heals this), or 'aiteamforge restart kanban'"
      drift_found=true
    elif [ "$VERBOSE" = true ]; then
      echo "    ${_team}: bound port ${_bound_port} matches canonical"
    fi
  done

  if [ "$drift_found" = false ] && [ "$checked" -gt 0 ]; then
    check_result pass "All running LCARS servers are on their canonical port (${checked} checked)"
  elif [ "$checked" -eq 0 ]; then
    check_result pass "No identifiable LCARS team servers running (no port drift)"
  fi
}

# Check: LCARS Python Runtime (XACA-0713)
#
# Distinct from check_python_venv (which validates the venv's PACKAGES via the
# login-shell AITEAMFORGE_PYTHON). This check guards the two XACA-0713 crash
# surfaces that check_python_venv does NOT cover:
#
#   1. server.py 3.9 import-safety — the canonical server.py uses PEP-604
#      `int | None` annotations. Without `from __future__ import annotations`
#      these eval at import time and raise TypeError on macOS system python 3.9.6.
#      We compile it in memory under /usr/bin/python3 (the 3.9 that crashed it).
#
#   2. Runtime resolver under a LAUNCHD / non-login PATH — the root cause. The
#      com.aiteamforge.lcars-health daemon runs with no /opt/homebrew/bin on
#      PATH, so `brew --prefix` returns empty and a brew-dependent resolver falls
#      back to system python3 (3.9) → the server crashes on auto-restart and the
#      daemon's retries SIGTERM-race any good server. We resolve the interpreter
#      exactly as the daemon would (scrubbed PATH, HOME preserved) and assert it
#      is the venv (>=3.10), never system 3.9.
check_lcars_python_runtime() {
  print_section "Checking LCARS Python Runtime (XACA-0713)"

  # share/ is a sibling of libexec/.
  local server_py="${LIBEXEC_DIR}/../share/lcars-ui/server.py"
  local helpers="${LIBEXEC_DIR}/../share/scripts/lcars-launch-helpers.sh"

  # ── 1. server.py 3.9 import-safety ──────────────────────────────────────
  if [ -f "$server_py" ]; then
    if [ -x /usr/bin/python3 ]; then
      local sysver
      sysver="$(/usr/bin/python3 --version 2>&1 | awk '{print $2}')"
      # XACA-1934: compile in memory; py_compile always writes a .pyc (it ignores
      # PYTHONDONTWRITEBYTECODE). Same syntax check, path passed as argv.
      if /usr/bin/python3 -c 'import sys; compile(open(sys.argv[1], "rb").read(), sys.argv[1], "exec")' "$server_py" >/dev/null 2>&1; then
        check_result pass "server.py compiles under system python3 (${sysver:-?}) — 3.9-safe"
      else
        check_result fail "server.py FAILS to compile under system python3 (${sysver:-?}) — PEP-604 annotations not deferred (XACA-0713)" \
          "server.py must begin with 'from __future__ import annotations'. Reinstall: brew upgrade aiteamforge"
      fi
    fi
  else
    check_result warn "LCARS python-runtime: server.py not found (${server_py})"
  fi

  # ── 2. resolve_lcars_python under a launchd-style PATH ───────────────────
  if [ ! -f "$helpers" ]; then
    check_result warn "LCARS python-runtime: launch helpers not found (${helpers}) — resolver check skipped"
    return 0
  fi

  # Reproduce the daemon's environment: scrub PATH (no brew), keep HOME (launchd
  # sets HOME for user agents). No LCARS_PYTHON/AITEAMFORGE_PYTHON override, so
  # this exercises the real absolute-path probe chain (XACA-0713 fix #2).
  local resolved
  resolved="$(env -i HOME="${HOME:-/tmp}" PATH=/usr/bin:/bin bash -c "source '${helpers}' >/dev/null 2>&1; resolve_lcars_python" 2>/dev/null || true)"

  if [ -z "$resolved" ]; then
    check_result warn "Daemon-context resolver returned nothing — cannot assess LCARS python" \
      "Provision the venv: brew postinstall aiteamforge"
    return 0
  fi

  # XACA-0728 review (PR #634): a SLASH-LESS result (e.g. bare "python3") is
  # resolve_lcars_python's last-resort fallback — it means NO venv was located,
  # so on a consumer under launchd this resolves via PATH to the system python3
  # (3.9) and crashes server.py. That is the XACA-0713 failure, not a soft WARN.
  # The explicit "/usr/bin/python3" branch below catches the case where PATH
  # happens to give an absolute system path; this catches the bare-name fallback.
  case "$resolved" in
    */*) : ;;  # has a slash — real (absolute) path, fall through to the checks below
    *)
      check_result fail "Daemon-context resolver fell through to bare '${resolved}' (PATH-dependent — system python on a consumer); venv not found (XACA-0713)" \
        "The venv must resolve by absolute path under launchd. Run: brew postinstall aiteamforge"
      return 0
      ;;
  esac

  if [ ! -x "$resolved" ]; then
    check_result warn "Daemon-context resolver returned a non-executable path: ${resolved}" \
      "Provision the venv: brew postinstall aiteamforge"
    return 0
  fi

  if [ "$resolved" = "/usr/bin/python3" ]; then
    check_result fail "Daemon-context resolver returns SYSTEM python3 — LCARS will crash on auto-restart (XACA-0713)" \
      "The launchd health daemon has no brew on PATH; the venv must resolve by absolute path. Run: brew postinstall aiteamforge"
    return 0
  fi

  local pv maj min
  pv="$("$resolved" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null || true)"
  maj="${pv%%.*}"; min="${pv#*.}"; maj="${maj:-0}"; min="${min:-0}"
  if [ "$maj" -gt 3 ] 2>/dev/null || { [ "$maj" -eq 3 ] && [ "$min" -ge 10 ]; } 2>/dev/null; then
    check_result pass "Daemon-context LCARS python is ${pv} (>=3.10) — ${resolved}"
  else
    check_result fail "Daemon-context LCARS python is ${pv:-unknown} (<3.10) — server.py will crash (XACA-0713)" \
      "Provision the 3.10+ venv: brew postinstall aiteamforge"
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# XACA-2001: can this machine run the release-test suite?
#
# `kb-release test` (XACA-1800) resolves the interpreter for every
# `<python> -m <module>` provider itself ($AITEAMFORGE_TEST_PYTHON, else the
# first python3 on PATH that can import the module plus the provider's
# `requires`) and REFUSES, posting nothing, when none can. This check asks the
# same question before a release run does. It calls the runner's own code
# (release_providers.load_providers, release_runner.resolve_interpreter and
# _preflight_message) through `python3 -I -c`, so the doctor and the runner can
# never disagree about which interpreter is used or what the fix is.
#
# WARN only, never FAIL: the runner stays the hard gate. NOT part of --preflight:
# each candidate's import probe can take up to PREFLIGHT_TIMEOUT_SEC (60s).
# No --fix: pytest is a dev-only dependency and must NOT go into
# share/requirements.txt (it would land in every consumer venv).
# ─────────────────────────────────────────────────────────────────────────────

# Probe body. stdin: "<team>\t<kanban_dir>" lines; argv[1]: share/kanban-hooks.
# stdout: "<pass|warn|info>\t<message>" lines. Any crash becomes a warn line, so
# a broken probe can never read as a pass.
_RTP_PROBE_PY=$(cat <<'PY'
import json
import os
import shlex
import sys

sys.path.insert(0, sys.argv[1])


def emit(level, msg):
    sys.stdout.write("%s\t%s\n" % (level, " ".join(str(msg).split())))


try:
    import release_providers as rp
    import release_runner as rr

    seen_dirs, seen, team_dirs = set(), set(), {}
    configs = probed = invalid = 0
    for line in sys.stdin:
        team, _sep, kdir = line.rstrip("\n").partition("\t")
        if not kdir:
            continue
        kdir = os.path.normpath(kdir)
        if kdir in seen_dirs:
            continue
        seen_dirs.add(kdir)
        path = os.path.join(kdir, "config", "test-providers.json")
        if not os.path.isfile(path):
            continue
        configs += 1
        try:
            doc = rp.load_providers(path)
        except rp.ProvidersError as e:
            detail = e.args[0] if e.args else e
            if isinstance(detail, list):
                detail = " ".join(str(d) for d in detail)
            emit("warn", "%s: release tests cannot run, test-providers.json is invalid: %s" % (team, detail))
            invalid += 1
            continue
        repo = os.path.dirname(kdir)   # the team repo: where `kb-release test --repo-dir .` runs
        # The same team label can reach two kanban dirs (registry vs configured
        # resolver); name the dir then, so two lines are never indistinguishable.
        team_dirs.setdefault(team, []).append(kdir)
        who = team if len(team_dirs[team]) == 1 else "%s (%s)" % (team, kdir)
        stages = sorted(doc.get("stages") or {})
        per_name = {}
        for stage in stages:
            for p in rp.providers_for_stage(doc, stage):
                per_name.setdefault(p.get("name"), set()).add(stage)
        for stage in stages:
            for p in rp.providers_for_stage(doc, stage):
                name = p.get("name")
                if p.get("kind") == "manual":
                    continue
                # A name is unique only within one stage of one file: label the
                # stage when the name repeats, so a WARN says which stage refuses.
                tag = name if len(per_name.get(name, ())) < 2 else "%s [%s]" % (name, stage)
                for field, key in (("listCommand", rr.LIST_KEY % name), ("command", name)):
                    # XACA-2001 review: dedupe on what resolve_interpreter depends on
                    # (dir + the field's command + requires/cwd/env), never on the
                    # label, or a differing same-name provider is silently skipped.
                    deps = ("listCommand", "cwd", "env") if field == "listCommand" \
                        else ("command", "requires", "cwd", "env")
                    ident = (kdir, field, json.dumps({k: p.get(k) for k in deps}, sort_keys=True, default=str))
                    if ident in seen:
                        continue
                    seen.add(ident)
                    label = tag if field == "command" else "%s (listCommand)" % tag
                    res = rr.resolve_interpreter(p, repo_dir=repo, field=field)
                    if res is None:
                        try:
                            shaped = rr.python_module_command(shlex.split(p.get(field) or ""))
                        except ValueError:
                            shaped = None
                        if shaped is not None:
                            emit("info", "%s/%s: not probed (a secret or the cwd is unavailable here)" % (who, label))
                        continue
                    probed += 1
                    if res["interpreter"]:
                        emit("pass", "%s/%s: %s imports %s" % (who, label, res["interpreter"], ", ".join(res["modules"])))
                    else:
                        emit("warn", "%s%s: kb-release test would refuse: %s" % (
                            who, "" if tag == name else " [%s]" % stage, rr._preflight_message(key, res)))
    if not configs:
        emit("info", "no team on this machine has a config/test-providers.json; nothing to check")
    elif not probed and not invalid:
        emit("info", "no '<python> -m <module>' release-test provider is configured; nothing to check")
except Exception as e:   # noqa: BLE001  never let a crashed probe pass silently
    emit("warn", "release-test python probe crashed: %s: %s" % (type(e).__name__, e))
PY
)

# Kanban dir for a configured (BASE) team id: same resolver order as
# check_board_resolution (registry instance key, then get_kanban_dir).
_rtp_team_kanban_dir() {
  local team="$1" key="$1" dir=""
  if command -v aiteamforge_resolve_team_key >/dev/null 2>&1; then
    key=$(aiteamforge_resolve_team_key "$team" 2>/dev/null) || key="$team"
    [ -z "$key" ] && key="$team"
  fi
  if command -v aiteamforge_team_kanban_dir >/dev/null 2>&1; then
    dir=$(aiteamforge_team_kanban_dir "$key" 2>/dev/null) || dir=""
  fi
  if [ -z "$dir" ] && command -v get_kanban_dir >/dev/null 2>&1; then
    dir=$(get_kanban_dir "$team" 2>/dev/null) || dir=""
  fi
  printf '%s' "$dir"
  return 0
}

check_release_test_python() {
  print_section "Checking Release-Test Python (XACA-2001)"

  local hooks="${LIBEXEC_DIR}/../share/kanban-hooks"
  if [ ! -f "${hooks}/release_runner.py" ] || [ ! -f "${hooks}/release_providers.py" ]; then
    check_result warn "Release-test python: release runner modules not found (${hooks}); check skipped" \
      "Reinstall: brew upgrade aiteamforge"
    return 0
  fi

  # The probe itself needs only the stdlib; the CANDIDATES it tests come from
  # this shell's PATH / AITEAMFORGE_TEST_PYTHON, exactly as kb-release test sees them.
  local py="${AITEAMFORGE_PYTHON:-}"
  if [ -z "$py" ] || [ ! -x "$py" ]; then
    py="$(command -v python3 2>/dev/null || true)"
  fi
  if [ -z "$py" ]; then
    check_result warn "Release-test python: no python3 found to run the probe; release tests cannot run here either" \
      "Install python3, then re-run: aiteamforge doctor --check release-test-python"
    return 0
  fi

  # "<team>\t<kanban_dir>" for every team on this machine: the team-paths
  # registry (overlay + seed; it carries teams such as academy that are not in
  # .aiteamforge-config's .teams[]), the configured base ids, and the working
  # dir's own kanban/. The probe de-duplicates dirs and skips any without a
  # config/test-providers.json.
  local pairs="" teams_str="" team kdir working_dir=""
  if command -v _aiteamforge_resolve_all >/dev/null 2>&1 \
    && command -v _aiteamforge_load_overlay_rows >/dev/null 2>&1 \
    && command -v _aiteamforge_load_default_rows >/dev/null 2>&1; then
    # ONE pass over overlay + seed (the aiteamforge_team_from_code idiom):
    # same answers as aiteamforge_team_kanban_dir per team, ~15x faster.
    _aiteamforge_load_overlay_rows "kanban_dir" 2>/dev/null || true
    _aiteamforge_load_default_rows "kanban_dir" 2>/dev/null || true
    if _aiteamforge_resolve_all "kanban_dir" "${_ATF_OVR_ROWS:-}" "${_ATF_DEF_ROWS:-}" 2>/dev/null; then
      pairs=$(printf '%s' "${_ATF_RESOLVED_ALL:-}" | cut -f1,2)
      [ -n "$pairs" ] && pairs="${pairs}"$'\n'
    fi
  elif command -v aiteamforge_list_teams >/dev/null 2>&1; then
    teams_str=$(aiteamforge_list_teams 2>/dev/null | tr '\n' ' ') || teams_str=""
  fi
  teams_str="${teams_str} $(get_configured_teams 2>/dev/null || true)"
  for team in $teams_str; do
    kdir=$(_rtp_team_kanban_dir "$team")
    [ -n "$kdir" ] && pairs="${pairs}${team}"$'\t'"${kdir}"$'\n'
  done
  working_dir=$(get_working_dir 2>/dev/null) || true
  if [ -n "$working_dir" ] && [ -d "${working_dir}/kanban" ]; then
    pairs="${pairs}working-dir"$'\t'"${working_dir}/kanban"$'\n'
  fi

  local out="" rc=0
  # XACA-1934: -B as well as -I. -I implies -E, which ignores the exported
  # PYTHONDONTWRITEBYTECODE, and this probe imports release_* modules from the
  # keg's share/kanban-hooks, so without -B it writes __pycache__ into the
  # recursively-watched Cellar and fires cellar-watch.
  out=$(printf '%s' "$pairs" | "$py" -I -B -c "$_RTP_PROBE_PY" "$hooks" 2>&1) || rc=$?

  local level msg seen=0 last=""
  while IFS=$'\t' read -r level msg; do
    case "$level" in
      pass) check_result pass "$msg"; seen=1 ;;
      warn) check_result warn "$msg"; seen=1 ;;
      info) print_info "Release-test python: $msg"; seen=1 ;;
      *) [ -n "$level" ] && last="${level}${msg:+ $msg}" ;;
    esac
  done <<< "$out"

  if [ "$rc" -ne 0 ] || [ "$seen" -eq 0 ]; then
    check_result warn "Release-test python probe failed (rc=${rc}, ${py}): ${last:-no output}" \
      "Re-run: aiteamforge doctor --check release-test-python --verbose"
  fi
  return 0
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

# Check: LaunchAgents
check_launchagents() {
  print_section "Checking LaunchAgents"

  local working_dir
  working_dir=$(get_working_dir)

  local launchagents_dir="${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}"

  # XACA-0734: MANDATORY plist presence.
  #
  # The per-agent checks below only ask "is it LOADED?", which quietly conflates
  # two very different states: "the plist exists but launchd has not loaded it"
  # (a warning — a re-login fixes it) and "the plist does not exist at all" (a
  # real failure — nothing will ever load it, and upgrade used to skip absent
  # plists, so it would never come back). The second case is how M1Pro ended up
  # with no auto-upgrade agent and no way to ever get one. Surface it as a FAILURE
  # with an actionable fix, not silence.
  #
  # An agent with a recorded opt-out is SUPPOSED to be absent — that is a pass,
  # not a problem. Absence is only a defect when nobody asked for it.
  #
  # ...and neither is it a defect on an install that RECORDED, at setup time, that
  # it has no LaunchAgents at all (XACA-0734 review, BLOCKING 1). Without this
  # gate `aiteamforge doctor` would turn RED with three FAILs on a perfectly
  # healthy cockpit box — while bin/aiteamforge-doctor.sh (check_services) calls
  # that identical state a PASS. Two doctors contradicting each other on the same
  # machine is worse than either verdict alone: it makes both untrustworthy.
  # Keep this consistent with bin/aiteamforge-doctor.sh, which now shares this gate.
  local _mandatory_applicable=true
  if ! _xaca0734_launchagents_applicable "$working_dir"; then
    _mandatory_applicable=false
    check_result pass "Mandatory LaunchAgents not applicable ($(_xaca0734_launchagents_skip_reason "$working_dir"))"
  fi

  local _agent
  if [ "$_mandatory_applicable" = true ]; then
    for _agent in $(_xaca0734_mandatory_launchagent_basenames); do
      if [ -f "${launchagents_dir}/${_agent}" ]; then
        continue
      fi
      if _xaca0734_is_opted_out "$_agent"; then
        check_result pass "${_agent} absent (opted out — intentional)"
        continue
      fi
      check_result fail "Mandatory LaunchAgent missing: ${launchagents_dir}/${_agent}"
      if [ "$VERBOSE" = true ]; then
        echo "    Fix: aiteamforge upgrade   (re-materializes mandatory LaunchAgents)"
        echo "    Or:  aiteamforge doctor --fix"
      fi
      # XACA-0734: always print the opt-out escape hatch (not VERBOSE-gated) —
      # this IS the "report a missing mandatory agent" moment the hint exists for,
      # mirroring update_launchagents' materialize path. No new CLI subcommand;
      # the sentinel is a plain user-editable file (see lib/launchagents.sh).
      _xaca0734_print_optout_hint "$_agent"
    done
  fi

  # Per-agent LOADED checks.
  #
  # XACA-0734 review #2: these are strictly about "the plist exists but launchd
  # has not loaded it" (a warning — a re-login fixes it). The "no plist at all"
  # case is ALREADY reported, with far better remediation, by the mandatory-presence
  # loop above. Reporting it a second time here as "not loaded" double-counted a
  # single defect: one missing plist produced a FAIL *and* a WARN, which inflates
  # the doctor's failure count and reads like two unrelated problems.
  # So: only warn about not-loaded when the plist is actually THERE — matching the
  # `elif [ -f ... ]` idiom the fleet-reporter and cr-poller checks below already use.
  local _kb_plist="${launchagents_dir}/com.aiteamforge.kanban-backup.plist"
  if _xaca0734_launchctl_is_loaded "com.aiteamforge.kanban-backup"; then
    check_result pass "Kanban backup LaunchAgent loaded"
  elif type _xaca1097_launchctl_is_disabled >/dev/null 2>&1 && _xaca1097_launchctl_is_disabled "com.aiteamforge.kanban-backup"; then
    # XACA-1097 subitem 003: present but explicitly DISABLED (launchctl
    # print-disabled), not merely unloaded. `launchctl load` on a disabled
    # agent exits 0 while the agent still never runs (M1Pro-confirmed:
    # kanban-backup/lcars-health/knowledge-sync all had plists on disk,
    # were disabled, and stayed un-loaded through the generic "not loaded"
    # branch below — its `launchctl load` remediation cannot actually fix
    # a disabled agent). Report distinctly with the remediation that
    # actually works. Same pattern repeated below for lcars-health,
    # fleet-reporter, cr-confluence-poller.
    check_result warn "Kanban backup LaunchAgent DISABLED" "Enable: launchctl enable gui/$(id -u)/com.aiteamforge.kanban-backup"
  elif [ -f "$_kb_plist" ]; then
    check_result warn "Kanban backup LaunchAgent not loaded"
    if [ "$VERBOSE" = true ]; then
      echo "    Load: launchctl load ${_kb_plist}"
    fi
  fi

  # LCARS health agent
  local _lh_plist="${launchagents_dir}/com.aiteamforge.lcars-health.plist"
  if _xaca0734_launchctl_is_loaded "com.aiteamforge.lcars-health"; then
    check_result pass "LCARS health LaunchAgent loaded"
  elif type _xaca1097_launchctl_is_disabled >/dev/null 2>&1 && _xaca1097_launchctl_is_disabled "com.aiteamforge.lcars-health"; then
    check_result warn "LCARS health LaunchAgent DISABLED" "Enable: launchctl enable gui/$(id -u)/com.aiteamforge.lcars-health"
  elif [ -f "$_lh_plist" ]; then
    check_result warn "LCARS health LaunchAgent not loaded"
    if [ "$VERBOSE" = true ]; then
      echo "    Load: launchctl load ${_lh_plist}"
    fi
  fi
  # XACA-0585: script the LaunchAgent invokes must exist; missing = exit 127 on every tick
  # XACA-0651: resolve via get_working_dir — bare ${AITEAMFORGE_DIR} is unset in the
  # doctor context on consumers, which collapsed the path to /lcars-health-check.sh
  # (root) and produced a false FAILURE even when the script was installed correctly.
  if [ -f "${working_dir}/lcars-health-check.sh" ]; then
    check_result pass "LCARS health check script present"
  else
    check_result fail "LCARS health check script missing: ${working_dir}/lcars-health-check.sh"
    if [ "$VERBOSE" = true ]; then
      echo "    Fix: aiteamforge setup  (re-runs the installer lay-down)"
      echo "    Note: 'aiteamforge upgrade' will NOT create a missing script — update_aux_scripts skips absent targets."
    fi
  fi

  # Fleet reporter agent
  if _xaca0734_launchctl_is_loaded "com.aiteamforge.fleet-reporter"; then
    check_result pass "Fleet reporter LaunchAgent loaded"
  elif type _xaca1097_launchctl_is_disabled >/dev/null 2>&1 && _xaca1097_launchctl_is_disabled "com.aiteamforge.fleet-reporter"; then
    check_result warn "Fleet reporter LaunchAgent DISABLED" "Enable: launchctl enable gui/$(id -u)/com.aiteamforge.fleet-reporter"
  elif [ -f "$HOME/Library/LaunchAgents/com.aiteamforge.fleet-reporter.plist" ]; then
    check_result warn "Fleet reporter LaunchAgent not loaded"
    if [ "$VERBOSE" = true ]; then
      echo "    Load: launchctl load ~/Library/LaunchAgents/com.aiteamforge.fleet-reporter.plist"
    fi
  fi

  # CR Confluence Poller agent (XACA-0328-003)
  if _xaca0734_launchctl_is_loaded "com.aiteamforge.cr-confluence-poller"; then
    check_result pass "CR Confluence Poller LaunchAgent loaded"
  elif type _xaca1097_launchctl_is_disabled >/dev/null 2>&1 && _xaca1097_launchctl_is_disabled "com.aiteamforge.cr-confluence-poller"; then
    check_result warn "CR Confluence Poller LaunchAgent DISABLED" "Enable: launchctl enable gui/$(id -u)/com.aiteamforge.cr-confluence-poller"
  elif [ -f "$HOME/Library/LaunchAgents/com.aiteamforge.cr-confluence-poller.plist" ]; then
    check_result warn "CR Confluence Poller LaunchAgent not loaded"
    if [ "$VERBOSE" = true ]; then
      echo "    Load: launchctl load ~/Library/LaunchAgents/com.aiteamforge.cr-confluence-poller.plist"
    fi
  fi

  # XACA-1269: installer-only agents (cellar-watch, lcars-watch, cr poller,
  # knowledge-sync) + the retired lcars-runatload inverse. ONE roster and ONE
  # evaluator in lib/launchagents.sh, shared with bin/aiteamforge-doctor.sh.
  _xaca1269_check_installer_only_launchagents "$launchagents_dir" "$working_dir" _xaca1269_doctor_emit
}

# Check: Git Repositories
check_git() {
  print_section "Checking Git Repositories"

  local working_dir
  working_dir=$(get_working_dir)

  # Main aiteamforge repo
  # XACA-0651: the git-repo checks are dev-source-of-truth-centric. A consumer tap
  # install lays down ${working_dir} (e.g. ~/aiteamforge) as a plain product dir with
  # NO .git — that is expected and healthy, not a fault. Only the dev checkout
  # (~/dev-team) is a git repo, so gate the clean/dirty checks on .git presence and
  # emit an informational note on consumers instead of a spurious warning.
  if [ -d "${working_dir}/.git" ]; then
    check_result pass "Dev-team git repository"

    # Check repo status
    cd "${working_dir}"
    if git status --porcelain 2>/dev/null | grep -q .; then
      check_result warn "Dev-team repo has uncommitted changes"
    else
      check_result pass "Dev-team repo clean"
    fi
  else
    print_info "Consumer install (${working_dir} is not a git checkout) — dev-repo checks skipped"
  fi

  # Check for worktrees
  if [ -d "${working_dir}/worktrees" ]; then
    local worktree_count
    worktree_count=$(find "${working_dir}/worktrees" -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
    worktree_count=$((worktree_count - 1)) # Subtract parent dir
    if [ "$VERBOSE" = true ] && [ "$worktree_count" -gt 0 ]; then
      echo "    Active worktrees: ${worktree_count}"
    fi
  fi
}

# Check: Network Connectivity
check_network() {
  print_section "Checking Network Connectivity"

  # Internet connectivity
  if ping -c 1 -t 5 8.8.8.8 &>/dev/null; then
    check_result pass "Internet connectivity"
  else
    check_result warn "No internet connectivity"
  fi

  # Tailscale (check CLI in PATH, Homebrew, /usr/local, and macOS app)
  # XACA-1097: was missing /usr/local/bin (Intel Homebrew prefix), the same
  # gap fixed in check_dependencies()'s Tailscale check above.
  local ts_cmd=""
  if command -v tailscale &>/dev/null; then
    ts_cmd="tailscale"
  elif [ -x "/opt/homebrew/bin/tailscale" ]; then
    ts_cmd="/opt/homebrew/bin/tailscale"
  elif [ -x "/usr/local/bin/tailscale" ]; then
    ts_cmd="/usr/local/bin/tailscale"
  elif [ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]; then
    ts_cmd="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
  fi

  if [ -n "$ts_cmd" ]; then
    if "$ts_cmd" status &>/dev/null 2>&1; then
      check_result pass "Tailscale connected"
      if [ "$VERBOSE" = true ]; then
        "$ts_cmd" status --peers=false 2>/dev/null | head -n3 || true
      fi
    else
      check_result warn "Tailscale not connected"
    fi
  fi
}

# Check: Disk Space
# ─────────────────────────────────────────────────────────────────────────────
# XACA-1443-004: CI runner capability state.
#
# ONE classifier (scripts/ci-runner/lib/ci-status.sh, shipped in the dormant bundle, mirrored from
# dev-team) shared with `aiteamforge ci status`, so the two can never disagree. Read-only: no sudo,
# no launchctl/dscl/limactl, no GitHub/Fleet API. Levels:
#   dormant (shipped default)            -> pass   (NOT a warning: nothing is wrong with a machine that has CI off)
#   enabled, in sync with this release   -> pass
#   enable-pending / disable-pending / paused / enabled+skew (skewed OR unknown) -> warn
#   misconfigured (corrupt/mis-moded state file, state vs artefact disagreement, stray plists,
#                  bundle missing, any probe that could not run)                   -> fail
# Dev-team source machine: reported as dormant-by-design and does NOT fail, but a stray
# com.doublenode.ci-runner* plist / state file there is still `misconfigured` (XACA-0212 history).
# Fail closed: if the classifier itself cannot be loaded this is a FAIL, never a pass.
# ─────────────────────────────────────────────────────────────────────────────
check_ci_capability() {
  print_section "Checking CI Runner Capability"

  local working_dir lib="" cand
  working_dir=$(get_working_dir)
  for cand in "${working_dir}/scripts/ci-runner/lib/ci-status.sh" "${LIBEXEC_DIR}/../share/scripts/ci-runner/lib/ci-status.sh"; do
    if [ -r "$cand" ]; then lib="$cand"; break; fi
  done
  if [ -z "$lib" ] || ! . "$lib" 2>/dev/null; then
    check_result fail "CI capability: cannot classify (ci-status.sh not found in ${working_dir}/scripts/ci-runner/lib)" \
      "Fix: aiteamforge upgrade   (restores the CI bundle)"
    return 0
  fi

  local rc=0 line first detail lane_note=""
  ci_capability_state || rc=$?
  # XACA-1461: a macOS-only host (lane=macos) has no Linux VM by design; say so, so "enabled" is not read as "VM + runners".
  [ "${CI_STATUS_LANE:-}" != macos ] || lane_note=" (macOS-only lane)"
  # first non-note reason (the verdict line); notes and detail stay in --verbose
  first=$(printf '%s\n' "${CI_STATUS_REASONS}" | grep -v '^note:' | head -n 1 || true)
  [ -n "$first" ] || first="${CI_STATUS_REASONS%%
*}"
  detail=$(printf '%s\n' "${CI_STATUS_REASONS}" | sed 's/^/    /' || true)

  case "$CI_STATUS_LEVEL" in
    ok)
      if [ "$CI_STATUS_STATE" = dormant ] && [ "$CI_STATUS_DEV" = 1 ]; then
        check_result pass "CI capability: dormant (dev-team source machine; CI capability disabled by design)" "$detail"
      elif [ "$CI_STATUS_STATE" = dormant ]; then
        check_result pass "CI capability: dormant (shipped default; 'aiteamforge ci enable' turns it on)" "$detail"
      else
        check_result pass "CI capability: ${CI_STATUS_STATE}${lane_note}, provision ${CI_STATUS_SKEW} with this release" "$detail"
      fi
      ;;
    warn)
      if [ "$CI_STATUS_STATE" = enabled ] || [ "$CI_STATUS_STATE" = paused ]; then
        check_result warn "CI capability: ${CI_STATUS_STATE}${lane_note}, provision ${CI_STATUS_SKEW} (${first})" "$detail"
      else
        check_result warn "CI capability: ${CI_STATUS_STATE} (${first})" "$detail"
      fi
      ;;
    *)
      check_result fail "CI capability: misconfigured (${first})" "$detail"
      ;;
  esac
  if [ "$CI_STATUS_LEVEL" != ok ] && [ -n "$CI_STATUS_NEXT" ]; then
    print_info "  Next: ${CI_STATUS_NEXT}"
  fi
  # skew detail is worth a line each even without --verbose: it names what to refresh
  if [ "$CI_STATUS_LEVEL" = warn ] && [ -n "$CI_STATUS_SKEW_REASONS" ]; then
    while IFS= read -r line; do [ -z "$line" ] || print_info "    ${line}"; done <<EOF_SKEW
${CI_STATUS_SKEW_REASONS}
EOF_SKEW
  fi
  if [ "$CI_STATUS_LEVEL" = warn ] && [ -n "$CI_STATUS_SKEW_UNSEEN" ]; then
    while IFS= read -r line; do [ -z "$line" ] || print_info "    (not seen) ${line}"; done <<EOF_UNSEEN
${CI_STATUS_SKEW_UNSEEN}
EOF_UNSEEN
  fi
  return 0
}

check_disk() {
  print_section "Checking Disk Space"

  local working_dir
  working_dir=$(get_working_dir)

  # Get disk space for aiteamforge directory
  local disk_usage
  disk_usage=$(du -sh "${working_dir}" 2>/dev/null | awk '{print $1}')
  check_result pass "Dev-team disk usage: ${disk_usage}"

  # Check available space
  local available_space
  available_space=$(df -h "${working_dir}" | awk 'NR==2 {print $4}')
  check_result pass "Available disk space: ${available_space}"

  # Warn if less than 1GB available
  local available_gb
  available_gb=$(df -g "${working_dir}" | awk 'NR==2 {print $4}')
  if [ "$available_gb" -lt 1 ]; then
    check_result warn "Low disk space (less than 1GB available)"
  fi

  # Check kanban backups
  if [ -d "${working_dir}/kanban-backups" ]; then
    local backup_count
    backup_count=$(find "${working_dir}/kanban-backups" -name "*.json" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$VERBOSE" = true ]; then
      echo "    Kanban backups: ${backup_count}"
    fi
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# First-launch preflight self-heal (XACA-0655-004)
#
# Runs ONLY the fast/critical subset (the things that brick first use):
#   - venv + iterm2 real import
#   - board resolution + stub-collision
#   - server durability
# Auto-applies SAFE remediations SILENTLY (FIX=true was set by --preflight),
# logs one line per action to ~/.aiteamforge/logs/doctor-preflight.log, prints
# at most a concise one-line summary, and NEVER blocks (always exit 0).
# Deliberately SKIPS the slow network/disk/git suite.
# ─────────────────────────────────────────────────────────────────────────────
if [ "$PREFLIGHT" = true ]; then
  _preflight_log_dir="${HOME}/.aiteamforge/logs"
  mkdir -p "$_preflight_log_dir" 2>/dev/null || true
  _preflight_log="${_preflight_log_dir}/doctor-preflight.log"
  _preflight_ts="$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || echo '?')"

  # Run the critical subset with ALL human-facing check output suppressed; the
  # remediation engine still appends to REMEDIATION_LOG, which we persist below.
  {
    check_python_venv
    check_lcars_python_runtime
    check_board_resolution
    check_services
  } >/dev/null 2>&1 || true

  # Persist results (append). Header line + each remediation action.
  {
    echo "=== doctor preflight ${_preflight_ts} (v${VERSION}) ==="
    echo "checks: pass=${PASSED_CHECKS} warn=${WARNING_CHECKS} fail=${FAILED_CHECKS}"
    if [ -n "$REMEDIATION_LOG" ]; then
      printf '%s' "$REMEDIATION_LOG"
    else
      echo "no remediation needed"
    fi
  } >> "$_preflight_log" 2>/dev/null || true

  # One concise line to the user — never block, never spam.
  if [ "$FAILED_CHECKS" -eq 0 ] && [ -z "$REMEDIATION_LOG" ]; then
    : # healthy + nothing applied → stay silent (near-no-op first launch)
  else
    # grep -c emits "0" AND exits 1 when there are no matches. Under
    # `set -eo pipefail` a failing command-substitution in an assignment aborts
    # the whole script, so the `|| true` is REQUIRED (not cosmetic). head -1
    # collapses any stray multi-line output to a single clean integer.
    _applied=$(printf '%s\n' "$REMEDIATION_LOG" | grep -c '^\[fix\]' | head -1) || true
    _manual=$(printf '%s\n' "$REMEDIATION_LOG" | grep -c '^\[manual\]' | head -1) || true
    _applied="${_applied:-0}"; _manual="${_manual:-0}"
    print_info "aiteamforge preflight: ${_applied} auto-fix(es) applied, ${_manual} manual item(s) — see ${_preflight_log}"
    # Surface any RISKY/manual items inline so the user can act.
    if [ "$_manual" -gt 0 ]; then
      printf '%s' "$REMEDIATION_LOG" | grep '^\[manual\]' || true
    fi
  fi
  exit 0
fi

# Run checks based on component
case "$CHECK_COMPONENT" in
  dependencies)
    check_dependencies
    ;;
  tap-trust)
    check_tap_trust
    ;;
  python-venv)
    check_python_venv
    ;;
  framework)
    check_framework
    ;;
  version-drift)
    check_version_drift
    ;;
  helpers-drift)
    check_kanban_helpers_inventory
    ;;
  vault-drift)
    check_vault_keygen_drift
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
  config)
    check_config
    ;;
  board)
    check_board_resolution
    ;;
  terminal-routing)
    check_terminal_routing
    ;;
  connect)
    check_connect_scripts
    ;;
  mandatory-teams)
    check_mandatory_teams
    ;;
  persona-orphans)
    check_persona_orphans
    ;;
  ci-capability)
    check_ci_capability
    ;;
  services)
    check_services
    ;;
  lcars-port-drift)
    check_lcars_port_drift
    ;;
  lcars-python-runtime)
    check_lcars_python_runtime
    ;;
  release-test-python)
    check_release_test_python
    ;;
  launchagents)
    check_launchagents
    ;;
  git)
    check_git
    ;;
  network)
    check_network
    ;;
  disk)
    check_disk
    ;;
  all)
    check_dependencies
    check_tap_trust
    check_python_venv
    check_framework
    check_version_drift
    check_kanban_helpers_inventory
    check_vault_keygen_drift
    check_vault_readiness
    check_plugin_binaries
    check_ttyd_bridge
    check_managed_policy
    check_config
    check_board_resolution
    check_terminal_routing
    check_connect_scripts
    check_mandatory_teams
    check_persona_orphans
    check_services
    check_lcars_port_drift
    check_lcars_python_runtime
    check_release_test_python
    check_launchagents
    check_git
    check_network
    check_disk
    check_ci_capability
    ;;
  *)
    print_error "Unknown component: ${CHECK_COMPONENT}"
    usage
    exit 1
    ;;
esac

# Summary
echo ""
print_section "Summary"
echo "Total checks:    ${TOTAL_CHECKS}"
print_color "${COLOR_SUCCESS}" "Passed:          ${PASSED_CHECKS}"
print_color "${COLOR_WARNING}" "Warnings:        ${WARNING_CHECKS}"
print_color "${COLOR_ERROR}" "Failed:          ${FAILED_CHECKS}"
echo ""

# Overall status
if [ $FAILED_CHECKS -eq 0 ]; then
  if [ $WARNING_CHECKS -eq 0 ]; then
    print_success "All checks passed - aiteamforge is healthy!"
    exit 0
  else
    print_warning "Some warnings detected - aiteamforge should work but has minor issues"
    exit 1
  fi
else
  print_error "Some checks failed - aiteamforge may not function correctly"
  echo ""
  if [ "$FIX" = true ]; then
    # XACA-0655-003: real remediation. SAFE fixes were auto-applied INLINE at
    # each failing check above (attempt_remediation <kind> --apply). RISKY ones
    # (config/board rewrites via `aiteamforge setup`) were print-only.
    if [ -n "$REMEDIATION_LOG" ]; then
      print_section "Remediation Summary (--fix)"
      printf '%s' "$REMEDIATION_LOG"
      echo ""
      print_info "SAFE fixes applied automatically; lines tagged [manual] require you to run them."
      print_info "Re-run 'aiteamforge doctor' to confirm the issues are resolved."
    else
      print_info "No auto-remediable issues detected for the failures above."
      print_info "Run: aiteamforge setup  (if config/board needs provisioning)"
    fi
  else
    print_info "Run with --fix to auto-apply SAFE remediations (venv, keepalive, server)"
    print_info "Or run: aiteamforge setup  (for config/board provisioning)"
  fi
  exit 2
fi
