#!/usr/bin/env bash
# ci-host.sh - pause / resume / status of a self-hosted CI host (XACA-1440).
#
# Thin CLI over lib/ci-host-lib.sh. Run it ON the CI host as an admin user
# (privileged steps use `sudo -n`; no SSH anywhere). Design:
# kanban/plans/XACA-1440/XACA-1440_ci_host_design.md
#
#   ci-host.sh pause  --host H [--reason TEXT] [--drain-timeout SECS] [--redirect-to HOST] [--force] [--dry-run]
#   ci-host.sh resume --host H [--online-timeout SECS] [--dry-run]
#   ci-host.sh status --host H [--json]
#   ci-host.sh recycle --host H [--if-idle] [--min-uptime SECS [--pressure-min-uptime SECS] [--pressure-mem-free-pct PCT]] [--online-timeout SECS] [--recover] [--dry-run]
#
# The last stdout line is always:  RESULT: <NAME> host=<h> rc=<n> detail=<...>
# (with `status --json` the RESULT line goes to stderr so stdout stays pure JSON).
set -u

_CIH_CLI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ci-host-lib.sh
. "${CIH_LIB:-$_CIH_CLI_DIR/lib/ci-host-lib.sh}"

usage() {
  cat <<'USAGE'
Usage:
  ci-host.sh pause  --host H [--reason TEXT] [--drain-timeout SECS] [--redirect-to HOST] [--force] [--dry-run]
  ci-host.sh resume --host H [--online-timeout SECS] [--dry-run]
  ci-host.sh status --host H [--json]
  ci-host.sh recycle --host H [--if-idle] [--min-uptime SECS [--pressure-min-uptime SECS] [--pressure-mem-free-pct PCT]] [--online-timeout SECS] [--recover] [--dry-run]

H is romulus or vulcan (any case). The old names m1mini (= romulus) and m4mini (= vulcan)
are accepted aliases until XACA-1936 closes the rename window; either spelling finds the same
daemons, state files (<state-dir>/m1mini.* / m4mini.*) and GitHub runners (XACA-1937).
Run ON the CI host as an admin user.
pause drains (never cancels a job), then stops the runners and the VM.
Defaults: --drain-timeout 3600, --online-timeout 300.
recycle (XACA-1708-004) restarts the Lima VM (graceful stop, never -f) ONLY when it is safe: no CI job
running (checked LOCALLY: Runner.Worker in the VM / on the macOS lane, pool agent slots; no GitHub access needed), no operator pause marker, no recycle sentinel, VM Running. Every
unreadable state refuses. It writes <state-dir>/<host>.recycle.json for the whole stop+start window.
  --if-idle      a busy host is a silent NOOP (rc 0) instead of BUSY (rc 13): for schedules
  --min-uptime N NOOP (rc 0) unless the guest has been up at least N seconds; unreadable uptime refuses
  --pressure-min-uptime N  (XACA-2079, needs --min-uptime; default 3600) when the guest is below --min-uptime
                 but the HOST is under memory pressure (sysctl kern.memorystatus_vm_pressure_level >= 2, OR
                 memory_pressure free% < --pressure-mem-free-pct), the uptime floor drops to N. Same thresholds
                 as the CI pool's mem-pressure / mem-free-low refusals. Unreadable pressure data never counts
                 as pressure (plain --min-uptime rule). Every other gate (idle, --if-idle, pause, sentinel) still applies.
  --pressure-mem-free-pct P (needs --min-uptime; default 35 = pool DEFAULT_THRESHOLDS.memFreePct, env
                 CIH_PRESSURE_MEM_FREE_PCT) free-memory percentage below which the host counts as under pressure.
  RESULT detail names the uptime rule: `rule=min-uptime ...`, `rule=pressure level=L free=F% floor=Ns ...`,
  `rule=none` (no --min-uptime). A NOOP skipped below the pressure floor WHILE under pressure has a detail
  starting `NOOP_MIN_UPTIME_UNDER_PRESSURE` (still RESULT NOOP, rc 0) so a reporter can surface it.
  --recover      finish an interrupted/failed recycle (start the VM, wait online, retire the sentinel)
--drain-timeout must be at least two poll intervals (30 s at the default 15 s poll); smaller is a usage error (rc 2).

Exit codes (stable; the last stdout line is `RESULT: <NAME> host=<h> rc=<n> detail=<...>`):
  rc  NAME            Meaning
   0  OK / NOOP       Done, or already in the requested state (idempotent re-run; `NOOP` in the RESULT line). `status`: active and healthy.
   1  INTERNAL        Bug or unexpected condition.
   2  USAGE           Bad or missing flag, unknown host.
   3  REFUSED         Routing precondition (R1, R2 fallback dead, malformed variable, `--redirect-to` target offline). Zero mutating calls made.
   4  DRAIN_TIMEOUT   H still busy, or still has pinned queued jobs, at `--drain-timeout`. Routing already moved; nothing stopped.
   5  ENV             Host not provisioned on this machine (`PLIST_VM` absent), `sudo -n` unavailable, `limactl` or python3 missing. Checked before any GitHub call.
   6  GITHUB          `gh` unauthenticated or not admin, an API/network error, an identity conflict, zero runners for H, or any response not classifiable as exactly what was asked for.
   7  LOCAL_SERVICE   A unit, daemon, VM stop or VM start failed, or the VM did not reach `Stopped`/`Running` within 120 s.
   8  ONLINE_TIMEOUT  `resume`: H's runners not all `online` within `--online-timeout` (default 300 s). Variables not restored.
   9  STATE_CONFLICT  Corrupt or foreign marker, live lock, saved-vs-live mismatch on re-pause, or `pause` during `resuming`. Refuses to guess.
  10  PAUSED          `status` only: marker `paused`, reality agrees.
  11  TRANSITIONAL    `status` only: `draining`/`resuming`, drift, or corrupt marker.
  12  DEGRADED        `status` only: active (no marker), but VM down or H's runners not online.
  13  BUSY            `recycle` only: a CI job is running on the host (local check). Nothing was stopped.
  14  RECYCLE_PENDING `recycle` only: a recycle sentinel exists (running or interrupted), or an `error` sentinel's
                  scheduled retries are used up (CIH_RECYCLE_AUTO_RETRIES, default 2). Use `recycle --recover`.
  (recycle also uses 3 REFUSED = VM not Running, 9 STATE_CONFLICT = operator pause marker / corrupt sentinel / live lock,
   6 / 7 / 8 as for pause and resume.)
USAGE
}

main() {
  local cmd="${1:-}" rc json=0 a
  case "$cmd" in
    -h|--help|help) usage; return 0 ;;
    pause|resume|status|recycle) shift ;;
    '') usage >&2; CIH_HOST=""; CIH_RESULT_NAME=USAGE; CIH_RESULT_DETAIL="no command"; _emit 2; return 2 ;;
    *)  usage >&2; CIH_HOST=""; CIH_RESULT_NAME=USAGE; CIH_RESULT_DETAIL="unknown command '$cmd'"; _emit 2; return 2 ;;
  esac
  for a in "$@"; do
    case "$a" in -h|--help) usage; return 0 ;; --json) json=1 ;; esac
  done
  trap '[ -z "${CIH_HOST:-}" ] || cih_lock_release "$CIH_HOST"' EXIT
  "cih_cmd_$cmd" "$@"; rc=$?
  [ "$json" = "1" ] && [ "$cmd" = "status" ] && _CIH_RESULT_TO_STDERR=1
  _emit "$rc"
  return "$rc"
}

_emit() { # RC
  local rc="$1" name="${CIH_RESULT_NAME:-}" detail="${CIH_RESULT_DETAIL:-}"
  [ -n "$name" ] || name="$(_cih_name_for_rc "$rc")"
  [ -n "$detail" ] || { [ "$rc" = "0" ] && detail="ok" || detail="see messages above"; }
  detail="$(printf '%s' "$detail" | tr '\n' ' ')"
  if [ -n "${_CIH_RESULT_TO_STDERR:-}" ]; then
    printf 'RESULT: %s host=%s rc=%s detail=%s\n' "$name" "${CIH_HOST:-}" "$rc" "$detail" >&2
  else
    printf 'RESULT: %s host=%s rc=%s detail=%s\n' "$name" "${CIH_HOST:-}" "$rc" "$detail"
  fi
}

main "$@"
exit $?
