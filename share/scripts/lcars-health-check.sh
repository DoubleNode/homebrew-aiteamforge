#!/usr/bin/env zsh
# ============================================================================
# LCARS Health Check & Auto-Restart
# ============================================================================
# Monitors LCARS servers and restarts any that have died
#
# Usage:
#   ./lcars-health-check.sh           # Check and restart unhealthy servers
#   ./lcars-health-check.sh --status  # Just show status, don't restart
#   ./lcars-health-check.sh --daemon  # Run as daemon with periodic checks
#
# Can be added to crontab for periodic health checks:
#   */5 * * * * /Users/darrenehlers/dev-team/lcars-health-check.sh >> /tmp/lcars-health.log 2>&1
# ============================================================================

# XACA-0626 Defect B fix: derive LCARS_UI_DIR from AITEAMFORGE_DIR instead of
# hardcoding ~/dev-team. On tap machines the install dir is ~/aiteamforge; on the
# dev source machine it is ~/dev-team. When AITEAMFORGE_DIR is not exported, probe
# both well-known dirs (tap first, then dev) — same idiom finance-connect.sh uses —
# so a manual/cron run on the dev machine resolves ~/dev-team rather than a
# non-existent ~/aiteamforge. An explicitly-set AITEAMFORGE_DIR always wins.
# DEV_TEAM_DIR is kept as an alias so any remaining references still compile.
if [[ -z "${AITEAMFORGE_DIR:-}" ]]; then
    for _atf_d in "$HOME/aiteamforge" "$HOME/dev-team"; do
        [[ -d "$_atf_d" ]] && AITEAMFORGE_DIR="$_atf_d" && break
    done
    AITEAMFORGE_DIR="${AITEAMFORGE_DIR:-$HOME/aiteamforge}"
    unset _atf_d
fi
DEV_TEAM_DIR="$AITEAMFORGE_DIR"
LCARS_UI_DIR="$AITEAMFORGE_DIR/lcars-ui"
# XACA-1233-013: LOG_FILE is the file rotate_log_if_needed() rotates. This
# script never opens it for writing — its content arrives via whoever
# redirects our stdout (the LaunchAgent's StandardOutPath, or a crontab
# `>> file`). So LOG_FILE is only correct if it names THAT file, and the only
# party that knows it is the caller. The tap's com.aiteamforge.lcars-health
# plist (canonical: scripts/templates/lcars-health-plist.template) therefore
# passes LCARS_HEALTH_LOG in its EnvironmentVariables, rendered from the SAME
# {{AITEAMFORGE_DIR}} token as its StandardOutPath, so the two cannot drift.
#
# Why an env var and not a path derived here from AITEAMFORGE_DIR/_SCRIPT_DIR:
# a derived path would move the rotation target on every box the moment this
# script is refreshed, while any plist not yet re-rendered still sends stdout
# to /tmp — a split sink (rotate one file, grow the other unbounded). With the
# env var, every caller that does not set it (a pre-XACA-1233 tap plist, the
# dev-native com.devteam.lcars-health job, crontab, a manual run) keeps the
# historical /tmp default, which is exactly where those callers still write.
# Full reasoning: docs/xaca-0787-plist-log-paths.md (§ "Why a plist-only fix
# does not actually work" and the XACA-1233-013 section at its end).
#
# A set-but-unusable value (relative path, or a trailing slash that names a
# directory) falls back to /tmp loudly on stderr rather than rotating
# something nobody writes to.
LOG_FILE="/tmp/lcars-health.log"
if [[ -n "${LCARS_HEALTH_LOG:-}" ]]; then
    if [[ "$LCARS_HEALTH_LOG" == /* && "$LCARS_HEALTH_LOG" != */ ]]; then
        LOG_FILE="$LCARS_HEALTH_LOG"
    else
        echo "WARNING: LCARS_HEALTH_LOG='$LCARS_HEALTH_LOG' is not an absolute file path; rotating $LOG_FILE instead." >&2
    fi
fi
STATUS_ONLY=false
DAEMON_MODE=false
DAEMON_INTERVAL=60  # Check every 60 seconds in daemon mode
# XACA-0890-013: restrict run_health_check's sweep to one team when set
# (--team <name>). Empty (default) = existing full-sweep behaviour, so the
# cron/LaunchAgent/--daemon path is completely unaffected. See run_health_check
# below for the filter and --team's arg-parse case just below for how it's set.
TEAM_FILTER=""

# XACA-0889 mitigation: require 2 CONSECUTIVE failed probes, spaced this many
# seconds apart, before a team is declared unhealthy / restarted. See the
# in-run-vs-persisted-state design note above _hc_check_health_with_retry()
# for why this is an in-run retry rather than a cross-invocation counter.
# Overridable via env for tests (e.g. HEALTH_CHECK_RETRY_DELAY=0).
HEALTH_CHECK_RETRY_DELAY="${HEALTH_CHECK_RETRY_DELAY:-3}"

# XACA-0889-007: validate the override. Without this, a negative or non-numeric
# value silently DISCARDS the backoff instead of failing: BSD sleep treats a
# leading '-' as an option flag ("sleep -5" -> "illegal option -- 5") and rejects
# non-numerics ("invalid time interval"), so the retry fires ~instantly while
# emitting stderr noise. That is the worst outcome — the mitigation appears
# configured but is not actually spacing the probes. Fail loudly to the default.
# NOTE the QUOTED regex. Under zsh, an UNQUOTED =~ right-hand side undergoes
# quote removal before regcomp sees it, so `\.` degrades to `.` — matching ANY
# character, which let 1x3 / 1-3 / 1@3 pass validation and then break sleep:
# exactly the silently-discarded-backoff failure this guard exists to prevent.
# (This is the OPPOSITE of bash, where quoting the =~ RHS forces a literal match.)
if ! [[ "$HEALTH_CHECK_RETRY_DELAY" =~ '^[0-9]+(\.[0-9]+)?$' ]]; then
    echo "WARNING: HEALTH_CHECK_RETRY_DELAY='$HEALTH_CHECK_RETRY_DELAY' is not a non-negative number; falling back to 3s." >&2
    HEALTH_CHECK_RETRY_DELAY=3
fi

# Parse arguments.
# XACA-0890-013: switched from `for arg in "$@"` to a shift-based `while`
# loop so --team can consume its following value — the for-loop form has no
# way to do that. Matches the existing --team convention used elsewhere in
# this repo (kb-reconcile-inprogress/kb-recover in kanban-helpers.sh,
# kb-port-reconcile).
while [[ $# -gt 0 ]]; do
    case "${1-}" in
        --status) STATUS_ONLY=true; shift ;;
        --daemon) DAEMON_MODE=true; shift ;;
        --team)
            TEAM_FILTER="${2-}"
            if [[ -z "$TEAM_FILTER" ]]; then
                echo "ERROR: --team requires a value" >&2
                exit 1
            fi
            shift 2
            ;;
        --help)
            echo "LCARS Health Check & Auto-Restart"
            echo ""
            echo "Usage:"
            echo "  $0                    # Check and restart unhealthy servers (all teams)"
            echo "  $0 --status           # Just show status, don't restart"
            echo "  $0 --daemon           # Run as daemon with periodic checks"
            echo "  $0 --team <name>      # Restrict the sweep to one team (e.g. --team finance-personal)"
            echo ""
            echo "--team narrows run_health_check's LCARS_SERVERS sweep to the single named"
            echo "team (matched against the team field of the infra table, among teams"
            echo "registered on this host — XACA-1223) instead of every LCARS-supervised,"
            echo "registered team on this host. Composable with --status/--daemon. Omit for"
            echo "the existing full-sweep behaviour (used by cron/LaunchAgent/--daemon)."
            echo ""
            echo "Host-ownership gate (XACA-1063): a team whose registry primary_host names"
            echo "a DIFFERENT fleet host than this one is reported as SUPPRESSED (marked"
            echo "with 🚫) instead of being restarted or counted unhealthy — the sweep skips"
            echo "it entirely and moves on. Every other state (no declared host, declared"
            echo "host matches this one, an unreadable registry, or this host's own identity"
            echo "failing to resolve) restarts exactly as before this change — the gate can"
            echo "only ever subtract a restart, never add one. Applies identically in"
            echo "--status mode: a suppressed team shows as suppressed, not unhealthy."
            echo ""
            echo "Routing-map gate (XACA-1857): when primary_host is absent or malformed,"
            echo "a ~/.aiteamforge/team-machines.json entry naming ANOTHER machine also"
            echo "suppresses the team (positive evidence, so the gate still fails open). A"
            echo "declared primary_host always wins over the map."
            exit 0
            ;;
        *)
            echo "WARNING: unrecognized argument '${1-}' ignored" >&2
            shift
            ;;
    esac
done

# ============================================================================
# XACA-2119: time limit for a one-shot sweep
# ============================================================================
# launchd starts no second instance while one is running, so a sweep stuck in
# any child (a wedged tmux server, lsof, a helper) silently ends supervision of
# every team until somebody kills it. A watcher ends such a sweep; the next
# interval starts a fresh one, which reclaims the dead holder's run lock.
# 600s is the age at which _hc_acquire_run_lock already calls a holder stuck.
# Not used by --daemon (one process, many sweeps) or when sourced.
LCARS_HEALTH_MAX_SWEEP_SECONDS="${LCARS_HEALTH_MAX_SWEEP_SECONDS:-600}"
if ! [[ "$LCARS_HEALTH_MAX_SWEEP_SECONDS" =~ '^[1-9][0-9]*$' ]]; then
    echo "WARNING: LCARS_HEALTH_MAX_SWEEP_SECONDS='$LCARS_HEALTH_MAX_SWEEP_SECONDS' is not a positive integer; using 600." >&2
    LCARS_HEALTH_MAX_SWEEP_SECONDS=600
fi
_HC_WATCHER_PID=""

# Runs in a background subshell; $$ is still the sweep's pid there. zselect
# waits without a child process, so stopping the watcher leaves no `sleep`
# behind holding the caller's stdout open.
_hc_sweep_watcher() {
    local _i
    zmodload zsh/zselect zsh/system || return 0
    for (( _i = 0; _i < LCARS_HEALTH_MAX_SWEEP_SECONDS; _i++ )); do
        zselect -t 100
        kill -0 $$ 2>/dev/null || return 0
    done
    echo "[$(date "+%Y-%m-%d %H:%M:%S")] 🚨 sweep exceeded ${LCARS_HEALTH_MAX_SWEEP_SECONDS}s and is stuck - ending it (pid $$); the next interval starts a fresh one (XACA-2119). Its children were:"
    # Descendants of the sweep, minus this watcher's own and any server it started.
    ps -axo pid=,ppid=,etime=,command= | awk -v root=$$ -v self="${sysparams[pid]}" '
        { parent[$1] = $2; line[$1] = $0 }
        END { for (p in parent) {
            if (line[p] ~ /server\.py/) continue
            for (q = p; (q in parent) && q != root && q != self; q = parent[q]) if (++hops[p] > 50) break
            if (q == root && p != root) print "    " substr(line[p], 1, 200)
        } }'
    kill -TERM $$ 2>/dev/null
    zselect -t 300
    kill -KILL $$ 2>/dev/null
}

if [[ "${zsh_eval_context[-1]}" == "toplevel" && "$DAEMON_MODE" != "true" ]]; then
    _hc_sweep_watcher &!
    _HC_WATCHER_PID=$!
fi

# ============================================================================
# LCARS Server Configuration
# ============================================================================
# Infrastructure-only metadata: funnel_port, tmux_socket, session_pattern.
# Format: "funnel_port:team:tmux_socket:session_pattern"
# session_pattern uses grep-compatible regex
#
# NOTE (XACA-0561): local_port is DERIVED at runtime from
# aiteamforge_paths.DEFAULT_TEAMS[team]["lcars_port"] — it does NOT live here.
# Funnel ports (8443+), tmux sockets, and session patterns are
# infrastructure-specific and live only here.
# A row is required for a team's LCARS to be supervised; the row alone never
# causes a restart (XACA-1223 — see the "XACA-1223 — Host Roster" section
# below). tests/test_xaca1223_supervision_rows.py fails when a DEFAULT_TEAMS
# team is neither given a row nor explicitly classified as unsupervised.
# Use 0 for funnel_port if the team is not Tailscale-funneled.
#
# XACA-1233-018: finance-personal/legal-coparenting's tmux_socket field used
# to repeat the row's own team id ("finance-personal"/"legal-coparenting"),
# but neither startup script ever creates a socket with that name —
# finance-startup.sh:59 sets TMUX_SOCKET="finance" and legal-startup.sh:94
# sets TMUX_SOCKET="legal" (the shared per-team socket, session-prefixed by
# project — e.g. session "finance-personal-lcars" lives ON socket
# "finance"). Measured live on M4Mini (2026-09-15): the `finance` socket is
# up and holds finance-personal-lcars; no `finance-personal` socket exists.
# The stale value only mattered on a restart: _hc_start_lcars_server passes
# tmux_socket straight to ensure_lcars_tmux_session (scripts/
# lcars-launch-helpers.sh), which recreated the LCARS terminal session on a
# nonexistent per-instance socket — orphaned from the real `tmux -L
# finance`/`legal` server the team's own tooling and the fleet reporter
# enumerate. The server process itself was unaffected (start_lcars_server
# never touches tmux). Same defect class as XACA-0866 (finance-personal-
# connect.sh baked TMUX_SOCKET=instance-id while startup uses the
# team-base socket). ensure_lcars_tmux_session only ever calls
# has-session/new-session on the target socket (never kill-session/
# kill-server), so pointing at the shared team socket is non-destructive:
# it either no-ops (session already present) or adds a new session
# alongside whatever else already lives on that socket.
#
# _hc_heal_noncanonical_port (XACA-0706 self-heal, below) is a SEPARATE
# consumer of tmux_socket and is NOT non-destructive: on that path it runs
# `kill-session -t "<session_name>"` against the socket. Before this fix
# that call ran against the nonexistent per-instance socket for finance/legal
# and was a silent no-op (has-session already failing meant kill-session did
# too); with the corrected shared socket it now really can kill the live
# finance-personal-lcars / legal-coparenting-lcars session on the team's
# shared tmux server whenever a non-canonical-port heal actually fires for
# that row. This is the intended XACA-0706 behavior (kill the stale session
# before _hc_start_lcars_server recreates it), and it stays scoped to
# exactly that one session because its targets use tmux's exact-name anchor
# `-t "=<name>"` (XACA-1233-023). A BARE `-t <name>` is NOT exact: when no
# session has that exact name tmux falls back to a unique prefix match, so
# `kill-session -t finance-personal-lcars` with only
# "finance-personal-lcars-old" present kills the -old session (reproduced,
# tmux 3.6a, both `-S <path>` and `-L <name>`). With "=" it returns 1 and
# leaves the sibling alone. No kill-server, no pattern kill — only the one
# named session on the one named socket. It is
# new reachable behavior for these two rows specifically (previously a
# no-op because the socket was wrong), not new behavior for the mechanism
# itself, which already ran this way for every other team.
declare -a _LCARS_INFRA=(
    "8446:academy:academy:academy-lcars"
    "8447:dns:dns:dns-lcars"
    "8449:command:command:command-lcars"
    "0:finance-personal:finance:finance-personal-lcars"
    "0:legal-coparenting:legal:legal-coparenting-lcars"
    "0:medical-general:medical:medical-general-lcars"
    "0:spacedock:spacedock:spacedock-lcars"
    "0:richmond:richmond:richmond-lcars"
)

# Derive lcars_port for each team from the team-paths registry at runtime via the
# shared kanban-hooks/lcars_ports.py helper (XACA-0561-008 — single source of the
# derivation logic, shared with lcars-smoke-test.sh).
# In this script, "canonical port" or "resolved port" means the team's registry port
# from ~/.aiteamforge/team-paths.json, NOT the DEFAULT_TEAMS template baseline.
# See docs/team-registry-guide.md § "LCARS Port Authority Model" (XACA-0803).
# XACA-1254: kanban-hooks/ is NOT always a child of this script's directory
# — that was a false assumption this comment used to make, and it has been
# wrong for both shipped layouts since the script first shipped (XACA-0585).
# Three on-disk layouts exist, and the hooks dir sits in a different place
# relative to the script in each:
#   - dev tree:  <repo-root>/lcars-health-check.sh + <repo-root>/kanban-hooks/
#                — hooks dir is a CHILD of the script's own directory.
#   - tap:       share/scripts/lcars-health-check.sh (placed by
#                sync-tap.sh:881) + share/kanban-hooks/ (placed by
#                sync-tap.sh:701) — hooks dir is a SIBLING one level up.
#   - installed: ~/aiteamforge/scripts/lcars-health-check.sh +
#                ~/aiteamforge/kanban-hooks/ — hooks dir is a SIBLING one
#                level up, same relationship as the tap layout.
# Probe both relationships, in that order, so the dev tree (already a child
# relationship) keeps resolving on candidate 1 and never falls through to
# candidate 2.
#
# MEASURED impact (XACA-1254 gate-round-1 correction — replaces an earlier,
# unverified claim in this comment and in the ticket that "every consumer's
# roster and port lookup failed" / teams "went unsupervised on every
# consumer"). Probed all 3 live consumers over SSH:
#   - The LaunchAgent on every host invokes the ROOT copy,
#     `$AITEAMFORGE_DIR/lcars-health-check.sh`. There, script-dir IS
#     `$AITEAMFORGE_DIR`, so candidate 1 (`$AITEAMFORGE_DIR/kanban-hooks`)
#     is a CHILD and always won — on every host, both before and after this
#     fix. Supervision via the LaunchAgent was NEVER broken.
#   - What WAS broken: kb-spacedock's health CHECK 3
#     (`_spd_find_lcars_health_check()`) resolves and runs a SEPARATE copy
#     at `$AITEAMFORGE_DIR/scripts/lcars-health-check.sh`, where script-dir
#     is `$AITEAMFORGE_DIR/scripts` and the correct hooks dir is the
#     SIBLING `$AITEAMFORGE_DIR/kanban-hooks` — candidate 2, unreachable
#     pre-fix. That `scripts/` copy exists on darren-m4-mini and
#     darren-m1-mini (CHECK 3 was genuinely broken there) but is ABSENT on
#     darren-m1pro-mbp, where kb-spacedock's CHECK 3 cannot run at all,
#     fix or no fix — a different gap this ticket does not close.
#   - `$AITEAMFORGE_DIR/scripts/kanban-hooks` (the directory this comment
#     used to worry could win candidate 1 empty-but-present, see below) is
#     ABSENT on all 3 hosts — not present-but-empty.
#
# XACA-1254 advisor ruling (post-002-review): this predicate answers ONE
# question only — WHICH DIRECTORY is the hooks dir? — and must stay
# separate from a second, already-solved question: which INDIVIDUAL helper
# files does that directory contain? XACA-1223 (:367-369 below) already
# handles a single missing helper file per-file, by simply letting its
# python3 invocation fail naturally (rc!=0 -> _HC_ROSTER_STATUS=
# "helper-failed") — that machinery is not being rebuilt here.
#
# Selection is TWO-PASS, not "first candidate holding at least one helper"
# (gate-round-1 reviewer finding 2 — that single-pass shape is exploitable:
# a stray/partial kanban-hooks/ at candidate 1, holding only ONE helper,
# would win outright and SHADOW a COMPLETE candidate 2 next to it):
#   - pass 1: the first candidate holding BOTH lcars_host_roster.py and
#     lcars_ports.py wins.
#   - pass 2 (only if pass 1 found none): the first candidate holding AT
#     LEAST ONE of the two wins. This fallback is what XACA-1223's
#     "partial-upgrade tree" test fixture (case d3) needs — it legitimately
#     ships lcars_ports.py without lcars_host_roster.py in what IS the
#     correct hooks dir (a CHILD relationship there, so it is always
#     candidate 1 regardless of ordering). Requiring "both" outright would
#     reject that tree and silently deny lcars_ports.py's self-heal "owner
#     tick" a helper file it actually has, in a directory that actually IS
#     the correct one.
# "Directory exists" alone is never sufficient at either pass — an empty
# (but present) kanban-hooks/ must not win by presence alone; it must
# actually hold a helper file.
#
# Candidate 2 (script-dir PARENT) is further constrained to when it names a
# genuine sibling relationship (gate-round-1 reviewer finding 3 — the $HOME
# escape): it is only ELIGIBLE TO WIN when the script's own directory is
# itself a recognised container segment ("scripts" — the tap
# `share/scripts/` and installed `scripts/` copy shape, the only layouts
# where the sibling relationship is real). A script sitting at a tree root
# (dev tree, or the installed root copy) has no legitimate sibling one
# level up — walking there escapes the install/dev tree entirely (for the
# installed root copy, `${_SCRIPT_DIR:h}` is exactly `$HOME`) — and
# candidate 1 already resolves both of those root-copy layouts via the
# child relationship, so this gate costs neither working layout anything.
# Candidate 2 is still recorded in _HC_HOOKS_TRIED for the DEGRADED
# diagnostic below regardless of eligibility — "name every path tried" is a
# diagnostic-completeness guarantee, independent of whether that path was
# eligible to WIN. XACA-1254-019: "recorded" is not "probed", and the
# DEGRADED message must not blur the two — it is built by joining
# _HC_HOOKS_TRIED verbatim and asserts "no candidate contained
# lcars_host_roster.py or lcars_ports.py", which is only true of paths this
# code actually checked. An ineligible candidate 2 was never opened, so it
# is appended here with an explicit "(skipped: not a scripts/ dir)"
# annotation instead of the bare path — the message still names every path
# that exists conceptually (diagnostic completeness intact), but no longer
# implies coverage that never happened for the ones it excludes.
_SCRIPT_DIR="${0:A:h}"
_KANBAN_HOOKS_DIR=""
typeset -ga _HC_HOOKS_TRIED=()
typeset -ga _HC_HOOKS_CANDIDATES=()
_HC_CAND1="${_SCRIPT_DIR}/kanban-hooks"
_HC_CAND2="${_SCRIPT_DIR:h}/kanban-hooks"
_HC_HOOKS_TRIED+=("$_HC_CAND1")
_HC_HOOKS_CANDIDATES+=("$_HC_CAND1")
if [[ "${_SCRIPT_DIR:t}" == "scripts" ]]; then
    _HC_HOOKS_TRIED+=("$_HC_CAND2")
    _HC_HOOKS_CANDIDATES+=("$_HC_CAND2")
else
    _HC_HOOKS_TRIED+=("${_HC_CAND2} (skipped: not a scripts/ dir)")
fi
for _cand in "${_HC_HOOKS_CANDIDATES[@]}"; do
    [[ -f "$_cand/lcars_host_roster.py" && -f "$_cand/lcars_ports.py" ]] || continue
    _KANBAN_HOOKS_DIR="$_cand"
    break
done
if [[ -z "$_KANBAN_HOOKS_DIR" ]]; then
    for _cand in "${_HC_HOOKS_CANDIDATES[@]}"; do
        [[ -f "$_cand/lcars_host_roster.py" || -f "$_cand/lcars_ports.py" ]] || continue
        _KANBAN_HOOKS_DIR="$_cand"
        break
    done
fi
unset _cand _HC_CAND1 _HC_CAND2

# XACA-1857: the routing-map router lives beside the other hooks. Set it from
# the dir resolved above so the health gate and ensure_lcars_tmux_session
# (scripts/lcars-launch-helpers.sh) consult the SAME team_routing.py. A caller
# that already set LCARS_TEAM_ROUTING_PY (tests) wins.
if [[ -n "$_KANBAN_HOOKS_DIR" && -z "${LCARS_TEAM_ROUTING_PY:-}" ]]; then
    LCARS_TEAM_ROUTING_PY="${_KANBAN_HOOKS_DIR}/team_routing.py"
fi

# XACA-1254-003: NEITHER candidate contained EITHER helper file — a true
# resolution failure, distinct from "resolved, but one helper is
# individually missing" (which is XACA-1223's existing per-file path and is
# deliberately left untouched — see the invocation guards at :~397 and
# :~468 below, which only take this DEGRADED branch, never the individual-
# missing-file case). Fail LOUDLY — name every path tried — but never
# fatally. This file is sourceable (see the $zsh_eval_context toplevel guard
# at the bottom, XACA-0889-017); a bare `exit` here would kill a sourcing
# shell, so this only sets a flag and prints a diagnostic. The flag drives
# three things downstream: (1) a distinct, mechanically-greppable roster
# note (see _hc_build_roster_note's DEGRADED branch below) instead of the
# generic "helper-failed" wording, (2) skipping the doomed
# lcars_host_roster.py / lcars_ports.py invocations below — calling python3
# against a bogus path (there being nowhere left to look) would just print
# its own confusing raw "No such file or directory" instead of this
# controlled diagnostic — while still landing on the EXISTING first-class
# "helper-failed" _HC_ROSTER_STATUS (XACA-1223) so the already-correct
# last-known-good-roster fallback runs unchanged, and (3) a distinct exit
# code for a one-shot sweep (run_health_check, near its `return 0`/
# `return 1` at the bottom) — never for a daemon, which must keep looping
# and supervising on the last-known-good roster rather than exit.
_HC_HOOKS_DEGRADED="false"
if [[ -z "$_KANBAN_HOOKS_DIR" ]]; then
    _HC_HOOKS_DEGRADED="true"
    echo "🚨 DEGRADED: could not resolve kanban-hooks/ — no candidate directory contained lcars_host_roster.py or lcars_ports.py. Tried: ${(j:, :)_HC_HOOKS_TRIED}" >&2
fi

# ============================================================================
# XACA-1223 — Host Roster (registry-membership restart gate)
# ============================================================================
# `lcars_ports.py` resolves each team as `live.get(team) or DEFAULT_TEAMS.get(team)`,
# a PER-TEAM fallback. A team this host's registry does not list still gets a
# DEFAULT_TEAMS port, and when the registry is missing or corrupt EVERY team
# does. Its output is therefore NEVER evidence that a team belongs on this
# host. Membership comes only from `lcars_host_roster.py` (`peek_config`,
# status `ok`) or, when that cannot be read, from the last-known-good roster
# (XACA-1223). `lcars_ports.py` is still called on every sweep, with every
# supervision row, because it is the designated self-heal owner
# (XACA-1193-001 Decision A).
#
# ORDER: the roster is read BEFORE lcars_ports.py runs, so a sweep that meets
# a corrupt registry sees the corruption before the owner tick
# (lcars_ports.py -> load_config()) can reseed it in the same tick (design
# doc §5 "Two reads, one snapshot").
#
# LKG path (XACA-1223 §3): ${registry_path:h}/run/lcars-health-roster.lkg,
# using the roster helper's own path= line whenever it produced one (so an
# isolated AITEAMFORGE_CONFIG in a sandbox isolates the LKG automatically);
# falls back to ${AITEAMFORGE_CONFIG:h} then $HOME/.aiteamforge only when the
# helper itself failed to run. LCARS_HEALTH_ROSTER_LKG overrides the whole
# path when set.
_hc_roster_lkg_path() {
    if [[ -n "${LCARS_HEALTH_ROSTER_LKG:-}" ]]; then
        printf '%s\n' "$LCARS_HEALTH_ROSTER_LKG"
        return 0
    fi
    local _base
    if [[ -n "${_HC_ROSTER_PATH:-}" ]]; then
        _base="${_HC_ROSTER_PATH:h}"
    elif [[ -n "${AITEAMFORGE_CONFIG:-}" ]]; then
        _base="${AITEAMFORGE_CONFIG:h}"
    else
        _base="$HOME/.aiteamforge"
    fi
    printf '%s\n' "${_base}/run/lcars-health-roster.lkg"
}

# XACA-1223 §3 LKG write rule: called ONLY from run_health_check(), ONLY in
# restart mode (STATUS_ONLY=false), ONLY when the roster read cleanly
# (status "ok"). Never at source time (sourcing must stay side-effect free,
# XACA-0889-017) and never in --status (a read must not mutate). Writes the
# filtered lookup lines for S, or a header-only file when S is empty — an
# empty file on disk means "known empty", never "unknown". Atomic: mktemp in
# the SAME directory, then mv. Fails soft (logs a warning, never aborts the
# sweep) if the directory can't be created or the write/rename fails.
#
# XACA-1223-015 (review round 1): a roster status of "ok" is NOT, by itself,
# proof that this sweep's port lookup is trustworthy enough to persist as
# last-known-good. Refuse the write — leaving the existing LKG untouched —
# and log a single ⚠️ line, when ANY of:
#   (a) lcars_ports.py (the owner tick, §9 step 2) exited non-zero this
#       sweep — its stdout cannot be trusted as a complete lookup even
#       though the roster itself read cleanly.
#   (b) a supervised team (_HC_SUPERVISED — registered AND has an
#       _LCARS_INFRA row) has no line in this sweep's effective lookup
#       (_TEAM_PORT[team] unset). This is a PARTIAL ports tick: some rows
#       resolved, at least one did not. Note this also covers a registered
#       team whose lcars_port is genuinely null (present key, null value,
#       XACA-1161-003 seed convergence never fills it in) — that team keeps
#       warning and keeps the old LKG on EVERY sweep until its port is
#       fixed. That recurring warning is the intended self-reporting
#       staleness, not a bug to silence.
#   (c) the write to the temp file itself fails (checked via the redirect's
#       own exit status, not merely mkdir/mktemp/mv succeeding).
# Without this gate, an "ok" roster read racing a broken/partial ports tick
# (or a disk-full write) could silently overwrite a good LKG with an empty
# or incomplete one — poisoning every future fallback sweep until the next
# clean write.
_hc_write_roster_lkg() {
    local _dir _tmp
    local -a _hc_lkg_missing
    local _hc_lkg_t

    if [[ "${_HC_PORTS_RC:-1}" -ne 0 ]]; then
        log "⚠️  roster: lcars_ports.py exited ${_HC_PORTS_RC} this sweep — last-known-good roster NOT updated (kept previous)"
        return 1
    fi

    _hc_lkg_missing=()
    for _hc_lkg_t in "${_HC_SUPERVISED[@]}"; do
        [[ -z "${_TEAM_PORT[$_hc_lkg_t]:-}" ]] && _hc_lkg_missing+=("$_hc_lkg_t")
    done
    if [[ ${#_hc_lkg_missing[@]} -gt 0 ]]; then
        log "⚠️  roster: partial ports tick — supervised team(s) [${(j:, :)_hc_lkg_missing}] have no lookup line this sweep — last-known-good roster NOT updated (kept previous)"
        return 1
    fi

    _dir="${_HC_ROSTER_LKG_PATH:h}"
    if ! mkdir -p "$_dir" 2>/dev/null; then
        log "⚠️  roster: could not create ${_dir} for the last-known-good roster — write skipped this sweep"
        return 1
    fi
    _tmp=$(mktemp "${_dir}/.lcars-health-roster.lkg.XXXXXX" 2>/dev/null)
    if [[ -z "$_tmp" ]]; then
        log "⚠️  roster: mktemp failed in ${_dir} — last-known-good roster not updated this sweep"
        return 1
    fi
    # XACA-1223 review round 2: the group's status must be "header written AND
    # (no lookup lines, or lookup lines written)". A bare `[[ -n ]] && printf`
    # as the group's LAST command returned 1 for an empty lookup, so a
    # successful header-only ("known empty") write was reported as failed and
    # never persisted; and a failed header printf was masked by a successful
    # second printf.
    if ! { printf '# written %s registry=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$_HC_ROSTER_PATH" \
        && { [[ -z "$_HC_EFFECTIVE_LOOKUP" ]] || printf '%s\n' "$_HC_EFFECTIVE_LOOKUP"; }
    } > "$_tmp"; then
        log "⚠️  roster: write to temp file ${_tmp} failed — last-known-good roster not updated this sweep"
        rm -f "$_tmp" 2>/dev/null
        return 1
    fi
    if ! mv "$_tmp" "$_HC_ROSTER_LKG_PATH" 2>/dev/null; then
        log "⚠️  roster: could not replace ${_HC_ROSTER_LKG_PATH} with the freshly-written last-known-good roster — write skipped this sweep"
        rm -f "$_tmp" 2>/dev/null
        return 1
    fi
    return 0
}

# XACA-1223 §9 step 1: roster (read-only). rc!=0 or no status= line at all
# (e.g. a partial-upgrade tree missing this file, design §12) is its own
# state, distinct from peek_config()'s five statuses, and falls to the LKG
# exactly like an unreadable registry.
#
# XACA-1254-003: when the hooks dir itself was never resolved, don't invoke
# python3 against a bogus path — synthesize the same shape a real helper
# failure produces (empty output, non-zero rc) so every downstream consumer
# of _HC_ROSTER_RAW/_HC_ROSTER_RC still takes the existing, already-correct
# "helper-failed" fallback path below, instead of a confusing raw "No such
# file or directory" from python3 itself.
if [[ "$_HC_HOOKS_DEGRADED" == "true" ]]; then
    _HC_ROSTER_RAW=""
    _HC_ROSTER_RC=127
else
    _HC_ROSTER_RAW=$(python3 "${_KANBAN_HOOKS_DIR}/lcars_host_roster.py")
    _HC_ROSTER_RC=$?
fi

_HC_ROSTER_STATUS=""
_HC_ROSTER_PATH=""
typeset -A _HC_REGISTERED
while IFS='=' read -r _hc_rk _hc_rv; do
    case "$_hc_rk" in
        status) _HC_ROSTER_STATUS="$_hc_rv" ;;
        path)   _HC_ROSTER_PATH="$_hc_rv" ;;
        team)   _HC_REGISTERED[$_hc_rv]=1 ;;
    esac
done <<< "$_HC_ROSTER_RAW"
unset _hc_rk _hc_rv

if [[ "$_HC_ROSTER_RC" -ne 0 || -z "$_HC_ROSTER_STATUS" ]]; then
    _HC_ROSTER_STATUS="helper-failed"
fi

_HC_ROSTER_LKG_PATH=$(_hc_roster_lkg_path)

# Extract the team names from the infra table for the port lookup, and split
# the rows into supervised-and-registered vs. not-registered-here — used
# both by the once-per-sweep roster note below and by the Summary line's
# "not registered on this host" count (run_health_check).
_INFRA_TEAMS=()
declare -a _HC_SUPERVISED=()
declare -a _HC_NOT_REGISTERED=()
for _e in "${_LCARS_INFRA[@]}"; do
    IFS=':' read -r _fp _team _sock _pat <<< "$_e"
    _INFRA_TEAMS+=("$_team")
    if [[ -n "${_HC_REGISTERED[$_team]:-}" ]]; then
        _HC_SUPERVISED+=("$_team")
    else
        _HC_NOT_REGISTERED+=("$_team")
    fi
done

# XACA-1223 §9 step 2: owner tick + ports — UNCHANGED invocation shape (every
# row, every sweep, every state) so lcars_ports.py keeps running as the
# designated self-heal owner even when S is empty (design §5).
# Emits "team:port:primary_host_field" per line to stdout (XACA-1063-002: the
# --with-primary-host flag added to lcars_ports.py); missing/None ports →
# stderr warning, omitted from output so we never build a LCARS_SERVERS entry
# with "". primary_host_field is one of: "-" (ABSENT — no declared owner,
# the normal state), "" (present but empty-string/null — malformed, distinct
# from ABSENT), or the declared owning host verbatim. See lcars_ports.py's
# docstring for the full field contract. ONE python invocation resolves BOTH
# port and ownership from the SAME registry snapshot (D9 in the design doc) —
# reading them separately would risk the two disagreeing mid-sweep if the
# registry is transiently corrupt between two reads.
#
# XACA-1223-015 (review round 1): capture-first — assign, THEN read $? on the
# very next line, before any other command can clobber it. _HC_PORTS_RC feeds
# _hc_write_roster_lkg()'s poisoned-write guard below.
#
# XACA-1254-003: same rationale as the roster helper above — skip the call
# entirely when the hooks dir was never resolved, and synthesize an
# equivalent failure shape instead of a raw python3 path error.
if [[ "$_HC_HOOKS_DEGRADED" == "true" ]]; then
    _PORT_LOOKUP=""
    _HC_PORTS_RC=127
else
    _PORT_LOOKUP=$(python3 "${_KANBAN_HOOKS_DIR}/lcars_ports.py" --with-primary-host "${_INFRA_TEAMS[@]}")
    _HC_PORTS_RC=$?
fi

# XACA-1223 §9 step 3: choose which lines feed LCARS_SERVERS. A registry that
# read "ok" filters lcars_ports.py's own output down to registered teams
# only — never the raw, unfiltered lookup, which would restore the per-team
# DEFAULT_TEAMS fallback as an implicit membership signal (the defect this
# ticket fixes). Any other status uses the frozen last-known-good roster
# verbatim (empty if none was ever written).
if [[ "$_HC_ROSTER_STATUS" == "ok" ]]; then
    _hc_effective_lines=()
    while IFS= read -r _hc_ll; do
        [[ -z "$_hc_ll" ]] && continue
        _hc_ll_team="${_hc_ll%%:*}"
        [[ -n "${_HC_REGISTERED[$_hc_ll_team]:-}" ]] && _hc_effective_lines+=("$_hc_ll")
    done <<< "$_PORT_LOOKUP"
    _HC_EFFECTIVE_LOOKUP="${(F)_hc_effective_lines}"
    _HC_LKG_EXISTS=""
else
    if [[ -f "$_HC_ROSTER_LKG_PATH" ]]; then
        _HC_LKG_EXISTS=1
        _HC_EFFECTIVE_LOOKUP=$(grep -v '^#' "$_HC_ROSTER_LKG_PATH")
    else
        _HC_LKG_EXISTS=""
        _HC_EFFECTIVE_LOOKUP=""
    fi
fi
unset _hc_ll _hc_ll_team _hc_effective_lines

# XACA-1223 §9 step 4: build the once-per-sweep roster diagnostic (design
# §3's table). Computed here, at source time, but NOT printed here —
# sourcing must stay side-effect free (XACA-0889-017) — run_health_check()
# logs $_HC_ROSTER_NOTE after the banner.
_hc_build_roster_note() {
    local _joined_s _joined_skipped _joined_teams _ts _display_path
    local _hc_note_line _hc_note_team
    local -a _hc_note_teams
    if [[ "$_HC_ROSTER_STATUS" == "ok" ]]; then
        if [[ ${#_HC_SUPERVISED[@]} -eq 0 ]]; then
            _HC_ROSTER_NOTE="ℹ️  roster: registry ok (${_HC_ROSTER_PATH}) — no LCARS-supervised team is registered on this host; nothing to restart"
            return 0
        fi
        _joined_s="${(j:, :)_HC_SUPERVISED}"
        if [[ ${#_HC_NOT_REGISTERED[@]} -gt 0 ]]; then
            _joined_skipped="${(j:, :)_HC_NOT_REGISTERED}"
            _HC_ROSTER_NOTE="ℹ️  roster: registry ok (${_HC_ROSTER_PATH}) — supervising [${_joined_s}]; not registered on this host, skipped: [${_joined_skipped}]"
        else
            _HC_ROSTER_NOTE="ℹ️  roster: registry ok (${_HC_ROSTER_PATH}) — supervising [${_joined_s}]"
        fi
        return 0
    fi

    # XACA-1254-003: when NO candidate directory contained EITHER helper
    # file (a true resolution failure — as opposed to a directory that
    # resolved fine but is individually missing one helper, which keeps the
    # existing "helper-failed" wording in the else branch below, untouched),
    # say so explicitly and name every candidate tried — "DEGRADED" is the
    # mechanically-greppable token that distinguishes this failure class
    # from an ordinary "helper-failed" registry/helper read. Both branches
    # below interpolate ${_display_path} into $_HC_ROSTER_NOTE, so this
    # alone is enough to carry the DEGRADED wording into the sweep's status
    # output, logged once per cycle by run_health_check (including every
    # daemon iteration — XACA-1223-017's source-time-snapshot note applies
    # here too: this diagnostic is frozen at source time same as the roster
    # itself).
    if [[ "$_HC_HOOKS_DEGRADED" == "true" ]]; then
        _display_path="DEGRADED — kanban-hooks/ not found; no candidate contained lcars_host_roster.py or lcars_ports.py. Tried: ${(j:, :)_HC_HOOKS_TRIED}"
    else
        _display_path="${_HC_ROSTER_PATH:-<unresolved — roster helper failed>}"
    fi
    if [[ -n "$_HC_LKG_EXISTS" ]]; then
        _ts=""
        if [[ -f "$_HC_ROSTER_LKG_PATH" ]]; then
            _ts=$(sed -n 's/^# written \([^ ]*\) registry=.*/\1/p' "$_HC_ROSTER_LKG_PATH" | head -1)
        fi
        [[ -z "$_ts" ]] && _ts="<unknown>"
        _hc_note_teams=()
        if [[ -n "$_HC_EFFECTIVE_LOOKUP" ]]; then
            while IFS= read -r _hc_note_line; do
                [[ -z "$_hc_note_line" ]] && continue
                _hc_note_team="${_hc_note_line%%:*}"
                _hc_note_teams+=("$_hc_note_team")
            done <<< "$_HC_EFFECTIVE_LOOKUP"
        fi
        _joined_teams="${(j:, :)_hc_note_teams}"
        _HC_ROSTER_NOTE="⚠️  roster: registry ${_HC_ROSTER_STATUS} (${_display_path}) — this host's team roster cannot be read; using last-known-good roster ${_HC_ROSTER_LKG_PATH} (written ${_ts}): [${_joined_teams}]. Teams outside it are NOT restarted until the registry reads clean; supervision resumes on the next health-check run once it reads clean (a long-running --daemon process must be restarted to pick this up) (XACA-1223)."
    else
        _HC_ROSTER_NOTE="🚨 roster: registry ${_HC_ROSTER_STATUS} (${_display_path}) and no last-known-good roster at ${_HC_ROSTER_LKG_PATH} — NO team is restart-eligible this sweep. Repair the registry (kb-spacedock / aiteamforge doctor); supervision resumes on the next health-check run once it reads clean (a long-running --daemon process must be restarted to pick this up) (XACA-1223)."
    fi
}
_hc_build_roster_note

# Build team->port and team->declared-primary-host associative arrays from the
# roster-filtered lookup output (XACA-1223: NOT the raw _PORT_LOOKUP — see
# step 3 above).
typeset -A _TEAM_PORT
typeset -A _TEAM_PRIMARY_HOST
while IFS=':' read -r _t _p _ph; do
    [[ -n "$_t" && -n "$_p" ]] && _TEAM_PORT[$_t]=$_p
    [[ -n "$_t" && -n "$_p" ]] && _TEAM_PRIMARY_HOST[$_t]="$_ph"
done <<< "$_HC_EFFECTIVE_LOOKUP"

# Build LCARS_SERVERS by combining infra metadata with derived ports.
# Format: "funnel_port:local_port:team:tmux_socket:session_pattern"
declare -a LCARS_SERVERS=()
for _e in "${_LCARS_INFRA[@]}"; do
    IFS=':' read -r _fp _team _sock _pat <<< "$_e"
    _lp="${_TEAM_PORT[$_team]}"
    if [[ -z "$_lp" ]]; then
        # XACA-1223: a row left out BY the roster gate (not registered on this
        # host, or outside the last-known-good roster) is an intended skip,
        # already reported once by $_HC_ROSTER_NOTE. Warning for it here would
        # print one stderr line per unhosted team on every 300s sweep. Warn
        # only for a registered team whose port genuinely failed to resolve.
        if [[ "$_HC_ROSTER_STATUS" == "ok" && -n "${_HC_REGISTERED[$_team]:-}" ]]; then
            echo "WARNING: no registry lcars_port for team '$_team' — skipping health-check entry" >&2
        fi
        continue
    fi
    LCARS_SERVERS+=("${_fp}:${_lp}:${_team}:${_sock}:${_pat}")
done

# ============================================================================
# XACA-1063-002 — Host-Ownership Gate
# ============================================================================
# Ruling (XACA-1063-001, kanban/plans/XACA-1063/XACA-1063-001-host-ownership-rule.md):
# refuse a restart ONLY on a positive foreign-host match; every other state —
# absent, empty, null, unreadable registry, unknown local host — falls through
# to pre-XACA-1063 behaviour and restarts. Fail OPEN. This gate can only ever
# SUBTRACT a restart the script would otherwise perform; it must never make
# the script more aggressive than it was before this change.
#
# ── CANONICAL SOURCE (drift guard obligation) ──────────────────────────────
# _hc_host_normalize / _hc_this_host_id / _hc_host_matches below are a
# DELIBERATE LOCAL COPY of kanban-helpers.sh's _kb_host_normalize /
# _kb_this_host_id / _kb_host_matches (~line 14380 onward), taken instead of
# sourcing kanban-helpers.sh because: (1) sourcing resets AITEAMFORGE_DIR
# (XACA-0564), unacceptable in a job that runs 720x/day under launchd; (2) the
# 14,000+ line file is a poor trade for four small functions on that cadence;
# (3) this script ships to homebrew-tap/share/scripts/ and must not gain a
# runtime dependency on a dev-tree-only helper file (XACA-1063-001 § 7).
# kanban-helpers.sh's versions are CANONICAL — this copy must be kept in
# lockstep with them. A byte-for-byte drift guard belongs in
# scripts/tests/ (XACA-1063-004, owned by QA) and must assert semantic
# equivalence between the two copies; do not let this copy diverge silently.
# ============================================================================

# _hc_host_normalize <host> — lowercased, trailing ".local" stripped.
# Mirrors kanban-helpers.sh's _kb_host_normalize exactly.
_hc_host_normalize() {
    local h
    h=$(printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]')
    h="${h%.local}"
    printf '%s\n' "$h"
}

# _hc_this_host_id — this host's canonical identity: `scutil --get
# ComputerName`, falling back to `hostname -s` when scutil is unavailable
# (non-macOS, or PATH stripped under launchd) or returns empty. Never fails;
# worst case echoes an empty line. Mirrors kanban-helpers.sh's
# _kb_this_host_id exactly.
_hc_this_host_id() {
    local id=""
    if command -v scutil &>/dev/null; then
        id=$(scutil --get ComputerName 2>/dev/null)
    fi
    if [[ -z "$id" ]]; then
        id=$(hostname -s 2>/dev/null)
    fi
    printf '%s\n' "$id"
}

# _hc_host_matches <declared> <actual> — true (0) when <declared> names THIS
# box. Case-insensitive, trailing ".local" stripped, matched against <actual>
# OR either live form (scutil ComputerName, hostname -s). Mirrors
# kanban-helpers.sh's _kb_host_matches exactly.
_hc_host_matches() {
    local declared="${1-}" actual="${2-}"
    [[ -z "$declared" ]] && return 1

    local want
    want=$(_hc_host_normalize "$declared")
    [[ -z "$want" ]] && return 1

    local scutil_name="" short_name="" pinned_name=""
    if command -v scutil &>/dev/null; then
        scutil_name=$(scutil --get ComputerName 2>/dev/null)
    fi
    short_name=$(hostname -s 2>/dev/null)
    # XACA-1688: the pinned fleet slug ($AITEAMFORGE_MACHINE_ID, else line 1 of
    # ~/.aiteamforge/machine-slug) is a name this machine answers to, so a
    # primary_host naming it keeps matching after a hostname rename.
    pinned_name="${AITEAMFORGE_MACHINE_ID:-}"
    # STRICT (XACA-1688-013/016, the same rule in every reader): env wins when non-blank
    # after trimming ASCII whitespace, else line 1 of the file; ASCII-only, lowercased,
    # canonical slug ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ <= 64, otherwise ignored.
    local _pin_ws=$' \t\r\n\v\f'
    [[ ${#pinned_name} -gt 8192 ]] && pinned_name=$'\001'  # over-long = invalid; never trimmed (bash trim is O(n^2))
    pinned_name="${pinned_name#"${pinned_name%%[!$_pin_ws]*}"}"
    pinned_name="${pinned_name%"${pinned_name##*[!$_pin_ws]}"}"
    if [[ -z "$pinned_name" && -r "$HOME/.aiteamforge/machine-slug" ]]; then
        # whole line 1 (no read cap; over 8192 = invalid; awk reads to EOF, so no SIGPIPE under pipefail); a NUL becomes \001 so it is kept and rejected, not dropped
        pinned_name=$(LC_ALL=C tr '\000' '\001' < "$HOME/.aiteamforge/machine-slug" | LC_ALL=C awk 'NR == 1')
        [[ ${#pinned_name} -gt 8192 ]] && pinned_name=$'\001'  # over-long = invalid; never trimmed (bash trim is O(n^2))
        pinned_name="${pinned_name#"${pinned_name%%[!$_pin_ws]*}"}"
        pinned_name="${pinned_name%"${pinned_name##*[!$_pin_ws]}"}"
    fi
    pinned_name=$(printf '%s' "$pinned_name" | LC_ALL=C tr 'A-Z' 'a-z')
    [[ ${#pinned_name} -le 64 && "$pinned_name" =~ ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ ]] || pinned_name=""

    local cand
    for cand in "$actual" "$scutil_name" "$short_name" "$pinned_name"; do
        [[ -z "$cand" ]] && continue
        [[ "$(_hc_host_normalize "$cand")" == "$want" ]] && return 0
    done
    return 1
}

# _hc_host_matches_resolved <declared> <actual> <scutil_name> <short_name>
# XACA-1063-016: NOT part of the drift-guarded trio above (_hc_host_normalize
# / _hc_this_host_id / _hc_host_matches must stay byte-identical to
# kanban-helpers.sh's _kb_* originals — see the "CANONICAL SOURCE" block
# near the top of this section). This is a purely local performance helper
# with no canonical counterpart, free to exist only here.
#
# Same matching semantics as _hc_host_matches, but takes the live host-name
# forms (scutil ComputerName, hostname -s) as PARAMETERS instead of deriving
# them via a fresh subprocess fork on every call. _hc_host_matches is called
# once per declared-host team per sweep (_hc_team_ownership_state's callsite
# below); on a host with several declared-host teams that means several
# redundant scutil+hostname forks per 120s sweep for values that cannot have
# changed since _hc_this_host_id resolved the same host identity moments
# earlier in the same sweep (XACA-1063-016 review finding — see PR #810).
# Resolve those forms ONCE per sweep (run_health_check, alongside
# _hc_actual_host) and thread them through here instead.
#
# _hc_host_matches itself is left completely untouched — this function
# exists purely so the guarded original never has to change.
_hc_host_matches_resolved() {
    local declared="${1-}" actual="${2-}" scutil_name="${3-}" short_name="${4-}"
    [[ -z "$declared" ]] && return 1

    local want
    want=$(_hc_host_normalize "$declared")
    [[ -z "$want" ]] && return 1

    local cand
    for cand in "$actual" "$scutil_name" "$short_name"; do
        [[ -z "$cand" ]] && continue
        [[ "$(_hc_host_normalize "$cand")" == "$want" ]] && return 0
    done
    return 1
}

# _hc_team_ownership_state <team> <actual> [<scutil_name> <short_name>]
# Resolves one team's ownership state against _TEAM_PRIMARY_HOST + this
# host's identity. Echoes one of: "local" (restart-eligible, silent),
# "absent" (restart-eligible, silent — row 1), "malformed" (restart-eligible,
# warn — row 5), "foreign" (SUPPRESS — row 3), "unknown-host" (restart-
# eligible, warn-once — row 6: this host's own identity could not be
# resolved, so it cannot claim any team is not its own; the caller is
# expected to have already checked $_HC_ACTUAL_HOST once per sweep and short-
# circuited every team to "unknown-host" rather than call this per team, but
# the check is duplicated defensively here so this function is safe to call
# in isolation too).
#
# THE ROW-6 GUARD: when called WITHOUT scutil_name/short_name (isolated call
# — e.g. a test calling this directly), it falls back to _hc_host_matches,
# which queries scutil/hostname internally on every call regardless of what
# "actual" it's handed, so an empty actual alone does not automatically make
# every team "foreign" — but it is exactly the state a naive reading of row 3
# gets wrong (see XACA-1063-001 § 2's "sixth state"). Treating empty actual
# as its own explicit state, checked FIRST below, is what prevents that
# failure mode rather than relying on _hc_host_matches to happen to fail
# safe. The optimized path (scutil_name/short_name supplied by the sweep
# loop, XACA-1063-016) preserves this identically — only WHERE the live
# names are derived changes, never the matching logic or the row-6 ordering.
_hc_team_ownership_state() {
    local team="$1" actual="$2" scutil_name="${3-}" short_name="${4-}"
    # NOTE the `-` (not `:-`). A team with a MALFORMED (present-but-empty)
    # primary_host has _TEAM_PRIMARY_HOST[$team] set to the empty string, and
    # `:-` treats empty-but-set the same as unset — which would silently
    # collapse "malformed" into "absent" here and drop row 5's warning
    # entirely (caught in manual verification: a live-registry probe with
    # dns's primary_host forced to "" produced zero WARNING output before
    # this fix). `-` only substitutes the ABSENT_SENTINEL when the key is
    # genuinely missing from the array, which is the only case that means
    # ABSENT.
    local declared="${_TEAM_PRIMARY_HOST[$team]-$_HC_ABSENT_SENTINEL}"

    if [[ -z "$actual" ]]; then
        printf '%s\n' "unknown-host"
        return 0
    fi

    if [[ "$declared" == "$_HC_ABSENT_SENTINEL" ]]; then
        printf '%s\n' "absent"
        return 0
    fi

    if [[ -z "$declared" ]]; then
        printf '%s\n' "malformed"
        return 0
    fi

    # XACA-1063-016: use the resolved-forms variant when the sweep loop has
    # already supplied scutil_name/short_name (the hot path, avoids 2
    # subprocess forks per call); fall back to the guarded, unmodified
    # _hc_host_matches for an isolated call that didn't supply them.
    if [[ -n "$scutil_name" || -n "$short_name" ]]; then
        if _hc_host_matches_resolved "$declared" "$actual" "$scutil_name" "$short_name"; then
            printf '%s\n' "local"
        else
            printf '%s\n' "foreign"
        fi
    elif _hc_host_matches "$declared" "$actual"; then
        printf '%s\n' "local"
    else
        printf '%s\n' "foreign"
    fi
}

# Must match lcars_ports.py's _ABSENT_SENTINEL exactly — the wire contract
# between the two halves of this gate.
_HC_ABSENT_SENTINEL="-"

# XACA-0890-025 fix: single source of truth for --team matching, called by
# BOTH the eager validation below and the sweep filter in run_health_check
# (search _hc_team_filter_matches there) so the two can never drift out of
# sync with each other.
#
# THE BUG THIS FIXES: XACA-0890-013 originally required an EXACT string
# match between --team's value and an _LCARS_INFRA entry's team field. The
# parametric connect template passed --team ${INSTANCE} — a COMPOSITE id
# (${TEAM_ID}-${PROJECT}, or ${TEAM_ID}-${GROUP}-${PROJECT} for freelance)
# — but _LCARS_INFRA's team field is NOT consistently team-shaped: for
# flat teams and freelance it IS the bare team id (freelance's session
# PATTERN is a wildcard, ".*-lcars", precisely because it covers every
# freelance instance), but for finance/legal it is already a specific
# PROVISIONED INSTANCE id ("finance-personal", "legal-coparenting") that
# does not necessarily match whatever project the connecting template's
# own TEAM_DEFAULT_PROJECT happens to compute (verified: legal.conf's
# TEAM_DEFAULT_PROJECT="default" produces INSTANCE "legal-default", which
# never equals the registered "legal-coparenting" under exact matching --
# only finance's "personal" happened to match by coincidence). Combined
# with the XACA-0890-013 eager validation (correctly conservative), every
# non-matching parametric team degraded from "restart on failure" to "warn
# and never restart" -- strictly worse than before XACA-0890-013.
#
# THE FIX: the template now passes --team ${TEAM_ID} (the bare team id,
# ALWAYS known statically from the top of the template -- no derivation,
# no guessing at what project is actually provisioned). Matching here
# accepts that bare id against BOTH shapes of _LCARS_INFRA entry:
#   - EXACT match: $team == $filter (flat teams, freelance's bare entry).
#   - PREFIX match: $team starts with "$filter-" (composite entries like
#     finance-personal/legal-coparenting -- the bare team id is a prefix
#     of the one instance actually registered for it).
# Deliberately ONE DIRECTION only (filter is a prefix of team, never the
# reverse) -- an instance-shaped filter like "legal-default" must NOT
# match "legal-coparenting" by design; only a bare team id may.
_hc_team_filter_matches() {
    local team="$1" filter="$2"
    [[ "$team" == "$filter" ]] && return 0
    [[ "$team" == "${filter}-"* ]] && return 0
    return 1
}

# XACA-0890-013: validate --team eagerly. Without this, a typo'd or stale
# team name (e.g. a renamed team, or a caller passing the wrong INSTANCE
# value) silently sweeps ZERO servers and exits 0 — indistinguishable from
# "everything's healthy" in both --status and restart mode. Fail loudly
# instead: this is invoked automatically over SSH by the parametric
# *-connect.sh scripts, where a silent no-op would look like a successful
# health check that actually checked nothing.
#
# XACA-0890-025: also fails loudly on AMBIGUITY (--team matching MORE THAN
# ONE _LCARS_INFRA entry), never silently restarting an arbitrarily-picked
# one. Not reachable with today's static table (verified: no two entries
# share a team-id prefix), but the prefix-match rule above makes it
# reachable in principle if a second project were ever registered for the
# same personal team (e.g. a hypothetical "legal-custody" alongside
# "legal-coparenting") -- a silent pick in that case would risk restarting
# the WRONG team's server, which is worse than refusing to guess.
if [[ -n "$TEAM_FILTER" ]]; then
    _team_filter_matches=()
    for _e in "${LCARS_SERVERS[@]}"; do
        IFS=':' read -r _ _ _e_team _ _ <<< "$_e"
        if _hc_team_filter_matches "$_e_team" "$TEAM_FILTER"; then
            _team_filter_matches+=("$_e_team")
        fi
    done
    if [[ ${#_team_filter_matches[@]} -eq 0 ]]; then
        echo "ERROR: --team '$TEAM_FILTER' did not match any team that is both registered on this host and LCARS-supervised (checked ${#LCARS_SERVERS[@]} entries in LCARS_SERVERS; a team missing its registry lcars_port — because it is not registered on this host (XACA-1223) or its port could not be resolved — is excluded; see the WARNING/roster note above, if any)." >&2
        exit 1
    elif [[ ${#_team_filter_matches[@]} -gt 1 ]]; then
        echo "ERROR: --team '$TEAM_FILTER' matched MULTIPLE configured teams (${_team_filter_matches[*]}) — ambiguous, refusing to guess which one to restart. Use a more specific --team value, or edit _LCARS_INFRA to disambiguate." >&2
        exit 1
    fi
    unset _team_filter_matches _e _e_team
fi

# ============================================================================
# Logging & Log Rotation
# ============================================================================
LOG_MAX_SIZE=5242880  # 5MB in bytes
LOG_KEEP_COUNT=2      # Keep 2 rotated logs

log() {
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    echo "[$timestamp] $1"
}

# Rotate log if it exceeds max size
rotate_log_if_needed() {
    [[ ! -f "$LOG_FILE" ]] && return

    local size=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)
    if [[ $size -ge $LOG_MAX_SIZE ]]; then
        # Rotate existing backups
        for ((i=$LOG_KEEP_COUNT-1; i>=1; i--)); do
            if [[ -f "${LOG_FILE}.${i}" ]]; then
                mv "${LOG_FILE}.${i}" "${LOG_FILE}.$((i+1))"
            fi
        done
        # Rotate current log
        mv "$LOG_FILE" "${LOG_FILE}.1"
        log "Log rotated (was ${size} bytes)"
    fi
}

# ============================================================================
# Check if a tmux session exists (meaning the team is "active")
# Supports simple patterns with grep matching
# ============================================================================
# Explicitly compute socket dir at runtime for launchd compatibility.
# XACA-2054: computed exactly the way tmux computes it — ${TMUX_TMPDIR:-/tmp}
# (empty TMUX_TMPDIR = unset) — so the health check looks where the servers
# actually are when sockets live outside /tmp.
TMUX_UID=$(id -u)
TMUX_SOCKET_DIR="${TMUX_TMPDIR:-/tmp}"
TMUX_SOCKET_DIR="${TMUX_SOCKET_DIR%/}/tmux-${TMUX_UID}"

# Debug: Show socket dir if it doesn't exist or is empty
if [[ ! -d "$TMUX_SOCKET_DIR" ]]; then
    log "WARNING: tmux socket dir not found: $TMUX_SOCKET_DIR (UID: $TMUX_UID)"
fi

# XACA-1241-002: under launchd PATH is /usr/bin:/bin:/usr/sbin:/sbin, so bare
# `tmux` (Homebrew: /opt/homebrew/bin or /usr/local/bin) was command-not-found
# at every call site below, silently (2>/dev/null): every session read "dead"
# and the heal path could neither see nor kill one. The ONE resolver lives in
# scripts/lcars-launch-helpers.sh (resolve_lcars_tmux_bin). Helpers are
# otherwise sourced lazily inside _hc_start_lcars_server, AFTER the checks
# below have already run, so they are sourced here too. Sourcing is
# side-effect free (function definitions plus one string constant; verified)
# and re-sourcing later just redefines the same functions.
if [[ -f "${_SCRIPT_DIR}/scripts/lcars-launch-helpers.sh" ]]; then
    # shellcheck disable=SC1091
    source "${_SCRIPT_DIR}/scripts/lcars-launch-helpers.sh" 2>/dev/null || true
fi

# Resolve tmux ONCE per sweep into LCARS_TMUX_BIN (also read by
# ensure_lcars_tmux_session) and log ONE warning if it is genuinely absent.
# Empty LCARS_TMUX_BIN = tmux unavailable: check_tmux_session then returns 2
# ("unknown", not "dead") and the heal path skips its tmux kill.
_hc_resolve_tmux() {
    # An inherited LCARS_TMUX_BIN (env / plist override) is honored: the
    # resolver re-validates it (-x) and falls through to its probes if stale.
    if typeset -f resolve_lcars_tmux_bin >/dev/null 2>&1; then
        LCARS_TMUX_BIN="$(resolve_lcars_tmux_bin 2>/dev/null)" || LCARS_TMUX_BIN=""
    elif [[ -n "${LCARS_TMUX_BIN:-}" && -x "${LCARS_TMUX_BIN}" ]]; then
        :   # helpers failed to source: keep the valid inherited override
    elif command -v tmux >/dev/null 2>&1; then
        # helpers failed to source: degrade to the old PATH-only behavior
        LCARS_TMUX_BIN="$(command -v tmux)"
    else
        LCARS_TMUX_BIN=""
    fi
    if [[ -z "$LCARS_TMUX_BIN" ]]; then
        log "WARNING: tmux not found (PATH=$PATH; also tried /opt/homebrew/bin, /usr/local/bin) - tmux session state is UNKNOWN this sweep and tmux sessions cannot be killed/recreated (XACA-1241-002)"
        return 1
    fi
    return 0
}

# ============================================================================
# XACA-2054: socketless tmux server sweep (once per run, before any team check)
# ============================================================================
# A live tmux server whose socket file was unlinked keeps every session, but
# `tmux -L <name>` can no longer reach it: check_tmux_session reads the team as
# having no session, and the heal path's ensure_lcars_tmux_session would then
# start a SECOND server on the path (incident 2026-12-05, ai-sol/XSPA-0001).
# This sweep finds every live server bound inside $TMUX_SOCKET_DIR whose socket
# is missing and recovers it in place with SIGUSR1 (tmux_ensure_socket in
# scripts/lcars-launch-helpers.sh) — lossless: sessions, panes and processes
# survive. It covers every socket in the directory, not just LCARS teams.
# Servers are matched by the path their listening socket is bound to, so a
# test server in a private TMUX_TMPDIR is never touched.
# Status-only mode reports and never signals. Split-brain (two or more live
# servers on one path) is logged loudly every run and never auto-repaired.
_hc_tmux_socket_sweep() {
    if ! typeset -f tmux_ensure_socket >/dev/null 2>&1; then
        log "⚠️  tmux socket sweep skipped: tmux_ensure_socket unavailable (scripts/lcars-launch-helpers.sh not sourced) (XACA-2054)"
        return 0
    fi
    local _hcs_names _hcs_split _hcs_n _hcs_out _hcs_rc _hcs_line
    _hcs_names="$(lcars_tmux_socketless_names "$TMUX_SOCKET_DIR")" || {
        log "⚠️  tmux socket sweep: cannot scan for tmux servers (lsof/ps unavailable) - socketless servers NOT detected this run (XACA-2054)"
        return 0
    }
    _hcs_split="$(lcars_tmux_split_brain_names "$TMUX_SOCKET_DIR")" || _hcs_split=""
    while IFS= read -r _hcs_line; do
        [[ -n "$_hcs_line" ]] || continue
        log "🚨 tmux SPLIT-BRAIN on ${TMUX_SOCKET_DIR}/${_hcs_line%% *}: live server PIDs (oldest first) ${_hcs_line#* } - the oldest normally holds the real sessions; a human must move the current socket aside and 'kill -USR1 <oldest>' (XACA-2054)"
    done <<< "$_hcs_split"
    while IFS= read -r _hcs_n; do
        [[ -n "$_hcs_n" ]] || continue
        if [[ "$STATUS_ONLY" == "true" ]]; then
            log "⚠️  tmux server for socket '${_hcs_n}' is running but ${TMUX_SOCKET_DIR}/${_hcs_n} is MISSING (status-only: not recovered) (XACA-2054)"
            continue
        fi
        _hcs_rc=0
        _hcs_out="$(tmux_ensure_socket "$_hcs_n" 2>&1)" || _hcs_rc=$?
        while IFS= read -r _hcs_line; do
            [[ -n "$_hcs_line" ]] && log "  ${_hcs_line}"
        done <<< "$_hcs_out"
        if [[ $_hcs_rc -eq 0 ]]; then
            log "🔧 recovered socketless tmux server '${_hcs_n}' (SIGUSR1)"
        else
            log "❌ could NOT recover socketless tmux server '${_hcs_n}' (rc ${_hcs_rc}) - sessions on it are unreachable; no second server will be started"
        fi
    done <<< "$_hcs_names"
    return 0
}

# Returns 0 = session matches, 1 = no match / no sessions, 2 = tmux itself
# unavailable (state unknown; callers treating nonzero as false are unchanged).
check_tmux_session() {
    local socket=$1
    local session_pattern=$2

    # Standalone callers (no sweep) resolve lazily, silently.
    local _tmux="${LCARS_TMUX_BIN:-}"
    if [[ -z "$_tmux" ]] && typeset -f resolve_lcars_tmux_bin >/dev/null 2>&1; then
        _tmux="$(resolve_lcars_tmux_bin 2>/dev/null)" || _tmux=""
    elif [[ -z "$_tmux" ]]; then
        # helpers not sourced: degrade to the old PATH-only lookup
        _tmux="$(command -v tmux 2>/dev/null)" || _tmux=""
    fi
    [[ -n "$_tmux" ]] || return 2

    # Use explicit socket path for launchd compatibility
    local socket_path="$TMUX_SOCKET_DIR/$socket"

    if [[ ! -S "$socket_path" ]]; then
        # Also try the -L syntax as fallback
        local sessions=$("$_tmux" -L "$socket" list-sessions -F "#{session_name}" 2>/dev/null)
        if [[ -n "$sessions" ]]; then
            if echo "$sessions" | grep -q "$session_pattern"; then
                return 0
            fi
        fi
        return 1  # Socket doesn't exist and -L didn't work
    fi

    # Get all sessions for this socket using -S (explicit path)
    local sessions=$("$_tmux" -S "$socket_path" list-sessions -F "#{session_name}" 2>/dev/null)

    if [[ -z "$sessions" ]]; then
        return 1  # No sessions at all
    fi

    # Check if any session matches the pattern (supports regex)
    if echo "$sessions" | grep -q "$session_pattern"; then
        return 0
    fi

    return 1
}

# ============================================================================
# Check if LCARS server is responding (local)
# ============================================================================
check_server_health() {
    local port=$1
    # XACA-0889 mitigation: raised 3 -> 10. server.py's single-threaded
    # socketserver.TCPServer can block its one worker thread for up to 5s
    # servicing /api/usage/current?refresh=1 (subprocess.run(..., timeout=5)),
    # during which /api/status also cannot be answered on a perfectly healthy
    # server. A 3s --max-time was shorter than that worst-case block, so a
    # busy-not-dead server read as unhealthy and got killed (observed: iOS
    # 24x, Firebase 8x, Android 5x false restarts in one log cycle). 10s
    # comfortably exceeds the 5s worst case with margin for queuing. The real
    # fix (ThreadingHTTPServer) is a separate subitem; this mitigation must
    # stand on its own for consumers who haven't picked that up yet.
    local timeout=10

    # Try to hit the status endpoint
    if curl -s --max-time $timeout "http://localhost:$port/api/status" > /dev/null 2>&1; then
        return 0  # Healthy
    else
        return 1  # Unhealthy
    fi
}

# ============================================================================
# Check if remote LCARS server is responding via SSH tunnel
# ============================================================================
check_remote_server_health() {
    local host=$1
    local port=$2
    # XACA-0889 mitigation: raised 3 -> 10, same rationale as
    # check_server_health() above (single-threaded server.py can legitimately
    # block up to 5s on /api/usage/current?refresh=1).
    local timeout=10

    # First check if SSH tunnel is alive (via ControlMaster check)
    if ! ssh -O check "$host" 2>/dev/null; then
        log "  SSH tunnel to $host is down"
        return 1
    fi

    # Check if LCARS responds through the tunnel
    if curl -s --max-time $timeout "http://localhost:$port/api/status" > /dev/null 2>&1; then
        return 0  # Healthy (tunnel alive and server responding)
    else
        # Determine if it's tunnel-down or server-down
        # If we got here, ControlMaster is alive, so it's server-down
        log "  LCARS server on $host not responding (tunnel alive)"
        return 1  # Server-down
    fi
}

# ============================================================================
# Get remote host from PID file (if tunnel exists for this port)
# Returns: hostname or empty string if no tunnel
# ============================================================================
get_remote_host_for_port() {
    local port=$1
    local pid_dir="/tmp/lcars-port-forwards"

    if [[ ! -d "$pid_dir" ]]; then
        echo ""
        return 0
    fi

    # Look for PID files matching this port
    for pid_file in "$pid_dir"/*-${port}.pid(N); do
        if [[ -f "$pid_file" ]]; then
            local filename=$(basename "$pid_file" .pid)
            # Extract hostname from "hostname-port.pid" format
            echo "${filename%-${port}}"
            return 0
        fi
    done

    echo ""
    return 0
}

# ============================================================================
# XACA-0894-004: bounded wait for a port to actually release.
# ============================================================================
# SIGNATURE B (logs/lcars-server-android.log.old): "OSError: [Errno 48]
# Address already in use" — a new server was launched before the old one's
# socket was actually released. server.py sets allow_reuse_address=True
# (XACA-0889-018), which avoids the classic TIME_WAIT-stuck-socket EADDRINUSE,
# but does NOT help when the OLD process is simply still alive and still
# holding the listening socket (SIGTERM was sent but the process hasn't
# exited yet) — that is a real, measurable race, not a TIME_WAIT artifact.
#
# PROBE CHOICE — `nc -z`, NOT `lsof`, for the per-iteration check (measured,
# XACA-0894-004): this repo's other scripts (tests/test-lcars-server-*.sh,
# scripts/remote-*.sh) use `lsof -iTCP:<port> -sTCP:LISTEN` for one-shot
# checks, and that idiom was the obvious first choice here too. But measured
# directly on this dev machine, a single `lsof` call took 2.3s-6.8s wall
# clock (it scans every open file across every process; this machine runs
# many personas/tmux sessions/servers) — looping it `timeout` times would
# silently inflate a "10s bounded wait" to 30-80s+, which is precisely the
# unbounded-looking behavior this function exists to prevent. `nc -z`
# (zero-I/O connect probe, `-G1` caps its own connection attempt at 1s)
# answers the SAME yes/no "is anything accepting on this port" question in
# ~0.03-0.25s measured here. `lsof` is still used, once, for the "who holds
# it" diagnostic in the caller below — that is a single call, not a loop, so
# its cost is acceptable there and it is the only way to get a holder PID.
#
# BOUND — wall-clock elapsed time, not an iteration counter: counting loop
# iterations only bounds wall-clock time if every iteration has a known,
# fixed cost. It doesn't here (see above) — so the bound is enforced by
# comparing `date +%s` against the start time on every iteration instead.
# Never busy-loops forever; returns 1 (still held) once the elapsed budget is
# exhausted so the caller can fail loudly instead of hanging.
# ============================================================================
_hc_wait_for_port_release() {
    local port=$1
    local timeout=${2:-10}
    local _start _now
    _start=$(date +%s)
    while true; do
        if ! nc -z -G1 127.0.0.1 "${port}" 2>/dev/null; then
            return 0  # nothing accepting connections on the port -> released
        fi
        _now=$(date +%s)
        if (( _now - _start >= timeout )); then
            return 1  # bounded wall-clock budget exhausted, still held
        fi
        sleep 1
    done
}

# ============================================================================
# Start LCARS server for a team (health-check restart path)
# ============================================================================
# XACA-0763 (004): this is now a THIN WRAPPER delegating to
# scripts/lcars-launch-helpers.sh::start_lcars_server instead of a hand-copied
# duplicate of its launch form. The two had drifted (this function's own
# header used to say "keep in sync with lcars-launch-helpers.sh::start_lcars_server",
# which is itself a k501 sibling-drift smell — see memory
# k501-sibling-heuristic-drift-pattern.md), and the drift was load-bearing:
#
#   - start_lcars_server runs its pkill UNDER a per-port `mkdir` advisory lock
#     (XACA-0661) with an ANCHORED port-boundary pattern, and short-circuits
#     when a healthy server is already answering on the port.
#   - This function's old pkill was a bare, UNLOCKED, UNANCHORED
#     `pkill -f "server.py.*$local_port"` with no short-circuit.
#
#   So the health-check loop could SIGTERM a server that a concurrent
#   `aiteamforge restart lcars` had launched moments earlier, and vice versa
#   (the "supervisor race" half of XACA-0763). Delegating inherits the lock,
#   the anchored pkill, the short-circuit, the XACA-0763-003 setsid(2) detach,
#   the XACA-0626 port-drift guard, and the XACA-0713 python-version warning —
#   all defined in exactly one place.
#
# Signature note: argument ORDER differs from start_lcars_server's
# (team, port, session_name) — this function keeps its historical
# (local_port, team, session_name) order for its own callers
# (_hc_heal_noncanonical_port, run_health_check), so the delegating call below
# transposes the first two arguments deliberately.
#
# lcars-target.js write suppression (trap avoided): start_lcars_server writes
# lcars-target.js (the router-redirect file) unconditionally when called
# directly, because its direct callers are the user opening/refreshing exactly
# that team's LCARS tab. This function's caller (run_health_check) instead
# restarts EVERY configured team in one sweep — naive delegation would rewrite
# lcars-target.js up to 9 times per cycle, last-team-wins, silently
# retargeting the user's LCARS cockpit to whichever team happened to be
# restarted last. We suppress that write here via LCARS_SKIP_TARGET_WRITE=1,
# a `local` (dynamically-scoped, so start_lcars_server sees it during this
# call only) — see the flag's definition in lcars-launch-helpers.sh for the
# full rationale.
#
# Log location (trap avoided, decided deliberately): start_lcars_server logs
# to the canonical ${AITEAMFORGE_DIR:-~/dev-team}/logs/lcars-server-<team>.log
# (log-rotation included) instead of this function's old ad hoc
# /tmp/lcars-<team>-<port>.log. Converging on ONE log location is desirable —
# it's the same file whichever launch site (dev startup script or health
# check) started the server, so there is exactly one place to look. BUT:
# /tmp/lcars-<team>-<port>.log is not merely a log — it is a load-bearing
# DETECTION SENTINEL. scripts/lcars-restart-helpers.sh::detect_active_lcars_team
# (used by the post-merge auto-restart hook) globs /tmp/lcars-*-*.log as its
# tier-2 "which team is currently running" signal (existence + mtime + a live
# process on that port — content is never read). Silently dropping that write
# would have broken that hook's detection for any server that was last
# (re)started via the health-check path. We therefore still touch a pointer
# stub at the legacy /tmp path after delegating, preserving the sentinel
# without duplicating real log content.
#
# Poll window (trap avoided, decided deliberately): start_lcars_server polls
# for up to 15s (30 x 0.5s); this function's own poll used to be 10s (10 x
# 1s). Converging on 15s (by simply propagating start_lcars_server's return
# code instead of re-polling here) is a strict improvement — a healthy but
# slightly slow boot now has 5 more seconds to answer before the health check
# gives up and logs a false failure.
#
# LaunchAgent compatibility: sources lcars-launch-helpers.sh once via the
# same _SCRIPT_DIR already used above to locate lcars_ports.py. Sourcing only
# defines functions (no side-effects); safe under launchd's minimal env. If
# sourcing fails or start_lcars_server is unavailable for any reason, this
# degrades to a loud failure rather than silently doing nothing (graceful
# degradation, not silent breakage).
#
# Called by: run_health_check (normal unhealthy-team restart) AND
# _hc_heal_noncanonical_port (XACA-0706 non-canonical-port self-heal).
#
# XACA-0983: gained a 4th (optional) arg, tmux_socket. Both existing callers
# already had a tmux_socket value in lexical scope (heal path: its own $4;
# restart path: the outer run_health_check loop variable) and were updated to
# pass it, so this is not a break for either — but it IS a real arity/behavior
# change: before starting the server, this function now also ensures the
# `<team>-lcars` tmux session exists (see ensure_lcars_tmux_session in
# lcars-launch-helpers.sh). The heal path kills that session as part of its
# repair with nothing to recreate it, leaving a healthy server with no tmux
# session — no Fleet Monitor LCARS tab, and the operator's attached LCARS
# terminal tab dies with the session. If tmux_socket is omitted, session
# recreation is skipped (loud log, not a silent no-op) and the rest of this
# function's original contract (args, return 0/1, log() messages) is
# unchanged.
_hc_start_lcars_server() {
    local local_port=$1
    local team=$2
    local session_name=$3
    local tmux_socket=$4

    log "  Starting LCARS server: team=$team port=$local_port session=$session_name"

    # Source the shared helpers to get start_lcars_server (XACA-0763-004;
    # previously only resolve_lcars_python was needed here — XACA-0614).
    # _SCRIPT_DIR is already set at the top of this file.
    local _helpers="${_SCRIPT_DIR}/scripts/lcars-launch-helpers.sh"
    if [[ -f "$_helpers" ]]; then
        # shellcheck disable=SC1090
        source "$_helpers" 2>/dev/null || true
    fi

    if ! typeset -f start_lcars_server >/dev/null 2>&1; then
        log "  ❌ start_lcars_server is not available (failed to source ${_helpers}) — cannot start server on port $local_port"
        return 1
    fi

    # XACA-0763 (004): suppress the lcars-target.js router-redirect write for
    # this health-check-triggered restart — see header comment above for why.
    local LCARS_SKIP_TARGET_WRITE=1

    # XACA-0988-001: tag the spawn ledger rows start_lcars_server is about to
    # write with the real call path — this is site #2 of the 3 known
    # server.py spawn sites (health-check's delegate), distinct from a master
    # <team>-startup.sh's own direct call (site #1, which shares the same
    # start_lcars_server function body and would otherwise be
    # indistinguishable in the ledger). Same dynamically-scoped `local`
    # pattern as LCARS_SKIP_TARGET_WRITE just above.
    local LCARS_SPAWN_LEDGER_SITE="health_check_delegate"

    # XACA-0983: recreate the `<team>-lcars` tmux session BEFORE starting the
    # server — mirrors canonical startup ordering (session first, server
    # second: academy-lcars-startup.sh:29 then academy-startup.sh:203) so the
    # session is present the instant the server answers. start_lcars_server
    # itself never touches tmux (bare nohup spawn); this is what closes the
    # kill-with-no-recreate gap in _hc_heal_noncanonical_port (see that
    # function's header comment). Soft-fail: a missing tmux_socket or a
    # failed create only logs — it never blocks the server start below,
    # matching this function's existing soft-fail contract.
    if [[ -n "$tmux_socket" ]]; then
        if typeset -f ensure_lcars_tmux_session >/dev/null 2>&1; then
            local _hc_ets_rc=0 _hc_ets_confirm="" _hc_ets_err
            # A declared primary_host naming THIS host wins over the routing
            # map, exactly as in the sweep gate (XACA-1857 test gate, row P4).
            [[ "${_hc_owner_state[$team]:-}" == "local" ]] && _hc_ets_confirm="$team"
            # Keep stderr: on a genuine tmux failure it is the only diagnostic.
            _hc_ets_err=$(LCARS_REGISTRY_CONFIRMS_LOCAL="$_hc_ets_confirm" \
                ensure_lcars_tmux_session "$session_name" "$tmux_socket" 2>&1 >/dev/null) || _hc_ets_rc=$?
            if [[ $_hc_ets_rc -eq 3 ]]; then
                # XACA-1857: the routing map places this team on another
                # machine. Normally the sweep gate already skipped it; this
                # is the defense-in-depth refusal.
                log "  🚫 ensure_lcars_tmux_session refused $session_name: team-machines.json places it on another machine (XACA-1857) — no tmux session created"
            elif [[ $_hc_ets_rc -ne 0 ]]; then
                log "  ⚠️  ensure_lcars_tmux_session failed for $session_name (socket $tmux_socket) — continuing without a tmux session"
                [[ -n "$_hc_ets_err" ]] && log "     ${_hc_ets_err//$'\n'/ | }"
            fi
        else
            log "  ⚠️  ensure_lcars_tmux_session is not available (failed to source ${_helpers}) — tmux session will not be recreated"
        fi
    else
        log "  ⚠️  no tmux_socket passed to _hc_start_lcars_server — skipping tmux session recreation for $session_name"
    fi

    # NOTE argument order: start_lcars_server takes (team, port, session_name),
    # this function's own params are (local_port, team, session_name) — do not
    # transpose.
    start_lcars_server "$team" "$local_port" "$session_name"
    local _rc=$?

    # XACA-0894-004: bounded EADDRINUSE recovery (Signature B).
    #
    # start_lcars_server's own pkill (XACA-0661-007, under its per-port mkdir
    # lock) sends SIGTERM to any stale holder on this port, but does NOT wait
    # to confirm the socket was actually released before binding the new
    # server — if the old process is slow to die (or was itself hung), the
    # new bind can lose that race. logs/lcars-server-android.log.old is a
    # confirmed instance: "OSError: [Errno 48] Address already in use".
    #
    # We detect this from a MEASURED fact — the literal EADDRINUSE signature
    # in the server's own stderr log — never a guess, and never duplicate
    # start_lcars_server's own pkill/lock here (a second, unlocked pkill in
    # this wrapper is exactly the drifted-duplicate antipattern XACA-0763-004
    # already removed once; see this file's header comment above
    # _hc_start_lcars_server). If the signature is present, we wait (bounded,
    # via _hc_wait_for_port_release) for the port to actually clear, then
    # retry the SAME locked/anchored start_lcars_server call exactly once.
    #
    # This addresses Signature B only. It does NOT address Signature A's
    # "before becoming ready" SIGTERM/status-143 death by itself — that death
    # happens before the server ever answers, and its cause (concurrent
    # userspace re-entrancy vs. a launchd process-group reap of the whole job
    # — the latter is what subitem 001/002's AbandonProcessGroup fix targets)
    # is not something a userspace retry can distinguish or repair. All this
    # retry can do for a Signature-A-shaped failure is attempt again; it will
    # only actually help if the underlying cause was transient.
    if [[ $_rc -ne 0 ]]; then
        local _server_log_path="${AITEAMFORGE_DIR:-$HOME/dev-team}/logs/lcars-server-${team}.log"
        if [[ -f "$_server_log_path" ]] && grep -q "Address already in use\|\[Errno 48\]" "$_server_log_path" 2>/dev/null; then
            # `lsof` gives us the holder PID for the log (nc can't — it only
            # answers yes/no), but measured on this machine a single lsof
            # call can itself take 2-7s under load (it scans every open file
            # across every process). Query it ONCE here and reuse the value
            # in both log lines below rather than re-querying after the wait
            # — a second lsof call on the give-up path would silently add
            # several more seconds on top of the already-bounded wait, which
            # is exactly the kind of hidden-latency drift this whole
            # subitem exists to eliminate. The holder is not expected to
            # change identity mid-wait (nothing else in this path signals
            # it to), so the pre-wait reading remains accurate context for
            # the give-up message too.
            local _holder
            _holder="$(lsof -ti tcp:"${local_port}" -sTCP:LISTEN 2>/dev/null | tr '\n' ' ')"
            log "  [measured] EADDRINUSE signature found in ${_server_log_path} — port ${local_port} currently held by pid(s)=[${_holder:-none}]"
            if _hc_wait_for_port_release "$local_port" 10; then
                log "  [measured] port ${local_port} released — retrying start once"
                start_lcars_server "$team" "$local_port" "$session_name"
                _rc=$?
            else
                log "  [measured] port ${local_port} still held after 10s bounded wait (holder pid(s) at detection time=[${_holder:-none}]) — not retrying further"
            fi
        fi
    fi

    # XACA-0763 (004): preserve the /tmp/lcars-<team>-<port>.log DETECTION
    # SENTINEL that scripts/lcars-restart-helpers.sh::detect_active_lcars_team
    # depends on (tier 2: existence + mtime + a live process on that port —
    # content is never read by that detector). start_lcars_server itself logs
    # to the canonical ${AITEAMFORGE_DIR}/logs/lcars-server-<team>.log now, so
    # write a one-line pointer stub here instead of duplicating real content.
    # Written unconditionally (best-effort) to match the old behavior, where
    # the /tmp file was created immediately on launch regardless of whether
    # the server subsequently passed its health poll.
    local _hc_sentinel="/tmp/lcars-${team}-${local_port}.log"
    echo "# XACA-0763: full log at ${AITEAMFORGE_DIR:-$HOME/dev-team}/logs/lcars-server-${team}.log" \
        > "${_hc_sentinel}" 2>/dev/null || true

    if [[ $_rc -eq 0 ]]; then
        log "  Server started successfully on port $local_port"
    else
        log "  FAILED to start server on port $local_port"
    fi
    return $_rc
}

# ============================================================================
# Check if server process exists (was started but may have crashed)
# ============================================================================
check_server_process_exists() {
    local port=$1
    pgrep -f "server.py.*$port" > /dev/null 2>&1
    return $?
}

# ============================================================================
# Detect the actual bound port of every running LCARS server, keyed by team.
# ============================================================================
# XACA-0706 (root cause of XACA-0613): the health loop below only asked
# "is something answering on the team's CANONICAL port?". It was blind to a
# live <instance>-lcars server.py bound to a NON-canonical port — the exact
# state M1Pro's finance-personal got stuck in after the v0.15.0 resolver
# refresh moved its canonical port (8360) while a long-lived session kept
# serving on the pre-refresh cksum port (8427). The launcher's has-session
# idempotency guard then BLOCKED recreation, so script+config fixes never
# rebound the running session; the phantom later died unnoticed for 13 days.
#
# This function does one cheap `ps eww` sweep and maps team -> bound port(s)
# so the loop can compare bound-vs-canonical and self-heal surgically.
#
# HOW WE READ THE BOUND PORT (verified against real `ps eww` on macOS):
#   Every LCARS server is launched (start_lcars_server / _hc_start_lcars_server)
#   as:  env LCARS_TEAM=<team> ... <python> server.py <PORT>
#   `ps eww -o args=` prints the argv ("<python> server.py <PORT>") immediately
#   followed by the inherited environment ("... LCARS_TEAM=<team> ..."), with NO
#   delimiter between them. We therefore parse two anchored tokens out of that
#   single string:
#     - PORT: the first integer that follows the literal "server.py " (argv tail)
#     - TEAM: the value after a whitespace-prefixed "LCARS_TEAM=" up to the next
#             space (team ids never contain whitespace)
#   Both anchors are immune to the noisy env blob (paths with spaces, the giant
#   CLAUDE_SYSTEM_PROMPT, CC_SESSION_NAME text that merely mentions "port", and
#   the sibling _ATF_TEAM= / LCARS_SESSION_NAME= vars) because neither the bare
#   word "port" nor those vars carry the exact `server.py <N>` / ` LCARS_TEAM=`
#   prefixes we anchor on.
#
# Populates the global associative array LCARS_BOUND_PORTS (team -> "p1 p2 ...").
# A team may legitimately appear with multiple ports if a stale + fresh server
# coexist; the caller handles that.
typeset -gA LCARS_BOUND_PORTS
detect_lcars_bound_ports() {
    LCARS_BOUND_PORTS=()
    local _pid _args _team _port
    for _pid in ${(f)"$(pgrep -f 'server\.py' 2>/dev/null)"}; do
        [[ -z "$_pid" ]] && continue
        _args="$(ps eww -o args= -p "$_pid" 2>/dev/null)"
        [[ -z "$_args" ]] && continue
        # Only LCARS servers carry an LCARS_TEAM env var; skip anything else
        # (e.g. an unrelated server.py) that lacks it.
        _team="${_args##*[[:space:]]LCARS_TEAM=}"
        # No match → ${...##...} returns the string unchanged; guard on that.
        [[ "$_team" == "$_args" ]] && continue
        _team="${_team%%[[:space:]]*}"
        [[ -z "$_team" ]] && continue
        # Port = first integer immediately after "server.py ".
        _port="${_args#*server.py[[:space:]]}"
        _port="${_port%%[^0-9]*}"
        [[ -z "$_port" ]] && continue
        if [[ -n "${LCARS_BOUND_PORTS[$_team]:-}" ]]; then
            LCARS_BOUND_PORTS[$_team]="${LCARS_BOUND_PORTS[$_team]} $_port"
        else
            LCARS_BOUND_PORTS[$_team]="$_port"
        fi
    done
}

# ============================================================================
# Surgically heal a team whose live LCARS server is bound to the wrong port:
# kill ONLY that team's <instance>-lcars tmux session and the stale server.py
# on the wrong port(s), then recreate on the registry (resolved) port.
# ============================================================================
# XACA-0706: This NEVER re-runs <team>-startup.sh — live agent tmux panes and
# sessions in that team must be untouched. We only kill the one <instance>-lcars
# session and the wrong-port server.py, then call _hc_start_lcars_server (which
# already mirrors start_lcars_server's HUP-immune nohup+disown launch form).
#
# "canonical port" in this function means the team's RESOLVED port from the
# registry (~/.aiteamforge/team-paths.json), NOT the template baseline.
_hc_heal_noncanonical_port() {
    local canonical_port=$1  # resolved port from registry
    local team=$2
    local session_name=$3
    local tmux_socket=$4
    local wrong_ports=$5  # space-separated list of bound ports != resolved port

    log "  Healing $team: live server bound to non-canonical port(s) [$wrong_ports], canonical=$canonical_port"

    # XACA-1124-001: source the spawn ledger EARLY — before the wrong-port
    # kill below, which is a DELIBERATE death this function causes and must
    # record. _hc_start_lcars_server (step 3 below) sources this same file
    # again indirectly via lcars-launch-helpers.sh's own source block;
    # re-sourcing just redefines the same functions and is harmless.
    local _ledger_helpers="${_SCRIPT_DIR}/scripts/lcars-spawn-ledger.sh"
    if [[ -f "$_ledger_helpers" ]]; then
        # shellcheck disable=SC1090
        source "$_ledger_helpers" 2>/dev/null || true
    fi

    # 1. Kill the team's <instance>-lcars tmux session ONLY (not other panes).
    #    The session name is the team's session_pattern with the leading ".*"
    #    glob stripped, matching how run_health_check derives it for restart.
    #    XACA-1233-023: targets are "=${kill_session}" (tmux exact-name
    #    anchor), NOT a bare name. A bare `-t name` falls back to a unique
    #    PREFIX match when no session has that exact name, so on a shared team
    #    socket (finance/legal) an absent finance-personal-lcars would resolve
    #    to, and kill, e.g. finance-personal-lcars-old (reproduced, tmux 3.6a,
    #    -S and -L). Keep the quotes: in zsh an unquoted `=name` is
    #    =-expansion (command-path lookup) and errors.
    local kill_session="${session_name}"
    local socket_path="$TMUX_SOCKET_DIR/$tmux_socket"
    # XACA-1241-002: absolute tmux (see _hc_resolve_tmux). Absent tmux: skip
    # only the session kill (nothing to kill without tmux); step 2 below still
    # kills the stale server.py by port, as before.
    local _tmux="${LCARS_TMUX_BIN:-}"
    if [[ -z "$_tmux" ]] && typeset -f resolve_lcars_tmux_bin >/dev/null 2>&1; then
        _tmux="$(resolve_lcars_tmux_bin 2>/dev/null)" || _tmux=""
    elif [[ -z "$_tmux" ]]; then
        # helpers not sourced: degrade to the old PATH-only lookup
        _tmux="$(command -v tmux 2>/dev/null)" || _tmux=""
    fi
    if [[ -z "$_tmux" ]]; then
        log "    tmux unavailable - skipping tmux session kill for $kill_session (socket $tmux_socket)"
    elif [[ -S "$socket_path" ]]; then
        if "$_tmux" -S "$socket_path" has-session -t "=${kill_session}" 2>/dev/null; then
            log "    Killing stale tmux session: $kill_session (socket $tmux_socket)"
            "$_tmux" -S "$socket_path" kill-session -t "=${kill_session}" 2>/dev/null || true
        fi
    else
        # Fallback to -L syntax.
        if "$_tmux" -L "$tmux_socket" has-session -t "=${kill_session}" 2>/dev/null; then
            log "    Killing stale tmux session: $kill_session (socket $tmux_socket)"
            "$_tmux" -L "$tmux_socket" kill-session -t "=${kill_session}" 2>/dev/null || true
        fi
    fi

    # 2. Kill the stale server.py process(es) on each wrong port. Anchor the
    #    port at a word boundary so "8427" cannot match "84270" (XACA-0661 idiom).
    # XACA-1124-001: _wpp is hoisted here (not declared bare inside the loop
    # below) — a bare `local _wpp` re-declared on each outer-loop iteration
    # would echo its PRIOR value to stdout in zsh once wrong_ports has more
    # than one entry (k130 / p049: zsh's bare `local NAME` is `typeset NAME`,
    # which prints an already-set variable instead of silently declaring it;
    # bash's `local NAME` doesn't have this behavior, but this file is
    # zsh-only). _wp_pids below already has a safe `=""` initializer.
    local _wp _wpp
    for _wp in ${=wrong_ports}; do
        [[ "$_wp" == "$canonical_port" ]] && continue
        log "    Killing stale server.py on wrong port $_wp"

        # XACA-1124-001: capture pid(s) about to die BEFORE the pkill —
        # pkill itself never reports which pid(s) it matched. Best-effort:
        # a failed pgrep just means no ledger row, never a blocked heal.
        local _wp_pids=""
        _wp_pids="$(pgrep -f "server\.py[[:space:]].*[[:space:]]${_wp}([[:space:]]|\$)" 2>/dev/null)"
        if [[ -z "$_wp_pids" ]]; then
            _wp_pids="$(pgrep -f "server\.py[[:space:]]${_wp}([[:space:]]|\$)" 2>/dev/null)"
        fi

        pkill -f "server\.py[[:space:]].*[[:space:]]${_wp}([[:space:]]|\$)" 2>/dev/null || \
            pkill -f "server\.py[[:space:]]${_wp}([[:space:]]|\$)" 2>/dev/null || true

        # XACA-1124-001: record the kill(s). ${(f)_wp_pids} is zsh's
        # split-on-newline flag (this file is zsh-only) — pgrep emits one
        # pid per line, matching detect_lcars_bound_ports's existing use of
        # the same idiom above.
        if [[ -n "$_wp_pids" ]] && typeset -f _lcars_ledger_write_exit >/dev/null 2>&1; then
            for _wpp in ${(f)_wp_pids}; do
                [[ -z "$_wpp" ]] && continue
                _lcars_ledger_write_exit "health_check_wrong_port_kill" "" \
                    "$team" "$_wp" "$session_name" "$_wpp" \
                    "" "SIGTERM" \
                    "non-canonical-port heal: server bound to wrong port $_wp (canonical=$canonical_port)"
            done
        fi
    done
    sleep 1

    # 3. Recreate on the CANONICAL port via the shared restart path. Pass
    #    tmux_socket (our own $4) so _hc_start_lcars_server can recreate the
    #    session we just killed above, on the same tmux server (XACA-0983).
    _hc_start_lcars_server "$canonical_port" "$team" "$session_name" "$tmux_socket"
    return $?
}

# ============================================================================
# XACA-1124-003: Unobserved (external-kill / OOM) death detection
# ============================================================================
# WHY THIS EXISTS: a SIGKILL cannot be caught by anything in-process (see
# lcars-ui/server.py) and, on a consumer machine, the shell that originally
# launched the server has usually already exited by the time the kill
# happens hours or days later — there is no live `wait` anywhere to observe
# it. XACA-1124-001's boot-poll `wait "${_server_pid}"` branches only cover
# the first ~15s of a launch's life (the boot window); a death after that
# window is invisible to every mechanism this repo had before this section.
#
# THE FIX IS A PERIODIC SWEEP, NOT A CATCH. _hc_detect_unobserved_deaths
# below reconstructs such deaths after the fact by walking the append-only
# spawn ledger (scripts/lcars-spawn-ledger.sh) for a spawn_result row whose
# recorded pid is no longer alive as the server.py it was launched as, with
# no server_exit row already covering it — and files exactly that finding,
# never more, as event="server_exit" reason="unobserved" (the schema slot
# XACA-1124-001 reserved for this).
#
# WHERE IT RUNS: from inside run_health_check, which already executes every
# 120s under com.devteam.lcars-health.plist's StartInterval (RunAtLoad too,
# and also reachable via `--daemon`/cron for anyone running it that way).
# That is exactly the "runs periodically and notices a server it expected to
# be alive is gone" cadence this subitem calls for, with no new daemon or
# plist to provision, monitor, or keep alive on its own — and it runs inside
# the SAME run-lock (_hc_acquire_run_lock, above) the rest of a sweep already
# uses, so two overlapping invocations can never race this detector against
# itself either. An alternative dedicated daemon was considered and rejected:
# it would duplicate this exact lock/schedule machinery for no added benefit.
#
# IDEMPOTENCY (the sharpest edge here): a dead pid must produce EXACTLY ONE
# server_exit row, not one per sweep forever, into a ledger nothing is ever
# allowed to rotate or prune. The detector's own idempotency check is
# authoritative: before considering a spawn_result row a candidate at all,
# it looks for ANY server_exit row already carrying that spawn's launch_id
# (written by this detector on a prior sweep, or by any of the SYNCHRONOUS
# XACA-1124-001 sites — boot-poll death, stale-port pkill, wrong-port heal,
# or the XACA-1124-003 Part B operator-restart sites in kanban-helpers.sh).
# Any one of those covering it is sufficient to skip it here.
#
# PID REUSE: `kill -0 <pid>` succeeding is NOT proof the LCARS server is
# still alive — macOS recycles pids, and an unrelated process can inherit
# one. The python helper below additionally verifies via `ps -o args=` that
# the LIVE process at that pid is actually a server.py bound to the expected
# port before concluding "still running"; a recycled pid running something
# else counts as a death, not as life.
#
# BOUNDING: the ledger is unbounded and append-only by design (XACA-0988-016)
# — a fresh sweep run for the first time against an old, already-large
# ledger must not resurrect months of history as a burst of death records.
# Two independent bounds enforce this: LCARS_LEDGER_DEATH_SCAN_MAX_LINES
# (default 20000) caps how much of the ledger's TAIL is even read (a cheap,
# reverse-chunked read from EOF, never the whole file), and
# LCARS_LEDGER_DEATH_SCAN_MAX_AGE_SECONDS (default 172800 = 48h) additionally
# refuses to EMIT a record for any spawn_result older than that, regardless
# of whether it is found dead — an old, dead, never-recorded launch is
# treated as pre-dating this detector's ability to say anything useful about
# it, not as fresh news.
#
# FORENSICS: best-effort ONLY, per this subitem's explicit instruction never
# to write a speculative cause into the record as if it were measured (the
# entire reason this ticket exists is that XACA-1099 shipped with an
# asserted root cause it could not actually distinguish). The python helper
# makes one bounded-timeout attempt (LCARS_LEDGER_DEATH_FORENSICS_TIMEOUT
# default 3s) to correlate the pid with macOS's own unified-log jetsam
# record via `log show`; on timeout, error, or simply finding nothing (the
# ONLY possible outcome against this subitem's own verification, which kills
# a decoy process with a plain `kill -9` — never a real jetsam event), the
# <reason> stays the bare literal "unobserved" the schema documents. A
# finding, when one exists, is appended after a colon
# ("unobserved: jetsam log match: ...") so `grep unobserved` still finds
# every row this detector ever writes, whether or not forensics succeeded.
# Set LCARS_LEDGER_DEATH_FORENSICS_ENABLED=0 to skip the attempt entirely.
# ============================================================================

# ---------------------------------------------------------------------------
# _hc_detect_unobserved_deaths
#
# See the section header directly above for the full design. Never aborts
# the caller (every failure path below is a silent `return 0`) — this is
# diagnostic instrumentation layered onto an already-running health sweep,
# and it must never be the reason that sweep fails to restart anything.
# ---------------------------------------------------------------------------
_hc_detect_unobserved_deaths() {
    command -v python3 >/dev/null 2>&1 || return 0

    # Lazily source the ledger helpers, exactly like _hc_heal_noncanonical_port
    # above — this file only sources scripts/lcars-spawn-ledger.sh on demand,
    # never unconditionally at load time.
    if ! typeset -f _lcars_ledger_write_exit >/dev/null 2>&1; then
        local _ud_ledger_helpers="${_SCRIPT_DIR}/scripts/lcars-spawn-ledger.sh"
        if [[ -f "${_ud_ledger_helpers}" ]]; then
            # shellcheck disable=SC1090
            source "${_ud_ledger_helpers}" 2>/dev/null || true
        fi
    fi
    typeset -f _lcars_ledger_path >/dev/null 2>&1 || return 0
    typeset -f _lcars_ledger_write_exit >/dev/null 2>&1 || return 0

    local _ud_ledger_path
    _ud_ledger_path="$(_lcars_ledger_path)"
    [[ -f "${_ud_ledger_path}" ]] || return 0

    # Env-overridable, non-numeric/empty falls back to the documented default
    # rather than erroring — matches every other tunable in this file
    # (HEALTH_CHECK_RETRY_DELAY above).
    local _ud_max_lines="${LCARS_LEDGER_DEATH_SCAN_MAX_LINES:-20000}"
    case "${_ud_max_lines}" in (''|*[!0-9]*) _ud_max_lines=20000 ;; esac

    local _ud_max_age="${LCARS_LEDGER_DEATH_SCAN_MAX_AGE_SECONDS:-172800}"
    case "${_ud_max_age}" in (''|*[!0-9]*) _ud_max_age=172800 ;; esac

    local _ud_forensics_enabled="${LCARS_LEDGER_DEATH_FORENSICS_ENABLED:-1}"
    case "${_ud_forensics_enabled}" in
        0) _ud_forensics_enabled=0 ;;
        *) _ud_forensics_enabled=1 ;;
    esac

    local _ud_forensics_timeout="${LCARS_LEDGER_DEATH_FORENSICS_TIMEOUT:-3}"
    case "${_ud_forensics_timeout}" in (''|*[!0-9.]*) _ud_forensics_timeout=3 ;; esac

    # The python helper does ALL of the JSON parsing, liveness/pid-reuse
    # verification, and best-effort forensics — see the section header above
    # for why each of those lives here rather than in shell. It never
    # WRITES to the ledger itself; it only prints tab-separated candidate
    # rows on stdout, one per confirmed unobserved death, and the actual
    # ledger write below happens via _lcars_ledger_write_exit — the same
    # shell-side function every other XACA-1124 call site uses. That keeps
    # the durable record coming from the shell, never from python, exactly
    # as this subitem requires (the parallel to server.py never being able
    # to record its own SIGKILL).
    local _ud_count=0
    local _ud_launch_id _ud_team _ud_port _ud_session _ud_pid _ud_reason
    while IFS=$'\t' read -r _ud_launch_id _ud_team _ud_port _ud_session _ud_pid _ud_reason; do
        [[ -z "${_ud_launch_id}" ]] && continue
        log "💀 ${_ud_team}:${_ud_port} - detected UNOBSERVED death (pid ${_ud_pid}, launch ${_ud_launch_id}) — recording server_exit (${_ud_reason})"
        _lcars_ledger_write_exit "health_check_unobserved_detector" "${_ud_launch_id}" \
            "${_ud_team}" "${_ud_port}" "${_ud_session}" "${_ud_pid}" \
            "" "" "${_ud_reason}"
        ((_ud_count++))
    done < <(python3 -c '
import sys, os, re, json, subprocess
from datetime import datetime, timezone

ledger_path = sys.argv[1]
max_lines = int(sys.argv[2])
max_age_seconds = int(sys.argv[3])
forensics_enabled = sys.argv[4] == "1"
forensics_timeout = float(sys.argv[5])


def tail_lines(path, n):
    # Reverse-chunked read from EOF -- never loads the whole (unbounded,
    # append-only, never-rotated) ledger into memory just to look at its
    # last N lines.
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            block = 65536
            data = b""
            pos = size
            newline_count = 0
            while pos > 0 and newline_count <= n:
                read_size = min(block, pos)
                pos -= read_size
                f.seek(pos)
                chunk = f.read(read_size)
                data = chunk + data
                newline_count += chunk.count(b"\n")
            lines = data.split(b"\n")
            if pos > 0 and lines:
                lines = lines[1:]
            out = [l.decode("utf-8", "replace") for l in lines if l.strip()]
            return out[-n:]
    except Exception:
        return []


rows = []
for line in tail_lines(ledger_path, max_lines):
    try:
        rows.append(json.loads(line))
    except Exception:
        continue

exited_launch_ids = set()
# XACA-1124 (PR #835 review): a server_exit row is NOT always able to carry the
# launch_id of the spawn it is ending. A recorder at a kill site knows the PID it
# is about to kill (via pgrep) but has no way to know which launch produced it —
# _kb_lcars_record_restart_kill in kanban-helpers.sh is exactly that case and
# writes launch_id="". Keying suppression ONLY on launch_id equality therefore
# silently fails to suppress every such row: the kill is correctly attributed AND
# THEN re-recorded by this sweep as reason="unobserved", permanently, into a file
# nothing is permitted to rotate. That turns every ordinary operator kb-restart
# into fabricated OOM signal in the one record this whole ticket exists to make
# trustworthy. Reproduced end-to-end before this fix.
#
# So suppression is keyed on EITHER identity:
#   (a) launch_id equality, when the exit row carries one; or
#   (b) (pid, port) equality, when it does not.
# (b) is deliberately narrowed by timestamp — a matching exit row only suppresses
# a spawn it could actually have ended, i.e. one recorded at or after that spawn
# began. Without that guard, macOS pid reuse would let an ancient exit row for
# pid 4242 silently suppress a genuine, unrelated death of a later pid 4242 —
# trading a false positive for a false NEGATIVE, which is strictly worse here:
# a fabricated death is visible and arguable, a swallowed one is invisible.
# parse_ts is DEFINED HERE, above its first use, deliberately.
# This is top-level python executed sequentially: the pre-pass below calls
# parse_ts, and when the def sat further down the file that call raised
# NameError and the whole program exited 1. Its stderr is discarded, so the
# failure was SILENT -- _hc_detect_unobserved_deaths simply produced no output,
# which is indistinguishable from "nothing to report" and left the detector
# permanently dead from the first attributed kill onward. Do not move this def
# back below the pre-pass.
def parse_ts(ts):
    try:
        return datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except Exception:
        return None


exited_pid_port_ts = {}
spawn_results = []
for row in rows:
    event = row.get("event", "")
    if event == "server_exit":
        lid = row.get("launch_id", "")
        if lid:
            exited_launch_ids.add(lid)
        else:
            e_pid = row.get("pid", "")
            e_port = row.get("port", "")
            e_ts = parse_ts(row.get("ts", ""))
            if e_pid and e_ts is not None:
                exited_pid_port_ts.setdefault((e_pid, e_port), []).append(e_ts)
    elif event == "spawn_result":
        spawn_results.append(row)

# XACA-1124 (PR #835 round-2 review): a (pid, port) key can be REUSED across
# spawns -- macOS recycles pids and a port outlives the process bound to it. An
# exit row must therefore only suppress the spawn GENERATION it falls inside,
# i.e. [that spawn ts, the next spawn ts for the same key). Bounding only below
# let one late exit row suppress every older spawn sharing the key, retroactively
# swallowing an earlier genuinely-unobserved death -- a false NEGATIVE, which
# this file argues (see above) is worse than the false positive it replaced.
spawn_ts_by_key = {}
for _r in spawn_results:
    _k = (_r.get("pid", ""), _r.get("port", ""))
    _t = parse_ts(_r.get("ts", ""))
    if _t is not None:
        spawn_ts_by_key.setdefault(_k, []).append(_t)
for _k in spawn_ts_by_key:
    spawn_ts_by_key[_k].sort()


def next_spawn_ts(key, ts):
    # The start of the NEXT generation for this key, or None if ts is the newest.
    for _t in spawn_ts_by_key.get(key, []):
        if _t > ts:
            return _t
    return None


def suppressed_by_pid_port(key, ts):
    _upper = next_spawn_ts(key, ts)
    for _e in exited_pid_port_ts.get(key, []):
        if _e >= ts and (_upper is None or _e < _upper):
            return True
    return False


now = datetime.now(timezone.utc)


def check_liveness(pid, port):
    # True = confirmed still running as the expected server.py. False =
    # confirmed dead (process gone, OR a recycled pid now running something
    # else -- XACA-1124-003s pid-reuse guard). None = could not determine
    # either way (transient ps failure) -- caller must not guess.
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except Exception:
        return None
    try:
        result = subprocess.run(
            ["ps", "-o", "args=", "-p", str(pid)],
            capture_output=True, text=True, timeout=2,
        )
        args = result.stdout.strip()
    except Exception:
        return None
    if not args:
        return False
    port_str = re.escape(str(port))
    pattern_a = re.compile(r"server\.py[ \t].*[ \t]" + port_str + r"([ \t]|$)")
    pattern_b = re.compile(r"server\.py[ \t]" + port_str + r"([ \t]|$)")
    if pattern_a.search(args) or pattern_b.search(args):
        return True
    return False


def jetsam_forensics(pid, timeout_s):
    # BEST-EFFORT ONLY -- see the shell-side section header for the full
    # rationale. Absence of a finding is never upgraded into a claim.
    if not forensics_enabled:
        return ""
    try:
        predicate = (
            "eventMessage CONTAINS \"" + str(pid) + "\""
            " AND (eventMessage CONTAINS \"jetsam\""
            " OR eventMessage CONTAINS \"memorystatus\")"
        )
        result = subprocess.run(
            ["log", "show", "--style", "compact", "--last", "15m",
             "--predicate", predicate],
            capture_output=True, text=True, timeout=timeout_s,
        )
        out = (result.stdout or "").strip()
        if not out:
            return ""
        # XACA-1124 (PR #835 QA): `log show` is NOT silent on a non-match. It
        # unconditionally prints a "Timestamp Ty Process[PID:TID]" header, and
        # -- far worse -- a self-referential preamble line recording the `log`
        # invocation itself, whose argv ECHOES THE PREDICATE. That echoed
        # predicate contains the pid AND the literal words "jetsam"/
        # "memorystatus", so the command matches itself. Treating "stdout is
        # non-empty" as "found something" therefore reported a jetsam match for
        # EVERY death, fabricating exactly the speculative cause this ticket
        # exists to keep out of the record -- the same failure as XACA-1099
        # asserting a cause it could not distinguish, committed inside the fix
        # for it. Verified by running the command with a nonsense token.
        #
        # So: discard the header and any line emitted by the `log` process
        # itself, then require what remains to independently satisfy the
        # the predicate own terms (pid AND a jetsam/memorystatus token). Nothing surviving means NO finding -- return
        # "" and let the caller record the bare literal "unobserved".
        pid_s = str(pid)
        for line in out.splitlines():
            line = line.strip()
            if not line:
                continue
            if line.startswith("Timestamp"):
                continue
            # The self-referential invocation record emitted by the `log`
            # tool itself. Identified by its PROCESS field (log[<pid>:<tid>]),
            # never by matching its echoed argv: the argv test would need
            # literal apostrophes, and this whole python program is embedded
            # inside a SINGLE-QUOTED shell string, where an apostrophe
            # terminates the string and breaks the parse (caught the hard way
            # while writing this very fix).
            if line.split("]", 1)[0].find("log[") != -1:
                continue
            low = line.lower()
            if pid_s in line and ("jetsam" in low or "memorystatus" in low):
                return "jetsam log match: " + line[:200]
        return ""
    except Exception:
        return ""


for row in spawn_results:
    launch_id = row.get("launch_id", "")
    if not launch_id or launch_id in exited_launch_ids:
        continue
    pid_str = row.get("pid", "")
    if not pid_str or not pid_str.isdigit():
        continue
    pid = int(pid_str)
    ts = parse_ts(row.get("ts", ""))
    if ts is None:
        continue
    # Identity (b): an exit row that carried no launch_id, but names this pid on
    # this port and was recorded at or after this spawn began. See the comment on
    # exited_pid_port_ts above for why the timestamp narrowing is load-bearing.
    if suppressed_by_pid_port((pid_str, row.get("port", "")), ts):
        continue
    age = (now - ts).total_seconds()
    if age < 0 or age > max_age_seconds:
        continue
    alive = check_liveness(pid, row.get("port", ""))
    if alive is None or alive:
        continue
    forensic = jetsam_forensics(pid, forensics_timeout)
    reason = "unobserved: " + forensic if forensic else "unobserved"
    fields = [
        launch_id,
        row.get("team", ""),
        row.get("port", ""),
        row.get("session", ""),
        str(pid),
        reason,
    ]
    print("\t".join(f.replace("\t", " ").replace("\n", " ") for f in fields))
' "${_ud_ledger_path}" "${_ud_max_lines}" "${_ud_max_age}" "${_ud_forensics_enabled}" "${_ud_forensics_timeout}" 2>/dev/null)

    if (( _ud_count > 0 )); then
        log "  Unobserved-death sweep: ${_ud_count} death(s) recorded (external-kill/OOM candidates)"
    fi
    return 0
}

# ============================================================================
# Require 2 consecutive failed health probes before a team is treated as
# unhealthy (XACA-0889 mitigation, second half — first half is the 3->10
# timeout raise on check_server_health/check_remote_server_health above).
# ============================================================================
# DESIGN DECISION (in-run retry, not cross-invocation persisted state):
#
# Two ways to require "2 consecutive failures" were considered:
#   1. In-run retry: on a failed probe, back off briefly and re-probe once
#      more within THIS SAME invocation before declaring unhealthy.
#   2. Cross-run persisted state: a per-team failure counter on disk that
#      survives between separate invocations (cron ticks / daemon loop
#      iterations / LaunchAgent runs), incremented on failure and reset on
#      success, restarting only once the counter reaches 2.
#
# Chose (1), in-run retry. Reasoning:
#   - The root cause is a request that blocks server.py's single worker
#     thread for AT MOST ~5s (subprocess.run(..., timeout=5)). A second
#     probe a few seconds later, still inside the same invocation, is on the
#     same timescale as the stall itself and reliably distinguishes
#     "busy" from "actually dead." Persisted state would instead wait for a
#     second separate invocation to confirm — with this script installable
#     either as a 5-minute cron job or a 60s daemon loop (both supported,
#     see file header / DAEMON_INTERVAL), that means anywhere from 60s to a
#     full 5 minutes of extra confirmation latency for a GENUINELY dead
#     server, which is a real regression in outage-detection time that a
#     few seconds of in-run backoff does not cause.
#   - No stale-state failure mode. This codebase has an existing problem
#     class of leftover per-team state/lock files needing their own sweeper
#     (see _sweep_stale_locks in lcars-ui/server.py) — a persisted
#     failure-counter file would be exactly that class again (needs reset-
#     on-success, needs to tolerate a missing/corrupt file, needs to not
#     accumulate forever across team churn). In-run retry needs none of
#     that: nothing written to disk, nothing to go stale, nothing to sweep.
#   - This script is invoked in three different modes (manual, cron,
#     --daemon) and manual/status-only runs would pollute or reset a
#     persisted counter in ways that don't reflect the daemon's own view of
#     "consecutive," making a shared on-disk counter an awkward fit anyway.
#
# HEALTH_CHECK_RETRY_DELAY (default 3s, env-overridable) is the backoff
# between the two probes. --status mode still never restarts anything —
# this wrapper only changes what counts as "unhealthy," the STATUS_ONLY gate
# around the actual restart call in run_health_check is untouched.
# ============================================================================
_hc_check_health_with_retry() {
    local local_port=$1
    local team=$2
    local remote_host=$3

    if [[ -n "$remote_host" ]]; then
        if check_remote_server_health "$remote_host" "$local_port"; then
            return 0
        fi
        log "  ⚠️  $team:$local_port - first health probe failed (remote: $remote_host); waiting ${HEALTH_CHECK_RETRY_DELAY}s to confirm before declaring unhealthy"
        sleep "$HEALTH_CHECK_RETRY_DELAY"
        check_remote_server_health "$remote_host" "$local_port"
        return $?
    else
        if check_server_health "$local_port"; then
            return 0
        fi
        log "  ⚠️  $team:$local_port - first health probe failed; waiting ${HEALTH_CHECK_RETRY_DELAY}s to confirm before declaring unhealthy"
        sleep "$HEALTH_CHECK_RETRY_DELAY"
        check_server_health "$local_port"
        return $?
    fi
}

# ============================================================================
# XACA-0894-004: whole-invocation single-instance lock.
# ============================================================================
# WHAT THIS DOES AND DOES NOT ADDRESS: the actual per-team restart (pkill +
# relaunch) is already serialized per-PORT inside start_lcars_server via its
# own mkdir lock (XACA-0661-007), and that lock is shared by every caller
# (this script's delegation AND team-startup.sh's direct calls), so a manual
# startup racing a health-check restart of the SAME team was already fixed by
# that prior work (XACA-0763-004 delegation). This lock is a DIFFERENT,
# coarser layer on top: it prevents two *invocations of this whole script*
# (e.g. a launchd StartInterval firing again before the previous run
# finished, or a manual/cron run overlapping a --daemon loop) from both
# executing run_health_check's team-by-team sweep at the same time. Two such
# sweeps racing each other would duplicate every per-team health probe and
# restart decision, adding load and log noise even though the per-port lock
# would still keep any individual restart itself safe.
#
# WHAT THIS DELIBERATELY DOES NOT CLAIM TO FIX: analysis of the available
# /tmp/lcars-health.log / .log.1 / .log.2 history found exactly two
# Signature-A ("exited ... before becoming ready", status 143) events in the
# retained history — android on 2026-08-04 08:33:43 and ios on 2026-08-05
# 09:27:56 — a full day apart, each the only unhealthy team in its own
# health-check run. No coincident same-run, different-team burst is visible
# in that data. A whole-run lock like this one cannot make two DIFFERENT
# teams' restarts (which already run sequentially within one invocation's
# `for` loop, never concurrently with each other) fail together — if the
# 143 death is caused by something process-group-wide (the AbandonProcessGroup
# hypothesis subitem 001/002 are testing), this lock does not touch that
# mechanism at all. It only closes the whole-script re-entrancy window.
#
# STALE-LOCK POLICY mirrors the proven pattern already in
# scripts/lcars-launch-helpers.sh::start_lcars_server (liveness check via
# `kill -0`, then an age fallback) rather than inventing a new one — see that
# function's header for the fuller rationale of why mkdir + these two tests.
# On failure to acquire (another live, recent run holds it), we SKIP this
# entire invocation rather than block: launchd re-fires every
# ${DAEMON_INTERVAL:-120}s regardless, so a skipped cycle costs at most one
# more interval of detection latency, which is far cheaper than two sweeps
# racing each other or a busy-wait piling up.
# ============================================================================
_HC_RUN_LOCK_DIR="/tmp/lcars-healthcheck-run-lock"

# XACA-0894-004 (Review #1): OWNERSHIP-AWARE release. The old body was a bare
# `rm -rf "${_HC_RUN_LOCK_DIR}"` — safe everywhere it used to be called (only
# on run_health_check's own fall-through path, always AFTER a successful
# _hc_acquire_run_lock, so ownership was implied by control flow). run_daemon's
# INT/TERM trap now also calls this (see below) to close a wedge-free-but-slow
# gap: the trap can fire asynchronously WHILE run_health_check is mid-sweep,
# i.e. between a successful acquire and its own release call, in which case
# skipping cleanup would leave the lock held until the 600s age fallback. But
# a bare rm -rf in the trap would be unsafe in general — the trap fires in
# EVERY invocation's process, including ones that never held the lock (skipped
# because another run was live) or already released it, and blindly removing
# the dir in those cases could delete a DIFFERENT invocation's live lock out
# from under it. So this checks the pid file against our own $$ before
# touching anything: only the process whose pid is actually recorded as
# holder may remove the dir.
#
# Death-at-each-step: if THIS process dies between the `cat` read and the
# `rm -rf`, at most a lock dir with our own (now-dead) pid in its pid file is
# left behind — indistinguishable from any other stale-holder case, self-heals
# via the existing kill -0 / 600s-age reclaim path in _hc_acquire_run_lock. No
# new wedge is possible: this function only ever deletes a dir it has just
# confirmed, by pid match, that it itself is the current holder of.
_hc_run_lock_release() {
    local _held_pid
    _held_pid="$(cat "${_HC_RUN_LOCK_DIR}/pid" 2>/dev/null || true)"
    if [[ -n "${_held_pid}" && "${_held_pid}" == "$$" ]]; then
        rm -rf "${_HC_RUN_LOCK_DIR}" 2>/dev/null || true
    fi
    # else: not our lock (never acquired it, already released it, or a
    # different invocation now legitimately holds it) — leave it alone.
}

# XACA-0894-004 (Review #2): opportunistic, age-bounded sweep of orphaned
# "<lock>.stale.<pid>" directories left behind by _hc_acquire_run_lock's
# atomic-mv reclaim (see that function's header for why the reclaim uses a
# uniquely-named intermediate). The reclaim winner normally removes its own
# "${_HC_RUN_LOCK_DIR}.stale.$$" immediately after the mv; a crash in that
# narrow window (after the mv, before the rm -rf) leaks the directory
# permanently — nothing ever revisits it otherwise, so these accumulate in
# /tmp without bound over the life of the machine.
#
# VERIFIED (not assumed) what a pid-reuse collision actually does on this
# platform's `mv` (BSD /bin/mv, no GNU -T/--no-target-directory): when the
# destination name "${_HC_RUN_LOCK_DIR}.stale.$$" already exists as a
# directory (an old orphan under a reused $$), plain `mv src dst` does NOT
# fail with ENOTEMPTY — it moves src INSIDE dst as dst/$(basename src), which
# succeeds, and the reclaim's own following `rm -rf "${_claim}"` then deletes
# that whole nested tree (old orphan contents included). This is safe, not a
# defect: a pid can only be reused after the OS has confirmed the previous
# holder of that pid is dead (pids are never shared between two live
# processes), so an orphan sitting at exactly our own "$$" name can never
# belong to a still-running concurrent reclaim — absorbing and discarding it
# is exactly correct. (A hand-rolled `mv -T`/`rename()` equivalent — which
# WOULD ENOTEMPTY-fail here — is deliberately not used; the existing "move
# into" form is what makes same-pid collisions self-heal for free instead of
# needlessly skipping a cycle, so the earlier draft plan to add ENOTEMPTY
# handling in the reclaim path is unnecessary here and was dropped.)
#
# So this sweep's job is pure hygiene, not correctness-for-the-reclaim: bound
# how long a truly-abandoned "<lock>.stale.<dead-pid>" directory can persist
# in /tmp, independent of whether a pid-reuse event ever happens to trigger
# the self-heal above. Without it, a crash-during-reclaim leaves a permanent,
# unbounded leak.
#
# SAFETY — must never remove a dir a CONCURRENT reclaim is actively using:
# that window is a single `mv` immediately followed by a single `rm -rf` —
# sub-millisecond in practice, no sleeps, no I/O other than one recursive
# delete of a directory containing at most a "pid" file. AGE_SECONDS below
# (60s) is >100x that real window, so anything old enough to sweep cannot be
# a live in-flight reclaim.
#
# BOUND — must not wedge or slow the common (uncontended) path: this is a
# single in-process glob (readdir, not a forked `find`) plus, for each match,
# one stat + conditional rm -rf. The common case (zero stale.* dirs) costs one
# empty glob. To keep the WORST case (many accumulated orphans, e.g. after a
# long outage this script wasn't invoked to sweep) bounded too, at most
# MAX_SWEEP dirs are removed per call — any remainder ages further and is
# swept on a later invocation, so this never has to do unbounded work in one
# pass.
#
# Death-at-each-step: dies mid-loop -> some already-processed orphans are
# gone, the rest untouched; every removal target is a uniquely pid-named
# orphan this call itself decided (by age) is abandoned, never the live
# ${_HC_RUN_LOCK_DIR} itself (that name never matches the .stale.* glob) and
# never a dir younger than AGE_SECONDS. No new wedge possible.
_hc_sweep_stale_lock_orphans() {
    local -a _stale_dirs
    local _d _mtime _now _age
    local _AGE_SECONDS=60
    local _MAX_SWEEP=25

    _stale_dirs=( "${_HC_RUN_LOCK_DIR}".stale.*(N) )
    (( ${#_stale_dirs[@]} == 0 )) && return 0

    _now="$(date +%s)"
    local _n=0
    for _d in "${_stale_dirs[@]}"; do
        (( _n >= _MAX_SWEEP )) && break
        [[ -d "$_d" ]] || continue
        _mtime="$(stat -c %Y "$_d" 2>/dev/null || stat -f %m "$_d" 2>/dev/null || echo "$_now")"
        _age=$(( _now - _mtime ))
        if (( _age > _AGE_SECONDS )); then
            rm -rf "$_d" 2>/dev/null || true
            ((_n++))
        fi
    done
    return 0
}

# Returns 0 if the lock is held by us (caller should proceed and MUST call
# _hc_run_lock_release before every return path), 1 if another live run holds
# it and this invocation should skip its sweep entirely.
#
# XACA-0894-004: STALE-RECLAIM ATOMICITY. The original implementation decided
# staleness, then did `rm -rf` followed by a SEPARATE `mkdir`. Two invocations
# racing against the same dead/aged-out lock could BOTH pass the staleness
# check, BOTH rm -rf, and BOTH mkdir successfully — each believing it alone
# holds the lock (reproduced 10/10 with a scripted two-process race). The fix
# below makes the reclaim decision hinge on a single atomic `mv` (rename(2),
# atomic on one filesystem — /tmp here) instead of the delete-then-create
# pair: a racer that judges the lock stale attempts to rename the stale dir
# to a name unique to its own pid. Exactly one racer's `mv` can succeed —
# rename(2) requires the source to exist, so the loser's `mv` fails with
# ENOENT because the winner already moved the source out from under it. No
# mutex is held across a window (nothing is held OVER the mv at all — it's a
# single atomic syscall), so there is no step whose failure produces a
# permanent wedge; see the death-at-each-step analysis in the XACA-0894-004
# plan doc / retro. Deliberately NOT using a second mkdir-based reclaim mutex
# guarding the rm+mkdir pair: if the mutex-holder died before releasing it,
# that mutex would itself be permanently orphaned and unreclaimable — trading
# an intermittent under-protection bug for a total, permanent outage of the
# health checker. Rejected for that reason.
_hc_acquire_run_lock() {
    # XACA-0894-004 (Review #2): sweep age-bounded orphaned .stale.<pid> dirs
    # opportunistically on every acquire attempt, BEFORE the fast-path mkdir.
    # Cheap on the common (no-orphans) path (see function header). This is
    # pure hygiene (bounds /tmp accumulation) — it is not required for
    # correctness of the reclaim below, which already self-heals a same-pid
    # collision safely on its own (see the sweep function's header for the
    # verified `mv` behavior and why that's safe).
    _hc_sweep_stale_lock_orphans

    if mkdir "${_HC_RUN_LOCK_DIR}" 2>/dev/null; then
        echo "$$" > "${_HC_RUN_LOCK_DIR}/pid" 2>/dev/null || true
        return 0
    fi

    local _holder_pid _mtime _now _age _stale=false _reason=""
    _holder_pid="$(cat "${_HC_RUN_LOCK_DIR}/pid" 2>/dev/null || true)"

    # Test 1: holder liveness — kill -0 fails → process is dead → stale lock.
    if [[ -n "${_holder_pid}" ]] && ! kill -0 "${_holder_pid}" 2>/dev/null; then
        _stale=true
        _reason="stale (holder pid ${_holder_pid} is dead)"
    else
        # Test 2: age guard. A single sweep restarting several unhealthy teams
        # can legitimately take a few minutes (per-team: up to ~20s lock-wait
        # + ~15s poll + ~10s EADDRINUSE bounded wait + ~15s retry poll); 600s
        # is generous headroom above that worst case for a holder that is
        # still genuinely working, while still reclaiming from a truly stuck
        # process rather than wedging forever.
        # Portable mtime: GNU `stat -c %Y` first, BSD `stat -f %m` fallback —
        # BSD `-f` does not error on Linux (means "filesystem" there), so
        # GNU-first is required for the `|| echo 0` fallback to ever fire.
        _mtime="$(stat -c %Y "${_HC_RUN_LOCK_DIR}" 2>/dev/null || stat -f %m "${_HC_RUN_LOCK_DIR}" 2>/dev/null || echo 0)"
        _now="$(date +%s)"
        _age=$(( _now - _mtime ))
        if (( _age > 600 )); then
            _stale=true
            _reason="${_age}s old (holder pid ${_holder_pid:-?} may be stuck)"
        fi
    fi

    if [[ "${_stale}" != "true" ]]; then
        log "  ⏭  another health-check run (pid ${_holder_pid:-?}) is in progress — skipping this cycle to avoid an overlapping sweep"
        return 1
    fi

    log "  ⚠️  run-lock: ${_reason} — attempting atomic reclaim"

    # Atomic winner-take-all: rename the stale dir to a name unique to our
    # own pid. At most one racing invocation's rename can succeed (see header
    # comment). A failure here means (a) another racer's mv beat ours, or (b)
    # the original holder finished and released the lock normally (rm -rf,
    # not rename) in the window between our staleness check and this mv —
    # indistinguishable from here, and both equally safe to treat the same
    # way: back off. Skipping one cycle is cheap; launchd re-fires on its own
    # interval regardless.
    #
    # NOTE on same-pid orphans: if ${_claim} already exists as a leftover
    # directory (an earlier invocation reused this exact pid and crashed
    # between its own mv and its own rm -rf), this `mv` does NOT fail on this
    # platform's `mv` (verified — see _hc_sweep_stale_lock_orphans's header) —
    # it succeeds by moving ${_HC_RUN_LOCK_DIR} INSIDE the existing ${_claim}
    # directory, and the `rm -rf "${_claim}"` a few lines below then discards
    # the whole nested tree, old orphan included. That is safe by
    # construction (a reused pid can only belong to a process the OS has
    # already confirmed is dead), so this `if` branch is never reached by a
    # same-pid collision — only by a genuinely different racer or a
    # concurrently-releasing original holder.
    local _claim="${_HC_RUN_LOCK_DIR}.stale.$$"
    if ! mv "${_HC_RUN_LOCK_DIR}" "${_claim}" 2>/dev/null; then
        log "  ⏭  run-lock: lost the reclaim race (or holder released concurrently) — skipping this cycle"
        return 1
    fi
    # Only the mv winner reaches here, and only the winner ever refers to
    # ${_claim} (the name is unique to our own $$) — safe to remove without
    # racing anyone else.
    rm -rf "${_claim}" 2>/dev/null || true

    if mkdir "${_HC_RUN_LOCK_DIR}" 2>/dev/null; then
        echo "$$" > "${_HC_RUN_LOCK_DIR}/pid" 2>/dev/null || true
        return 0
    fi
    # A brand-new invocation's ordinary top-level mkdir landed in the gap we
    # opened by moving the stale dir away, and it now holds a legitimate
    # fresh lock. Yield to it — proceeding unlocked here would recreate
    # exactly the double-proceed defect this fix exists to close, now that we
    # have a positive signal (failed mkdir) that a live holder exists.
    log "  ⏭  run-lock: another invocation acquired a fresh lock during our reclaim — skipping this cycle"
    return 1
}

# ============================================================================
# Fleet reporter registration (XACA-2115)
# ============================================================================
# The reporter LaunchAgent vanished from launchd on ai-sol while its plist stayed
# installed, and nothing said so. This sweep runs every few minutes on every
# host, so it says so: one WARNING line per run. It only reports. It never
# bootstraps the job (that would hide whatever keeps removing it) and never
# affects healing or the exit code. Same three-state rule as
# _kb_msg_reporter_agents in kanban-helpers.sh, which this script does not
# source: only launchd's "Could not find service" means not loaded; any other
# failure (no gui domain, no launchctl) is UNKNOWN and says so.
_hc_warn_reporter_unloaded() {
    local _ra_label _ra_plist _ra_out _ra_rc _ra_enable _ra_missing="" _ra_unknown=""
    for _ra_label in com.aiteamforge.fleet-reporter com.devteam.fleet-reporter; do
        _ra_plist="$HOME/Library/LaunchAgents/${_ra_label}.plist"
        [[ -f "$_ra_plist" ]] || continue
        _ra_rc=0
        _ra_out=$(launchctl print "gui/$(id -u)/${_ra_label}" 2>&1) || _ra_rc=$?
        if (( _ra_rc == 0 )); then
            return 0    # a reporter is loaded; a leftover plist for the other label is not a fault
        elif [[ "$_ra_out" == *"Could not find service"* ]]; then
            # A disabled label refuses bootstrap until it is enabled again.
            # Older macOS prints "=> true" where newer prints "=> disabled".
            _ra_enable=""
            _ra_out=$(launchctl print-disabled "gui/$(id -u)" 2>/dev/null) || _ra_out=""
            if [[ "$_ra_out" == *"\"${_ra_label}\" => disabled"* || "$_ra_out" == *"\"${_ra_label}\" => true"* ]]; then
                _ra_enable="launchctl enable gui/\$(id -u)/${_ra_label} (it is DISABLED), then "
            fi
            _ra_missing="${_ra_missing:+$_ra_missing; }${_ra_label} is installed but NOT loaded - fix: ${_ra_enable}launchctl bootstrap gui/\$(id -u) ${_ra_plist}"
        else
            _ra_unknown="${_ra_unknown:+$_ra_unknown, }${_ra_label}"
        fi
    done
    if [[ -n "$_ra_missing" ]]; then
        log "WARNING: fleet reporter is down, the kb-msg relay receive path with it: ${_ra_missing} (XACA-2115)"
    elif [[ -n "$_ra_unknown" ]]; then
        log "WARNING: launchctl could not say whether the fleet reporter is loaded (${_ra_unknown}) - state UNKNOWN (XACA-2115)"
    fi
    return 0
}

# ============================================================================
# Main health check routine
# ============================================================================
run_health_check() {
    # Rotate log if it's getting too large
    rotate_log_if_needed

    if ! _hc_acquire_run_lock; then
        return 0  # another live invocation is already sweeping; not an error
    fi

    # XACA-1241-002: resolve tmux once per sweep (one warning if absent).
    _hc_resolve_tmux || true

    local healthy=0
    local unhealthy=0
    local skipped=0
    local restarted=0
    local drifted=0
    local foreign=0
    # XACA-1223: not registered on this host — computed once at source time
    # (_HC_NOT_REGISTERED, XACA-1223 §2/§9), not a loop counter; captured
    # here for the Summary line below.
    # Only an "ok" roster can say a team is NOT registered; in fallback the
    # roster is unknown, so the count would wrongly claim every row.
    local not_registered="${#_HC_NOT_REGISTERED[@]} not registered on this host"
    [[ "$_HC_ROSTER_STATUS" != "ok" ]] && not_registered="registry roster unreadable (${_HC_ROSTER_STATUS}) — see roster note"
    # XACA-1254-003: re-assert DEGRADED in the Summary line too, every cycle
    # (this function body runs fresh each sweep, including each daemon
    # iteration) — not just in the once-per-sweep roster note above.
    [[ "$_HC_HOOKS_DEGRADED" == "true" ]] && not_registered="DEGRADED — kanban-hooks/ unresolved, see roster note above"
    # XACA-0706: hoist loop-scoped scratch var. A bare `local _bp` INSIDE the
    # outer loop re-declares an already-set local on the 2nd+ iteration, which
    # zsh prints as `_bp=<value>` to stdout — corrupting the health-check log
    # (k501-zsh-local-in-loop-gotcha). Declare once here, assign without `local`
    # inside the loop.
    local _bp
    # XACA-1063-002: same k501-zsh-local-in-loop-gotcha as _bp above — this is
    # assigned once per team INSIDE the sweep loop below, so it must be
    # declared here, not with `local` at the point of assignment.
    local _hc_ownership

    log "═══════════════════════════════════════════════════════"
    log "LCARS Health Check"
    log "═══════════════════════════════════════════════════════"

    # XACA-2054: recover socketless tmux servers BEFORE any team's session
    # check, so a team whose socket was unlinked reads as alive (and its heal
    # path never starts a second server on the path).
    _hc_tmux_socket_sweep

    # XACA-2115: report-only, one line at most; see the function's header.
    _hc_warn_reporter_unloaded || true

    # XACA-1223 §3/§9: log the once-per-sweep roster diagnostic (built at
    # source time into $_HC_ROSTER_NOTE — see the "XACA-1223 — Host Roster"
    # section above) and, only in restart mode with a cleanly-read registry,
    # persist this sweep's set as the new last-known-good roster.
    log "$_HC_ROSTER_NOTE"
    if [[ "$STATUS_ONLY" == "false" && "$_HC_ROSTER_STATUS" == "ok" ]]; then
        _hc_write_roster_lkg
    fi

    # XACA-1063-002: resolve this host's identity ONCE per sweep (D9 — one
    # snapshot, shared by every team's ownership check this run) rather than
    # once per team. If it resolves empty (no scutil, stripped PATH under
    # launchd, hostname -s also fails), this host cannot make a positive
    # claim about who anything belongs to — XACA-1063-001 § 2's "sixth
    # state." Treat that exactly like an unreadable registry (row 4): warn
    # ONCE for the whole sweep, and let every team fall through to its
    # pre-XACA-1063 behaviour. _hc_team_ownership_state re-checks this per
    # team too (defense in depth), but the once-per-sweep warning belongs
    # here, not spammed per team.
    local _hc_actual_host
    _hc_actual_host=$(_hc_this_host_id)
    if [[ -z "$_hc_actual_host" ]]; then
        log "⚠️  WARNING: could not resolve this host's identity (scutil --get ComputerName and hostname -s both empty/unavailable) — host-ownership gate disabled for this sweep; every team restarts as if unclaimed (fail-open, XACA-1063-001 row 6)"
    fi

    # XACA-1063-016: resolve the live host-name forms ONCE per sweep too
    # (same rationale as _hc_actual_host above) and thread them into
    # _hc_team_ownership_state per team, so _hc_host_matches_resolved never
    # has to fork scutil/hostname again for a value that cannot have changed
    # since the lines above resolved it. See _hc_host_matches_resolved's
    # comment for the accounting (2 forks x N declared-host teams x 720
    # sweeps/day, previously).
    local _hc_scutil_name="" _hc_short_name=""
    if command -v scutil &>/dev/null; then
        _hc_scutil_name=$(scutil --get ComputerName 2>/dev/null)
    fi
    _hc_short_name=$(hostname -s 2>/dev/null)

    # XACA-1857: routing-map ownership, resolved ONCE per sweep (one python
    # fork for the whole roster, not one per team). The XACA-1063 gate fails
    # open on an absent primary_host, which is how M4Mini restarted academy and
    # created a stray `academy-lcars` although its team-machines.json said
    # academy -> ai-sol. A map entry naming ANOTHER machine is positive
    # foreign-host evidence, so honouring it keeps the fail-open ruling: every
    # unreadable/absent/self-naming state leaves _hc_map_owner empty for that
    # team. Skipped when this host's own identity is unknown (row 6): a host
    # that cannot say who it is cannot call anything foreign.
    typeset -A _hc_map_owner
    _hc_map_owner=()
    # XACA-1857: this sweep's registry verdict per team. zsh scoping is
    # dynamic, so _hc_start_lcars_server (called from this function) reads it
    # to tell ensure_lcars_tmux_session that a declared primary_host already
    # claims the team for THIS host, which outranks the routing map.
    typeset -A _hc_owner_state
    _hc_owner_state=()
    local _hc_mf_entry _hc_mf_t _hc_mf_o _hc_mf_x1 _hc_mf_x2 _hc_mf_x3 _hc_mf_x4 _hc_mf_lhn=""
    local -a _hc_mf_teams _hc_mf_also
    _hc_mf_teams=()
    _hc_mf_also=()
    if [[ -n "$_hc_actual_host" && -f "${LCARS_TEAM_ROUTING_PY:-}" ]] && command -v python3 &>/dev/null; then
        for _hc_mf_entry in "${LCARS_SERVERS[@]}"; do
            IFS=':' read -r _hc_mf_x1 _hc_mf_x2 _hc_mf_t _hc_mf_x3 _hc_mf_x4 <<< "$_hc_mf_entry"
            [[ -n "$_hc_mf_t" ]] && _hc_mf_teams+=("$_hc_mf_t")
        done
        command -v scutil &>/dev/null && _hc_mf_lhn=$(scutil --get LocalHostName 2>/dev/null)
        [[ -n "$_hc_short_name" ]] && _hc_mf_also+=(--also "$_hc_short_name")
        [[ -n "$_hc_scutil_name" ]] && _hc_mf_also+=(--also "$_hc_scutil_name")
        [[ -n "$_hc_mf_lhn" ]] && _hc_mf_also+=(--also "$_hc_mf_lhn")
        if [[ ${#_hc_mf_teams[@]} -gt 0 ]]; then
            while read -r _hc_mf_t _hc_mf_o; do
                [[ -n "$_hc_mf_t" && -n "$_hc_mf_o" ]] && _hc_map_owner[$_hc_mf_t]="$_hc_mf_o"
            done < <(python3 "$LCARS_TEAM_ROUTING_PY" owners-elsewhere "${_hc_mf_teams[@]}" "${_hc_mf_also[@]}" 2>/dev/null)
        fi
    fi

    # XACA-0706: one ps sweep up front — map every live LCARS server's actual
    # bound port by team, so the loop can catch a server bound to the wrong port
    # (the XACA-0613 refresh-gap) before the registry-port health check masks it.
    detect_lcars_bound_ports

    # XACA-1124-003: reconstruct any external-kill/OOM deaths no live waiter
    # ever saw, BEFORE the per-team restart loop below. This is a ledger-wide
    # sweep (not scoped to one team), runs unconditionally (including
    # STATUS_ONLY — it only RECORDS, it never restarts or kills anything), and
    # is safe to run every sweep by construction (see its own header comment
    # for the idempotency guarantee). Ordering relative to the loop below does
    # not matter for correctness (this only reads/appends to the ledger, the
    # loop below only touches live processes/tmux), but running it first means
    # a death this sweep is ABOUT to restart-and-thereby-obscure (the ordinary
    # "not responding" path further down never records the OLD launch's death
    # at all) still gets its historical record written first.
    _hc_detect_unobserved_deaths

    for server_config in "${LCARS_SERVERS[@]}"; do
        # Parse config
        IFS=':' read -r funnel_port local_port team tmux_socket session_pattern <<< "$server_config"

        # XACA-0890-013: --team scopes the sweep to a single team. This is an
        # opt-in filter (TEAM_FILTER empty by default) so the daemon/cron/
        # LaunchAgent path — which is SUPPOSED to check everything — is
        # completely unaffected; only an explicit `--team <name>` invocation
        # (used by the parametric *-connect.sh scripts' remote health check)
        # narrows the loop. Fixes the real defect behind the ~191s worst-case
        # connect-script latency: a connect attempt for team X was triggering
        # a full-fleet sweep of every OTHER team on the host, not just X.
        # XACA-0890-025: uses the SAME _hc_team_filter_matches the eager
        # validation above already used to decide TEAM_FILTER was valid —
        # see that function's comment for why this is a prefix match, not
        # an exact one.
        if [[ -n "$TEAM_FILTER" ]] && ! _hc_team_filter_matches "$team" "$TEAM_FILTER"; then
            continue
        fi

        # XACA-1063-002: Host-Ownership Gate. See the "XACA-1063-002 —
        # Host-Ownership Gate" section above for the primitives and the
        # ruling this implements (XACA-1063-001). This can only ever
        # SUBTRACT a restart — every branch except "foreign" falls straight
        # through to the unchanged pre-XACA-1063 sweep below.
        _hc_ownership=$(_hc_team_ownership_state "$team" "$_hc_actual_host" "$_hc_scutil_name" "$_hc_short_name")
        _hc_owner_state[$team]="$_hc_ownership"
        # XACA-1857: a registry with NO positive owner claim (absent or
        # malformed primary_host) defers to the routing map when the map names
        # another machine. A declared primary_host (local or foreign) still
        # wins: the map only fills the gap the registry left open.
        if [[ ( "$_hc_ownership" == "absent" || "$_hc_ownership" == "malformed" ) && -n "${_hc_map_owner[$team]:-}" ]]; then
            log "🚫 $team:$local_port - primary_host is ${_hc_ownership}, but team-machines.json places '$team' on '${_hc_map_owner[$team]}', this host is '$_hc_actual_host' — SUPPRESSING restart (not this host's team, XACA-1857 routing-map gate)"
            ((foreign++))
            continue
        fi
        case "$_hc_ownership" in
            foreign)
                # Row 3: positive foreign-host claim — suppress. Do not
                # start, do not count as unhealthy. Logged on EVERY sweep
                # (D8): XACA-0998's inversion survived precisely because
                # nothing spoke up about it.
                log "🚫 $team:$local_port - declared owner is '${_TEAM_PRIMARY_HOST[$team]}', this host is '$_hc_actual_host' — SUPPRESSING restart (not this host's team, XACA-1063 host-ownership gate)"
                ((foreign++))
                continue
                ;;
            malformed)
                # Row 5: primary_host key present but empty-string/null.
                # Same ACTION as absent (restart), opposite MEANING (a
                # writer is malfunctioning) — warn, then fall through.
                log "⚠️  WARNING: $team - primary_host is present but empty/null (malformed registry field) — treating as unclaimed and proceeding with normal health check"
                ;;
            absent|local|unknown-host)
                # Rows 1, 2, and 6 (unknown-host warned once above, not
                # per-team): unchanged behaviour, silent.
                ;;
        esac

        # The <instance>-lcars session name = pattern minus the ".*" glob
        # (freelance uses ".*-lcars"). Used for both surgical heal and the
        # normal restart path below.
        local canonical_session="${session_pattern/\.\*/}"

        # XACA-0706: PORT DRIFT DETECTION.
        # Compare the team's actual bound port(s) against its resolved port
        # (from the registry). A live server.py for this team bound to a port
        # != $local_port is the XACA-0613 stuck-on-stale-port case. We detect
        # it BEFORE the registry-port health check because the correct port is
        # usually dead in that state (the server is serving the wrong port) —
        # and even if both are up, a server on the wrong port is still wrong
        # and must be reconciled.
        local _bound="${LCARS_BOUND_PORTS[$team]:-}"
        local _noncanonical=""
        if [[ -n "$_bound" ]]; then
            for _bp in ${=_bound}; do
                [[ "$_bp" != "$local_port" ]] && _noncanonical="${_noncanonical:+$_noncanonical }$_bp"
            done
        fi
        if [[ -n "$_noncanonical" ]]; then
            log "  [diag] $team: bound=[$_bound] canonical=$local_port — NON-CANONICAL DRIFT on [$_noncanonical]"
            ((drifted++))
            if [[ "$STATUS_ONLY" == "false" ]]; then
                log "🔧 $team - self-healing non-canonical-port drift"
                if _hc_heal_noncanonical_port "$local_port" "$team" "$canonical_session" "$tmux_socket" "$_noncanonical"; then
                    ((restarted++))
                fi
                continue
            else
                log "⚠️  $team:$local_port - bound to non-canonical port(s) [$_noncanonical] (status-only: not healed)"
                # Fall through to normal status reporting below.
            fi
        else
            log "  [diag] $team: bound=[${_bound:-none}] canonical=$local_port — port OK"
        fi

        # Check if this port has a remote tunnel
        local remote_host=$(get_remote_host_for_port "$local_port")

        # First, check if the server is responding. XACA-0889: this now
        # requires 2 CONSECUTIVE failed probes (see
        # _hc_check_health_with_retry's design-decision comment above) before
        # falling through to the unhealthy/restart path below — a lone failed
        # probe against a server.py that's merely busy for up to ~5s no
        # longer triggers a restart.
        if _hc_check_health_with_retry "$local_port" "$team" "$remote_host"; then
            if [[ -n "$remote_host" ]]; then
                log "✅ $team:$local_port - healthy (remote: $remote_host)"
            else
                log "✅ $team:$local_port - healthy"
            fi
            ((healthy++))
            continue
        fi

        # XACA-0626 Defect C fix: gate on configured-team membership, not on a live
        # tmux session or zombie process. After a machine reboot no tmux sessions
        # exist and no processes are running, so the old "team_active" check would
        # skip ALL teams — preventing the health check from ever restarting LCARS.
        # Any team that made it into LCARS_SERVERS (i.e., has a valid resolved port
        # from aiteamforge_paths.py / team-paths.json) is a configured team that
        # SHOULD have LCARS running. We still log session/process state as a hint.
        local has_session=false has_process=false
        check_tmux_session "$tmux_socket" "$session_pattern"
        case $? in
            0) has_session=true ;;
            2) has_session=unknown ;;   # XACA-1241-002: tmux unavailable, not "dead"
        esac
        if check_server_process_exists "$local_port"; then
            has_process=true
        fi
        log "  [diag] $team: tmux_session=$has_session process=$has_process"
        # All teams in LCARS_SERVERS are configured; if the server is not responding,
        # attempt restart regardless of session/process state.

        # Server not responding for a configured team — restart it
        log "❌ $team:$local_port - NOT RESPONDING (configured team)"
        ((unhealthy++))

        if [[ "$STATUS_ONLY" == "false" ]]; then
            # Pass tmux_socket (the loop variable above) so a team whose
            # session is already gone — reboot, crash, or a prior run of
            # this very bug — gets it recreated here too (XACA-0983).
            _hc_start_lcars_server "$local_port" "$team" "$canonical_session" "$tmux_socket"
            if [[ $? -eq 0 ]]; then
                ((restarted++))
            fi
        fi
    done

    log "───────────────────────────────────────────────────────"
    log "Summary: $healthy healthy, $unhealthy unhealthy (configured teams that were restarted/retried), $drifted non-canonical-port drift, $skipped skipped (port-unresolved), $foreign suppressed (not this host's team, XACA-1063), $not_registered"

    if [[ "$STATUS_ONLY" == "false" && $restarted -gt 0 ]]; then
        log "Restarted: $restarted servers"
    fi

    log "═══════════════════════════════════════════════════════"

    # XACA-1254-003: a hooks-dir resolution failure gets its own exit code,
    # distinct from the ordinary healthy/unhealthy codes below (0 and 1 are
    # the only codes in use elsewhere in this script — see the --team
    # handling and argument-parsing exits above — so 3 is free and
    # unambiguous). This applies ONLY to a one-shot invocation: run_daemon's
    # `while true; do run_health_check; sleep ...; done` never inspects this
    # return value, and must not exit at all on a resolver failure — it
    # keeps looping and re-asserting DEGRADED every cycle via the roster
    # note + Summary line above instead. Checked first, ahead of the
    # ordinary STATUS_ONLY unhealthy/drifted check below, since the resolver
    # failure is the more fundamental problem being surfaced.
    #
    # XACA-1254 gate-round-3 narrative correction: "run_daemon keeps
    # looping" describes a mode PRODUCTION DOES NOT USE. Neither shipped
    # plist (com.devteam.lcars-health.plist here, com.aiteamforge.lcars-health
    # from scripts/templates/lcars-health-plist.template on tap consumers)
    # passes `--daemon` — both invoke this script bare and rely on launchd's
    # own `StartInterval` (120s / 300s) for periodicity, so `DAEMON_MODE` is
    # always false in production and this `return 3` DOES fire on every
    # cycle of a degraded install. That is not a gap: `KeepAlive` is false
    # (explicit on the tap template, absent — same default — on the
    # dev-native plist), so launchd does not treat this exit as a crash to
    # respawn from; there is no respawn storm to avoid. `return 3` also
    # fires only AFTER this function's restart sweep above has already run
    # for every configured team on the last-known-good roster, so no restart
    # work is skipped because of it. The practical effect is exactly the
    # log-visibility one it looks like: this process instance exits 3,
    # launchd's StartInterval fires the next instance 120s/300s later, and
    # that instance re-asserts DEGRADED the same way — supervision continues
    # uninterrupted, once per interval, for exactly the same reason
    # run_daemon's loop would if anything actually ran in `--daemon` mode
    # (nothing does).
    if [[ "$_HC_HOOKS_DEGRADED" == "true" && "$DAEMON_MODE" != "true" ]]; then
        _hc_run_lock_release
        return 3
    fi

    # Return non-zero in status-only mode if any server is unhealthy or bound to
    # the wrong port (XACA-0706 — surfaces the drift to callers/monitors).
    if [[ "$STATUS_ONLY" == "true" && ( $unhealthy -gt 0 || $drifted -gt 0 ) ]]; then
        _hc_run_lock_release
        return 1
    fi
    _hc_run_lock_release
    return 0
}

# ============================================================================
# Daemon mode - run periodic checks
# ============================================================================
run_daemon() {
    log "Starting LCARS health daemon (checking every ${DAEMON_INTERVAL}s)"
    log "Press Ctrl+C to stop"

    # XACA-1223-017 (review round 1): the roster/ports/LCARS_SERVERS globals
    # are all resolved ONCE at source time (design doc §12 "Daemon mode" —
    # explicitly out of scope to re-derive per sweep here), so whatever
    # registry state this daemon happened to start against is frozen for its
    # entire lifetime. If that state was anything other than "ok", repairing
    # the registry later does NOT self-heal this already-running daemon —
    # only a fresh one-shot sweep, or restarting this daemon, re-reads it.
    # Warn once, at start, so that is not silently discovered days later.
    if [[ "$_HC_ROSTER_STATUS" != "ok" ]]; then
        log "⚠️  roster: this daemon started with registry status '${_HC_ROSTER_STATUS}' — its team roster is FROZEN at start (source-time snapshot) and will NOT self-heal even after the registry is repaired. Restart this daemon once the registry reads clean (XACA-1223-017)."
    fi

    # XACA-0894-004 (Review #1): release the run lock deterministically on
    # daemon shutdown instead of relying solely on the 600s staleness
    # backstop. _hc_run_lock_release is ownership-aware (checks the pid file
    # against $$ before removing anything — see its header comment), so this
    # is safe to call unconditionally even when this trap fires in an
    # invocation that never acquired the lock, already released it, or whose
    # acquire attempt is not the one currently holding it: in every such case
    # it is a safe no-op. It IS a real fix in the one case that matters: the
    # signal arriving while run_health_check is mid-sweep (between a
    # successful _hc_acquire_run_lock and its own release call at the end),
    # which the exit here would otherwise bypass.
    trap 'log "Daemon stopped"; _hc_run_lock_release; exit 0' INT TERM

    while true; do
        run_health_check
        sleep $DAEMON_INTERVAL
    done
}

# ============================================================================
# Main
# ============================================================================
# XACA-0889-017: sourced-vs-executed guard. Without this, `source
# lcars-health-check.sh` (the only way a test harness — or any future caller
# — can reuse _hc_check_health_with_retry/check_server_health/etc. as
# functions) unconditionally fired a real run_health_check sweep as a side
# effect of sourcing, including restarts when STATUS_ONLY is false. Verified:
# sourcing this file before this guard wrote a live entry to
# /tmp/lcars-health.log and printed the full health-check banner.
#
# $zsh_eval_context is zsh's stack of the contexts the currently-running code
# is nested under; its LAST element is "toplevel" only when THIS file is the
# outermost script being run (`./lcars-health-check.sh` or
# `zsh lcars-health-check.sh`), and "file" when it was reached via
# `source`/`.` from another script or an interactive shell. Functions/vars
# defined above this guard are still fully usable after sourcing — only the
# auto-run at the bottom is suppressed.
if [[ "${zsh_eval_context[-1]}" == "toplevel" ]]; then
    if [[ "$DAEMON_MODE" == "true" ]]; then
        run_daemon
    else
        run_health_check
        _hc_sweep_rc=$?
        [[ -n "$_HC_WATCHER_PID" ]] && kill "$_HC_WATCHER_PID" 2>/dev/null
        exit $_hc_sweep_rc
    fi
fi
