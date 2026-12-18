#!/usr/bin/env bash
# cellar-watch-trigger.sh — Invoked by com.aiteamforge.cellar-watch LaunchAgent when
# the Homebrew Cellar dir for aiteamforge changes.
#
# Guards against the uninstall-fires-watcher race (XACA-0578 audit Q1d): when a
# user runs `brew uninstall aiteamforge`, launchd fires this watcher because the
# Cellar parent dir's mtime changes. At that moment the formula is gone and an
# `aiteamforge upgrade` call would fail confusingly. Verify the formula is
# actually installed before chaining the upgrade.
#
# XACA-1934: launchd WatchPaths on the Cellar dir is RECURSIVE, so writes INSIDE
# the keg (bytecode caches, xattrs) fire this watcher too, not only brew installs.
# Guard 4 below skips the refresh when the keg version is unchanged. Consequence:
# a same-version `brew reinstall` does not refresh; run
# `aiteamforge upgrade --non-interactive` by hand to force one.
#
# XACA-0578

set -eo pipefail

# Default is the WORKING dir ~/aiteamforge (not the ~/.aiteamforge config dir),
# matching the tap CLI and the LaunchAgent (XACA-1384).
AITEAMFORGE_DIR="${AITEAMFORGE_DIR:-$HOME/aiteamforge}"
LOG_FILE="${AITEAMFORGE_DIR}/logs/cellar-watch.log"
mkdir -p "$(dirname "$LOG_FILE")"

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"; }

# XACA-1934 Guard 4 helper: succeed (0) ONLY when the Cellar holds exactly one keg
# dir whose name equals the working-dir .installed-version stamp (normalised like
# doctor's check_version_drift: whitespace stripped, leading 'v' dropped). Every
# failure to read returns 1, so the caller refreshes (fail open). Called only as
# an `if` condition, so set -e does not abort on a failed read inside it.
version_unchanged() {
  local cellar stamp stamp_file="${AITEAMFORGE_DIR}/.installed-version" entry keg="" count=0
  cellar="$(brew --cellar aiteamforge 2>/dev/null)" || return 1
  [ -n "$cellar" ] && [ -d "$cellar" ] || return 1
  [ -f "$stamp_file" ] || return 1
  stamp="$(tr -d '[:space:]' < "$stamp_file" 2>/dev/null | sed 's/^v//')" || return 1
  [ -n "$stamp" ] || return 1
  for entry in "$cellar"/*; do   # the glob skips dot-entries (.DS_Store, .metadata)
    [ -d "$entry" ] || continue
    count=$((count + 1))
    keg="${entry##*/}"
  done
  [ "$count" -eq 1 ] && [ "$keg" = "$stamp" ] || return 1
  _G4_KEG="$keg"
}

# XACA-1240: the run logic lives in main() so bash parses it fully before
# executing it; `aiteamforge upgrade` rewrites this file in place (see final line).
main() {
  log "===== cellar-watch trigger fired ====="

  # Guard 1: brew available?
  if ! command -v brew &>/dev/null; then
    log "WARNING: brew not on PATH ($PATH) — skipping upgrade"
    exit 0
  fi

  # Guard 2: formula installed? (catches uninstall events firing this watcher)
  if ! brew list aiteamforge &>/dev/null; then
    log "INFO: aiteamforge formula not installed — likely an uninstall event, skipping upgrade"
    exit 0
  fi

  # Guard 3: aiteamforge CLI reachable?
  if ! command -v aiteamforge &>/dev/null; then
    log "WARNING: aiteamforge CLI not on PATH — Cellar may be mid-install, skipping"
    exit 0
  fi

  # Guard 4: version unchanged? (XACA-1934)
  # WatchPaths on the Cellar dir is RECURSIVE (FSEvents), so ANY write inside the
  # keg fires this watcher — a keg-run python writing __pycache__, a Spotlight
  # xattr, our own refresh. Skip only when the Cellar holds exactly ONE keg and its
  # version equals the working-dir stamp doctor's check_version_drift compares.
  # Two kegs (an upgrade pouring; also EVERY event on a box that keeps old kegs
  # via HOMEBREW_NO_INSTALL_CLEANUP), a keg name that differs from the stamp
  # (a revision suffix counts: 0.9.0_1 != 0.9.0, 0.9.0_1 == 0.9.0_1), or anything
  # unreadable FAILS OPEN to the refresh so a real upgrade is never missed.
  # Known edge: `brew reinstall` of the SAME version is skipped (the working dir
  # already matches); force a refresh with `aiteamforge upgrade --non-interactive`.
  if version_unchanged; then
    log "INFO: no version change — skipping refresh (Cellar keg ${_G4_KEG} == working-dir stamp)"
    exit 0
  fi

  # Run the working-dir refresh
  # XACA-1781: this watcher is a REFRESH-only caller — Homebrew already changed the
  # Cellar (that is what fired us), so `aiteamforge upgrade` must not run
  # `brew upgrade` itself. Without AITEAMFORGE_BREW_UPGRADE_DONE=1 it would, which
  # could upgrade past the version-pin hold (honoured only by auto-upgrade.sh) and
  # race auto-upgrade's own brew run for Homebrew's lock. Per-command, not exported.
  log "Running: aiteamforge upgrade --non-interactive"
  if AITEAMFORGE_BREW_UPGRADE_DONE=1 aiteamforge upgrade --non-interactive >> "$LOG_FILE" 2>&1; then
    log "SUCCESS: working-dir refresh complete"
  else
    rc=$?
    log "ERROR: aiteamforge upgrade --non-interactive exited $rc"
    exit "$rc"
  fi

  log "===== cellar-watch trigger complete ====="
}

# XACA-1240: bash parses a whole command line before running it, so this call
# line is already in memory when `aiteamforge upgrade` rewrites this file in
# place mid-run. The `exit` MUST stay on this same line — a bare `main "$@"`
# lets bash read on into the rewritten bytes after main returns.
main "$@"; exit $?
